//! One daemon per home: the serving daemon unloads this home's launchd login job when that job's
//! process runs a build an update superseded.
//!
//! Leo, 2026-11-30: "clearly our restart to update is just retarded and we have no sense of garbage
//! collcetion". On cosmic-gray the app's daemon for `~/.acpmux` (pid 92063, taken over at the
//! 19:18Z update) ran beside pid 60347, launchd's `com.cmux.acpmux.daemon.93dddea71c4f4569` from
//! `~/.acpmux/daemon-login-session.plist`, started 11-26 18:55Z. 60347 found the home held and
//! stood by (`launchd_standby.rs`): no lock, no socket, no relay, so no handover ever asked it to
//! go and no update watch ran in it, and ten updates moved its bundle to
//! `nightly-update/backup/retired/` while it waited. It was one start from serving the home with a
//! four-day-old build: a standby takes the lock once the holder is gone, and the home's next
//! command start read its job as running and waited for it (`login_session::Started::Running`).
//!
//! A standby of a newer build exits by itself once its build is replaced
//! (`launchd_standby::Build`). One from before that cannot, so the serving daemon, which holds the
//! home, looks at the home's own job labels ([`login_placement::job_label`] and the legacy one) at
//! its start and every [`REAP_EVERY`]: a job whose process is not this daemon and whose executable
//! is not the file its program path names now ([`superseded`]) is booted out. Its plist stays where
//! a start writes it, and the home's next command start writes it again for the installed build.
//! A job of the current build (a standby that keeps launchd supervising the home when the app quits)
//! is left alone, and an executable that cannot be read is never reaped on a guess.

use std::path::{Path, PathBuf};
use std::time::Duration;

/// How often the serving daemon looks: a superseded standby is gone within this of the daemon's
/// start (the first look is at once) or of the standby's own start. Two `launchctl print` calls.
// timeout: not a deadline; the period of a two-call look.
pub(super) const REAP_EVERY: Duration = Duration::from_secs(60);

/// How long one `launchctl` call may take.
#[cfg(target_os = "macos")]
// timeout: a cleanup sweep's launchctl call; past it that job is skipped and left running as it was
const LAUNCHCTL_BUDGET: Duration = Duration::from_secs(2);

/// Why a job's process runs a superseded build, or `None` when it runs the file its program path
/// names now. `running`: the executable the kernel says the process runs; `program_now`: the job's
/// program path resolved now. An unreadable `running` is `None`: never reaped on a guess.
#[cfg(any(target_os = "macos", test))]
pub(super) fn superseded(running: Option<&Path>, program_now: Option<&Path>) -> Option<String> {
    let running = running?;
    match program_now {
        None => Some(format!("it runs {} and its program path is gone", running.display())),
        Some(now) if now != running => Some(format!(
            "it runs {} and its program path is now {}",
            running.display(),
            now.display()
        )),
        Some(_) => None,
    }
}

/// The value of `KEY = VALUE` at the job's own level of a `launchctl print` (one tab deep), or
/// `None`.
#[cfg(any(target_os = "macos", test))]
pub(super) fn field<'a>(print: &'a str, key: &str) -> Option<&'a str> {
    print.lines().find_map(|line| {
        let rest = line.strip_prefix('\t')?;
        if rest.starts_with('\t') {
            return None;
        }
        let (k, v) = rest.split_once(" = ")?;
        (k == key).then_some(v.trim())
    })
}

#[cfg(target_os = "macos")]
fn resolved(path: PathBuf) -> PathBuf {
    std::fs::canonicalize(&path).unwrap_or(path)
}

/// One look: boots out each of `home`'s login jobs whose process is another, superseded build.
/// Returns one line per job booted out.
#[cfg(target_os = "macos")]
pub(super) fn pass(home: &Path) -> Vec<String> {
    use super::login_placement::{job_label, legacy_job_label};
    use super::login_session::launchctl;
    let me = std::process::id();
    // SAFETY: getuid has no preconditions.
    let domain = format!("gui/{}", unsafe { libc::getuid() });
    let mut labels = vec![job_label(home), legacy_job_label(home)];
    labels.dedup();
    let mut out = Vec::new();
    for label in labels {
        let target = format!("{domain}/{label}");
        let Ok((true, print)) = launchctl(&["print", &target], LAUNCHCTL_BUDGET) else {
            continue;
        };
        let Some(pid) = field(&print, "pid").and_then(|p| p.parse::<u32>().ok()) else {
            continue; // Loaded, not running: the start sweep and the next start handle it.
        };
        if pid == me {
            continue;
        }
        let running = crate::agent_host::tree::exe(pid).map(resolved);
        let program_now =
            field(&print, "program").map(PathBuf::from).filter(|p| p.exists()).map(resolved);
        let Some(why) = superseded(running.as_deref(), program_now.as_deref()) else {
            continue;
        };
        match launchctl(&["bootout", &target], LAUNCHCTL_BUDGET) {
            Ok((true, _)) => {
                let line = format!("booted out {target} (pid {pid}): {why}");
                tracing::info!(%target, pid, "{line}");
                out.push(line);
            }
            Ok((false, said)) => {
                tracing::warn!(%target, pid, "{why}; launchctl bootout refused: {}", said.trim())
            }
            Err(e) => tracing::warn!(%target, pid, "{why}; launchctl bootout: {e:#}"),
        }
    }
    out
}

#[cfg(not(target_os = "macos"))]
pub(super) fn pass(_home: &Path) -> Vec<String> {
    Vec::new()
}

/// [`pass`] at once, then every [`REAP_EVERY`], off the runtime's workers, while the daemon runs.
pub(super) async fn every_while_serving(home: PathBuf) {
    if !cfg!(target_os = "macos") {
        return std::future::pending().await;
    }
    loop {
        let look = home.clone();
        let _ = tokio::task::spawn_blocking(move || pass(&look)).await;
        tokio::time::sleep(REAP_EVERY).await;
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "standby_reap_tests.rs"]
mod tests;
