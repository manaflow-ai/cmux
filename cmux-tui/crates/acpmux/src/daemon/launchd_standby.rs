//! A launchd job's daemon that finds its home held stands by instead of exiting.
//!
//! launchd restarts a `KeepAlive` job whatever its exit status (it has no
//! `RestartPreventExitStatus`, which keeps systemd's unit from looping on the lock refusal,
//! exit 75). So a LaunchDaemon or LaunchAgent that runs `acpmux daemon run` on a home another
//! daemon serves (the app's own, `/Applications/cmux NIGHTLY.app/.../acpmux`) started, met the
//! held lock, exited 75 and was started again every ten seconds: 1311 runs on one Mac by
//! 2026-11-25, and a "daemon down" page for a home that was served all along.
//!
//! Such a start now waits instead: it holds nothing, never asks the holder to hand over (the
//! home stays the app's), and looks at the lock every [`STANDBY_LOOK`]. Once the holder is gone
//! it lets [`STANDBY_GRACE`] pass, so a handover's successor (the app's next daemon) takes the
//! home first, and only then tries the lock itself: launchd still supervises the home, as
//! `KeepAlive` meant, without one run per ten seconds.

use std::time::Duration;

/// How often a standing-by start looks at the lock: one read of the lock file each.
// timeout: not a deadline; the standby lasts as long as the holder does.
pub(super) const STANDBY_LOOK: Duration = Duration::from_secs(2);

/// How long a standing-by start leaves the home free after its holder went before trying the
/// lock, so the holder's own successor (an update or handover) takes it first.
// timeout: not a deadline; a handover's successor takes the lock within it.
pub(super) const STANDBY_GRACE: Duration = Duration::from_secs(30);

/// Whether a start that found its home held stands by: launchd started it directly (its parent
/// is pid 1) as one of acpmux's daemon jobs (`launchd_label`, launchd's `XPC_SERVICE_NAME`), and
/// it is no `--take-over` start (that one asks the holder to hand over). A start from a shell,
/// the app or `daemon start` keeps the prompt refusal (exit 75) its caller reads.
pub(super) fn stands_by(launchd_label: Option<&str>, parent_pid: u32, take_over: bool) -> bool {
    !take_over && parent_pid == 1 && launchd_label.is_some_and(is_daemon_job_label)
}

/// acpmux's own daemon job labels: `host setup`'s LaunchAgent and the per-home login-session
/// job (`login_placement::LABEL_PREFIX`), which a fleet Mac may also run as a LaunchDaemon.
fn is_daemon_job_label(label: &str) -> bool {
    label == crate::cli::daemon_service_spec::LAUNCHD_LABEL
        || label.starts_with(super::login_placement::LABEL_PREFIX)
}

/// [`stands_by`] for this process. launchd runs only on macOS: elsewhere no start has a
/// launchd label, so none stands by.
pub(super) fn this_start_stands_by(take_over: bool) -> bool {
    #[cfg(target_os = "macos")]
    {
        // SAFETY: getppid has no preconditions.
        let parent = unsafe { libc::getppid() } as u32;
        stands_by(std::env::var("XPC_SERVICE_NAME").ok().as_deref(), parent, take_over)
    }
    #[cfg(not(target_os = "macos"))]
    {
        stands_by(None, 0, take_over)
    }
}

/// The build a standing-by start runs, read when it begins to stand by: its installed path and the
/// identity of that file and every folder above it (`home_watch::Owned`, as the serving daemon's
/// own update watch reads them in `exe_swap.rs`).
///
/// Leo, 2026-11-30: "clearly our restart to update is just broken and we have no sense of garbage
/// collcetion". cosmic-gray: a `com.cmux.acpmux.daemon.<hash>` login job started at 11-26 18:55Z
/// found `~/.acpmux` held by the app's daemon and stood by. A standby holds no lock and serves
/// nothing, so the update watch that swaps a serving daemon never ran in it: ten updates later it
/// still stood by, four days on, from a bundle `nightly-update` had moved to `backup/retired/`
/// (749 MB held), beside the app's current daemon for the same home, and any start that read the
/// job as running took it for that home's daemon. A standby whose build an update replaced now
/// exits within one [`STANDBY_LOOK`]: a `KeepAlive` job's next start runs the installed build, a
/// one-shot login job ends and the home's next start replaces its plist.
pub(super) struct Build {
    installed: std::path::PathBuf,
    owned: super::home_watch::Owned,
}

impl Build {
    /// This process's build now; `None` when its path cannot be read (then it is never judged
    /// superseded: a path never read is never a loss).
    pub(super) fn now() -> Option<Self> {
        Self::of(std::env::current_exe().ok()?)
    }

    /// The build at `installed` now.
    pub(super) fn of(installed: std::path::PathBuf) -> Option<Self> {
        let owned = super::home_watch::Owned::now(&[&installed])?;
        Some(Self { installed, owned })
    }

    /// Why an update superseded this build: its installed path, or a folder above it, is no longer
    /// the file this process runs, and a runnable file is there again. `None` while it still is,
    /// or while the update has not put a build there yet.
    pub(super) fn superseded(&self) -> Option<String> {
        let why = self.owned.lost()?;
        runnable(&self.installed).then_some(why)
    }
}

/// A regular file this user may run.
fn runnable(path: &std::path::Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
    }
    #[cfg(not(unix))]
    {
        path.is_file()
    }
}

/// A standing-by start whose build an update replaced ([`Build::superseded`]): it exits 0 instead
/// of standing by on, or taking the home with, the old build.
#[derive(Debug)]
pub(super) struct SupersededStandby(pub String);

impl std::fmt::Display for SupersededStandby {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "this standing-by start's build was replaced ({}): it exits so the installed build \
             serves this home next",
            self.0
        )
    }
}

impl std::error::Error for SupersededStandby {}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "launchd_standby_tests.rs"]
mod tests;
