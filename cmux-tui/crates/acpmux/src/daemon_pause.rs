//! What `_acpmux/watchdog_hold` and the `/run/cmux-pausing` mark do on a guest just before its
//! VM pauses.
//!
//! Leo: "a paused machine comes back exactly as it was, with the agent, dev server and shell all
//! intact."

use serde_json::Value;

/// How long the hold waits for the relay to answer each registration's pausing Ping.
#[cfg(feature = "hub-carrier")]
const REGISTRATION_PAUSING_BOUND: std::time::Duration = std::time::Duration::from_secs(2);

/// `_acpmux/watchdog_hold`'s reply, just before a pause: the watchdog held, this daemon's own hub
/// links quiet until the resume (`pause_quiet.rs`), each kept circuit this machine serves told it
/// is pausing (`hub_carrier_quiet.rs`, `PAUSING_NOTE`), each idle outbound dialer circuit closed
/// so remote peers/relays cannot wake the frozen VM (cmux#77188), and each relay registration told
/// so its Standbys close and its heartbeat holds.
pub(crate) async fn watchdog_hold_reply() -> Value {
    let held = crate::daemon::watchdog_hold();
    // Enter pause_quiet first so hub_carrier reopen loops cannot race with closing idle dialer
    // circuits, and so HTTP hub pool closes drain in parallel with carrier quiet steps.
    let pools = crate::pause_quiet::enter();
    #[cfg(feature = "hub-carrier")]
    let (told, dialer_closed, registrations) = tokio::join!(
        crate::hub_carrier::mux::announce_pausing(),
        crate::hub_carrier::mux::close_idle_dialer_circuits(),
        cmux_remote::provider::announce_registrations_pausing(REGISTRATION_PAUSING_BOUND),
    );
    #[cfg(not(feature = "hub-carrier"))]
    let (told, dialer_closed, registrations) = (0usize, 0usize, 0usize);
    let agent_told = false;
    tokio::time::sleep(crate::pause_quiet::CLOSE_SETTLE).await;
    serde_json::json!({
        "held": held,
        "until_resume": held,
        "kept_circuits_told": told,
        "dialer_circuits_closed": dialer_closed,
        "relay_registrations_told": registrations,
        "cloud_agent_told": agent_told,
        "hub_links_quiet": pools,
    })
}

/// Watches `/run/cmux-pausing` on Linux daemons so even when `_acpmux/watchdog_hold` is not called
/// (or times out), touching the platform's pausing mark still holds the watchdog, quiets outbound
/// HTTP pools, announces pausing on served circuits, and closes idle dialer circuits (relay
/// registrations have their own watcher in `cmux-remote::relay_pausing_mark`).
#[cfg(target_os = "linux")]
pub(crate) fn watch_pausing_mark_once() {
    use std::path::PathBuf;

    // test-hook-allow: not a test hook; one watcher per daemon process
    static STARTED: std::sync::OnceLock<()> = std::sync::OnceLock::new();
    let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
    STARTED.get_or_init(|| {
        runtime.spawn(async {
            watch_pausing_mark_at(PathBuf::from(PAUSING_FILE), FALLBACK_POLL, || async {
                let held = crate::daemon::watchdog_hold();
                let pools = crate::pause_quiet::enter();
                #[cfg(feature = "hub-carrier")]
                let (told, dialer_closed) = tokio::join!(
                    crate::hub_carrier::mux::announce_pausing(),
                    crate::hub_carrier::mux::close_idle_dialer_circuits(),
                );
                #[cfg(not(feature = "hub-carrier"))]
                let (told, dialer_closed) = (0usize, 0usize);
                tracing::info!(
                    held,
                    pools,
                    told,
                    dialer_closed,
                    "acpmux: pausing mark seen; quieted daemon links for VM pause"
                );
            })
            .await;
        });
    });
}

#[cfg(target_os = "linux")]
const PAUSING_FILE: &str = "/run/cmux-pausing";
#[cfg(target_os = "linux")]
const FALLBACK_POLL: std::time::Duration = std::time::Duration::from_millis(50);
#[cfg(target_os = "linux")]
const FRESH: std::time::Duration = std::time::Duration::from_secs(30);

#[cfg(target_os = "linux")]
fn mark_at(path: &std::path::Path) -> Option<std::time::SystemTime> {
    std::fs::metadata(path).and_then(|m| m.modified()).ok()
}

/// Tracks the last pausing mark timestamp acted on so each fresh pause triggers once.
#[cfg(target_os = "linux")]
#[derive(Default)]
struct PausingMarkState {
    seen: Option<std::time::SystemTime>,
}

#[cfg(target_os = "linux")]
impl PausingMarkState {
    fn check(&mut self, mark: Option<std::time::SystemTime>, now: std::time::SystemTime) -> bool {
        let Some(mark) = mark else { return false };
        if self.seen.is_some_and(|prev| mark <= prev) {
            return false;
        }
        self.seen = Some(mark);
        !now.duration_since(mark).is_ok_and(|age| age > FRESH)
    }
}

/// Event-driven Linux `inotify` watch on the pausing mark's parent directory (`/run`), integrated
/// into Tokio's epoll reactor via `AsyncFd` with zero timers and zero extra OS threads.
#[cfg(target_os = "linux")]
struct InotifyMarkWatch {
    fd: tokio::io::unix::AsyncFd<std::os::fd::OwnedFd>,
    target_name: Vec<u8>,
}

#[cfg(target_os = "linux")]
impl InotifyMarkWatch {
    fn new(path: &std::path::Path) -> std::io::Result<Self> {
        use std::ffi::CString;
        use std::os::fd::{FromRawFd as _, OwnedFd};
        use std::os::unix::ffi::OsStrExt as _;

        let parent = path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .ok_or_else(|| std::io::Error::other("pausing mark path has no parent directory"))?;
        let target_name = path
            .file_name()
            .ok_or_else(|| std::io::Error::other("pausing mark path has no file name"))?
            .as_bytes()
            .to_vec();
        let parent_c = CString::new(parent.as_os_str().as_bytes())
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidInput, e))?;

        // SAFETY: `inotify_init1` is called with valid flags and returns a new fd or -1.
        let raw_fd = unsafe { libc::inotify_init1(libc::IN_NONBLOCK | libc::IN_CLOEXEC) };
        if raw_fd < 0 {
            return Err(std::io::Error::last_os_error());
        }
        // SAFETY: `raw_fd` is a newly created, valid file descriptor owned exclusively here.
        let owned = unsafe { OwnedFd::from_raw_fd(raw_fd) };

        let mask = libc::IN_CREATE
            | libc::IN_CLOSE_WRITE
            | libc::IN_MOVED_TO
            | libc::IN_ATTRIB
            | libc::IN_MODIFY;
        // SAFETY: `owned` is a valid inotify fd and `parent_c` is a NUL-terminated path.
        let wd = unsafe { libc::inotify_add_watch(raw_fd, parent_c.as_ptr(), mask) };
        if wd < 0 {
            return Err(std::io::Error::last_os_error());
        }

        // SAFETY: `owned` is an exclusively owned non-blocking inotify `OwnedFd` whose raw fd
        // stays open and valid for the entire lifetime of the returned `AsyncFd`.
        let fd = unsafe {
            tokio::io::unix::AsyncFd::register_with_interest(owned, tokio::io::Interest::READABLE)?
        };
        Ok(Self { fd, target_name })
    }

    /// Parks in epoll until an inotify event touches `target_name` (or overflows the queue).
    /// Events for unrelated sibling files in the parent directory are drained and ignored.
    async fn wait_for_target(&self) -> std::io::Result<()> {
        use std::os::fd::AsRawFd as _;

        #[repr(C, align(8))]
        struct AlignedBuf([u8; 4096]);
        let mut buf = AlignedBuf([0u8; 4096]);

        loop {
            let mut guard = self.fd.readable().await?;
            let mut matched = false;
            loop {
                // SAFETY: reading into our stack buffer from a valid non-blocking inotify fd.
                let n = unsafe {
                    libc::read(
                        self.fd.get_ref().as_raw_fd(),
                        buf.0.as_mut_ptr().cast::<libc::c_void>(),
                        buf.0.len(),
                    )
                };
                if n < 0 {
                    let err = std::io::Error::last_os_error();
                    if err.kind() == std::io::ErrorKind::WouldBlock {
                        guard.clear_ready();
                        break;
                    }
                    if err.kind() == std::io::ErrorKind::Interrupted {
                        continue;
                    }
                    return Err(err);
                }
                if n == 0 {
                    guard.clear_ready();
                    break;
                }
                let bytes = &buf.0[..n as usize];
                match scan_inotify_events(bytes, &self.target_name) {
                    ScanOutcome::Matched => matched = true,
                    ScanOutcome::WatchInvalidated => {
                        return Err(std::io::Error::other("inotify watch invalidated"));
                    }
                    ScanOutcome::Ignore => {}
                }
            }
            if matched {
                return Ok(());
            }
        }
    }
}

#[cfg(target_os = "linux")]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ScanOutcome {
    Ignore,
    Matched,
    WatchInvalidated,
}

#[cfg(target_os = "linux")]
fn scan_inotify_events(bytes: &[u8], target_name: &[u8]) -> ScanOutcome {
    let header_len = std::mem::size_of::<libc::inotify_event>();
    let mut offset = 0usize;
    let mut matched = false;
    while offset.saturating_add(header_len) <= bytes.len() {
        // SAFETY: `offset + header_len <= bytes.len()`, and `read_unaligned` handles any alignment.
        let ev = unsafe {
            std::ptr::read_unaligned(bytes.as_ptr().add(offset).cast::<libc::inotify_event>())
        };
        offset += header_len;
        let name_len = ev.len as usize;
        if offset.saturating_add(name_len) > bytes.len() {
            break;
        }
        let name_bytes = &bytes[offset..offset + name_len];
        offset += name_len;

        if (ev.mask & (libc::IN_DELETE_SELF | libc::IN_MOVE_SELF | libc::IN_IGNORED)) != 0 {
            return ScanOutcome::WatchInvalidated;
        }
        if (ev.mask & libc::IN_Q_OVERFLOW) != 0 {
            matched = true;
            continue;
        }
        let trimmed = match name_bytes.iter().position(|&b| b == 0) {
            Some(end) => &name_bytes[..end],
            None => name_bytes,
        };
        if trimmed == target_name {
            matched = true;
        }
    }
    if matched { ScanOutcome::Matched } else { ScanOutcome::Ignore }
}

/// Watches `path` via Linux `inotify` (zero idle wakeups), checking once right after arming the
/// watch so a pre-existing fresh mark is never missed. Falls back to `fallback_poll` only if
/// `inotify` setup fails.
#[cfg(target_os = "linux")]
async fn watch_pausing_mark_at<F, Fut>(
    path: std::path::PathBuf,
    fallback_poll: std::time::Duration,
    mut on_pause: F,
) where
    F: FnMut() -> Fut,
    Fut: std::future::Future<Output = ()>,
{
    let mut watch = match InotifyMarkWatch::new(&path) {
        Ok(w) => Some(w),
        Err(error) => {
            tracing::warn!(
                path = %path.display(),
                %error,
                "acpmux: inotify watch unavailable for pausing mark; falling back to polling"
            );
            None
        }
    };
    let mut state = PausingMarkState::default();
    // Check once at startup after arming inotify so a pre-existing or racing fresh mark is never
    // missed.
    if state.check(mark_at(&path), std::time::SystemTime::now()) {
        on_pause().await;
    }
    loop {
        if let Some(inotify) = watch.as_ref() {
            if let Err(error) = inotify.wait_for_target().await {
                tracing::warn!(
                    path = %path.display(),
                    %error,
                    "acpmux: pausing mark inotify watch failed; re-arming"
                );
                watch = InotifyMarkWatch::new(&path).ok();
                if watch.is_none() {
                    tokio::time::sleep(fallback_poll).await;
                }
            }
        } else {
            tokio::time::sleep(fallback_poll).await;
        }
        if state.check(mark_at(&path), std::time::SystemTime::now()) {
            on_pause().await;
        }
    }
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::{Duration, SystemTime};

    #[test]
    fn pausing_mark_state_filters_stale_and_duplicate_marks() {
        let t0 = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000_000);
        let mut state = PausingMarkState::default();
        assert!(!state.check(None, t0));
        assert!(state.check(Some(t0), t0));
        assert!(!state.check(Some(t0), t0 + Duration::from_secs(1)));
        // Older than FRESH is ignored even when newer than `seen`.
        assert!(!state.check(
            Some(t0 + Duration::from_secs(10)),
            t0 + Duration::from_secs(10) + FRESH + Duration::from_secs(1),
        ));
        // A newer fresh mark fires again.
        assert!(state.check(Some(t0 + Duration::from_secs(100)), t0 + Duration::from_secs(100)));
    }

    #[tokio::test]
    async fn inotify_wakes_immediately_on_mark_and_ignores_siblings() {
        let dir = tempfile::tempdir().unwrap();
        let mark_path = dir.path().join("cmux-pausing");
        let sibling_path = dir.path().join("unrelated-file");

        let hits = Arc::new(AtomicUsize::new(0));
        let notify = Arc::new(tokio::sync::Notify::new());
        let hits_task = hits.clone();
        let notify_task = notify.clone();
        // Huge fallback poll proves wakes come strictly from inotify, never polling.
        let task = tokio::spawn(watch_pausing_mark_at(
            mark_path.clone(),
            Duration::from_secs(3600),
            move || {
                let hits = hits_task.clone();
                let notify = notify_task.clone();
                async move {
                    hits.fetch_add(1, Ordering::SeqCst);
                    notify.notify_one();
                }
            },
        ));

        // Give the watcher a brief turn to arm inotify.
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert_eq!(hits.load(Ordering::SeqCst), 0);

        // Unrelated sibling creates/writes must not trigger the pausing callback.
        std::fs::write(&sibling_path, b"ignore").unwrap();
        tokio::time::sleep(Duration::from_millis(40)).await;
        assert_eq!(hits.load(Ordering::SeqCst), 0);

        // Creating the mark file wakes immediately via inotify.
        std::fs::write(&mark_path, b"1").unwrap();
        tokio::time::timeout(Duration::from_secs(2), notify.notified())
            .await
            .expect("inotify should wake immediately on create");
        assert_eq!(hits.load(Ordering::SeqCst), 1);

        // Touching the mark file with a newer mtime (via rename / MOVED_TO) wakes immediately.
        let tmp_path = dir.path().join("cmux-pausing.tmp");
        let file = std::fs::File::create(&tmp_path).unwrap();
        file.set_modified(SystemTime::now() + Duration::from_secs(1)).unwrap();
        drop(file);
        std::fs::rename(&tmp_path, &mark_path).unwrap();
        tokio::time::timeout(Duration::from_secs(2), notify.notified())
            .await
            .expect("inotify should wake immediately on rename/touch");
        assert_eq!(hits.load(Ordering::SeqCst), 2);

        task.abort();
    }

    #[tokio::test]
    async fn startup_check_catches_preexisting_fresh_mark() {
        let dir = tempfile::tempdir().unwrap();
        let mark_path = dir.path().join("cmux-pausing");
        std::fs::write(&mark_path, b"preexisting").unwrap();

        let notify = Arc::new(tokio::sync::Notify::new());
        let notify_task = notify.clone();
        let task =
            tokio::spawn(watch_pausing_mark_at(mark_path, Duration::from_secs(3600), move || {
                let notify = notify_task.clone();
                async move {
                    notify.notify_one();
                }
            }));

        tokio::time::timeout(Duration::from_secs(2), notify.notified())
            .await
            .expect("startup check must detect a pre-existing fresh mark immediately");

        task.abort();
    }
}
