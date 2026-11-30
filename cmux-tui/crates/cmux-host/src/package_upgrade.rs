//! `cmux host package-upgraded`: what the deb/rpm postinst starts after an upgrade
//! (`scripts/ci/linux-postinst.sh`, in a transient systemd unit so dpkg/rpm do not wait).
//!
//! An upgrade replaces `/usr/bin/cmux` and `/usr/bin/acpmux`, but the running cmux-host and
//! acpmux daemons keep the old code (version skew). This verb drains first, the way the Cloud
//! updater waits for idle (`updater::busy_sessions_in`, retried every `BUSY_RETRY`): while any
//! logged-in user's acpmux runs a turn, waits on a permission or starts an agent, it waits. Once
//! idle, it restarts what runs the replaced code, and the new daemons adopt the agents. Past the
//! bound it restarts nothing, kills nothing, and writes [`PENDING`] ("update pending"; the status
//! replies carry it as `update_pending`, which the client shows as "update available"), and arms
//! one repeating timer ([`RETRY_UNIT`], every [`RETRY_EVERY`]) that looks again; the run that finds
//! every session idle applies the update, clears the marker and stops the timer. A reboot applies
//! it too (the marker names its boot, so the status replies drop a spent one).
//! A reply it cannot read counts as busy (fails closed), as in the updater.

use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

pub const HOST_UNIT: &str = "cmux-host.service";
pub const ACPMUX_UNIT: &str = "acpmux.service";
/// The package's acpmux; a daemon whose executable was this path before the upgrade replaced it.
pub const PACKAGE_ACPMUX: &str = "/usr/bin/acpmux";
pub const PACKAGE_CMUX: &str = "/usr/bin/cmux";
/// "Update pending": the drain timed out, the new binaries are installed, the old daemons run.
pub const PENDING: &str = cmux_server_core::update_pending::PATH;
/// The transient timer (and its service) that retries a deferred update.
pub const RETRY_UNIT: &str = "cmux-package-upgraded-retry";
/// How often a deferred update is looked at again.
pub const RETRY_EVERY: &str = "15min";
/// How long the drain waits for idle by default before it defers.
pub const DEFAULT_WAIT: Duration = Duration::from_secs(6 * 60 * 60);

/// One look's verdict.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    /// Every session is idle: restart now.
    Restart,
    /// Sessions are busy (by name) and the bound is not reached: look again later.
    Wait(Vec<String>),
    /// The bound is reached while busy (or unreadable): mark pending, restart nothing.
    Defer(String),
}

/// The pure rule: `busy` is the union of every user's busy sessions, an Err when one could
/// not be read (counted as busy).
pub fn decide(busy: &Result<Vec<String>, String>, waited: Duration, bound: Duration) -> Step {
    let why = match busy {
        Ok(names) if names.is_empty() => return Step::Restart,
        Ok(names) => names.join(", "),
        Err(e) => e.clone(),
    };
    if waited >= bound {
        return Step::Defer(why);
    }
    Step::Wait(match busy {
        Ok(names) => names.clone(),
        Err(e) => vec![format!("(unreadable: {e})")],
    })
}

/// What the drain touches, so tests run it against a fake machine.
pub trait Machine {
    /// Every logged-in user's busy acpmux sessions; Err when one could not be read.
    fn busy(&mut self) -> Result<Vec<String>, String>;
    /// Restart what runs replaced code: cmux-host.service if active, each user's acpmux.service
    /// whose ExecStart is the package's acpmux (the binary the upgrade replaced). The names of what it restarted.
    fn restart(&mut self) -> Result<Vec<String>, String>;
    fn sleep(&mut self, d: Duration);
    fn elapsed(&self) -> Duration;
    /// The marker's text, None when there is none.
    fn read_pending(&self) -> Option<String>;
    fn write_pending(&mut self, body: &str) -> Result<(), String>;
    fn clear_pending(&mut self);
    /// This boot's id (`/proc/sys/kernel/random/boot_id`), empty when unknown.
    fn boot_id(&self) -> String;
    /// Arm [`RETRY_UNIT`]'s repeating timer unless it is armed: true when this call armed it.
    fn arm_retry(&mut self) -> Result<bool, String>;
    /// Stop [`RETRY_UNIT`]'s timer (none armed is fine).
    fn cancel_retry(&mut self);
}

#[derive(Debug, PartialEq, Eq)]
pub enum Outcome {
    Restarted(Vec<String>),
    Deferred(String),
    Failed(String),
}

/// The marker a deferral writes: the update's `version` (the one given, else the pending
/// marker's), waiting `since` the first deferral of that version on this boot.
pub fn pending_marker(
    prior: Option<&str>,
    version: Option<&str>,
    now_secs: u64,
    boot_id: &str,
    busy: &str,
) -> cmux_server_core::update_pending::Marker {
    use cmux_server_core::update_pending::{Marker, UpdatePending, current};
    let prior = prior.and_then(|t| current(t, Some(boot_id).filter(|b| !b.is_empty())));
    let version = version.map(str::to_owned).or_else(|| prior.as_ref().map(|p| p.version.clone()));
    let version = version.unwrap_or_default();
    let since = prior.filter(|p| p.version == version).map_or(now_secs, |p| p.since);
    Marker {
        pending: UpdatePending { version, since },
        boot_id: boot_id.to_owned(),
        busy: busy.to_owned(),
    }
}

/// Look, wait every `poll` while busy, and restart or defer.
pub fn drain(
    m: &mut impl Machine,
    bound: Duration,
    poll: Duration,
    now_secs: u64,
    version: Option<&str>,
) -> Outcome {
    let mut last_said = String::new();
    loop {
        let busy = m.busy();
        match decide(&busy, m.elapsed(), bound) {
            Step::Restart => {
                return match m.restart() {
                    Ok(done) => {
                        m.clear_pending();
                        m.cancel_retry();
                        Outcome::Restarted(done)
                    }
                    Err(e) => Outcome::Failed(e),
                };
            }
            Step::Wait(names) => {
                let said = names.join(", ");
                if said != last_said {
                    log(&format!("waiting for idle: {said}"));
                    last_said = said;
                }
                m.sleep(poll);
            }
            Step::Defer(why) => {
                let prior = m.read_pending();
                let marker =
                    pending_marker(prior.as_deref(), version, now_secs, &m.boot_id(), &why);
                let body = serde_json::to_string(&marker).unwrap_or_default();
                if let Err(e) = m.write_pending(&body) {
                    log(&format!("writing {PENDING}: {e}"));
                }
                match m.arm_retry() {
                    Ok(true) => {
                        log(&format!("armed {RETRY_UNIT}.timer: looks again every {RETRY_EVERY}"))
                    }
                    Ok(false) => {}
                    Err(e) => log(&format!("arming {RETRY_UNIT}.timer: {e}")),
                }
                return Outcome::Deferred(why);
            }
        }
    }
}

fn log(line: &str) {
    eprintln!("cmux host package-upgraded: {line}");
}

const USAGE: &str =
    "usage: cmux host package-upgraded [--version V] [--wait-secs N] [--poll-secs N]";

/// The verb. Exits 0 on a restart and on a deferral (the package is installed either way).
pub fn verb(args: &[String]) -> u8 {
    let mut bound = DEFAULT_WAIT;
    let mut poll = crate::updater::role::BUSY_RETRY;
    let mut version = None;
    let mut it = args.iter();
    while let Some(a) = it.next() {
        let secs =
            |v: Option<&String>| v.and_then(|v| v.parse::<u64>().ok()).map(Duration::from_secs);
        match a.as_str() {
            "--wait-secs" => match secs(it.next()) {
                Some(d) => bound = d,
                None => return usage(),
            },
            "--poll-secs" => match secs(it.next()) {
                Some(d) => poll = d.max(Duration::from_secs(1)),
                None => return usage(),
            },
            "--version" => match it.next() {
                Some(v) if !v.is_empty() => version = Some(v.clone()),
                _ => return usage(),
            },
            _ => return usage(),
        }
    }
    let now = crate::updater::role::now();
    match drain(&mut Real::new(), bound, poll, now, version.as_deref()) {
        Outcome::Restarted(done) if done.is_empty() => {
            log("idle; nothing ran the old binaries");
            0
        }
        Outcome::Restarted(done) => {
            log(&format!("idle; restarted {}", done.join(", ")));
            0
        }
        Outcome::Deferred(why) => {
            log(&format!(
                "still busy ({why}); restart deferred, update pending ({PENDING}), retried by {RETRY_UNIT}.timer"
            ));
            0
        }
        Outcome::Failed(e) => {
            log(&format!("restart failed: {e}"));
            1
        }
    }
}

fn usage() -> u8 {
    eprintln!("{USAGE}");
    2
}

/// A logged-in user whose systemd user manager may run acpmux.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Login {
    pub uid: u32,
    pub name: String,
}

/// `loginctl list-users --no-legend` rows: `UID USER ...`.
pub fn logins_in(out: &str) -> Vec<Login> {
    out.lines()
        .filter_map(|l| {
            let mut w = l.split_whitespace();
            let uid = w.next()?.parse().ok()?;
            let name = w.next()?.to_owned();
            Some(Login { uid, name })
        })
        .collect()
}

/// Whether a unit's `ExecStart` (`systemctl show -p ExecStart --value`: `{ path=/usr/bin/acpmux ;
/// argv[]=... }`) runs the package's `path`, the binary the upgrade replaced. A unit of another
/// build (an app's bundled acpmux, the Cloud store's) is not the package's to restart.
pub fn runs_package_binary(exec_start: &str, path: &str) -> bool {
    exec_start
        .split(';')
        .filter_map(|f| f.trim().trim_start_matches('{').trim().strip_prefix("path="))
        .any(|p| p.trim() == path)
}

struct Real {
    began: Instant,
}

impl Real {
    fn new() -> Self {
        Real { began: Instant::now() }
    }
}

/// `timeout 20 runuser -u USER -- env XDG_RUNTIME_DIR=... ARGS`: (exit 0, stdout).
fn as_user(login: &Login, args: &[&str]) -> Option<(bool, String)> {
    let out = Command::new("timeout")
        .args(["20", "runuser", "-u", &login.name, "--", "env"])
        .arg(format!("XDG_RUNTIME_DIR=/run/user/{}", login.uid))
        .args(args)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    Some((out.status.success(), String::from_utf8_lossy(&out.stdout).into_owned()))
}

fn logins() -> Result<Vec<Login>, String> {
    let out = Command::new("timeout")
        .args(["20", "loginctl", "list-users", "--no-legend"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .map_err(|e| format!("loginctl: {e}"))?;
    if !out.status.success() {
        return Err("loginctl list-users failed".to_owned());
    }
    Ok(logins_in(&String::from_utf8_lossy(&out.stdout)))
}

/// One user's busy sessions, by the updater's rule; Err (busy) when unreadable.
fn user_busy(login: &Login) -> Result<Vec<String>, String> {
    if !Path::new(&format!("/run/user/{}", login.uid)).is_dir() {
        return Ok(Vec::new());
    }
    let who = &login.name;
    let (_, status) = as_user(login, &[PACKAGE_ACPMUX, "--json", "daemon", "status"])
        .ok_or_else(|| format!("{who}: acpmux did not run"))?;
    match crate::updater::daemon_running(&status) {
        Some(false) => return Ok(Vec::new()),
        None => return Err(format!("{who}: acpmux daemon status is unreadable")),
        Some(true) => {}
    }
    let (ok, ls) = as_user(login, &[PACKAGE_ACPMUX, "--json", "ls"])
        .ok_or_else(|| format!("{who}: acpmux ls did not run"))?;
    if !ok {
        return Err(format!("{who}: acpmux ls failed"));
    }
    let busy = crate::updater::busy_sessions_in(&ls)
        .ok_or_else(|| format!("{who}: acpmux ls is unreadable"))?;
    Ok(busy.into_iter().map(|s| format!("{who}/{s}")).collect())
}

impl Machine for Real {
    fn busy(&mut self) -> Result<Vec<String>, String> {
        let mut all = Vec::new();
        for login in logins()? {
            all.extend(user_busy(&login)?);
        }
        Ok(all)
    }

    fn restart(&mut self) -> Result<Vec<String>, String> {
        let mut done = Vec::new();
        // Each user's acpmux first, so the new cmux-host sees the new acpmux.
        for login in logins()? {
            let Some((_, exec)) = as_user(
                &login,
                &["systemctl", "--user", "show", "-p", "ExecStart", "--value", ACPMUX_UNIT],
            ) else {
                continue;
            };
            if !runs_package_binary(&exec, PACKAGE_ACPMUX) {
                continue;
            }
            match as_user(&login, &["systemctl", "--user", "try-restart", ACPMUX_UNIT]) {
                Some((true, _)) => done.push(format!("{}/{ACPMUX_UNIT}", login.name)),
                _ => {
                    return Err(format!(
                        "{}: systemctl --user try-restart {ACPMUX_UNIT}",
                        login.name
                    ));
                }
            }
        }
        let active = Command::new("systemctl")
            .args(["is-active", "--quiet", HOST_UNIT])
            .status()
            .is_ok_and(|s| s.success());
        if active {
            let ok = Command::new("systemctl")
                .args(["try-restart", HOST_UNIT])
                .status()
                .is_ok_and(|s| s.success());
            if !ok {
                return Err(format!("systemctl try-restart {HOST_UNIT}"));
            }
            done.push(HOST_UNIT.to_owned());
        }
        Ok(done)
    }

    fn sleep(&mut self, d: Duration) {
        std::thread::sleep(d);
    }

    fn elapsed(&self) -> Duration {
        self.began.elapsed()
    }

    fn write_pending(&mut self, body: &str) -> Result<(), String> {
        let path = Path::new(PENDING);
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
        }
        let tmp = path.with_extension("json.tmp");
        std::fs::write(&tmp, format!("{body}\n")).map_err(|e| e.to_string())?;
        std::fs::rename(&tmp, path).map_err(|e| e.to_string())
    }

    fn clear_pending(&mut self) {
        let _ = std::fs::remove_file(PENDING);
    }

    fn read_pending(&self) -> Option<String> {
        std::fs::read_to_string(PENDING).ok()
    }

    fn boot_id(&self) -> String {
        std::fs::read_to_string(BOOT_ID).map(|t| t.trim().to_owned()).unwrap_or_default()
    }

    fn arm_retry(&mut self) -> Result<bool, String> {
        let timer = format!("{RETRY_UNIT}.timer");
        if systemctl(&["is-active", "--quiet", &timer]) {
            return Ok(false);
        }
        // A stopped or failed one of an earlier deferral keeps its name until it is reset.
        let _ = systemctl(&["stop", &timer]);
        let _ = systemctl(&["reset-failed", &timer, &format!("{RETRY_UNIT}.service")]);
        let ok = Command::new("timeout")
            .args(["20", "systemd-run", "--quiet", "--collect"])
            .arg(format!("--unit={RETRY_UNIT}"))
            .arg(format!("--on-active={RETRY_EVERY}"))
            .arg(format!("--on-unit-active={RETRY_EVERY}"))
            // retry-prompt-ok: a systemd timer description; the timer is the automatic retry
            .arg("--description=cmux: retry the deferred package update")
            .args(retry_argv())
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success());
        if ok { Ok(true) } else { Err(format!("systemd-run --unit={RETRY_UNIT} failed")) }
    }

    fn cancel_retry(&mut self) {
        let _ = systemctl(&["stop", &format!("{RETRY_UNIT}.timer")]);
    }
}

const BOOT_ID: &str = "/proc/sys/kernel/random/boot_id";

/// What the retry timer runs: one look (`--wait-secs 0`), the version from the marker.
pub fn retry_argv() -> [&'static str; 5] {
    [PACKAGE_CMUX, "host", "package-upgraded", "--wait-secs", "0"]
}

/// `timeout 20 systemctl ARGS` exited 0.
fn systemctl(args: &[&str]) -> bool {
    Command::new("timeout")
        .arg("20")
        .arg("systemctl")
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A machine whose acpmux answers `busy` per look, one entry each (the last repeats).
    struct Fake {
        looks: Vec<Result<Vec<String>, String>>,
        slept: Duration,
        restarted: u32,
        pending: Option<String>,
        /// The retry timer is armed.
        armed: bool,
        /// Times a call armed it.
        arms: u32,
        boot: String,
    }

    impl Fake {
        fn new(looks: Vec<Result<Vec<String>, String>>) -> Self {
            Fake {
                looks,
                slept: Duration::ZERO,
                restarted: 0,
                pending: Some("old".into()),
                armed: false,
                arms: 0,
                boot: "boot-1".into(),
            }
        }
    }

    impl Machine for Fake {
        fn busy(&mut self) -> Result<Vec<String>, String> {
            if self.looks.len() > 1 { self.looks.remove(0) } else { self.looks[0].clone() }
        }
        fn restart(&mut self) -> Result<Vec<String>, String> {
            self.restarted += 1;
            Ok(vec![HOST_UNIT.to_owned()])
        }
        fn sleep(&mut self, d: Duration) {
            self.slept += d;
        }
        fn elapsed(&self) -> Duration {
            self.slept
        }
        fn write_pending(&mut self, body: &str) -> Result<(), String> {
            self.pending = Some(body.to_owned());
            Ok(())
        }
        fn clear_pending(&mut self) {
            self.pending = None;
        }
        fn read_pending(&self) -> Option<String> {
            self.pending.clone()
        }
        fn boot_id(&self) -> String {
            self.boot.clone()
        }
        fn arm_retry(&mut self) -> Result<bool, String> {
            if self.armed {
                return Ok(false);
            }
            self.armed = true;
            self.arms += 1;
            Ok(true)
        }
        fn cancel_retry(&mut self) {
            self.armed = false;
        }
    }

    fn marker(m: &Fake) -> cmux_server_core::update_pending::Marker {
        cmux_server_core::update_pending::parse_marker(m.pending.as_deref().unwrap()).unwrap()
    }

    const BOUND: Duration = Duration::from_secs(60);
    const POLL: Duration = Duration::from_secs(15);

    #[test]
    fn idle_sessions_restart_at_once_and_clear_pending() {
        let mut m = Fake::new(vec![Ok(vec![])]);
        assert_eq!(
            drain(&mut m, BOUND, POLL, 7, Some("2.0")),
            Outcome::Restarted(vec![HOST_UNIT.into()])
        );
        assert_eq!((m.restarted, m.slept, m.pending), (1, Duration::ZERO, None));
    }

    #[test]
    fn a_busy_session_that_ends_restarts_after_the_wait() {
        let mut m = Fake::new(vec![Ok(vec!["cmux/chat".into()]), Ok(vec![])]);
        assert!(matches!(drain(&mut m, BOUND, POLL, 7, Some("2.0")), Outcome::Restarted(_)));
        assert_eq!((m.restarted, m.slept), (1, POLL));
    }

    #[test]
    fn a_busy_session_past_the_bound_defers_and_marks_pending_without_a_restart() {
        let mut m = Fake::new(vec![Ok(vec!["cmux/chat".into()])]);
        assert_eq!(
            drain(&mut m, BOUND, POLL, 7, Some("2.0")),
            Outcome::Deferred("cmux/chat".into())
        );
        assert_eq!(m.restarted, 0, "a busy session is never restarted under");
        let pending: serde_json::Value =
            serde_json::from_str(m.pending.as_deref().unwrap()).unwrap();
        assert_eq!(pending["since"], 7);
        assert_eq!(pending["version"], "2.0");
        assert_eq!(pending["boot_id"], "boot-1");
        assert_eq!(pending["busy"], "cmux/chat");
        assert!(m.armed, "a deferral arms the retry");
    }

    #[test]
    fn retries_keep_one_timer_and_the_first_since_and_an_apply_cancels_it() {
        let mut m = Fake::new(vec![Ok(vec!["cmux/chat".into()])]);
        m.pending = None;
        assert!(matches!(drain(&mut m, BOUND, POLL, 7, Some("2.0")), Outcome::Deferred(_)));
        // The timer's run: one look, no version given, still busy.
        assert!(matches!(drain(&mut m, Duration::ZERO, POLL, 900, None), Outcome::Deferred(_)));
        assert!(matches!(drain(&mut m, Duration::ZERO, POLL, 1800, None), Outcome::Deferred(_)));
        assert_eq!(m.arms, 1, "re-arming an armed timer makes no second one");
        let k = marker(&m);
        assert_eq!((k.pending.version.as_str(), k.pending.since), ("2.0", 7));
        // A newer package while the old one waits starts its own wait.
        assert!(matches!(
            drain(&mut m, Duration::ZERO, POLL, 2000, Some("3.0")),
            Outcome::Deferred(_)
        ));
        let k = marker(&m);
        assert_eq!((k.pending.version.as_str(), k.pending.since), ("3.0", 2000));
        // Idle at last: applied, the marker cleared, the timer stopped.
        m.looks = vec![Ok(vec![])];
        assert!(matches!(drain(&mut m, Duration::ZERO, POLL, 2700, None), Outcome::Restarted(_)));
        assert_eq!((m.pending.as_deref(), m.armed, m.restarted), (None, false, 1));
        // A later deferral arms a fresh one.
        m.looks = vec![Ok(vec!["b".into()])];
        assert!(matches!(
            drain(&mut m, Duration::ZERO, POLL, 3000, Some("4.0")),
            Outcome::Deferred(_)
        ));
        assert_eq!((m.armed, m.arms), (true, 2));
    }

    #[test]
    fn a_marker_of_an_earlier_boot_starts_a_new_wait() {
        let prior = r#"{"version":"2.0","since":7,"boot_id":"boot-0"}"#;
        let k = pending_marker(Some(prior), None, 99, "boot-1", "a");
        assert_eq!(
            (k.pending.version.as_str(), k.pending.since, k.boot_id.as_str()),
            ("", 99, "boot-1")
        );
        let k = pending_marker(Some(prior), Some("2.0"), 99, "boot-0", "a");
        assert_eq!(k.pending.since, 7);
        assert_eq!(retry_argv(), [PACKAGE_CMUX, "host", "package-upgraded", "--wait-secs", "0"]);
    }

    #[test]
    fn an_unreadable_acpmux_counts_as_busy() {
        let mut m = Fake::new(vec![Err("cmux: acpmux ls is unreadable".into())]);
        assert!(matches!(drain(&mut m, BOUND, POLL, 7, Some("2.0")), Outcome::Deferred(_)));
        assert_eq!(m.restarted, 0);
    }

    #[test]
    fn decide_waits_inside_the_bound() {
        let busy = Ok(vec!["a".to_owned()]);
        assert_eq!(decide(&busy, Duration::ZERO, BOUND), Step::Wait(vec!["a".into()]));
        assert_eq!(decide(&busy, BOUND, BOUND), Step::Defer("a".into()));
        assert_eq!(decide(&Ok(vec![]), BOUND * 9, BOUND), Step::Restart);
    }

    #[test]
    fn the_updaters_busy_rule_reads_a_live_turn_and_a_permission_wait() {
        let ls = r#"{"sessions":[
            {"name":"idle","status":"idle","turn":null,"pendingPermissions":0,"starting":false},
            {"name":"turn","status":"idle","turn":{"id":"t"},"pendingPermissions":0,"starting":false},
            {"name":"perm","status":"idle","turn":null,"pendingPermissions":1,"starting":false}]}"#;
        assert_eq!(crate::updater::busy_sessions_in(ls).unwrap(), vec!["turn", "perm"]);
    }

    #[test]
    fn logins_and_replaced_executables_parse() {
        let out = "1000 leo   no active\n 999 cmux yes active\n";
        assert_eq!(
            logins_in(out),
            vec![Login { uid: 1000, name: "leo".into() }, Login { uid: 999, name: "cmux".into() }]
        );
        let ours = "{ path=/usr/bin/acpmux ; argv[]=/usr/bin/acpmux daemon run ; ignore_errors=no ; start_time=[n/a] ; stop_time=[n/a] ; pid=0 ; code=(null) ; status=0/0 }";
        assert!(runs_package_binary(ours, PACKAGE_ACPMUX));
        let store = "{ path=/opt/cmux/current/bin/acpmux ; argv[]=/opt/cmux/current/bin/acpmux daemon run ; ignore_errors=no }";
        assert!(!runs_package_binary(store, PACKAGE_ACPMUX));
        assert!(!runs_package_binary("", PACKAGE_ACPMUX));
    }
}
