//! `SIGTERM` watcher for long-lived `acpmux` worker subprocesses (`codex-pool-serve`,
//! `codex-link`, `bg-supervisor`).
//!
//! During a macOS app update (e.g. `cmux NIGHTLY` Sparkle auto-update replacing the app bundle
//! on disk as the old app exits), `loginwindow` can hit a transient BTM lookup failure and sweep
//! `SIGTERM` across subordinate processes tied to the exiting app (`manaflow-ai/cmuxterm-hq#6338`).
//! Ignoring those subordinate-sweep `SIGTERM`s keeps shared Codex app-servers and background tasks
//! running across updates while still honoring `launchd` (pid 1), explicit stops, and user signals.

#[cfg(unix)]
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};

/// macOS `loginwindow` executable path. Genuine logout or shutdown stops processes from `launchd`
/// (pid 1), never `loginwindow`.
#[cfg_attr(not(any(target_os = "macos", all(test, acpmux_tests_rest))), allow(dead_code))]
const MACOS_LOGINWINDOW_PATH: &str =
    "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow";

/// Whether a `ps` command string belongs to macOS `loginwindow`.
#[cfg_attr(not(any(target_os = "macos", all(test, acpmux_tests_rest))), allow(dead_code))]
pub(crate) fn is_loginwindow_command(command: &str) -> bool {
    let trimmed = command.trim();
    trimmed == MACOS_LOGINWINDOW_PATH
        || trimmed
            .strip_prefix(MACOS_LOGINWINDOW_PATH)
            .is_some_and(|rest| rest.starts_with(char::is_whitespace))
}

/// Whether `pid` is macOS `loginwindow` running an app-exit subordinate sweep (never pid 1/launchd).
pub(crate) fn is_app_exit_subordinate_sweep(pid: i32) -> bool {
    if pid <= 1 {
        return false;
    }
    #[cfg(target_os = "macos")]
    {
        ps_command(pid).is_some_and(|command| is_loginwindow_command(&command))
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = pid;
        false
    }
}

#[cfg(target_os = "macos")]
fn ps_command(pid: i32) -> Option<String> {
    let output = std::process::Command::new("/bin/ps")
        .args(["-o", "command=", "-p", &pid.to_string()])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        // bounded: /bin/ps -o command= -p <pid> reads one kernel process-table row and exits immediately.
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let command = String::from_utf8_lossy(&output.stdout).trim().to_owned();
    (!command.is_empty()).then_some(command)
}

#[cfg(unix)]
static RECORDED: AtomicBool = AtomicBool::new(false);
#[cfg(unix)]
static SENDER: AtomicI32 = AtomicI32::new(0);

#[cfg(unix)]
fn ensure_sender_recorded() {
    if RECORDED.swap(true, Ordering::SeqCst) {
        return;
    }
    // SAFETY: the action only performs an atomic store, which is async-signal-safe.
    let registered = unsafe {
        signal_hook_registry::register_sigaction(libc::SIGTERM, |info: &libc::siginfo_t| {
            // SAFETY: SIGTERM's siginfo carries the sender's pid (kill(2), or 0 from the kernel).
            SENDER.store(info.si_pid(), Ordering::SeqCst);
        })
    };
    if let Err(error) = registered {
        RECORDED.store(false, Ordering::SeqCst);
        tracing::warn!(%error, "cannot record worker SIGTERM sender");
    }
}

#[cfg(unix)]
async fn settled_and_clear() -> Option<i32> {
    for _ in 0..20 {
        let pid = SENDER.swap(0, Ordering::SeqCst);
        if pid > 0 {
            return Some(pid);
        }
        tokio::time::sleep(std::time::Duration::from_millis(1)).await;
    }
    match SENDER.swap(0, Ordering::SeqCst) {
        pid if pid > 0 => Some(pid),
        _ => None,
    }
}

/// A `SIGTERM` listener for worker subprocesses that skips macOS `loginwindow` subordinate sweeps.
#[cfg(unix)]
pub(crate) struct WorkerTerm {
    signal: tokio::signal::unix::Signal,
}

#[cfg(unix)]
impl WorkerTerm {
    pub(crate) fn install() -> std::io::Result<Self> {
        let signal = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
        ensure_sender_recorded();
        Ok(Self { signal })
    }

    /// Resolves only on a genuine `SIGTERM`, ignoring macOS `loginwindow` subordinate sweeps.
    pub(crate) async fn stopped(&mut self) {
        while self.signal.recv().await.is_some() {
            if let Some(pid) = settled_and_clear().await
                && is_app_exit_subordinate_sweep(pid)
            {
                tracing::warn!(
                    pid,
                    "ignoring SIGTERM from loginwindow (macOS app-exit subordinate sweep)"
                );
                continue;
            }
            return;
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "worker_term_tests.rs"]
mod tests;
