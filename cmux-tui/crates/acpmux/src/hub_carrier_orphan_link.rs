//! A `cmux link serve` that outlived its state directory holds this machine's node key lock for
//! nothing: the carrier's `KeyLease::take` stops that one process and takes the lock.
//!
//! 2026-12-08, a Mac: an app reopen left `cmux-tui link serve --state-dir .../tui/link
//! --key-lock-dir ~/.acpmux` running under launchd after its state directory was removed. The link
//! recorded for the home no longer existed, so `link_serves` said no and the carrier took its own
//! lease. The orphan still held `wg-key.lock`, so every daemon start logged "hub carrier off for
//! this run: another process holds this machine's node key", and every relay dial to this machine
//! was refused (carrier.off) until someone killed the process by hand.
//!
//! What is stopped is narrow: only the pid the lock's record names, only when its exact argv
//! (`agent_host::tree::argv`) is `... link serve ... --state-dir S --key-lock-dir H` with H this
//! home and S an absolute path that no longer exists. Anything else that holds the lock (a live
//! link, acpmux's own WireGuard transport, another daemon) is left alone and the carrier stays off
//! as before. The link side ends itself too (cmux-tui `link/state_dir_watch.rs`). This file handles
//! builds that came before that change, and a link killed before it noticed.

use std::path::{Path, PathBuf};

/// How long a SIGTERM'd orphan gets to let go of the lock before SIGKILL.
#[cfg(unix)]
// timeout: SIGTERM grace before SIGKILL for an orphaned link
const TERM_WAIT: std::time::Duration = std::time::Duration::from_secs(3);
/// How long the lock is waited for after SIGKILL (the kernel frees it on exit).
#[cfg(unix)]
// timeout: the kernel frees the lock as soon as a SIGKILL'd process exits
const KILL_WAIT: std::time::Duration = std::time::Duration::from_secs(2);
#[cfg(unix)]
const POLL: std::time::Duration = std::time::Duration::from_millis(50);

/// The removed state directory of a `link serve` whose argv is `argv` and that locks in `home`;
/// `None` for any other process, or when the state directory still exists (`exists`).
pub(super) fn orphan_state_dir(
    argv: &[String],
    home: &Path,
    exists: impl Fn(&Path) -> bool,
) -> Option<PathBuf> {
    if !argv.windows(2).any(|w| w[0] == "link" && w[1] == "serve") {
        return None;
    }
    let flag = |name: &str| argv.windows(2).find(|w| w[0] == name).map(|w| PathBuf::from(&w[1]));
    let state = flag("--state-dir")?;
    let lock_dir = flag("--key-lock-dir")?;
    if !same_dir(&lock_dir, home) || !state.is_absolute() || exists(&state) {
        return None;
    }
    Some(state)
}

fn same_dir(a: &Path, b: &Path) -> bool {
    let canonical = |path: &Path| std::fs::canonicalize(path).unwrap_or_else(|_| path.to_owned());
    canonical(a) == canonical(b)
}

/// Stops `pid` when it is an orphaned link holding `home`'s key lock ([`orphan_state_dir`]), and
/// waits, bounded, for the lock to come free. True when it stopped one and the lock is free now
/// (the caller then takes it); false, with nothing signalled, for any other holder.
#[cfg(unix)]
pub(super) fn reclaim(home: &Path, pid: u32) -> bool {
    if pid == std::process::id() || pid <= 1 {
        return false;
    }
    let Some(argv) = crate::agent_host::tree::argv(pid) else { return false };
    let Some(state) = orphan_state_dir(&argv, home, Path::exists) else { return false };
    let Ok(raw) = libc::pid_t::try_from(pid) else { return false };
    tracing::warn!(
        pid,
        state_dir = %state.display(),
        "hub carrier: the node key lock is held by a cmux link whose state directory is gone; \
         stopping that link to take the lock"
    );
    // SAFETY: a signal to one pid whose argv was read just above.
    unsafe { libc::kill(raw, libc::SIGTERM) };
    if lock_freed(home, pid, TERM_WAIT) {
        return true;
    }
    // Still the same process (no pid reuse in between): only then the hard stop.
    if crate::agent_host::tree::argv(pid).as_deref() == Some(argv.as_slice()) {
        tracing::warn!(pid, "hub carrier: the orphaned cmux link ignored SIGTERM; sending SIGKILL");
        // SAFETY: as above, argv read again just before.
        unsafe { libc::kill(raw, libc::SIGKILL) };
    }
    lock_freed(home, pid, KILL_WAIT)
}

/// Other systems: nothing is reclaimed.
#[cfg(not(unix))]
pub(super) fn reclaim(_home: &Path, _pid: u32) -> bool {
    false
}

/// Whether, within `wait`, `home`'s key lock is no longer held by `pid`.
#[cfg(unix)]
fn lock_freed(home: &Path, pid: u32, wait: std::time::Duration) -> bool {
    let until = std::time::Instant::now() + wait;
    loop {
        match cmux_link::key_holder::holder(home) {
            Ok(None) => return true,
            Ok(Some(Some(other))) if other != pid => return false,
            _ => {}
        }
        if std::time::Instant::now() >= until {
            return false;
        }
        // A bounded wait for another process to exit: nothing here signals that.
        std::thread::sleep(POLL);
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    fn words(line: &[&str]) -> Vec<String> {
        line.iter().map(|w| (*w).to_owned()).collect()
    }

    fn home() -> PathBuf {
        std::env::temp_dir()
    }

    fn serve(state: &str, lock: &Path) -> Vec<String> {
        words(&[
            "/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux-tui",
            "link",
            "serve",
            "--state-dir",
            state,
            "--key-lock-dir",
            &lock.to_string_lossy(),
            "--ready-fd",
            "7",
        ])
    }

    #[test]
    fn a_link_serve_whose_state_dir_is_gone_is_an_orphan_of_this_home() {
        let gone = "/nonexistent/removed-app-state/link";
        assert_eq!(
            orphan_state_dir(&serve(gone, &home()), &home(), |_| false),
            Some(PathBuf::from(gone))
        );
    }

    #[test]
    fn a_live_link_another_homes_link_or_another_command_is_never_an_orphan() {
        let gone = "/nonexistent/link";
        // Its state directory exists: a live link, the one key holder by design.
        assert_eq!(orphan_state_dir(&serve(gone, &home()), &home(), |_| true), None);
        // It locks in another home.
        let other = Path::new("/nonexistent/other-acpmux-home");
        assert_eq!(orphan_state_dir(&serve(gone, other), &home(), |_| false), None);
        // Not a serve.
        let ensure = words(&["cmux", "link", "ensure", "--state-dir", gone]);
        assert_eq!(orphan_state_dir(&ensure, &home(), |_| false), None);
        // No --key-lock-dir: nothing says which lock it holds.
        let bare = words(&["cmux", "link", "serve", "--state-dir", gone]);
        assert_eq!(orphan_state_dir(&bare, &home(), |_| false), None);
        // A relative state directory is never judged by this process's cwd.
        assert_eq!(orphan_state_dir(&serve("link", &home()), &home(), |_| false), None);
    }

    /// The real path end to end, minus the lock: a process whose argv reads as an orphaned link
    /// of this home is stopped, and one whose state directory exists is not.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn reclaim_stops_only_the_orphan() {
        let base = std::env::temp_dir().join(format!(
            "acpmux-orphan-link-{}-{}",
            std::process::id(),
            line!()
        ));
        let home = base.join("home");
        let live = base.join("live-state");
        std::fs::create_dir_all(&home).unwrap();
        std::fs::create_dir_all(&live).unwrap();
        let spawn = |state: &Path| {
            // A loop keeps the shell (and so this argv) from exec'ing into sleep; its last
            // `sleep 1` ends within a second of the shell.
            std::process::Command::new("/bin/sh")
                .args(["-c", "while :; do sleep 1; done", "sh", "link", "serve", "--state-dir"])
                .arg(state)
                .arg("--key-lock-dir")
                .arg(&home)
                .spawn()
                .unwrap()
        };
        let mut orphan = spawn(&base.join("gone-state"));
        let mut kept = spawn(&live);
        // Let both exec before their argv is read.
        std::thread::sleep(std::time::Duration::from_millis(200));
        assert!(reclaim(&home, orphan.id()), "the orphan was not reclaimed");
        let status = orphan.wait().unwrap();
        assert!(!status.success(), "the orphan was not signalled: {status:?}");
        assert!(!reclaim(&home, kept.id()), "a link with its state directory was stopped");
        assert!(kept.try_wait().unwrap().is_none(), "the live link is gone");
        let _ = kept.kill();
        let _ = kept.wait();
        let _ = std::fs::remove_dir_all(&base);
    }
}
