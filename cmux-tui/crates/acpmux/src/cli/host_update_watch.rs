//! The daemon's watch on its channel: a fleet host takes a new feat-cmux-next
//! build within a minute of it being published, not at the next tick of
//! `acpmux-update.timer` (every 15 minutes, plus up to 2 of jitter).
//!
//! Leo, 2026-11-25: "so this is why we need the split-off of the stripped down
//! rust binary or whateevr the transport protocol situatoin. the bundling that
//! we have on vms and stuff".
//!
//! Every [`EVERY`] the daemon reads the build controller's marker, the
//! build `host self-update` takes first ([`prepare`](super::prepare)). When
//! that build's sha256 is not the installed `~/.local/bin/acpmux`'s, it waits
//! up to [`JITTER`] so the hosts of one fleet do not restart together, then
//! starts `acpmux-update.service`: the same unit the timer starts, so the
//! sha256 check, rollback, the lock, holds, the restart window and
//! [`NO_AUTO_UPDATE`] all still decide. The timer stays as the fallback.
//!
//! The watch reads only the controller, never the R2 channel self-update
//! falls back to. R2 is the Actions channel, which moves about once an hour,
//! so a controller read that missed used to name R2's older build. That
//! started the service for a build the install step then refused, and reset
//! the retry count of the new build. a lane VM saw 6 such starts in
//! 35 minutes on 2026-11-25. A miss is retried once after [`MISS_RETRY`];
//! when that misses too, the pass is skipped and the reason is logged when it
//! changes. Nor does the watch start for a build no newer than the installed
//! one: once a self-update has downloaded a build (`~/.acpmux/update/<sha>`),
//! its commit-time stamp is compared with the installed binary's, the same
//! rule the install step's `newerInstalled` refusal keeps. The controller's
//! marker can name an older commit after a newer one was installed (22b26281
//! after d3f59cc48, 2026-11-25), and the watch then started the service on
//! every retry, for a build it would never take.
//!
//! Fleet hosts only: the watch runs where a build controller is configured
//! (`CMUX_CI_CONTROLLER` or the fleet client's `client.json`), acpmux's own
//! update service is installed and [`NO_AUTO_UPDATE`] is absent. Every other
//! host updates as before.

use super::super::super::host_auto_update::{NO_AUTO_UPDATE, UPDATE_SERVICE};
use super::{CONTROLLER_FETCH, Controller};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// The channel the update service follows (`host self-update`'s default).
const CHANNEL: &str = "feat-cmux-next";

/// How often the watch reads the channel: a ~600 byte marker over the tailnet.
pub(super) const EVERY: Duration = Duration::from_secs(30);

/// The most a start of the update service is put off after a new build is seen.
pub(super) const JITTER: Duration = Duration::from_secs(30);

/// How long after a start the watch starts the service again while the build
/// is still not installed (a restart window, a busy daemon, a lock).
pub(super) const RETRY: Duration = Duration::from_secs(120);

/// Starts of the service for one build before the watch leaves it to the timer.
pub(super) const TRIES: u32 = 10;

/// How long the watch waits before reading the controller again after a read
/// that missed (a dropped connection, a timeout), within the same pass.
pub(super) const MISS_RETRY: Duration = Duration::from_secs(3);

/// What the watch remembers between reads.
#[derive(Debug, Default)]
pub(super) struct Watch {
    /// The sha256 the last start was for, when it was started and how often.
    pending: Option<(String, Instant, u32)>,
}

impl Watch {
    /// Whether to start the update service now: the channel's build `head`
    /// is not `installed`, is not known to be built from a commit no newer
    /// than the installed one (`not_newer`, [`Reads::not_newer`]), and no
    /// start for it is in flight or out of tries.
    pub(super) fn due(
        &mut self,
        head: &str,
        installed: Option<&str>,
        not_newer: bool,
        now: Instant,
    ) -> bool {
        if installed == Some(head) || not_newer {
            self.pending = None;
            return false;
        }
        match &mut self.pending {
            Some((sha, at, tries)) if sha == head => {
                if *tries >= TRIES || now.duration_since(*at) < RETRY {
                    return false;
                }
                *at = now;
                *tries += 1;
                true
            }
            _ => {
                self.pending = Some((head.to_owned(), now, 1));
                true
            }
        }
    }
}

/// The sha256 of the acpmux build for `target` the controller's marker
/// names, read again once after [`MISS_RETRY`] when the first read fails; the
/// reason when neither read gives a marker that is on and has the target.
pub(super) async fn head(controller: &Controller<'_>, target: &str) -> Result<String, String> {
    match controller.marker(CHANNEL, target).await {
        Ok(marker) => Ok(marker.sha256),
        Err(_) => {
            tokio::time::sleep(MISS_RETRY).await;
            controller.marker(CHANNEL, target).await.map(|marker| marker.sha256)
        }
    }
}

/// Whether `candidate` is built from a commit no newer than `installed`'s, by
/// the `acpmux-commit-time=<secs>;` stamp each carries. The rule matches the
/// install step's `acpmux_downgrade`, which refuses a strictly older one: an
/// installed binary with no stamp (or 0) never counts as newer, and a
/// candidate with no stamp is from before the stamp, so older. An equal
/// commit time is the same commit, which the watch does not start for either.
#[cfg(test)]
pub(super) fn not_newer(candidate: &[u8], installed: &[u8]) -> bool {
    use crate::daemon::start_exe::embedded_commit_time;
    not_newer_stamped(embedded_commit_time(candidate), embedded_commit_time(installed))
}

/// [`not_newer`] on the two builds' `acpmux-commit-time` stamps, already read.
pub(super) fn not_newer_stamped(candidate: Option<u64>, installed: Option<u64>) -> bool {
    let Some(ours) = installed.filter(|t| *t > 0) else { return false };
    match candidate {
        None => true,
        Some(0) => false,
        Some(theirs) => theirs <= ours,
    }
}

/// A file's identity: what the watch read from it holds until this changes. An install
/// renames a new file over the path (a new inode); a write in place changes the size or
/// the modification time.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Stamp {
    dev: u64,
    ino: u64,
    len: u64,
    modified: Option<std::time::SystemTime>,
}

impl Stamp {
    pub(super) fn of(path: &Path) -> Option<Self> {
        let meta = std::fs::metadata(path).ok()?;
        #[cfg(unix)]
        let (dev, ino) = {
            use std::os::unix::fs::MetadataExt;
            (meta.dev(), meta.ino())
        };
        #[cfg(not(unix))]
        let (dev, ino) = (0, 0);
        Some(Self { dev, ino, len: meta.len(), modified: meta.modified().ok() })
    }
}

/// The installed binary as the watch last read it.
#[derive(Clone, Debug)]
pub(super) struct Installed {
    pub(super) sha256: String,
    pub(super) commit_time: Option<u64>,
}

/// What the watch read from the installed binary and from the downloaded build it last
/// compared, each kept while its file's [`Stamp`] holds. Before, every pass (every
/// [`EVERY`]) read the whole installed binary (~90 MB) and hashed it, and read the whole
/// downloaded build (~170 MB) and scanned both for their stamps: about 260 MB read and
/// 90 MB hashed every 30 s on every fleet host, for files that change once per update.
#[derive(Debug, Default)]
pub(super) struct Reads {
    installed: Option<(Stamp, Installed)>,
    candidate: Option<(PathBuf, Stamp, Option<u64>)>,
    /// Whole-file reads made, for the tests.
    pub(super) reads: u32,
}

impl Reads {
    /// The installed binary's sha256 and stamp, read again only when the file changed.
    pub(super) fn installed(&mut self, path: &Path) -> Option<Installed> {
        let Some(stamp) = Stamp::of(path) else {
            self.installed = None;
            return None;
        };
        if let Some((held, read)) = &self.installed
            && *held == stamp
        {
            return Some(read.clone());
        }
        self.reads += 1;
        let bytes = std::fs::read(path).ok()?;
        let read = Installed {
            sha256: crate::sha256::sha256_hex(&bytes),
            commit_time: crate::daemon::start_exe::embedded_commit_time(&bytes),
        };
        // A file that changed while it was read is read again next pass.
        if Stamp::of(path) == Some(stamp) {
            self.installed = Some((stamp, read.clone()));
        }
        Some(read)
    }

    /// Whether the build `sha` that a self-update already downloaded to `downloads`
    /// (`<sha>/acpmux-<target>`) is built from a commit no newer than the installed
    /// stamp; false when it has not been downloaded. The downloaded build is read again
    /// only when it changed.
    pub(super) fn not_newer(
        &mut self,
        downloads: &Path,
        sha: &str,
        target: &str,
        installed: Option<u64>,
    ) -> bool {
        let path = downloads.join(sha).join(format!("acpmux-{target}"));
        let Some(stamp) = Stamp::of(&path) else { return false };
        let theirs = match &self.candidate {
            Some((held, at, theirs)) if *held == path && *at == stamp => *theirs,
            _ => {
                self.reads += 1;
                let theirs = crate::daemon::start_exe::commit_time_of(&path);
                if Stamp::of(&path) == Some(stamp) {
                    self.candidate = Some((path, stamp, theirs));
                }
                theirs
            }
        };
        not_newer_stamped(theirs, installed)
    }
}

/// Whether this host is a fleet host whose daemon the watch keeps current.
pub(super) fn fleet_host(home: &Path, user: &Path, controller: bool) -> bool {
    controller
        && !home.join(NO_AUTO_UPDATE).exists()
        && std::fs::read(user.join(".config/systemd/user/acpmux-update.service"))
            .is_ok_and(|text| text == UPDATE_SERVICE.as_bytes())
}

/// A number in `0..max`, different across hosts and runs.
fn jitter(max: Duration) -> Duration {
    use std::hash::{BuildHasher, Hasher};
    let mut h = std::collections::hash_map::RandomState::new().build_hasher();
    h.write_u32(std::process::id());
    let ms = max.as_millis().max(1) as u64;
    Duration::from_millis(h.finish() % ms)
}

/// Run the watch for the daemon's life, on a fleet host ([`fleet_host`]);
/// elsewhere it returns at once.
pub(crate) async fn run() {
    if !cfg!(target_os = "linux") {
        return;
    }
    let Some(target) = super::local_target() else { return };
    let Some(user) = dirs::home_dir() else { return };
    let home = crate::config::default_home();
    let Some(url) = Controller::configured() else { return };
    if !fleet_host(&home, &user, true) {
        return;
    }
    let controller = Controller { url, fetch: &CONTROLLER_FETCH };
    let installed: PathBuf = user.join(".local/bin/acpmux");
    tracing::info!("watching {CHANNEL} for new acpmux builds every {}s", EVERY.as_secs());
    let downloads = home.join("update");
    let mut watch = Watch::default();
    let mut reads = Reads::default();
    // The last miss's reason, so a run of misses logs once and the recovery once.
    let mut missed: Option<(String, u32)> = None;
    // The build last found no newer than the installed one, so that is logged once.
    let mut older: Option<String> = None;
    loop {
        tokio::time::sleep(EVERY).await;
        if home.join(NO_AUTO_UPDATE).exists() {
            continue;
        }
        let head = match head(&controller, target).await {
            Ok(head) => head,
            Err(why) => {
                match &mut missed {
                    Some((last, n)) if *last == why => *n += 1,
                    _ => {
                        tracing::warn!(
                            "{CHANNEL} watch: no marker this pass, nothing started: {why}"
                        );
                        missed = Some((why, 1));
                    }
                }
                continue;
            }
        };
        if let Some((why, n)) = missed.take() {
            tracing::info!(
                "{CHANNEL} watch: the controller answers again after {n} missed passes ({why})"
            );
        }
        // Off the runtime: a changed binary is read and hashed whole.
        let (ours, not_newer, back) = {
            let (installed, downloads, head, target) =
                (installed.clone(), downloads.clone(), head.clone(), target.to_owned());
            let mut reads = std::mem::take(&mut reads);
            let Ok(got) = tokio::task::spawn_blocking(move || {
                let ours = reads.installed(&installed);
                let not_newer = ours.as_ref().is_some_and(|o| {
                    o.sha256 != head && reads.not_newer(&downloads, &head, &target, o.commit_time)
                });
                (ours.map(|o| o.sha256), not_newer, reads)
            })
            .await
            else {
                continue;
            };
            got
        };
        reads = back;
        if not_newer && older.as_deref() != Some(head.as_str()) {
            tracing::info!(
                "{CHANNEL} names acpmux {head}, built from a commit no newer than the installed one; not starting acpmux-update.service"
            );
            older = Some(head.clone());
        }
        if !watch.due(&head, ours.as_deref(), not_newer, Instant::now()) {
            continue;
        }
        let wait = jitter(JITTER);
        tracing::info!(
            "{CHANNEL} names acpmux {head}; starting acpmux-update.service in {}s",
            wait.as_secs()
        );
        tokio::time::sleep(wait).await;
        let started = tokio::process::Command::new("systemctl")
            .args(["--user", "start", "--no-block", "acpmux-update.service"])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::piped())
            .output()
            .await;
        match started {
            Ok(out) if out.status.success() => {}
            Ok(out) => tracing::warn!(
                "starting acpmux-update.service failed: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            ),
            Err(e) => tracing::warn!("starting acpmux-update.service failed: {e}"),
        }
    }
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "host_update_watch_tests.rs"]
mod tests;
