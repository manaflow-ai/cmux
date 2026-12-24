//! The cmux host's own look at the platform's pausing mark.
//!
//! The platform writes [`PAUSING_FILE`] as root just before it asks the provider to pause
//! (cmux-platform `PauseWatchdogHold.ts`, `pausingMarkCommand`). Until now the host heard of a
//! pause only from acpmux's `{"pausing":true}` line on the Auto mode socket; a guest whose acpmux
//! was down, busy or old kept the host's keep-alives open, and the far end's answer or idle close
//! woke the paused VM (cmuxterm-hq machine-resume-intact `wake_sockets`: `cmux/17604` to
//! `104.21.x.1:443`). On Linux this thread blocks on `inotify` (zero idle wakeups, falling back to
//! [`LOOK_EVERY`] polling only if `inotify` is unavailable); a mark newer than the last one it saw,
//! and fresh, runs the same hook the socket line runs ([`super::role::PAUSE_HOOK`]): every Cloud
//! poster's idle connection closes and none dials until the resume (`HostEvent::Resumed`,
//! `cloud_http::resumed`) or the gate's own bound. On non-Linux hosts `/run/cmux-pausing` does not
//! exist and `watch_once` is a no-op.
//!
//! Leo, 2026-12-04: "be able to hang on to those network requests een with pause and stuff".

use std::path::Path;
use std::time::{Duration, SystemTime};

/// The platform's pausing mark (root's `/run`, gone at reboot): its modification time is when
/// the pause was asked for.
pub const PAUSING_FILE: &str = "/run/cmux-pausing";
/// Fallback polling interval when Linux `inotify` is unavailable.
pub const LOOK_EVERY: Duration = Duration::from_millis(50);
/// A mark older than this when first seen is an old pause's, not this one's.
pub const FRESH: Duration = Duration::from_secs(30);

/// The mark's time, if there is one.
fn mark_at(path: &Path) -> Option<SystemTime> {
    std::fs::metadata(path).and_then(|m| m.modified()).ok()
}

/// Which marks were seen: a pause is acted on once.
#[derive(Debug, Default)]
pub struct MarkWatch {
    seen: Option<SystemTime>,
}

impl MarkWatch {
    /// Starts past the mark already at `path`: a mark from before this process is no pause of its.
    pub fn new(path: &Path) -> MarkWatch {
        MarkWatch { seen: mark_at(path) }
    }

    /// Whether `mark` is a pause to act on at `now`: newer than the last one seen, and fresh.
    pub fn fresh(&mut self, mark: Option<SystemTime>, now: SystemTime) -> bool {
        let Some(mark) = mark else { return false };
        if self.seen.is_some_and(|seen| mark <= seen) {
            return false;
        }
        self.seen = Some(mark);
        now.duration_since(mark).map_or(true, |age| age <= FRESH)
    }
}

#[cfg(target_os = "linux")]
static WATCH: std::sync::Once = std::sync::Once::new();

/// Starts the thread that runs `hook` on each fresh mark, once per process.
/// Only Linux VM guests write `/run/cmux-pausing`; non-Linux hosts need no thread.
#[cfg(target_os = "linux")]
pub fn watch_once(hook: fn()) {
    WATCH.call_once(|| {
        let path = std::path::PathBuf::from(PAUSING_FILE);
        let run = move || {
            linux_watch::watch(&path, LOOK_EVERY, || {
                eprintln!("cmux-host: cloud: pausing mark seen; Cloud links closed");
                hook();
                true
            });
        };
        let spawned =
            std::thread::Builder::new().name("cmux-host-pausing-mark".to_owned()).spawn(run);
        if let Err(e) = spawned {
            eprintln!("cmux-host: cloud: pausing mark thread: {e}");
        }
    });
}

#[cfg(not(target_os = "linux"))]
pub fn watch_once(_hook: fn()) {}

#[cfg(target_os = "linux")]
pub(super) mod linux_watch {
    use super::{MarkWatch, mark_at};
    use std::ffi::CString;
    use std::io::{Error, ErrorKind, Result};
    use std::os::fd::{AsRawFd as _, FromRawFd as _, OwnedFd};
    use std::os::unix::ffi::OsStrExt as _;
    use std::path::Path;
    use std::time::{Duration, SystemTime};

    /// Blocking Linux `inotify` watch on `/run` (zero idle wakeups).
    struct InotifyWatch {
        fd: OwnedFd,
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
            // SAFETY: valid flags; returns a fresh blocking fd or -1.
            let raw = unsafe { libc::inotify_init1(libc::IN_CLOEXEC) };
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
            Ok(Self { fd: owned, target })
        }

        fn wait_for_target(&self) -> Result<()> {
            #[repr(C, align(8))]
            struct Buf([u8; 4096]);
            let mut buf = Buf([0u8; 4096]);
            loop {
                // SAFETY: reading from valid blocking inotify fd into stack buffer.
                let n = unsafe {
                    libc::read(
                        self.fd.as_raw_fd(),
                        buf.0.as_mut_ptr().cast::<libc::c_void>(),
                        buf.0.len(),
                    )
                };
                if n < 0 {
                    let err = Error::last_os_error();
                    if err.kind() == ErrorKind::Interrupted {
                        continue;
                    }
                    return Err(err);
                }
                let Ok(read_len) = usize::try_from(n) else {
                    return Err(Error::other("short inotify read"));
                };
                if read_len == 0 {
                    return Err(Error::new(ErrorKind::UnexpectedEof, "inotify fd returned EOF"));
                }
                if let Some(chunk) = buf.0.get(..read_len)
                    && scan_events(chunk, &self.target)?
                {
                    return Ok(());
                }
            }
        }
    }

    fn scan_events(bytes: &[u8], target: &[u8]) -> Result<bool> {
        let hdr = std::mem::size_of::<libc::inotify_event>();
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

    /// Watches `path` until `on_pause` returns `false`, using Linux `inotify` and falling back to
    /// `fallback_poll` only if `inotify` is unavailable.
    pub(crate) fn watch(path: &Path, fallback_poll: Duration, mut on_pause: impl FnMut() -> bool) {
        let mut watch = MarkWatch::new(path);
        let mut inotify = InotifyWatch::new(path)
            .inspect_err(|error| {
                eprintln!(
                    "cmux-host: cloud: inotify unavailable for {}: {error}; falling back to polling",
                    path.display()
                );
            })
            .ok();
        // Check once after arming inotify so a mark written during watch setup is never missed,
        // while a prior pause's mark from before startup never falsely triggers on restart.
        if watch.fresh(mark_at(path), SystemTime::now()) && !on_pause() {
            return;
        }
        loop {
            if let Some(w) = inotify.as_ref() {
                if let Err(error) = w.wait_for_target() {
                    eprintln!(
                        "cmux-host: cloud: re-arming pausing mark inotify for {}: {error}",
                        path.display()
                    );
                    inotify = InotifyWatch::new(path).ok();
                    if inotify.is_none() {
                        std::thread::sleep(fallback_poll);
                    }
                }
            } else {
                std::thread::sleep(fallback_poll);
            }
            if watch.fresh(mark_at(path), SystemTime::now()) && !on_pause() {
                return;
            }
        }
    }
}
