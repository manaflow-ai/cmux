//! `acpmux host doctor --here` (also `cmux machine doctor` with no machine):
//! whether this machine's one-line join works, step by step, each failure
//! with the exact command that fixes it.
//!
//! The steps are the Add Machine checklist's lines (`{"step","state",
//! "detail","fix"}`, then `{"report":…}`; `host_steps.rs`), so the app shows
//! them unchanged. What the join holds comes from `acpmux host join --status
//! --json` of the join install or the app's bundled acpmux:
//! `{credentialPresent, machineId, teamId, hubOrigin, hubReachable,
//! lastHeartbeat, revoked, consent: {screen, control, grantedAt?}}`; a field
//! it does not report skips its step instead of failing it.
//!
//! `--fix` runs only local, idempotent repairs (enable the installed service,
//! start the daemon). It never mints or redeems a token.

// The probes are Unix only (joining is macOS and Linux); the steps build everywhere.
#![cfg_attr(not(unix), allow(dead_code, unused_imports))]

use crate::block_on::BlockOnErased as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

use serde::Serialize;
use serde_json::{Value, json};

use crate::cli::host_steps::StepState;

/// The platform the join line comes from when the status names none: the
/// join's own default hub.
pub const JOIN_ORIGIN: &str = super::cloud_join::DEFAULT_HUB;
/// A heartbeat older than this means the machine has dropped off the mesh
/// (the hub's own limit, cmux#27079).
pub const HEARTBEAT_WITHIN_MS: u64 = 90_000;
const STATUS_TIMEOUT: Duration = Duration::from_secs(15);
const NEW_LINE: &str = "Make a new line on your Mac: cmux machine add, and paste it here";
const SERVICE: &str = "acpmux.service";
const LAUNCHD_LABEL: &str = "com.acpmux.daemon";

/// One checklist line.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct JoinStep {
    pub step: &'static str,
    pub state: StepState,
    pub detail: String,
    pub fix: Option<String>,
    /// Structured readiness data for callers such as the app. Sensitive command output is
    /// reduced to booleans before it reaches this field.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data: Option<Value>,
}

impl JoinStep {
    pub fn new(step: &'static str, state: StepState, detail: impl Into<String>) -> Self {
        Self { step, state, detail: detail.into(), fix: None, data: None }
    }

    pub fn fail(step: &'static str, detail: impl Into<String>, fix: impl Into<String>) -> Self {
        Self {
            step,
            state: StepState::Fail,
            detail: detail.into(),
            fix: Some(fix.into()),
            data: None,
        }
    }

    pub fn with_fix(mut self, fix: impl Into<String>) -> Self {
        self.fix = Some(fix.into());
        self
    }

    pub fn with_data(mut self, data: Value) -> Self {
        self.data = Some(data);
        self
    }

    pub fn healthy(&self) -> bool {
        !matches!(self.state, StepState::Fail)
    }
}

/// The installed binary.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Binary {
    Ok(PathBuf),
    Missing(PathBuf),
    NotExecutable(PathBuf),
}

/// The service that keeps the daemon running.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Service {
    /// The running daemon belongs to the installed app bundle on this Mac.
    AppManaged,
    /// Running under systemd or launchd; `linger` is Linux's (None: unknown, or macOS).
    Active { linger: Option<bool> },
    /// Not running; `installed` when its unit or plist is on disk.
    Inactive { installed: bool },
    /// No systemd user session or launchctl here (a container).
    NoManager,
    /// macOS with no one logged in at the screen: the LaunchAgent is installed and loads at the
    /// next login there (no GUI domain to load it into now); the daemon runs in place until then.
    AtNextLogin,
}

/// What `acpmux host join --status --json` said.
#[derive(Clone, Debug, PartialEq)]
pub enum Status {
    Json(Value),
    /// The installed acpmux predates joining (it refused `--status`).
    Unsupported,
    /// It failed another way; the words say how (never its output).
    Failed(String),
    /// Not asked: there is no binary to ask.
    NotRun,
}

/// The running process identifies its image independently of any CLI on disk.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct DaemonBinary {
    path: Option<PathBuf>,
    build: Option<String>,
    version: Option<String>,
}

impl DaemonBinary {
    fn from_status(status: &Value, pid_exe: impl FnOnce(u32) -> Option<PathBuf>) -> Self {
        let field = |key: &str| status[key].as_str().filter(|v| !v.is_empty() && plain(v));
        let path = field("exe").map(PathBuf::from).filter(|p| p.is_absolute()).or_else(|| {
            let pid = u32::try_from(status["pid"].as_u64()?).ok().filter(|pid| *pid > 0)?;
            pid_exe(pid).filter(|path| path.is_absolute() && plain(&path.to_string_lossy()))
        });
        #[cfg(target_os = "linux")]
        let path = path.map(crate::self_command::undeleted);
        Self {
            path,
            build: field("build").map(str::to_owned),
            version: field("version").map(str::to_owned),
        }
    }
}

/// Everything the steps read, gathered by [`probe`] (tests build it by hand).
#[derive(Clone, Debug, PartialEq)]
pub struct Facts {
    pub linux: bool,
    pub binary: Binary,
    pub service: Service,
    pub daemon_running: bool,
    pub daemon_binary: DaemonBinary,
    /// Versioned executable found first on PATH, when it resolves to another file.
    pub path_binary: Option<(PathBuf, String)>,
    /// The running daemon's capability ids (`acpmux daemon status --json`); `None` when it
    /// could not be read (no daemon, or it did not answer).
    pub capabilities: Option<Vec<String>>,
    pub status: Status,
}

/// The capability a daemon with the join consent gate serves.
pub const CONSENT_GATE: &str = "machine-consent-v1";

/// The join line's origin for fix text: the hub the status names, else development.
/// Only a bare `https://host[:port]` is printed: no user, path, query or fragment (a pasted
/// secret could hide in any of them).
fn origin(facts: &Facts) -> String {
    let bare = |o: &&str| {
        o.strip_prefix("https://").is_some_and(|rest| {
            let host = rest.strip_suffix('/').unwrap_or(rest);
            !host.is_empty()
                && host
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b':'))
        }) && plain(o)
    };
    match &facts.status {
        Status::Json(v) => v["hubOrigin"]
            .as_str()
            .filter(bare)
            .unwrap_or(JOIN_ORIGIN)
            .trim_end_matches('/')
            .to_owned(),
        _ => JOIN_ORIGIN.to_owned(),
    }
}

/// `text` as one shell word: as is when it is only `A-Za-z0-9/._-~+`, else single-quoted.
fn shell_word(text: &str) -> String {
    let bare = !text.is_empty()
        && text.bytes().all(|b| b.is_ascii_alphanumeric() || b"/._-~+".contains(&b));
    if bare { text.to_owned() } else { format!("'{}'", text.replace('\'', "'\\''")) }
}

/// Text from the status that is safe to print: no control characters and no join token or
/// machine credential.
fn plain(text: &str) -> bool {
    !text.chars().any(char::is_control) && !text.contains("cmj_") && !text.contains("cmm_")
}

fn rejoin(facts: &Facts) -> String {
    // retry-prompt-ok: the fix is the join script itself (an install with side effects on this
    // machine), not a repeat of a failed call.
    format!(
        "Re-run the join line without a token: curl -fsSL {}/v1/machines/join.sh | sh",
        origin(facts)
    )
}

/// The checklist for `facts` at `now_ms`.
pub fn steps(facts: &Facts, now_ms: u64) -> Vec<JoinStep> {
    let mut steps = vec![binary_step(facts)];
    steps.extend(path_warning(&facts.daemon_binary, facts.path_binary.as_ref()));
    steps.push(service_step(facts));
    steps.push(if facts.daemon_running {
        JoinStep::new("daemon", StepState::Ok, "the acpmux daemon answers")
    } else {
        JoinStep::fail("daemon", "the acpmux daemon does not answer", "acpmux daemon start")
    });
    let status = match &facts.status {
        Status::Json(v) => Some(v),
        _ => None,
    };
    let credential = credential_step(facts);
    let joined = credential.state == StepState::Ok;
    steps.push(credential);
    let skip = |step: &'static str, why: &str| JoinStep::new(step, StepState::Skip, why);
    let Some(status) = status.filter(|_| joined) else {
        for step in ["team", "revoked", "hub", "heartbeat"] {
            steps.push(skip(step, "this machine has not joined"));
        }
        steps.push(consent_step(facts, status));
        return steps;
    };
    steps.push(team_step(status));
    let revoked = status["revoked"].as_bool() == Some(true);
    steps.push(match status["revoked"].as_bool() {
        Some(true) => JoinStep::fail("revoked", "your team revoked this machine", NEW_LINE),
        Some(false) => JoinStep::new("revoked", StepState::Ok, "not revoked"),
        None => skip("revoked", "acpmux did not say whether this machine is revoked"),
    });
    let hub = origin(facts);
    steps.push(match status["hubReachable"].as_bool() {
        Some(true) => JoinStep::new("hub", StepState::Ok, format!("reaches {hub}")),
        Some(false) => JoinStep::fail(
            "hub",
            format!("cannot reach {hub}"),
            format!("This machine cannot reach {hub} on 443: check its outbound HTTPS or proxy"),
        ),
        None => skip("hub", "acpmux did not say whether it reaches the hub"),
    });
    steps.push(if revoked {
        skip("heartbeat", "this machine is revoked")
    } else {
        match status.get("lastHeartbeat") {
            // A field this acpmux does not report; `null` is "none yet", a failure.
            None => skip("heartbeat", "acpmux did not report the last heartbeat"),
            Some(at) => heartbeat_step(at, now_ms),
        }
    });
    steps.push(consent_step(facts, Some(status)));
    steps
}

fn binary_step(facts: &Facts) -> JoinStep {
    if facts.daemon_running {
        let daemon = &facts.daemon_binary;
        let build =
            daemon.build.as_deref().or(daemon.version.as_deref()).unwrap_or("build unknown");
        return match &daemon.path {
            Some(path) => JoinStep::new(
                "binary",
                StepState::Ok,
                format!("running daemon at {} ({build})", path.display()),
            ),
            None => JoinStep::new(
                "binary",
                StepState::Warn,
                format!("running daemon executable unknown ({build})"),
            ),
        };
    }
    match &facts.binary {
        Binary::Ok(path) => {
            JoinStep::new("binary", StepState::Ok, format!("acpmux at {}", path.display()))
        }
        Binary::Missing(path) => {
            JoinStep::fail("binary", format!("no acpmux at {}", path.display()), rejoin(facts))
        }
        Binary::NotExecutable(path) => {
            JoinStep::fail("binary", format!("{} is not executable", path.display()), rejoin(facts))
        }
    }
}

fn path_warning(daemon: &DaemonBinary, candidate: Option<&(PathBuf, String)>) -> Option<JoinStep> {
    let (path, build) = candidate?;
    let exe = daemon.path.as_ref()?;
    let running_build = daemon.build.as_deref()?;
    if path == exe || build == running_build {
        return None;
    }
    Some(
        JoinStep::new(
            "path",
            StepState::Warn,
            format!(
                "PATH selects {} ({build}). The daemon runs {} ({running_build})",
                path.display(),
                exe.display()
            ),
        )
        .with_fix(format!("Remove or update the stale acpmux at {}", path.display())),
    )
}

fn service_step(facts: &Facts) -> JoinStep {
    let (what, start) = if facts.linux {
        (SERVICE.to_owned(), format!("systemctl --user enable --now {SERVICE}"))
    } else {
        (
            format!("the {LAUNCHD_LABEL} LaunchAgent"),
            format!(
                "launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/{LAUNCHD_LABEL}.plist"
            ),
        )
    };
    match facts.service {
        Service::AppManaged => {
            JoinStep::new("service", StepState::Ok, "the cmux app runs the daemon")
        }
        Service::Active { linger: Some(false) } => JoinStep::new(
            "service",
            StepState::Warn,
            format!("{what} runs, but stops when you log out (linger is off)"),
        )
        .with_fix("loginctl enable-linger $USER"),
        Service::Active { .. } => JoinStep::new("service", StepState::Ok, format!("{what} runs")),
        // The daemon answers, only not under the service: this join works now and stops at the
        // next reboot, which is a warning (a headless user with no systemd user session, or a
        // daemon someone started by hand), never a failed join.
        Service::Inactive { installed: true } if facts.daemon_running => JoinStep::new(
            "service",
            StepState::Warn,
            format!("{what} is installed but not running; the daemon runs without it"),
        )
        .with_fix(start),
        Service::Inactive { installed: false } if facts.daemon_running => JoinStep::new(
            "service",
            StepState::Warn,
            format!("{what} is not installed; the daemon runs without it"),
        )
        .with_fix(rejoin(facts)),
        Service::Inactive { installed: true } => {
            JoinStep::fail("service", format!("{what} is installed but not running"), start)
        }
        Service::Inactive { installed: false } => {
            JoinStep::fail("service", format!("{what} is not installed"), rejoin(facts))
        }
        Service::NoManager => JoinStep::new(
            "service",
            StepState::Warn,
            "no service manager here: the daemon runs only while something starts it",
        ),
        Service::AtNextLogin => JoinStep::new(
            "service",
            StepState::Warn,
            format!(
                "{what} is installed and loads at the next login at this Mac's screen (no one is logged in there now)"
            ),
        ),
    }
}

fn credential_step(facts: &Facts) -> JoinStep {
    match &facts.status {
        Status::Json(v) if v["credentialPresent"].as_bool() == Some(true) => {
            let mode = v["credentialMode"].as_str().map(|m| m.trim_start_matches('0'));
            let loose = mode.is_some_and(|mode| mode != "600");
            if loose {
                let shown = mode.filter(|m| m.len() <= 4 && m.bytes().all(|b| b.is_ascii_digit()));
                let fix = match v["credentialPath"].as_str().filter(|p| plain(p)) {
                    Some(path) => format!("chmod 600 {}", shell_word(path)),
                    None => "chmod 600 the file acpmux host join --status --json names as credentialPath"
                        .to_owned(),
                };
                return JoinStep::fail(
                    "credential",
                    format!(
                        "the credential file is mode {}, readable by others",
                        shown.unwrap_or("not 600")
                    ),
                    fix,
                );
            }
            let id = v["machineId"].as_str().filter(|id| plain(id) && id.len() <= 128);
            JoinStep::new(
                "credential",
                StepState::Ok,
                format!("joined as {}", id.unwrap_or("this machine")),
            )
        }
        Status::Json(v) if v.get("credentialPresent").is_none() => JoinStep::new(
            "credential",
            StepState::Skip,
            "acpmux did not say whether this machine joined",
        ),
        Status::Json(_) => {
            JoinStep::fail("credential", "this machine has not joined a team", NEW_LINE)
        }
        Status::Unsupported => JoinStep::fail(
            "credential",
            "this acpmux cannot join yet (it has no host join --status)",
            rejoin(facts),
        ),
        Status::Failed(why) => JoinStep::fail(
            "credential",
            format!("acpmux host join --status failed ({why})"),
            rejoin(facts),
        ),
        Status::NotRun => JoinStep::new("credential", StepState::Skip, "no acpmux to ask"),
    }
}

/// The backend's id for `user`'s personal team (cmux-platform `personalTeamIdFor`:
/// `team_` and the first 20 hex digits of SHA-256 of `personal:<user>`).
pub fn personal_team_of(user: &str) -> String {
    use sha2::{Digest, Sha256};
    let hex: String = Sha256::digest(format!("personal:{user}"))
        .iter()
        .take(10)
        .map(|b| format!("{b:02x}"))
        .collect();
    format!("team_{hex}")
}

/// Which team the join is in, and whether that is the person's personal team. The hub scopes
/// both the hub carrier and the vault by the join's team: a person's machines joined in another
/// team never get a relay ticket to this one (`machine.not_found`), and a machine joined in a
/// shared team never receives its owner's vault (`vault.forbidden`), while its heartbeat, hub
/// and credential all read healthy. So a join outside the personal team is a warning that says
/// so, with how to move it.
fn team_step(status: &Value) -> JoinStep {
    let id =
        |key: &str| status[key].as_str().filter(|v| !v.is_empty() && plain(v) && v.len() <= 128);
    let Some(team) = id("teamId") else {
        return JoinStep::new(
            "team",
            StepState::Skip,
            "acpmux did not say which team this join is in",
        );
    };
    let Some(user) = id("userId").filter(|user| user.starts_with("user_")) else {
        return JoinStep::new(
            "team",
            StepState::Ok,
            format!("joined in team {team}; the join names no account, so whether it is your personal team is unknown"),
        )
        .with_data(json!({"teamId": team, "userId": null, "personalTeam": null}));
    };
    let personal = personal_team_of(user);
    let data = json!({"teamId": team, "userId": user, "personalTeam": personal});
    if team == personal {
        return JoinStep::new(
            "team",
            StepState::Ok,
            format!("joined in your personal team {team} as {user}"),
        )
        .with_data(data);
    }
    JoinStep::new(
        "team",
        StepState::Warn,
        format!(
            "joined in team {team} as {user}, not in your personal team {personal}: your machines \
             joined in {personal} get no hub route to this one (machine.not_found) and this one's \
             vault pull is refused (vault.forbidden)"
        ),
    )
    .with_fix(format!(
        "If your other machines are in {personal}: select your personal team in the cmux app on \
         this machine (a sign-in join follows the app's team), or run acpmux machine leave and join \
         again with a line made in your personal team. If this team is the one you meant, join the \
         other machines here too."
    ))
    .with_data(data)
}

fn heartbeat_step(value: &Value, now_ms: u64) -> JoinStep {
    let fix = "acpmux daemon restart; if it persists, acpmux config must name meshRelay";
    let Some(at) = epoch_ms(value) else {
        return JoinStep::fail("heartbeat", "no heartbeat reached the hub yet", fix);
    };
    let age = now_ms.saturating_sub(at);
    if age < HEARTBEAT_WITHIN_MS {
        JoinStep::new("heartbeat", StepState::Ok, format!("last heartbeat {}s ago", age / 1000))
    } else {
        JoinStep::fail("heartbeat", format!("last heartbeat {} ago", age_words(age)), fix)
    }
}

/// Informational: never fails.
fn consent_step(facts: &Facts, status: Option<&Value>) -> JoinStep {
    // A running daemon without the gate serves screen and control to the team ungated.
    if facts.daemon_running
        && facts.capabilities.as_ref().is_some_and(|ids| !ids.iter().any(|id| id == CONSENT_GATE))
    {
        return JoinStep::fail(
            "consent",
            format!("this acpmux daemon has no consent gate ({CONSENT_GATE})"),
            format!("Update acpmux. {}", rejoin(facts)),
        );
    }
    // `consent` is the record, or the daemon's `{consent, lastRefusal}` view of it.
    let view = status.map(|s| &s["consent"]);
    let nested = view.map(|v| &v["consent"]).filter(|c| c.is_object());
    let Some(consent) = nested.or(view.filter(|c| c.is_object())) else {
        return JoinStep::new("consent", StepState::Skip, "acpmux did not report consent");
    };
    let on = |key: &str| matches!(&consent[key], Value::Bool(true)) || consent[key] == "granted";
    let word = |key: &str| if on(key) { "on" } else { "off" };
    let mut detail = format!("screen sharing {}, control {}", word("screen"), word("control"));
    let refusal = [view.map(|v| &v["lastRefusal"]), status.map(|s| &s["lastRefusal"])]
        .into_iter()
        .flatten()
        .find(|r| r.is_object());
    if let Some(surface) =
        refusal.and_then(|r| r["surface"].as_str()).filter(|s| matches!(*s, "screen" | "control"))
    {
        detail.push_str(&format!("; a {surface} request was last refused here"));
    }
    if !on("screen") || !on("control") {
        detail.push_str(
            "; to allow, turn it on in the cmux app here, or as this Mac's admin: sudo acpmux machine consent grant --control (or --screen)",
        );
    }
    JoinStep::new("consent", StepState::Ok, detail)
}

/// "3 min", "2 h", "4 days".
pub fn age_words(ms: u64) -> String {
    let minutes = ms / 60_000;
    match minutes {
        0..=1 => format!("{}s", ms / 1000),
        2..=119 => format!("{minutes} min"),
        120..=2879 => format!("{} h", minutes / 60),
        _ => format!("{} days", minutes / 1440),
    }
}

/// Milliseconds since the epoch from RFC 3339 text, epoch milliseconds, or epoch seconds.
pub fn epoch_ms(value: &Value) -> Option<u64> {
    match value {
        Value::Number(n) => {
            let n = n.as_u64()?;
            Some(if n < 100_000_000_000 { n.saturating_mul(1000) } else { n })
        }
        // `host join --status` reports the stored heartbeat as epoch milliseconds in a string
        // (`cloud_join::record_auth_result`); a number in text reads as the number does.
        Value::String(text) if !text.is_empty() && text.bytes().all(|b| b.is_ascii_digit()) => {
            epoch_ms(&Value::Number(text.parse::<u64>().ok()?.into()))
        }
        Value::String(text) => {
            cmux_chat_index::time::parse_rfc3339_ms(text).and_then(|ms| u64::try_from(ms).ok())
        }
        _ => None,
    }
}

/// How many times `--here` asks again for a first heartbeat, a second apart: a join restarts
/// the daemon with its mesh relay and the doctor runs seconds later, before that daemon's first
/// heartbeat may have reached the hub (its relay waits for the daemon's startup first).
pub const FIRST_HEARTBEAT_POLLS: u32 = 10;
const FIRST_HEARTBEAT_PAUSE: Duration = Duration::from_secs(1);

/// Whether a join that is otherwise sound has had no heartbeat yet: a running daemon, a
/// credential that is not revoked, `lastHeartbeat` reported as `null`, and a mesh relay that is
/// not reported as off. Only then is a first heartbeat worth waiting for; a stale one, a
/// revoked machine or a stopped daemon is checked as it is.
pub fn awaits_first_heartbeat(facts: &Facts) -> bool {
    let Status::Json(v) = &facts.status else { return false };
    facts.daemon_running
        && v["credentialPresent"].as_bool() == Some(true)
        && v["revoked"].as_bool() != Some(true)
        && v.get("lastHeartbeat").is_some_and(Value::is_null)
        && v["meshRelayConfigured"].as_bool() != Some(false)
}

/// `facts` once the first heartbeat is in, or as they stand after at most `polls` more asks
/// (`ask`, each after a `pause`): a daemon that never heartbeats still fails its step.
pub fn wait_first_heartbeat(
    mut facts: Facts,
    polls: u32,
    mut ask: impl FnMut() -> Status,
    mut pause: impl FnMut(),
) -> Facts {
    for _ in 0..polls {
        if !awaits_first_heartbeat(&facts) {
            break;
        }
        pause();
        match ask() {
            status @ Status::Json(_) => facts.status = status,
            // A status that stopped answering is checked as the last one that did.
            _ => break,
        }
    }
    facts
}

/// How the checklist prints.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Print {
    /// Aligned lines for a person.
    Human,
    /// One JSON line per step, then `{"report":…}`.
    Lines,
    /// Nothing; the exit code says it.
    Quiet,
}

/// The checklist as text, and whether every step is healthy.
pub fn render(name: &str, host: &str, steps: &[JoinStep], print: Print) -> (String, bool) {
    let ok = steps.iter().all(JoinStep::healthy);
    let mut text = String::new();
    match print {
        Print::Quiet => {}
        Print::Lines => {
            for step in steps {
                text.push_str(&serde_json::to_string(step).unwrap_or_default());
                text.push('\n');
            }
            let report = json!({"report": {"name": name, "host": host, "ok": ok, "steps": steps}});
            text.push_str(&report.to_string());
            text.push('\n');
        }
        Print::Human => {
            for step in steps {
                let state = serde_json::to_value(step.state)
                    .ok()
                    .and_then(|v| v.as_str().map(str::to_owned))
                    .unwrap_or_default();
                text.push_str(&format!("{state:<6} {:<10} {}\n", step.step, step.detail));
                if let Some(fix) = &step.fix {
                    text.push_str(&format!("{:<17} fix: {fix}\n", ""));
                }
            }
            let verdict = if ok { "healthy" } else { "needs attention" };
            text.push_str(&format!("{name} ({host}): {verdict}\n"));
        }
    }
    (text, ok)
}

/// The installed binary's path: `~/.local/bin/acpmux`.
fn installed(home: &Path) -> PathBuf {
    home.join(".local/bin/acpmux")
}

/// Reads this machine.
#[cfg(unix)]
pub fn probe() -> Facts {
    use std::os::unix::fs::PermissionsExt as _;
    let home = dirs::home_dir().unwrap_or_default();
    let answer = daemon_status().filter(Value::is_object);
    let daemon_running = answer.is_some()
        || std::os::unix::net::UnixStream::connect(crate::config::socket_path()).is_ok();
    let daemon_binary = answer
        .as_ref()
        .map(|status| DaemonBinary::from_status(status, crate::agent_host::tree::exe))
        .unwrap_or_default();
    let capabilities = answer.as_ref().map(capability_ids);
    let path_binary = daemon_binary
        .path
        .as_deref()
        .filter(|_| daemon_binary.build.is_some())
        .and_then(other_path_build);
    let bundled = daemon_binary
        .path
        .as_deref()
        .filter(|exe| cfg!(target_os = "macos") && crate::daemon::is_app_acpmux(exe));
    let path = bundled.map(Path::to_owned).unwrap_or_else(|| installed(&home));
    let binary = match std::fs::metadata(&path) {
        Ok(meta) if meta.is_file() && meta.permissions().mode() & 0o111 != 0 => {
            Binary::Ok(path.clone())
        }
        Ok(_) => Binary::NotExecutable(path.clone()),
        Err(_) => Binary::Missing(path.clone()),
    };
    let linux = cfg!(target_os = "linux");
    let service = if bundled.is_some() {
        Service::AppManaged
    } else if linux {
        systemd_service(&home)
    } else {
        launchd_service(&home)
    };
    let status = match &binary {
        Binary::Ok(path) => join_status(path),
        _ => Status::NotRun,
    };
    Facts {
        linux,
        binary,
        service,
        daemon_running,
        daemon_binary,
        path_binary,
        capabilities,
        status,
    }
}

/// `command args…` run with no stdin and a deadline: its exit code and stdout.
#[cfg(unix)]
fn output(program: &Path, args: &[&str]) -> Option<(i32, String)> {
    use std::io::Read as _;
    use wait_timeout::ChildExt as _;
    let mut child = Command::new(program)
        .args(args)
        // The caller's cmux credential and any join token stay out of the children.
        .env_remove("CMUX_CLOUD_ACCESS_TOKEN")
        .env_remove("CMUX_JOIN")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let mut stdout = child.stdout.take()?;
    let reader = std::thread::spawn(move || {
        let mut text = String::new();
        let _ = stdout.read_to_string(&mut text);
        text
    });
    let status = match child.wait_timeout(STATUS_TIMEOUT).ok()? {
        Some(status) => status,
        None => {
            let _ = child.kill();
            let _ = child.wait();
            return None;
        }
    };
    let text = reader.join().unwrap_or_default();
    Some((status.code().unwrap_or(-1), text))
}

/// Ask the local socket itself, even on a machine with no standalone CLI. The
/// synchronous doctor also runs inside the CLI's async runtime.
#[cfg(unix)]
fn daemon_status() -> Option<Value> {
    let request = || {
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().ok()?;
        runtime.block_on_erased(async {
            tokio::time::timeout(STATUS_TIMEOUT, async {
                let client =
                    crate::client::Client::connect_without_caller(&crate::config::socket_path())
                        .await?;
                client.request(crate::rpc::method::MUX_STATUS, json!({})).await
            })
            .await
            .ok()?
            .ok()
        })
    };
    std::thread::scope(|scope| scope.spawn(request).join().ok().flatten())
}

#[cfg(unix)]
fn other_path_build(exe: &Path) -> Option<(PathBuf, String)> {
    use std::os::unix::fs::MetadataExt as _;
    let path = std::path::absolute(crate::harness_install::which_on_path("acpmux")?).ok()?;
    if path == exe || !plain(&path.to_string_lossy()) {
        return None;
    }
    let candidate = path.metadata().ok()?;
    if exe.metadata().is_ok_and(|m| (m.dev(), m.ino()) == (candidate.dev(), candidate.ino())) {
        return None;
    }
    let (code, version) = output(&path, &["--version"])?;
    let build = super::host_enroll::build_of(&version).filter(|v| code == 0 && plain(v))?;
    Some((path, build.to_owned()))
}

/// `status.capabilities` as ids; absent or malformed is none.
pub fn capability_ids(status: &Value) -> Vec<String> {
    status["capabilities"]
        .as_array()
        .map(|ids| ids.iter().filter_map(Value::as_str).map(str::to_owned).collect())
        .unwrap_or_default()
}

#[cfg(unix)]
fn join_status(binary: &Path) -> Status {
    match output(binary, &["host", "join", "--status", "--json"]) {
        None => Status::Failed("it did not answer in time".into()),
        Some((0, text)) => match serde_json::from_str::<Value>(text.trim()) {
            Ok(v) if v.is_object() => Status::Json(v),
            _ => Status::Failed("it printed no status".into()),
        },
        // clap's usage error: this build has no `--status`.
        Some((2, _)) => Status::Unsupported,
        Some((code, _)) => Status::Failed(format!("exit {code}")),
    }
}

#[cfg(unix)]
fn systemd_service(home: &Path) -> Service {
    let Some((_, state)) = output(Path::new("systemctl"), &["--user", "is-active", SERVICE]) else {
        return Service::NoManager;
    };
    let installed = home.join(".config/systemd/user").join(SERVICE).is_file();
    let service = systemd_state(&state, installed);
    if service == (Service::Active { linger: None }) {
        let user = std::env::var("USER").unwrap_or_default();
        let linger =
            output(Path::new("loginctl"), &["show-user", &user, "--property=Linger", "--value"])
                .map(|(_, v)| v.trim() == "yes");
        return Service::Active { linger };
    }
    service
}

/// `systemctl --user is-active`'s stdout read as a service state. A user manager that answers
/// prints a state word (`active`, `inactive`, `failed`, ...); with no systemd user session (a
/// headless user without linger, a container) it prints nothing and fails on stderr ("Failed
/// to connect to bus"): no manager here, not a stopped service.
pub fn systemd_state(stdout: &str, installed: bool) -> Service {
    match stdout.trim() {
        "active" => Service::Active { linger: None },
        "" => Service::NoManager,
        _ => Service::Inactive { installed },
    }
}

#[cfg(unix)]
fn launchd_service(home: &Path) -> Service {
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    let domain = format!("gui/{uid}");
    let job = format!("{domain}/{LAUNCHD_LABEL}");
    let installed =
        home.join("Library/LaunchAgents").join(format!("{LAUNCHD_LABEL}.plist")).is_file();
    match output(Path::new("launchctl"), &["print", &job]) {
        None => Service::NoManager,
        Some((0, _)) => Service::Active { linger: None },
        Some(_) => {
            let gui_login =
                matches!(output(Path::new("launchctl"), &["print", &domain]), Some((0, _)));
            launchd_state(installed, gui_login)
        }
    }
}

/// A LaunchAgent that is not loaded: with no GUI domain (no one logged in at the screen) an
/// installed one is waiting for the next login there, which nothing here can hasten.
pub fn launchd_state(installed: bool, gui_login: bool) -> Service {
    if installed && !gui_login { Service::AtNextLogin } else { Service::Inactive { installed } }
}

/// The local repairs for `facts`: reinstall a missing binary (the join script, no token),
/// start the installed service, turn linger on, then start the daemon. True when one ran.
#[cfg(unix)]
fn repair(facts: &Facts) -> bool {
    if facts.service == Service::AppManaged {
        return false;
    }
    let mut ran = false;
    // A missing binary or service: the one install path, the join script with no token,
    // which installs and repairs only (checked download, service, daemon) and never redeems.
    // Then the rest below runs on what it left.
    let reinstalled;
    let facts = if !matches!(facts.binary, Binary::Ok(_))
        || facts.service == (Service::Inactive { installed: false })
    {
        ran = true;
        let script = format!(
            "curl --proto '=https' --tlsv1.2 -fsSL {}/v1/machines/join.sh | sh",
            origin(facts)
        );
        let _ = output(Path::new("sh"), &["-c", &script]);
        reinstalled = probe();
        &reinstalled
    } else {
        facts
    };
    if facts.service == (Service::Inactive { installed: true }) {
        ran = true;
        if facts.linux {
            let _ = output(Path::new("systemctl"), &["--user", "enable", "--now", SERVICE]);
        } else {
            // SAFETY: getuid has no preconditions.
            let uid = unsafe { libc::getuid() };
            let home = dirs::home_dir().unwrap_or_default();
            let plist = home.join("Library/LaunchAgents").join(format!("{LAUNCHD_LABEL}.plist"));
            let plist = plist.display().to_string();
            let _ = output(Path::new("launchctl"), &["bootstrap", &format!("gui/{uid}"), &plist]);
        }
    }
    if facts.service == (Service::Active { linger: Some(false) }) {
        ran = true;
        let user = std::env::var("USER").unwrap_or_default();
        if !user.is_empty() {
            let _ = output(Path::new("loginctl"), &["enable-linger", &user]);
        }
    }
    if !facts.daemon_running
        && let Binary::Ok(binary) = &facts.binary
    {
        ran = true;
        let _ = output(binary, &["daemon", "start"]);
    }
    ran
}

/// `before`'s failures that `after` no longer has, marked fixed.
pub fn mark_fixed(before: &[JoinStep], mut after: Vec<JoinStep>) -> Vec<JoinStep> {
    for step in &mut after {
        let failed = before.iter().any(|b| b.step == step.step && b.state == StepState::Fail);
        if failed && step.state == StepState::Ok {
            step.state = StepState::Fixed;
        }
    }
    after
}

/// This machine's short name, as the checklist's verdict line names it.
#[cfg(unix)]
pub fn here_name() -> String {
    crate::cli::hosts::short_name(&crate::hand::pair::hostname())
}

/// Joining is macOS and Linux only: no name to read.
#[cfg(not(unix))]
pub fn here_name() -> String {
    "this machine".to_owned()
}

/// Runs the checklist here; with `fix`, the local repairs first. The exit
/// code is 0 when every step is healthy, else 1.
pub fn run_here(fix: bool, print: Print, out: &mut dyn std::io::Write) -> i32 {
    let (name, checked) = here_steps(fix);
    let (text, ok) = render(&name, "this machine", &checked, print);
    let _ = out.write_all(text.as_bytes());
    let _ = out.flush();
    i32::from(!ok)
}

/// This machine's checklist (with `fix`, after the local repairs) and its name, for a caller that
/// adds its own steps before rendering (`cmux device doctor`'s phone rows).
#[cfg(unix)]
pub fn here_steps(fix: bool) -> (String, Vec<JoinStep>) {
    let now = || {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
            .unwrap_or_default()
    };
    let mut facts = probe();
    if let Binary::Ok(binary) = facts.binary.clone() {
        facts = wait_first_heartbeat(
            facts,
            FIRST_HEARTBEAT_POLLS,
            || join_status(&binary),
            || std::thread::sleep(FIRST_HEARTBEAT_PAUSE),
        );
    }
    let mut checked = steps(&facts, now());
    if fix && repair(&facts) {
        checked = mark_fixed(&checked, steps(&probe(), now()));
    }
    let name = here_name();
    if let Some(step) = crate::cli::host_sandbox::local_step(fix) {
        checked.push(step);
    }
    if let Some(step) = crate::cli::host_agents::local_step(&name) {
        checked.push(step);
    }
    (name, checked)
}

/// Joining is macOS and Linux only.
#[cfg(not(unix))]
pub fn here_steps(_fix: bool) -> (String, Vec<JoinStep>) {
    let step = JoinStep::new("binary", StepState::Fail, "joining needs macOS or Linux");
    (here_name(), vec![step])
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "host_join_doctor_tests.rs"]
mod tests;
