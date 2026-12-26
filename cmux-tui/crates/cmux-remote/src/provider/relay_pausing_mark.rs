//! The platform's pausing mark, for every relay registration this process runs.
//!
//! `_acpmux/watchdog_hold` tells the registrations of the acpmux process itself
//! ([`super::announce_registrations_pausing`]); another process that registers on the relay
//! (cmux-tui's server, the cmux host) hears no call. The platform touches [`PAUSING_FILE`] as root
//! just before it asks for the pause (cmux-platform `PauseWatchdogHold.ts`, `pausingMarkCommand`),
//! so on Linux the first registration of a process starts one `inotify` watcher (zero idle timers,
//! falling back to polling only if `inotify` is unavailable) and, on a mark newer than the last,
//! tells this process's registrations the same way. On non-Linux hosts `/run/cmux-pausing` does
//! not exist and `watch_once` is a no-op.
//!
//! Leo, 2026-12-04: "be able to hang on to those network requests een with pause and stuff".

use std::time::{Duration, SystemTime};

/// The platform's pausing mark (root's `/run`, gone at reboot): its modification time is when
/// the pause was asked for.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(super) const PAUSING_FILE: &str = "/run/cmux-pausing";
/// Fallback polling interval when Linux `inotify` is unavailable.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(super) const LOOK_EVERY: Duration = Duration::from_millis(50);
/// A mark older than this when first seen is an old pause's, not this one's.
pub(super) const FRESH: Duration = Duration::from_secs(30);
/// How long the watcher waits for the relay to answer each registration's pausing Ping.
#[cfg(target_os = "linux")]
const ANNOUNCE_BOUND: Duration = Duration::from_secs(2);

/// The mark's word for a machine nobody has claimed yet (cmux-platform `pausingMarkCommand`),
/// followed by the second it was written.
const UNCLAIMED: &str = "unclaimed";
/// The word's second and the mark's own time are at most this far apart. A later pause that only
/// touches the mark leaves the word behind, and somebody may have claimed the machine since.
const WORD_IS_THE_MARKS: Duration = Duration::from_secs(3);

/// Whether the mark, whose text is `text` and time `at`, says that nobody has claimed this machine.
fn says_unclaimed(text: &str, at: SystemTime) -> bool {
    let Some(second) = text.trim().strip_prefix(UNCLAIMED) else { return false };
    let Ok(second) = second.trim().parse::<u64>() else { return false };
    let written = SystemTime::UNIX_EPOCH + Duration::from_secs(second);
    let apart = at.duration_since(written).unwrap_or_else(|early| early.duration());
    apart <= WORD_IS_THE_MARKS
}

/// Whether the platform pauses a machine nobody has claimed: no client knows it, and a claim
/// always starts it, so its registrations close for the pause (`relay_pause_close.rs`).
pub(super) fn machine_is_unclaimed() -> bool {
    let read = || {
        let at = std::fs::metadata(PAUSING_FILE)?.modified()?;
        Ok::<_, std::io::Error>(says_unclaimed(&std::fs::read_to_string(PAUSING_FILE)?, at))
    };
    read().unwrap_or(false)
}

/// Remembers the last mark acted on, so each pause is announced once.
pub(super) struct MarkWatch {
    seen: Option<SystemTime>,
    /// A pause was announced and its mark is still there.
    announced: bool,
}

/// What a look at the mark says.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum MarkWord {
    /// A pause asked for since the last one acted on.
    Pausing,
    /// The announced pause's mark is gone: the platform cancelled that pause (cmux-platform
    /// `pausingMarkLiftCommand`).
    Lifted,
}

impl MarkWatch {
    /// Starts past whatever mark is there now: a mark from before this process is no pause of its.
    pub(super) fn starting_at(seen: Option<SystemTime>) -> Self {
        Self { seen, announced: false }
    }

    /// What `mark` (read at `now`) says that the last look did not.
    pub(super) fn look(&mut self, mark: Option<SystemTime>, now: SystemTime) -> Option<MarkWord> {
        let Some(mark) = mark else {
            return std::mem::take(&mut self.announced).then_some(MarkWord::Lifted);
        };
        if self.seen.is_some_and(|seen| mark <= seen) {
            return None;
        }
        self.seen = Some(mark);
        self.announced = now.duration_since(mark).map_or(true, |age| age <= FRESH);
        self.announced.then_some(MarkWord::Pausing)
    }
}

/// Starts this process's watcher once, on the current tokio runtime (none: nothing to start).
/// Only Linux VM guests write `/run/cmux-pausing`; non-Linux hosts need no watcher.
#[cfg(target_os = "linux")]
pub(super) fn watch_once() {
    // test-hook-allow: not a test hook; one watcher per process, started by its first registration
    static STARTED: std::sync::OnceLock<()> = std::sync::OnceLock::new();
    let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
    STARTED.get_or_init(|| {
        runtime.spawn(async {
            linux_watch::watch(
                std::path::PathBuf::from(PAUSING_FILE),
                LOOK_EVERY,
                |word| async move {
                    if word == MarkWord::Lifted {
                        super::announce_pause_lifted();
                        tracing::info!(
                            "relay registrations: the pausing mark is gone; they connect"
                        );
                        return;
                    }
                    let told = super::announce_registrations_pausing(ANNOUNCE_BOUND).await;
                    tracing::info!(
                        told,
                        "relay registrations: the pausing mark; told them the VM pauses"
                    );
                },
            )
            .await;
        });
    });
}

#[cfg(not(target_os = "linux"))]
pub(super) fn watch_once() {}

#[cfg(target_os = "linux")]
mod linux_watch {
    use super::{MarkWatch, MarkWord};
    use std::ffi::CString;
    use std::io::{Error, ErrorKind, Result};
    use std::os::fd::{AsRawFd as _, FromRawFd as _, OwnedFd};
    use std::os::unix::ffi::OsStrExt as _;
    use std::path::{Path, PathBuf};
    use std::time::{Duration, SystemTime};
    use tokio::io::{Interest, unix::AsyncFd};

    fn mark_at(path: &Path) -> Option<SystemTime> {
        std::fs::metadata(path).and_then(|m| m.modified()).ok()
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
                    let Ok(read_len) = usize::try_from(n) else {
                        guard.clear_ready();
                        break;
                    };
                    if read_len == 0 {
                        guard.clear_ready();
                        break;
                    }
                    if let Some(chunk) = buf.0.get(..read_len) {
                        matched |= scan_events(chunk, &self.target)?;
                    }
                }
                if matched {
                    return Ok(());
                }
            }
        }
    }

    fn scan_events(bytes: &[u8], target: &[u8]) -> Result<bool> {
        let hdr = size_of::<libc::inotify_event>();
        let mut off = 0usize;
        let mut matched = false;
        while let Some(name_start) = off.checked_add(hdr) {
            if name_start > bytes.len() {
                break;
            }
            // SAFETY: `off + hdr <= bytes.len()`; `read_unaligned` handles arbitrary offsets.
            let ev = unsafe {
                std::ptr::read_unaligned(bytes.as_ptr().add(off).cast::<libc::inotify_event>())
            };
            let len = usize::try_from(ev.len).unwrap_or(usize::MAX);
            let Some(next) = name_start.checked_add(len) else {
                break;
            };
            let Some(raw_name) = bytes.get(name_start..next) else {
                break;
            };
            off = next;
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
        F: FnMut(MarkWord) -> Fut,
        Fut: Future<Output = ()>,
    {
        let mut watch = MarkWatch::starting_at(mark_at(&path));
        let mut inotify = InotifyWatch::new(&path)
            .inspect_err(|error| {
                tracing::warn!(
                    path = %path.display(),
                    %error,
                    "relay registrations: inotify unavailable for pausing mark; falling back to polling"
                );
            })
            .ok();
        // Check once after arming inotify so a mark written during watch setup is never missed,
        // while a prior pause's mark from before startup never falsely triggers on restart.
        if let Some(word) = watch.look(mark_at(&path), SystemTime::now()) {
            on_pause(word).await;
        }
        loop {
            if let Some(w) = inotify.as_ref() {
                if let Err(error) = w.wait_for_target().await {
                    tracing::warn!(
                        path = %path.display(),
                        %error,
                        "relay registrations: re-arming pausing mark inotify"
                    );
                    inotify = InotifyWatch::new(&path).ok();
                    if inotify.is_none() {
                        tokio::time::sleep(fallback_poll).await;
                    }
                }
            } else {
                tokio::time::sleep(fallback_poll).await;
            }
            if let Some(word) = watch.look(mark_at(&path), SystemTime::now()) {
                on_pause(word).await;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const S: fn(u64) -> Duration = Duration::from_secs;

    #[test]
    fn each_new_mark_is_announced_once_and_an_old_one_never() {
        let t0 = SystemTime::UNIX_EPOCH + S(1_000_000);
        let mut watch = MarkWatch::starting_at(Some(t0));
        assert_eq!(watch.look(Some(t0), t0 + S(1)), None);
        assert_eq!(watch.look(None, t0 + S(1)), None);
        assert_eq!(watch.look(Some(t0 + S(10)), t0 + S(10)), Some(MarkWord::Pausing));
        assert_eq!(watch.look(Some(t0 + S(10)), t0 + S(11)), None);
        assert_eq!(watch.look(Some(t0 + S(20)), t0 + S(20) + FRESH + S(1)), None);
        assert_eq!(watch.look(Some(t0 + S(100)), t0 + S(100)), Some(MarkWord::Pausing));
        assert_eq!(MarkWatch::starting_at(None).look(Some(t0), t0), Some(MarkWord::Pausing));
    }

    /// Only the platform's own word, written with this very mark, says that nobody has claimed the
    /// machine. An empty mark, another word, or one left from an earlier pause does not.
    #[test]
    fn only_a_word_written_with_the_mark_says_unclaimed() {
        let at = SystemTime::UNIX_EPOCH + S(1_000_000);
        assert!(says_unclaimed("unclaimed 1000000\n", at));
        assert!(says_unclaimed("unclaimed 999999\n", at));
        assert!(!says_unclaimed("unclaimed 999000\n", at), "touched again by a later pause");
        for text in ["", "\n", "unclaimed", "unclaimed soon", "claimed 1000000", "1000000"] {
            assert!(!says_unclaimed(text, at), "{text:?}");
        }
    }

    /// A start that cancels a pause takes its mark away, once: said once, and only of a pause that
    /// was announced. The next pause's mark is a new one.
    #[test]
    fn a_mark_taken_away_lifts_the_pause_it_announced() {
        let t0 = SystemTime::UNIX_EPOCH + S(1_000_000);
        let mut watch = MarkWatch::starting_at(Some(t0));
        assert_eq!(watch.look(None, t0 + S(5)), None);
        assert_eq!(watch.look(Some(t0 + S(10)), t0 + S(10)), Some(MarkWord::Pausing));
        assert_eq!(watch.look(None, t0 + S(11)), Some(MarkWord::Lifted));
        assert_eq!(watch.look(None, t0 + S(12)), None);
        assert_eq!(watch.look(Some(t0 + S(60)), t0 + S(60)), Some(MarkWord::Pausing));
    }

    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn inotify_wakes_immediately_and_ignores_siblings_and_prior_mark() {
        use std::sync::Arc;
        use std::sync::atomic::{AtomicUsize, Ordering};

        let dir = std::env::temp_dir().join(format!(
            "cmux-remote-pausing-mark-{}-{}",
            std::process::id(),
            SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map_or(0, |d| d.as_nanos())
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let mark = dir.join("cmux-pausing");
        std::fs::File::create(&mark)
            .unwrap()
            .set_modified(SystemTime::now() - Duration::from_secs(5))
            .unwrap();

        let hits = Arc::new(AtomicUsize::new(0));
        let notify = Arc::new(tokio::sync::Notify::new());
        let (h, n) = (hits.clone(), notify.clone());
        let task = tokio::spawn(linux_watch::watch(
            mark.clone(),
            Duration::from_secs(3600),
            move |word| {
                let (h, n) = (h.clone(), n.clone());
                async move {
                    h.fetch_add(if word == MarkWord::Pausing { 1 } else { 10 }, Ordering::SeqCst);
                    n.notify_one();
                }
            },
        ));

        tokio::time::sleep(Duration::from_millis(20)).await;
        std::fs::write(dir.join("unrelated"), b"x").unwrap();
        tokio::time::sleep(Duration::from_millis(40)).await;
        assert_eq!(hits.load(Ordering::SeqCst), 0);

        let tmp = dir.join("cmux-pausing.tmp");
        std::fs::File::create(&tmp)
            .unwrap()
            .set_modified(SystemTime::now() + Duration::from_secs(1))
            .unwrap();
        std::fs::rename(&tmp, &mark).unwrap();

        tokio::time::timeout(Duration::from_secs(2), notify.notified())
            .await
            .expect("inotify must wake immediately on pausing mark rename");
        assert_eq!(hits.load(Ordering::SeqCst), 1);

        std::fs::remove_file(&mark).unwrap();
        tokio::time::timeout(Duration::from_secs(2), notify.notified())
            .await
            .expect("inotify must wake immediately when the mark is taken away");
        assert_eq!(hits.load(Ordering::SeqCst), 11);

        task.abort();
        let _ = task.await;
        let _ = std::fs::remove_dir_all(&dir);
    }
}
