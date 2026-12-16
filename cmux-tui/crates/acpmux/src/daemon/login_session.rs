//! The daemon runs in the user's login (Aqua) session on macOS, so every agent it
//! starts reads the login keychain: "i did that... but acpmux itslef needs to fix
//! that stuff.." (Leo, 2026-10-22, about `gh` failing in agent sessions).
//!
//! A process started from an ssh login is in that login's security session, where
//! the login keychain is not readable: `security find-generic-password` fails with
//! errSecInteractionNotAllowed (36), so `gh auth token`, Codex, Claude and git
//! credential helpers fail for every agent that daemon starts. A daemon an ssh
//! client starts (a remote `acpmux` command, a peer's restart) therefore goes to the
//! user's GUI launchd domain instead, as a job that loads only in the Aqua session
//! (`LimitLoadToSessionType`). With no one logged in at the screen there is no such
//! domain, and the daemon starts in place as before. Only the person's own homes
//! (`~/.acpmux` and the per-build homes under it) move: a test's or a CI runner's
//! temporary home keeps its daemon in place. `acpmux daemon status` says
//! when a daemon still runs outside the login session (`keychain` in the status).

use anyhow::{Context, Result, anyhow};
use std::path::Path;

/// `SessionAttributeBits.sessionHasGraphicAccess` (Security/AuthSession.h).
const HAS_GRAPHIC_ACCESS: u32 = 0x0010;
/// `callerSecuritySession` (Security/AuthSession.h).
const CALLER_SECURITY_SESSION: i32 = -1;

#[link(name = "Security", kind = "framework")]
unsafe extern "C" {
    fn SessionGetInfo(session: i32, session_id: *mut u32, attributes: *mut u32) -> i32;
}

// Only `checked` outside tests calls these (through `window_server_session_gone`).
#[cfg(not(test))]
#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGSessionCopyCurrentDictionary() -> *const std::ffi::c_void;
}

#[cfg(not(test))]
#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFRelease(cf: *const std::ffi::c_void);
}

/// Whether this process's login has no window server session: `CGSessionCopyCurrentDictionary`
/// is NULL. In a login that ended it is (seen 2026-12-04 in an ended session 100024, where
/// `launchctl print gui/<uid>` also failed, "141: Reentrancy avoided", so the login at the
/// screen could not be read from there). The login at the screen, and a fast user switch's
/// login in the background, get their session's dictionary.
#[cfg(not(test))]
fn window_server_session_gone() -> bool {
    // SAFETY: no arguments; the result is a +1 CFDictionary or NULL.
    let dict = unsafe { CGSessionCopyCurrentDictionary() };
    if dict.is_null() {
        return true;
    }
    // SAFETY: `dict` is the non-NULL +1 reference the copy returned, released once.
    unsafe { CFRelease(dict) };
    false
}

/// Whether this process's security session reaches the login GUI (and so the
/// login keychain). None when it cannot be read (`SessionGetInfo` failed).
pub(crate) fn in_login_session() -> Option<bool> {
    let mut id = 0u32;
    let mut attributes = 0u32;
    // SAFETY: both out pointers are valid for the call.
    let status = unsafe { SessionGetInfo(CALLER_SECURITY_SESSION, &mut id, &mut attributes) };
    (status == 0).then_some(attributes & HAS_GRAPHIC_ACCESS != 0)
}

/// This process's security session id (the audit session id) when that session has graphic
/// access: a GUI login, current or ended. None for an ssh session (no graphic access; its
/// keychain gap is `in_login_session`'s false, with its own fix) and when it cannot be read.
/// `daemon status` reports it (`guiSession`): the app hands off a daemon whose GUI login is not
/// its own, and keeps one an ssh login started.
pub(crate) fn own_gui_session_id() -> Option<u32> {
    let mut id = 0u32;
    let mut attributes = 0u32;
    // SAFETY: both out pointers are valid for the call.
    let status = unsafe { SessionGetInfo(CALLER_SECURITY_SESSION, &mut id, &mut attributes) };
    (status == 0 && attributes & HAS_GRAPHIC_ACCESS != 0).then_some(id)
}

/// The audit session id in `launchctl print gui/<uid>`'s `security context` block
/// (`asid = 103876`): the login now at the screen. Only the domain's own block counts (one
/// level in), only once it closes, and only with exactly one `asid`: a nested or cut-off
/// block reads as unknown.
pub(crate) fn domain_session_id(print: &str) -> Option<u32> {
    let mut depth = 0usize;
    // The depth the domain's security context opened at, and the asids read inside it.
    let mut context: Option<(usize, Vec<&str>)> = None;
    for line in print.lines().map(str::trim) {
        if line == "}" {
            if let Some((at, asids)) = &context
                && *at == depth
            {
                return match asids.as_slice() {
                    [one] => one.parse().ok(),
                    _ => None,
                };
            }
            depth = depth.saturating_sub(1);
            continue;
        }
        if let Some((at, asids)) = &mut context
            && depth == *at
            && let Some(asid) = line.strip_prefix("asid = ")
        {
            asids.push(asid.trim());
        }
        if line.ends_with('{') {
            depth += 1;
            if depth == 2 && context.is_none() && line.starts_with("security context") {
                context = Some((depth, Vec::new()));
            }
        }
    }
    None
}

/// A daemon whose login ended: the session it runs in, and the login at the screen now (None
/// when launchd could not be read from the ended login, which happens there).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Ended {
    pub(crate) daemon: u32,
    pub(crate) login: Option<u32>,
}

/// Whether a daemon in session `daemon` outlived its login, with `login` the session of the
/// GUI login now: both known and not equal. When the login at the screen does not read,
/// `window_server_gone` (this session has no window server session) still proves it. No GUI
/// login, or a session that does not read, is never an ended login: nothing is said on a guess.
pub(crate) fn ended_verdict(
    daemon: Option<u32>,
    login: Option<u32>,
    window_server_gone: bool,
) -> Option<Ended> {
    match (daemon, login) {
        (Some(daemon), Some(login)) if daemon != login => {
            Some(Ended { daemon, login: Some(login) })
        }
        (Some(daemon), None) if window_server_gone => Some(Ended { daemon, login: None }),
        _ => None,
    }
}

/// How long one answer of [`ended`] is reused: a burst of failing turns asks launchd once.
const ENDED_FOR: std::time::Duration = std::time::Duration::from_secs(30);

/// A known answer of [`ended`]: when it was read (for reuse, and as Unix ms for `daemon
/// status`) and what it found. An answer that could not be read is never kept.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Checked {
    pub(crate) at: std::time::Instant,
    pub(crate) at_ms: u64,
    /// This daemon's GUI session (`own_gui_session_id`).
    pub(crate) daemon: u32,
    /// The login at the screen (`domain_session_id`); None when launchd did not answer and the
    /// window server proved this login ended.
    pub(crate) login: Option<u32>,
    pub(crate) ended: Option<Ended>,
}

/// Held for a whole check, so concurrent failing turns run one `launchctl` and the rest reuse it.
static CHECKING: std::sync::Mutex<()> = std::sync::Mutex::new(());
/// The last known answer. Its own lock, held only to copy: `daemon status` reads it from the
/// runtime and never waits on a check in flight.
static LAST: std::sync::Mutex<Option<Checked>> = std::sync::Mutex::new(None);

/// Whether this daemon outlived the macOS login it started in (a WindowServer crash or a log
/// out ends the login; the daemon keeps running in the ended session, where its agents read
/// neither the login keychain nor the user's preferences, and every Claude turn fails "Not
/// logged in", 2026-12-03). Its `in_login_session` still says true: an ended session keeps its
/// graphic access bit, so this compares session ids with the login launchd has at the screen.
/// Asked only after a failure that may come from it, never at rest; one `launchctl print`,
/// reused for [`ENDED_FOR`]. Blocking: call it off the runtime.
pub(crate) fn ended() -> Option<Ended> {
    checked().and_then(|c| c.ended)
}

/// The same cached check as [`ended`], with both session ids: adoption ends a host only from
/// a daemon that is the login at the screen (`hub/login_hosts.rs`). None when either id does
/// not read. Blocking: call it off the runtime.
pub(crate) fn checked() -> Option<Checked> {
    // Tests never read this machine's login: a hub test's failing turn or adoption would run
    // `launchctl` and write the kept answer the reuse tests check (`checked_with` is what they
    // test, and adoption tests inject their reads).
    #[cfg(test)]
    return None;
    #[cfg(not(test))]
    checked_with(std::time::Instant::now(), crate::store::now_ms(), || {
        // A daemon outside a GUI login (an ssh login) has no login to have outlived: no
        // `launchctl` for it, on every failing turn or adoption.
        let Some(own) = own_gui_session_id() else { return (None, None, false) };
        let login = gui_domain_print(&gui_domain()).as_deref().and_then(domain_session_id);
        // Asked only when launchd did not answer: inside an ended login it does not.
        let gone = login.is_none() && window_server_session_gone();
        (Some(own), login, gone)
    })
}

/// [`ended`] at `now` with what `read` finds (this daemon's GUI session, the login at the
/// screen, whether this session's window server session is gone), for tests.
#[cfg(test)]
pub(crate) fn ended_with(
    now: std::time::Instant,
    now_ms: u64,
    read: impl FnOnce() -> (Option<u32>, Option<u32>, bool),
) -> Option<Ended> {
    checked_with(now, now_ms, read).and_then(|c| c.ended)
}

/// [`checked`] at `now` with what `read` finds: the kept answer while it is fresh, else a new
/// read, kept only when this daemon's session read and either the login read or the window
/// server proved the login ended.
pub(crate) fn checked_with(
    now: std::time::Instant,
    now_ms: u64,
    read: impl FnOnce() -> (Option<u32>, Option<u32>, bool),
) -> Option<Checked> {
    let _checking = CHECKING.lock().unwrap_or_else(|e| e.into_inner());
    let fresh = |c: &Checked| now.saturating_duration_since(c.at) < ENDED_FOR;
    if let Some(kept) = last_checked().filter(fresh) {
        return Some(kept);
    }
    let (Some(daemon), login, window_server_gone) = read() else { return None };
    let ended = ended_verdict(Some(daemon), login, window_server_gone);
    if login.is_none() && ended.is_none() {
        return None;
    }
    let checked = Checked { at: now, at_ms: now_ms, daemon, login, ended };
    *LAST.lock().unwrap_or_else(|e| e.into_inner()) = Some(checked);
    Some(checked)
}

/// The last known answer of [`ended`], without asking again: `daemon status` reports it and
/// never runs `launchctl` itself (the app reads the status on every lookup).
pub(crate) fn last_checked() -> Option<Checked> {
    *LAST.lock().unwrap_or_else(|e| e.into_inner())
}

/// Forgets the kept answer (tests: each starts from no check).
#[cfg(test)]
pub(crate) fn forget_checked() {
    *LAST.lock().unwrap_or_else(|e| e.into_inner()) = None;
}

/// Whether an agent's error is one an ended login session causes besides "Not logged in":
/// Codex's "Failed to synchronize managed preferences" (it cannot reach the user's preferences
/// daemon) and the keychain's errSecInteractionNotAllowed.
pub(crate) fn says_session_lost(message: &str) -> bool {
    let m = message.to_ascii_lowercase();
    m.contains("failed to synchronize managed preferences")
        || m.contains("errsecinteractionnotallowed")
        || m.contains("user interaction is not allowed")
}

/// `TASK_AUDIT_TOKEN` (mach/task_info.h).
const TASK_AUDIT_TOKEN: u32 = 15;

unsafe extern "C" {
    static mach_task_self_: u32;
    fn task_name_for_pid(target: u32, pid: i32, name: *mut u32) -> i32;
    fn task_info(task: u32, flavor: u32, info: *mut u32, count: *mut u32) -> i32;
    fn mach_port_deallocate(task: u32, name: u32) -> i32;
}

/// The audit session process `pid` runs in (`val[6]` of its audit token): the login it belongs
/// to. A login that ended keeps its id, so a process left in it reads that old id. None when it
/// cannot be read (the process is gone, or the kernel refused its task name port).
pub(crate) fn audit_session_of(pid: u32) -> Option<u32> {
    let pid = i32::try_from(pid).ok().filter(|pid| *pid > 0)?;
    let mut task = 0u32;
    // SAFETY: `mach_task_self_` is set before main runs; the out pointer is valid for the call.
    if unsafe { task_name_for_pid(mach_task_self_, pid, &mut task) } != 0 {
        return None;
    }
    let mut token = [0u32; 8];
    let mut count = token.len() as u32;
    // SAFETY: `token` holds `count` words, which is TASK_AUDIT_TOKEN_COUNT.
    let status = unsafe { task_info(task, TASK_AUDIT_TOKEN, token.as_mut_ptr(), &mut count) };
    // SAFETY: `task` is the send right `task_name_for_pid` gave this process.
    unsafe { mach_port_deallocate(mach_task_self_, task) };
    if status != 0 || count as usize != token.len() {
        return None;
    }
    token.get(6).copied()
}

/// How long one `launchctl` call may take before it is killed: a stalled launchd never holds a
/// start past its budget.
const LAUNCHCTL_BUDGET: std::time::Duration = std::time::Duration::from_secs(2);

/// `launchctl ARGS`, killed after `budget`: its exit status and stdout, or an error (it could
/// not start, or it timed out).
pub(crate) fn launchctl(args: &[&str], budget: std::time::Duration) -> Result<(bool, String)> {
    use std::io::Read;
    let mut child = std::process::Command::new("/bin/launchctl")
        .args(args)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .context("launchctl")?;
    // Drained while it runs: a `print` larger than the pipe never blocks it into the budget.
    let drain = |pipe: Option<Box<dyn Read + Send>>| {
        std::thread::spawn(move || {
            let mut out = String::new();
            if let Some(mut pipe) = pipe {
                let _ = pipe.read_to_string(&mut out);
            }
            out
        })
    };
    let stdout = drain(child.stdout.take().map(|p| Box::new(p) as Box<dyn Read + Send>));
    let stderr = drain(child.stderr.take().map(|p| Box::new(p) as Box<dyn Read + Send>));
    let deadline = std::time::Instant::now() + budget;
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break status;
        }
        if std::time::Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            return Err(anyhow!("launchctl {} did not answer within {budget:?}", args.join(" ")));
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    };
    let mut out = stdout.join().unwrap_or_default();
    let err = stderr.join().unwrap_or_default();
    if !status.success() {
        out.push_str(&err);
    }
    Ok((status.success(), out))
}

/// The user's GUI launchd domain, `gui/<uid>`.
/// Whether the user's `gui/<uid>` domain exists: someone is logged in at the screen. Blocking.
pub(crate) fn gui_login_exists() -> bool {
    gui_domain_print(&gui_domain()).is_some()
}

fn gui_domain() -> String {
    // SAFETY: getuid has no preconditions.
    format!("gui/{}", unsafe { libc::getuid() })
}

/// The user's background launchd domain, `user/<uid>`, when launchd answers for it: the domain
/// a Mac with no one logged in at the screen still has (an ssh login brings it up). A daemon
/// that runs as a job there has launchd's own bootstrap port, which outlives every login. One
/// started in place instead keeps the port of the login that started it: once that login ends,
/// its agents reach neither opendirectoryd nor trustd (`id -un` prints the uid, `gh` fails
/// `x509: OSStatus -26276`). Blocking.
fn background_domain() -> Option<String> {
    // SAFETY: getuid has no preconditions.
    let domain = format!("user/{}", unsafe { libc::getuid() });
    gui_domain_print(&domain).map(|_| domain)
}

/// The session type a job loads in: the GUI login's, or the background domain's (`user/<uid>`
/// takes no job without it: `5: Input/output error`).
const AQUA: &str = "Aqua";
const BACKGROUND: &str = "Background";

/// The user's GUI launchd domain as `launchctl print` shows it, or None: no GUI login now (the
/// domain does not exist) or launchd did not answer.
fn gui_domain_print(domain: &str) -> Option<String> {
    launchctl(&["print", domain], LAUNCHCTL_BUDGET).ok().and_then(|(ok, out)| ok.then_some(out))
}

/// Boots out this user's daemon jobs (other homes' too) that ended and whose program is gone:
/// each per-build home has its own label, so a deleted app copy's job would sit loaded, `not
/// running`, forever. A job running, or whose program is there, is never touched. The job's
/// home's start lock is held (never waited for) from the recheck through the bootout, so no
/// start of that home can bootstrap the label in between and lose its new daemon.
fn sweep_stale_jobs(domain: &str, domain_print: &str, keep: &[&str]) {
    use super::login_placement::{job_home, stale_daemon_labels, stale_job_program};
    let print = |target: &str| match launchctl(&["print", target], LAUNCHCTL_BUDGET) {
        Ok((true, out)) => Some(out),
        _ => None,
    };
    for label in stale_daemon_labels(domain_print) {
        if keep.contains(&label.as_str()) {
            continue;
        }
        let target = format!("{domain}/{label}");
        let Some(first) = print(&target) else { continue };
        // A home deleted under its ended job (a test's temporary home): no start of it can race,
        // there is no folder to start in, so no lock to take.
        if let Some(home) = super::login_placement::stale_job_home(&first, |p| p.exists()) {
            if let Ok((true, _)) = launchctl(&["bootout", &target], LAUNCHCTL_BUDGET) {
                tracing::info!(%target, home = %home.display(), "booted out a daemon job whose home is gone");
            }
            continue;
        }
        if stale_job_program(&first, |p| p.exists()).is_none() {
            continue;
        }
        // No home to lock (its plist is not where a start writes it, or the home is gone):
        // left alone, as a start of it could not be fenced off.
        let Some(home) = job_home(&first) else { continue };
        let Ok(lock) = crate::config::private_state_rw(&home.join("daemon-login-session.lock"))
        else {
            continue;
        };
        // SAFETY: flock on a descriptor this function owns; released when `lock` drops.
        let fd = std::os::fd::AsRawFd::as_raw_fd(&lock);
        if unsafe { libc::flock(fd, libc::LOCK_EX | libc::LOCK_NB) } != 0 {
            continue; // That home is starting: its own start handles its job.
        }
        let Some(program) = print(&target).and_then(|p| stale_job_program(&p, |p| p.exists()))
        else {
            continue;
        };
        if let Ok((true, _)) = launchctl(&["bootout", &target], LAUNCHCTL_BUDGET) {
            tracing::info!(%target, program = %program.display(), "booted out a stale daemon job");
        }
        drop(lock);
    }
}

/// What [`start_in_login_session`] did.
pub(crate) enum Started {
    /// Nothing: in the login session already, or not the person's own home. The
    /// daemon starts in place.
    No,
    /// A keyed start outside the login session: the daemon starts in place, and its
    /// agents cannot read the login keychain (`login_placement::KEYED_IN_PLACE`).
    KeyedInPlace,
    /// No GUI login on this Mac: the daemon starts in place, and its agents
    /// cannot read the login keychain (`login_placement::NO_GUI_LOGIN`).
    NoGuiLogin,
    /// The job `gui/<uid>/<label>` (or, with no GUI login, `user/<uid>/<label>`) was
    /// bootstrapped.
    Job(String),
    /// This home's job is still running: another command's start, or a daemon
    /// that is stopping. It is never booted out; the caller waits for it as for a
    /// daemon that holds the lock.
    Running,
}

/// Whether launchd job `target` (`gui/<uid>/<label>`) is loaded and not known to
/// have ended: running, or bootstrapped and about to spawn. Only a loaded job whose
/// state reads `not running` (its daemon exited) counts as ended. A `launchctl`
/// that does not answer counts as running: nothing is booted out on a guess.
pub(crate) fn job_running(target: &str, budget: std::time::Duration) -> bool {
    match launchctl(&["print", target], budget) {
        Ok((true, out)) => !out.lines().any(|l| l.trim() == "state = not running"),
        Ok((false, _)) => false,
        Err(_) => true,
    }
}

/// Start `daemon run` for `home` as a job in the user's GUI domain when this
/// process is outside the login session and the user has one. With no GUI login the job goes to
/// the user's background domain ([`background_domain`]), so the daemon never keeps the bootstrap
/// port of the ssh login that started it; only when that domain does not answer, or does not
/// take the job, does the daemon start in place ([`Started::NoGuiLogin`]).
pub(crate) fn start_in_login_session(
    this: &crate::self_command::SelfCommand,
    home: &Path,
    log: &Path,
    keyed: bool,
) -> Result<Started> {
    use super::login_placement::{Placement, own_home, placement};
    let (here, own) = (in_login_session(), own_home(home, &crate::config::default_home()));
    // A login that ended keeps its graphic access bit: a command run there is outside the login
    // at the screen, so its daemon goes to that login when launchd answers.
    let here = if here == Some(true) && ended().is_some() { Some(false) } else { here };
    let domain = gui_domain();
    // Only asked when it decides anything (one `launchctl print`).
    let domain_print =
        (here != Some(true) && own && !keyed).then(|| gui_domain_print(&domain)).flatten();
    let gui_login = domain_print.is_some();
    let (domain, session_type, domain_print) = match placement(here, own, gui_login, keyed) {
        Placement::InPlace => return Ok(Started::No),
        Placement::KeyedInPlace => return Ok(Started::KeyedInPlace),
        Placement::NoGuiLogin => match background_domain() {
            Some(background) => (background, BACKGROUND, None),
            None => return Ok(Started::NoGuiLogin),
        },
        Placement::LoginJob => (domain, AQUA, domain_print),
    };
    // One start per home at a time, from the check below through the bootstrap: a
    // second command waits here, then finds the first one's job and waits for it.
    let lock = crate::config::private_state_rw(&home.join("daemon-login-session.lock"))?;
    // SAFETY: flock on a descriptor this function owns; released when `lock` drops.
    if unsafe { libc::flock(std::os::fd::AsRawFd::as_raw_fd(&lock), libc::LOCK_EX) } != 0 {
        return Err(anyhow!("lock {}: {}", home.display(), std::io::Error::last_os_error()));
    }
    let label = super::login_placement::job_label(home);
    let target = format!("{domain}/{label}");
    if job_running(&target, LAUNCHCTL_BUDGET) {
        return Ok(Started::Running);
    }
    // The label an older build gave this home: its daemon running is this home's daemon (no
    // second one); ended, its job is removed so the home keeps one.
    let legacy = super::login_placement::legacy_job_label(home);
    if legacy != label {
        let legacy_target = format!("{domain}/{legacy}");
        if job_running(&legacy_target, LAUNCHCTL_BUDGET) {
            return Ok(Started::Running);
        }
        let _ = launchctl(&["bootout", &legacy_target], LAUNCHCTL_BUDGET);
    }
    if let Some(print) = &domain_print {
        sweep_stale_jobs(&domain, print, &[&label, &legacy]);
    }
    let mut argv = vec![this.exe.to_string_lossy().into_owned()];
    argv.extend(this.args_lossy(&["daemon", "run"]));
    // The job's environment is launchd's, not this ssh login's: only what the
    // daemon needs to find its home and the agent CLIs (no secrets on disk).
    // Both against this command's folder: launchd starts the job in `/`.
    let cwd = std::env::current_dir().context("this command's folder")?;
    let socket = crate::config::env_path("ACPMUX_SOCKET");
    let mut env: Vec<(String, String)> =
        super::login_placement::daemon_env(home, socket.as_deref(), &cwd)
            .into_iter()
            .map(|(k, v)| (k.to_owned(), v.to_string_lossy().into_owned()))
            .collect();
    let log = &if log.is_relative() { cwd.join(log) } else { log.to_path_buf() };
    for key in ["PATH", "LANG", "SHELL", super::exe_path::ALLOW_ENV] {
        if let Ok(v) = std::env::var(key) {
            env.push((key.to_owned(), v));
        }
    }
    let plist = home.join("daemon-login-session.plist");
    {
        use std::io::Write;
        let mut file = crate::config::private_state_rw(&plist)?;
        file.set_len(0)?;
        file.write_all(job_plist(&label, &argv, &env, log, session_type).as_bytes())
            .with_context(|| format!("write {}", plist.display()))?;
    }
    // A finished job of the same label (the last daemon's) is removed first; a
    // running one never gets here, and none can start meanwhile (`lock`).
    let _ = launchctl(&["bootout", &target], LAUNCHCTL_BUDGET);
    let plist_arg = plist.to_string_lossy();
    let (answered, said) = match launchctl(&["bootstrap", &domain, &plist_arg], LAUNCHCTL_BUDGET) {
        Ok((ok, out)) => (Some(ok), out.trim().to_owned()),
        Err(e) => (None, format!("{e:#}")),
    };
    use super::login_placement::{Bootstrap, bootstrap_outcome};
    match bootstrap_outcome(answered, || job_running(&target, LAUNCHCTL_BUDGET)) {
        Bootstrap::Job => {
            drop(lock);
            Ok(Started::Job(target))
        }
        // The background domain is the fallback for a Mac with no GUI login: one that does not
        // take the job leaves the daemon in place, as before it was tried, and says why.
        Bootstrap::Failed if session_type == BACKGROUND => {
            tracing::warn!(%domain, %said, "the background domain did not take the daemon's job");
            Ok(Started::NoGuiLogin)
        }
        Bootstrap::Failed => Err(anyhow!("launchctl bootstrap {domain} {plist_arg}: {said}")),
    }
}

fn xml(text: &str) -> String {
    text.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;")
}

/// A launchd job that runs `argv` once, in `session_type` only ([`AQUA`] or [`BACKGROUND`]),
/// and leaves the daemon's agent hosts running when the daemon exits.
fn job_plist(
    label: &str,
    argv: &[String],
    env: &[(String, String)],
    log: &Path,
    session_type: &str,
) -> String {
    let args: String =
        argv.iter().map(|a| format!("<string>{}</string>", xml(a))).collect::<Vec<_>>().join("");
    let vars: String = env
        .iter()
        .map(|(k, v)| format!("<key>{}</key><string>{}</string>", xml(k), xml(v)))
        .collect::<Vec<_>>()
        .join("");
    let log = xml(&log.to_string_lossy());
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>{label}</string>
<key>ProgramArguments</key><array>{args}</array>
<key>EnvironmentVariables</key><dict>{vars}</dict>
<key>LimitLoadToSessionType</key><string>{session_type}</string>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><false/>
<key>AbandonProcessGroup</key><true/>
<key>ProcessType</key><string>Interactive</string>
<key>StandardOutPath</key><string>{log}</string>
<key>StandardErrorPath</key><string>{log}</string>
</dict></plist>
"#,
        label = xml(label),
        session_type = xml(session_type)
    )
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "login_session_tests.rs"]
mod tests;

/// Unloads the login-session job this daemon runs as once its home is gone
/// ([`super::login_placement::job_to_remove_after_home_lost`]), the last step of its shutdown.
/// `launchctl remove` does not wait for this process: launchd's SIGTERM finds the shutdown done.
pub(crate) fn remove_own_job_after_home_lost() {
    let service = std::env::var("XPC_SERVICE_NAME").ok();
    let Some(label) = super::login_placement::job_to_remove_after_home_lost(
        service.as_deref(),
        crate::config::home_lost(),
    ) else {
        return;
    };
    match launchctl(&["remove", label], LAUNCHCTL_BUDGET) {
        Ok((true, _)) => tracing::info!(%label, "removed this daemon's job: its home is gone"),
        Ok((false, said)) => tracing::warn!(%label, "launchctl remove: {said}"),
        Err(error) => tracing::warn!(%label, "launchctl remove: {error:#}"),
    }
}
