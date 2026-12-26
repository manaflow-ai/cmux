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
    #[cfg(target_os = "linux")]
    if taken_back() {
        // The platform took this pause back while its hold was still on the way here.
        lift();
        return serde_json::json!({
            "held": false, "until_resume": false, "lifts": true, "taken_back": true,
        });
    }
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
        // The platform cancels a pause for someone who connects only on a daemon that says so: an
        // older one kept its hub links closed for minutes after its mark went.
        "lifts": cfg!(target_os = "linux"),
        "kept_circuits_told": told,
        "dialer_circuits_closed": dialer_closed,
        "relay_registrations_told": registrations,
        "cloud_agent_told": agent_told,
        "hub_links_quiet": pools,
    })
}

/// When the mark last went away, for a hold of the same pause that arrives after it.
#[cfg(target_os = "linux")]
static LIFTED: std::sync::Mutex<Option<std::time::Instant>> = std::sync::Mutex::new(None);

/// Whether the pause a hold announces was taken back already: its mark, written before the hold is
/// asked for, is gone again.
#[cfg(target_os = "linux")]
fn taken_back() -> bool {
    let lifted = *LIFTED.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    lifted.is_some_and(|at| at.elapsed() < mark_watch::FRESH)
        && !std::path::Path::new(mark_watch::PAUSING_FILE).exists()
}

/// The machine runs on: the hub links open again and systemd's watchdog counts again, now rather
/// than after their own bounds. Whether the links were quiet.
#[cfg(target_os = "linux")]
fn lift() -> bool {
    crate::daemon::watchdog::release();
    crate::pause_quiet::lift()
}

/// Watches `/run/cmux-pausing` on Linux daemons so even when `_acpmux/watchdog_hold` is not called
/// (or times out), touching the platform's pausing mark still holds the watchdog, quiets outbound
/// HTTP pools, announces pausing on served circuits, and closes idle dialer circuits (relay
/// registrations have their own watcher in `cmux-remote::relay_pausing_mark`). The platform takes
/// the mark away when the pause does not happen (someone connected first): everything opens again.
#[cfg(target_os = "linux")]
pub(crate) fn watch_pausing_mark_once() {
    // test-hook-allow: not a test hook; one watcher per daemon process
    static STARTED: std::sync::OnceLock<()> = std::sync::OnceLock::new();
    let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
    STARTED.get_or_init(|| {
        let mark = std::path::PathBuf::from(mark_watch::PAUSING_FILE);
        runtime.spawn(mark_watch::watch(mark, mark_watch::FALLBACK_POLL, on_mark));
    });
}

#[cfg(target_os = "linux")]
pub(crate) async fn on_mark(word: mark_watch::MarkWord) {
    if word == mark_watch::MarkWord::Lifted {
        *LIFTED.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
            Some(std::time::Instant::now());
        if lift() {
            tracing::info!("acpmux: pausing mark gone; the machine runs on, hub links on");
        }
        return;
    }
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
}

#[cfg(target_os = "linux")]
pub(crate) mod mark_watch {
    use std::ffi::CString;
    use std::io::{Error, ErrorKind, Result};
    use std::os::fd::{AsRawFd as _, FromRawFd as _, OwnedFd};
    use std::os::unix::ffi::OsStrExt as _;
    use std::path::{Path, PathBuf};
    use std::time::{Duration, SystemTime};
    use tokio::io::{Interest, unix::AsyncFd};

    pub(super) const PAUSING_FILE: &str = "/run/cmux-pausing";
    pub(super) const FALLBACK_POLL: Duration = Duration::from_millis(50);
    pub(super) const FRESH: Duration = Duration::from_secs(30);

    fn mark_at(path: &Path) -> Option<SystemTime> {
        std::fs::metadata(path).and_then(|m| m.modified()).ok()
    }

    /// What the platform says with the mark.
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub(crate) enum MarkWord {
        /// Written: a pause is coming.
        Pausing,
        /// Taken away: the pause does not happen.
        Lifted,
    }

    /// The newest mark seen, and whether one was there at the last look.
    struct MarkState {
        newest: Option<SystemTime>,
        there: bool,
    }

    impl MarkState {
        fn new(mark: Option<SystemTime>) -> Self {
            Self { newest: mark, there: mark.is_some() }
        }

        /// `changed`: inotify named the mark, so one that is not there now went away, even when it
        /// came and went between two looks.
        fn look(
            &mut self,
            mark: Option<SystemTime>,
            changed: bool,
            now: SystemTime,
        ) -> Option<MarkWord> {
            let was_there = std::mem::replace(&mut self.there, mark.is_some());
            let Some(mark) = mark else {
                return (was_there || changed).then_some(MarkWord::Lifted);
            };
            if self.newest.is_some_and(|newest| mark <= newest) {
                return None;
            }
            self.newest = Some(mark);
            (!now.duration_since(mark).is_ok_and(|age| age > FRESH)).then_some(MarkWord::Pausing)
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
                | libc::IN_DELETE
                | libc::IN_MOVED_FROM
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
            let Some(raw_name) = bytes.get(off..off.saturating_add(len)) else { break };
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

    pub(crate) async fn watch<F, Fut>(path: PathBuf, fallback_poll: Duration, on_word: F)
    where
        F: FnMut(MarkWord) -> Fut,
        Fut: std::future::Future<Output = ()>,
    {
        let state = MarkState::new(mark_at(&path));
        let inotify = InotifyWatch::new(&path)
            .inspect_err(|error| {
                tracing::warn!(
                    path = %path.display(),
                    %error,
                    "acpmux: inotify unavailable for pausing mark; falling back to polling"
                );
            })
            .ok();
        watch_with(path, state, inotify, fallback_poll, on_word).await;
    }

    async fn watch_with<F, Fut>(
        path: PathBuf,
        mut state: MarkState,
        mut inotify: Option<InotifyWatch>,
        fallback_poll: Duration,
        mut on_word: F,
    ) where
        F: FnMut(MarkWord) -> Fut,
        Fut: std::future::Future<Output = ()>,
    {
        // Check once after arming inotify so a mark written during watch setup is never missed,
        // while a prior pause's mark from before startup never falsely triggers on restart.
        if let Some(word) = state.look(mark_at(&path), false, SystemTime::now()) {
            on_word(word).await;
        }
        loop {
            let mut changed = false;
            if let Some(w) = inotify.as_ref() {
                match w.wait_for_target().await {
                    Ok(()) => changed = true,
                    Err(error) => {
                        tracing::warn!(path = %path.display(), %error, "acpmux: re-arming inotify");
                        inotify = InotifyWatch::new(&path).ok();
                        if inotify.is_none() {
                            tokio::time::sleep(fallback_poll).await;
                        }
                    }
                }
            } else {
                tokio::time::sleep(fallback_poll).await;
            }
            if let Some(word) = state.look(mark_at(&path), changed, SystemTime::now()) {
                on_word(word).await;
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
            use MarkWord::{Lifted, Pausing};
            let t0 = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000_000);
            let after = |s| t0 + Duration::from_secs(s);
            let mut s = MarkState::new(Some(t0));
            assert_eq!(s.look(Some(t0), true, after(1)), None, "a prior pause's");
            assert_eq!(s.look(Some(after(10)), true, after(41)), None, "stale");
            assert_eq!(s.look(Some(after(100)), true, after(100)), Some(Pausing));
            assert_eq!(s.look(Some(after(100)), true, after(101)), None, "said already");
            assert_eq!(s.look(None, false, after(102)), Some(Lifted));
            assert_eq!(s.look(None, false, after(103)), None, "said already");
            assert_eq!(s.look(None, true, after(104)), Some(Lifted), "came and went unseen");
            assert_eq!(s.look(Some(after(105)), true, after(105)), Some(Pausing), "the next pause");
        }

        /// The person came back before the machine froze: the platform takes the mark away, and
        /// nothing waits out the quiet's own bound. In a process of its own, as the quiet is the
        /// whole process's.
        #[test]
        fn a_mark_taken_away_ends_the_quiet_at_once() {
            crate::pause_quiet::tests::isolated(
                module_path!(),
                "a_mark_taken_away_ends_the_quiet_at_once",
                a_mark_taken_away_ends_the_quiet_at_once_body,
            );
        }

        async fn a_mark_taken_away_ends_the_quiet_at_once_body() {
            tokio::time::pause();
            let dir = tempfile::tempdir().unwrap();
            let mark = dir.path().join("cmux-pausing");
            // No inotify: its events come on the real clock, the polls on the virtual one.
            let state = MarkState::new(None);
            let watching =
                watch_with(mark.clone(), state, None, FALLBACK_POLL, super::super::on_mark);
            let task = tokio::spawn(watching);
            for _ in 0..2 {
                std::fs::write(&mark, b"1").unwrap();
                crate::pause_quiet::entered().await;
                tokio::time::sleep(Duration::from_secs(2)).await;
                assert!(crate::pause_quiet::quiet(), "quiet until the pause, or until it is off");
                std::fs::remove_file(&mark).unwrap();
                let gone = tokio::time::Instant::now();
                tokio::time::timeout(Duration::from_secs(299), crate::pause_quiet::awake())
                    .await
                    .expect("hub links still closed 299 s after the pause was taken back");
                assert!(gone.elapsed() <= FALLBACK_POLL * 2, "after {:?}", gone.elapsed());
            }
            task.abort();
        }

        /// The pause's own hold can arrive after the platform took the pause back.
        #[test]
        fn a_hold_after_its_mark_went_keeps_nothing_quiet() {
            crate::pause_quiet::tests::isolated(
                module_path!(),
                "a_hold_after_its_mark_went_keeps_nothing_quiet",
                a_hold_after_its_mark_went_keeps_nothing_quiet_body,
            );
        }

        async fn a_hold_after_its_mark_went_keeps_nothing_quiet_body() {
            use super::super::{on_mark, watchdog_hold_reply};
            tokio::time::pause();
            // A hold with no mark at all, as a platform without one asks for it.
            let held = watchdog_hold_reply().await;
            assert_eq!(
                (&held["taken_back"], &held["lifts"]),
                (&serde_json::Value::Null, &true.into())
            );
            assert!(crate::pause_quiet::quiet());
            on_mark(MarkWord::Pausing).await;
            on_mark(MarkWord::Lifted).await;
            assert!(!crate::pause_quiet::quiet());
            assert_eq!(watchdog_hold_reply().await["taken_back"], true);
            assert!(!crate::pause_quiet::quiet(), "the late hold closed the hub links again");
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
            let task = tokio::spawn(watch(mark.clone(), Duration::from_secs(3600), move |word| {
                let (h, n) = (h.clone(), n.clone());
                async move {
                    assert_eq!(word, MarkWord::Pausing);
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
