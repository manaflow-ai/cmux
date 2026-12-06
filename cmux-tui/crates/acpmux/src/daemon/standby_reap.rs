//! One daemon per home: the serving daemon unloads this home's launchd login job when that job's
//! process runs a build an update superseded.
//!
//! Leo, 2026-11-30: "clearly our restart to update is just broken and we have no sense of garbage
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
//! its start, and again only when a file that can change the answer changes: the home's login plist
//! (a command start writes it for the job it starts) or the program file of a job seen running (an
//! update replaces it). A job whose process is not this daemon and whose executable is not the file
//! its program path names now ([`superseded`]) is booted out. Its plist stays where
//! a start writes it, and the home's next command start writes it again for the installed build.
//! A job of the current build (a standby that keeps launchd supervising the home when the app quits)
//! is left alone, and an executable that cannot be read is never reaped on a guess.

#[cfg(any(target_os = "macos", test))]
use std::path::Path;
use std::path::PathBuf;
#[cfg(target_os = "macos")]
use std::time::Duration;

/// The file a home's login job starts from (`login_session.rs` writes it at each command start).
#[cfg(any(target_os = "macos", test))]
const PLIST: &str = "daemon-login-session.plist";

/// How long one `launchctl` call may take.
#[cfg(target_os = "macos")]
// timeout: one local launchctl call; past it the job is skipped and the next sweep retries.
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
/// Also returns the program files of the jobs it saw running as another process: an update that
/// replaces one can make its job superseded, so [`watch`] wakes the next look on its change.
#[cfg(target_os = "macos")]
fn look(home: &Path) -> (Vec<String>, Vec<PathBuf>) {
    use super::login_placement::{job_label, legacy_job_label};
    use super::login_session::launchctl;
    let me = std::process::id();
    // SAFETY: getuid has no preconditions.
    let domain = format!("gui/{}", unsafe { libc::getuid() });
    let mut labels = vec![job_label(home), legacy_job_label(home)];
    labels.dedup();
    let mut out = Vec::new();
    let mut programs = Vec::new();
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
        if let Some(program) = field(&print, "program") {
            programs.push(PathBuf::from(program));
        }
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
    (out, programs)
}

/// What a file looks like now, to tell a change from a sibling's in the same folder: its device,
/// inode, size and modification time, or `None` when it is not there. Read through a symlink: a
/// program path may name one (`bin/acpmux` to the multi-call `bin/cmux`).
#[cfg(all(unix, any(target_os = "macos", test)))]
pub(super) fn stamp(path: &Path) -> Option<(u64, u64, u64, i64, i64)> {
    use std::os::unix::fs::MetadataExt;
    let m = std::fs::metadata(path).ok()?;
    Some((m.dev(), m.ino(), m.size(), m.mtime(), m.mtime_nsec()))
}

/// Windows (its tests): no device or inode here, so a file's size and modification time.
#[cfg(all(not(unix), test))]
pub(super) fn stamp(path: &Path) -> Option<(u64, u64, u64, i64, i64)> {
    let m = std::fs::metadata(path).ok()?;
    let t = m.modified().ok()?.duration_since(std::time::UNIX_EPOCH).ok()?;
    Some((0, 0, m.len(), i64::try_from(t.as_secs()).ok()?, i64::from(t.subsec_nanos())))
}

/// The files whose change asks for another look, and the folders that hold them (watched for their
/// entries: a file written by a rename, as the plist and an update's bundle are, shows there).
#[cfg(any(target_os = "macos", test))]
pub(super) fn watched(home: &Path, programs: &[PathBuf]) -> (Vec<PathBuf>, Vec<PathBuf>) {
    let mut files = vec![home.join(PLIST)];
    for program in programs {
        if !files.contains(program) {
            files.push(program.clone());
        }
    }
    let mut dirs: Vec<PathBuf> = Vec::new();
    for file in &files {
        if let Some(dir) = file.parent().map(Path::to_path_buf)
            && !dirs.contains(&dir)
        {
            dirs.push(dir);
        }
    }
    (files, dirs)
}

/// Wakes `changed` when one of `files` changes (not on a sibling's change in the same folder); the
/// watch ends when it drops. `None` when no folder can be watched.
#[cfg(target_os = "macos")]
fn watch(
    files: Vec<PathBuf>,
    dirs: &[PathBuf],
    changed: std::sync::Arc<tokio::sync::Notify>,
) -> Option<crate::agent_host::record_watch::DirWatch> {
    let mut last: Vec<_> = files.iter().map(|f| stamp(f)).collect();
    crate::agent_host::record_watch::DirWatch::start(dirs, move || {
        let now: Vec<_> = files.iter().map(|f| stamp(f)).collect();
        if now != last {
            last = now;
            changed.notify_one();
        }
        false
    })
}

/// A look at once, then again each time the home's login plist or a running job's program file
/// changes, off the runtime's workers, while the daemon runs. No timer: an idle daemon with no
/// standby beside it never looks again (it ran two `launchctl print` every 60 s, the one periodic
/// wake of an idle daemon, cmux20-bench 2026-12-01).
pub(super) async fn every_while_serving(home: PathBuf) {
    #[cfg(not(target_os = "macos"))]
    {
        let _ = home;
        std::future::pending::<()>().await;
    }
    #[cfg(target_os = "macos")]
    {
        let changed = std::sync::Arc::new(tokio::sync::Notify::new());
        loop {
            let at = home.clone();
            let programs =
                crate::heap_future::spawn_blocking(move || look(&at).1).await.unwrap_or_default();
            let (files, dirs) = watched(&home, &programs);
            // Held across the wait: the look it wakes sees every change since this one began.
            let _watch = watch(files, &dirs, changed.clone());
            changed.notified().await;
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "standby_reap_tests.rs"]
mod tests;
