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
    // test-hook-allow: not a test hook; one watcher per daemon process
    static STARTED: std::sync::OnceLock<()> = std::sync::OnceLock::new();
    let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
    STARTED.get_or_init(|| {
        runtime.spawn(async {
            mark_watch::watch(
                std::path::PathBuf::from(mark_watch::PAUSING_FILE),
                mark_watch::FALLBACK_POLL,
                || async {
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
                },
            )
            .await;
        });
    });
}

#[cfg(target_os = "linux")]
mod mark_watch {
    use std::ffi::CString;
    use std::io::{Error, ErrorKind, Result};
    use std::os::fd::{AsRawFd as _, FromRawFd as _, OwnedFd};
    use std::os::unix::ffi::OsStrExt as _;
    use std::path::{Path, PathBuf};
    use std::time::{Duration, SystemTime};
    use tokio::io::{Interest, unix::AsyncFd};

    pub(super) const PAUSING_FILE: &str = "/run/cmux-pausing";
    pub(super) const FALLBACK_POLL: Duration = Duration::from_millis(50);
    const FRESH: Duration = Duration::from_secs(30);

    fn mark_at(path: &Path) -> Option<SystemTime> {
        std::fs::metadata(path).and_then(|m| m.modified()).ok()
    }

    struct MarkState(Option<SystemTime>);

    impl MarkState {
        fn check(&mut self, mark: Option<SystemTime>, now: SystemTime) -> bool {
            let Some(mark) = mark else { return false };
            if self.0.is_some_and(|prev| mark <= prev) {
                return false;
            }
            self.0 = Some(mark);
            !now.duration_since(mark).is_ok_and(|age| age > FRESH)
        }
    }

    /// Linux `inotify` watch on `/run` integrated into Tokio epoll via `AsyncFd` (zero timers).
    struct InotifyWatch {
        fd: AsyncFd<OwnedFd>,
        target: Vec<u8>,
    }

    impl InotifyWatch {
        fn new(path: &Path) -> Result<Self> {
            let parent = path
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .ok_or_else(|| Error::other("pausing mark path has no parent"))?;
            let target = path
                .file_name()
                .ok_or_else(|| Error::other("pausing mark path has no file name"))?
                .as_bytes()
                .to_vec();
            let parent_c = CString::new(parent.as_os_str().as_bytes())
                .map_err(|e| Error::new(ErrorKind::InvalidInput, e))?;
            // SAFETY: valid flags; returns a fresh fd or -1.
            let raw = unsafe { libc::inotify_init1(libc::IN_NONBLOCK | libc::IN_CLOEXEC) };
            if raw < 0 {
                return Err(Error::last_os_error());
            }
            // SAFETY: `raw` is a newly opened fd owned exclusively here.
            let owned = unsafe { OwnedFd::from_raw_fd(raw) };
            let mask = libc::IN_CREATE
                | libc::IN_CLOSE_WRITE
                | libc::IN_MOVED_TO
                | libc::IN_ATTRIB
                | libc::IN_MODIFY
                | libc::IN_DELETE_SELF
                | libc::IN_MOVE_SELF;
            // SAFETY: `owned` is a valid inotify fd and `parent_c` is NUL-terminated.
            if unsafe { libc::inotify_add_watch(raw, parent_c.as_ptr(), mask) } < 0 {
                return Err(Error::last_os_error());
            }
            #[allow(deprecated)]
            Ok(Self { fd: AsyncFd::with_interest(owned, Interest::READABLE)?, target })
        }

        async fn wait_for_target(&self) -> Result<()> {
            #[repr(C, align(8))]
            struct Buf([u8; 4096]);
            let mut buf = Buf([0u8; 4096]);
            loop {
                let mut guard = self.fd.readable().await?;
                let mut matched = false;
                loop {
                    // SAFETY: reading from valid non-blocking inotify fd into stack buffer.
                    let n = unsafe {
                        libc::read(
                            self.fd.get_ref().as_raw_fd(),
                            buf.0.as_mut_ptr().cast::<libc::c_void>(),
                            buf.0.len(),
                        )
                    };
                    if n < 0 {
                        match Error::last_os_error() {
                            e if e.kind() == ErrorKind::WouldBlock => {
                                guard.clear_ready();
                                break;
                            }
                            e if e.kind() == ErrorKind::Interrupted => continue,
                            e => return Err(e),
                        }
                    }
                    if n == 0 {
                        guard.clear_ready();
                        break;
                    }
                    matched |= scan_events(&buf.0[..n as usize], &self.target)?;
                }
                if matched {
                    return Ok(());
                }
            }
        }
    }

    fn scan_events(bytes: &[u8], target: &[u8]) -> Result<bool> {
        let hdr = std::mem::size_of::<libc::inotify_event>();
        let (mut off, mut matched) = (0usize, false);
        while off.saturating_add(hdr) <= bytes.len() {
            // SAFETY: bounds checked above; `read_unaligned` handles arbitrary offsets.
            let ev = unsafe {
                std::ptr::read_unaligned(bytes.as_ptr().add(off).cast::<libc::inotify_event>())
            };
            off += hdr;
            let len = ev.len as usize;
            if off.saturating_add(len) > bytes.len() {
                break;
            }
            let raw_name = &bytes[off..off + len];
            off += len;
            if (ev.mask & (libc::IN_DELETE_SELF | libc::IN_MOVE_SELF | libc::IN_IGNORED)) != 0 {
                return Err(Error::other("inotify watch invalidated"));
            }
            if (ev.mask & libc::IN_Q_OVERFLOW) != 0
                || raw_name.split(|&b| b == 0).next() == Some(target)
            {
                matched = true;
            }
        }
        Ok(matched)
    }

    pub(super) async fn watch<F, Fut>(path: PathBuf, fallback_poll: Duration, mut on_pause: F)
    where
        F: FnMut() -> Fut,
        Fut: std::future::Future<Output = ()>,
    {
        let mut state = MarkState(mark_at(&path));
        let mut inotify = InotifyWatch::new(&path)
            .inspect_err(|error| {
                tracing::warn!(
                    path = %path.display(),
                    %error,
                    "acpmux: inotify unavailable for pausing mark; falling back to polling"
                );
            })
            .ok();
        // Check once after arming inotify so a mark written during watch setup is never missed,
        // while a prior pause's mark from before startup never falsely triggers on restart.
        if state.check(mark_at(&path), SystemTime::now()) {
            on_pause().await;
        }
        loop {
            if let Some(w) = inotify.as_ref() {
                if let Err(error) = w.wait_for_target().await {
                    tracing::warn!(path = %path.display(), %error, "acpmux: re-arming inotify");
                    inotify = InotifyWatch::new(&path).ok();
                    if inotify.is_none() {
                        tokio::time::sleep(fallback_poll).await;
                    }
                }
            } else {
                tokio::time::sleep(fallback_poll).await;
            }
            if state.check(mark_at(&path), SystemTime::now()) {
                on_pause().await;
            }
        }
    }

    #[cfg(all(test, acpmux_tests_rest))]
    mod tests {
        use super::*;
        use std::sync::Arc;
        use std::sync::atomic::{AtomicUsize, Ordering};

        #[test]
        fn state_skips_prior_stale_and_duplicate_marks() {
            let t0 = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000_000);
            let mut s = MarkState(Some(t0));
            let s10 = t0 + Duration::from_secs(10);
            let s100 = t0 + Duration::from_secs(100);
            assert!(!s.check(None, t0) && !s.check(Some(t0), t0 + Duration::from_secs(1)));
            assert!(!s.check(Some(s10), s10 + FRESH + Duration::from_secs(1)));
            assert!(s.check(Some(s100), s100));
            assert!(!s.check(Some(s100), s100 + Duration::from_secs(1)));
        }

        #[tokio::test]
        async fn inotify_wakes_immediately_and_ignores_siblings_and_prior_mark() {
            let dir = tempfile::tempdir().unwrap();
            let mark = dir.path().join("cmux-pausing");
            std::fs::File::create(&mark)
                .unwrap()
                .set_modified(SystemTime::now() - Duration::from_secs(5))
                .unwrap();

            let hits = Arc::new(AtomicUsize::new(0));
            let notify = Arc::new(tokio::sync::Notify::new());
            let (h, n) = (hits.clone(), notify.clone());
            let task = tokio::spawn(watch(mark.clone(), Duration::from_secs(3600), move || {
                let (h, n) = (h.clone(), n.clone());
                async move {
                    h.fetch_add(1, Ordering::SeqCst);
                    n.notify_one();
                }
            }));

            tokio::time::sleep(Duration::from_millis(20)).await;
            std::fs::write(dir.path().join("unrelated"), b"x").unwrap();
            tokio::time::sleep(Duration::from_millis(40)).await;
            assert_eq!(hits.load(Ordering::SeqCst), 0);

            let tmp = dir.path().join("cmux-pausing.tmp");
            std::fs::File::create(&tmp)
                .unwrap()
                .set_modified(SystemTime::now() + Duration::from_secs(1))
                .unwrap();
            std::fs::rename(&tmp, &mark).unwrap();
            tokio::time::timeout(Duration::from_secs(2), notify.notified())
                .await
                .expect("inotify should wake immediately on MOVED_TO");
            assert_eq!(hits.load(Ordering::SeqCst), 1);
            task.abort();
        }
    }
}
