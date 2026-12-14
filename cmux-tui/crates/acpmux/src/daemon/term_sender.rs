//! Who sent the daemon's SIGTERM. The stop line names the sender (its pid, parent and command
//! line), so a stop that no client asked for can be traced to the process that signalled it.
//!
//! After a NIGHTLY update relaunch on macOS the old daemon sometimes got a SIGTERM about 1 s after
//! the app quit, before the new app started, and its agent host was lost with it
//! (manaflow-ai/cmuxterm-hq#6338): the log said only "SIGTERM", so nothing named who sent it.
//!
//! A `SA_SIGINFO` action beside tokio's own records `si_pid` (both go through
//! `signal-hook-registry`, which runs every action registered for the signal). The action only
//! stores an integer, so it is async-signal-safe; the description is read later, on the stop.

use std::sync::atomic::{AtomicI32, Ordering};

/// The pid of the last SIGTERM's sender; 0 when none came or the kernel named none.
static SENDER: AtomicI32 = AtomicI32::new(0);

/// Records each SIGTERM's sender from now on. Call it only after tokio's own SIGTERM stream is
/// registered: this action alone would replace SIGTERM's default action (the process would no
/// longer end on it). Every action runs inside the same signal delivery, so the sender is stored
/// before the daemon's task reads the stream's wake-up.
pub(crate) fn record() {
    // SAFETY: the action only does an atomic store, which is async-signal-safe.
    let registered = unsafe {
        signal_hook_registry::register_sigaction(libc::SIGTERM, |info: &libc::siginfo_t| {
            // SAFETY: SIGTERM's siginfo carries the sender's pid (kill(2), or 0 from the kernel).
            SENDER.store(info.si_pid(), Ordering::SeqCst);
        })
    };
    if let Err(error) = registered {
        tracing::warn!(%error, "cannot record who sends SIGTERM");
    }
}

/// The last SIGTERM's sender, if one was recorded.
pub(crate) fn last() -> Option<i32> {
    match SENDER.load(Ordering::SeqCst) {
        pid if pid > 0 => Some(pid),
        _ => None,
    }
}

/// [`last`], once the action that stores it has run. Tokio's own action runs first and may wake
/// the reader on another thread before ours stored the sender: wait for it, briefly and bounded
/// (#35147 review F1).
pub(crate) async fn settled() -> Option<i32> {
    for _ in 0..20 {
        if let Some(pid) = last() {
            return Some(pid);
        }
        tokio::time::sleep(std::time::Duration::from_millis(1)).await;
    }
    last()
}

/// [`settled`], clearing the stored sender so an ignored SIGTERM never masks a later genuine stop.
pub(crate) async fn settled_and_clear() -> Option<i32> {
    let pid = settled().await;
    SENDER.store(0, Ordering::SeqCst);
    pid
}

/// macOS `loginwindow` executable path. During an app update (e.g. Sparkle replacing the bundle on
/// disk as the old app exits), `loginwindow` can hit a transient BTM lookup failure and sweep
/// `SIGTERM` across the exiting app's subordinate processes (`cmuxterm-hq#6338`). Genuine logout or
/// shutdown stops processes from `launchd` (pid 1), not `loginwindow`.
#[cfg_attr(not(any(target_os = "macos", test)), allow(dead_code))]
const LOGINWINDOW_PATH: &str =
    "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow";

/// Whether a `ps` command string belongs to macOS `loginwindow`.
#[cfg_attr(not(any(target_os = "macos", test)), allow(dead_code))]
pub(crate) fn is_loginwindow_command(command: &str) -> bool {
    command.split_whitespace().next() == Some(LOGINWINDOW_PATH)
}

/// Whether `pid` is macOS `loginwindow` running an app-exit subordinate sweep (never pid 1/launchd).
#[cfg(target_os = "macos")]
pub(crate) fn is_app_exit_subordinate_sweep(pid: i32) -> bool {
    if pid <= 1 {
        return false;
    }
    ps_row(pid).is_some_and(|(_, command)| is_loginwindow_command(&command))
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn is_app_exit_subordinate_sweep(_pid: i32) -> bool {
    false
}

/// Resolves a received daemon `SIGTERM`: returns `None` if it came from macOS `loginwindow`'s
/// app-exit subordinate sweep (logging that it was ignored), else `Some(described_sender)`.
pub(crate) async fn accept_daemon_term() -> Option<Option<String>> {
    let sender = settled_and_clear().await;
    let from = sender.map(describe);
    if sender.is_some_and(is_app_exit_subordinate_sweep) {
        tracing::warn!(
            "ignoring SIGTERM from {} (macOS app-exit subordinate sweep; preserving sessions)",
            from.as_deref().unwrap_or("loginwindow")
        );
        return None;
    }
    Some(from)
}

/// Formats one line for `agent-host-signals.log` when an agent host receives `SIGTERM`.
pub(crate) fn host_signal_line(session: &str, sender: Option<i32>, ignored: bool) -> String {
    let from = sender.map(describe).unwrap_or_else(|| "an unknown sender".into());
    let now = chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Micros, true);
    let pid = std::process::id();
    if ignored {
        format!(
            "{now} agent host {pid} (session {session}) ignoring: SIGTERM from {from} (macOS app-exit subordinate sweep)
"
        )
    } else {
        format!(
            "{now} agent host {pid} (session {session}) stopping: SIGTERM from {from}
"
        )
    }
}

/// `ppid command` of `pid`. Linux reads `/proc` (no process spawned on the stop path: two `ps`
/// runs took hundreds of ms on a one-CPU machine under load); elsewhere `ps`.
#[cfg(target_os = "linux")]
fn ps_row(pid: i32) -> Option<(i32, String)> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let cmdline = std::fs::read(format!("/proc/{pid}/cmdline")).unwrap_or_default();
    proc_row(&stat, &cmdline)
}

/// `ppid command` from `/proc/PID/stat` and `/proc/PID/cmdline` (NUL-separated arguments; a
/// kernel thread has none, so its `comm` stands in).
#[cfg_attr(not(any(target_os = "linux", test)), allow(dead_code))]
fn proc_row(stat: &str, cmdline: &[u8]) -> Option<(i32, String)> {
    // `pid (comm) state ppid ...`: comm may hold spaces and parentheses, so split at the last ')'.
    let open = stat.find('(')?;
    let close = stat.rfind(')')?;
    let comm = stat.get(open + 1..close)?;
    let mut rest = stat.get(close + 1..)?.split_whitespace();
    let _state = rest.next()?;
    let ppid: i32 = rest.next()?.parse().ok()?;
    let args: Vec<String> = cmdline
        .split(|b| *b == 0)
        .filter(|a| !a.is_empty())
        .map(|a| String::from_utf8_lossy(a).into_owned())
        .collect();
    let command = if args.is_empty() { format!("[{comm}]") } else { args.join(" ") };
    parse_row(&format!("{ppid} {command}"))
}

#[cfg(not(target_os = "linux"))]
fn ps_row(pid: i32) -> Option<(i32, String)> {
    let out = std::process::Command::new("/bin/ps")
        .args(["-o", "ppid=,command=", "-p", &pid.to_string()])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .ok()?;
    parse_row(&String::from_utf8_lossy(&out.stdout))
}

/// The text the stop line gives the sender `pid`: its pid, then its parent and command line when
/// the process table still lists it (`ps`, bounded by the process's own speed).
pub(crate) fn describe(pid: i32) -> String {
    match ps_row(pid) {
        Some((ppid, command)) => {
            let parent = ps_row(ppid).map(|(_, c)| c).unwrap_or_else(|| "gone".into());
            format!("pid {pid} ({command}), parent {ppid} ({parent})")
        }
        None => format!("pid {pid} (already gone)"),
    }
}

/// `ppid command` from one `ps -o ppid=,command=` row.
fn parse_row(text: &str) -> Option<(i32, String)> {
    let line = text.lines().find(|l| !l.trim().is_empty())?.trim_start();
    let (ppid, command) = line.split_once(char::is_whitespace)?;
    let mut command = command.trim().to_string();
    if command.len() > 300 {
        let mut end = 300;
        while !command.is_char_boundary(end) {
            end -= 1;
        }
        command.truncate(end);
    }
    Some((ppid.parse().ok()?, command))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "term_sender_tests.rs"]
mod tests;
