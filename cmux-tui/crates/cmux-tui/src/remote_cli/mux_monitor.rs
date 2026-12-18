//! Event-driven wait for `remote-sidecar` monitoring the mux owner socket,
//! the sidecar runtime exit signal, and process shutdown signals without a
//! periodic polling timer.

use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::time::Duration;

/// Fallback poll ceiling when directory change notifications (kqueue vnode on
/// macOS/BSD or inotify on Linux) cannot be armed on the socket's parent dir.
const FALLBACK_DIR_CHECK: Duration = Duration::from_secs(5);

/// Waits until the mux monitor socket becomes readable/closed, the socket's
/// parent directory changes (unlink/rename), the runtime finishes, or a
/// termination signal arrives.
pub(super) struct MuxMonitorWaiter {
    #[cfg(any(
        target_os = "macos",
        target_os = "freebsd",
        target_os = "netbsd",
        target_os = "openbsd",
        target_os = "dragonfly",
    ))]
    kq: Option<OwnedFd>,
    #[cfg(any(
        target_os = "macos",
        target_os = "freebsd",
        target_os = "netbsd",
        target_os = "openbsd",
        target_os = "dragonfly",
    ))]
    _dir_fd: Option<OwnedFd>,
    #[cfg(target_os = "linux")]
    inotify_fd: Option<OwnedFd>,
    has_dir_watch: bool,
    mux_fd: RawFd,
    runtime_fd: Option<RawFd>,
    shutdown_fd: Option<RawFd>,
}

impl MuxMonitorWaiter {
    pub(super) fn new(
        stream: &UnixStream,
        socket_path: &Path,
        runtime_fd: Option<RawFd>,
        shutdown_fd: Option<RawFd>,
    ) -> Self {
        let mux_fd = stream.as_raw_fd();
        #[cfg(any(
            target_os = "macos",
            target_os = "freebsd",
            target_os = "netbsd",
            target_os = "openbsd",
            target_os = "dragonfly",
        ))]
        {
            Self::new_kqueue(mux_fd, socket_path, runtime_fd, shutdown_fd)
        }
        #[cfg(target_os = "linux")]
        {
            Self::new_linux(mux_fd, socket_path, runtime_fd, shutdown_fd)
        }
        #[cfg(not(any(
            target_os = "macos",
            target_os = "freebsd",
            target_os = "netbsd",
            target_os = "openbsd",
            target_os = "dragonfly",
            target_os = "linux",
        )))]
        {
            let _ = socket_path;
            Self { has_dir_watch: false, mux_fd, runtime_fd, shutdown_fd }
        }
    }

    #[cfg(any(
        target_os = "macos",
        target_os = "freebsd",
        target_os = "netbsd",
        target_os = "openbsd",
        target_os = "dragonfly",
    ))]
    fn new_kqueue(
        mux_fd: RawFd,
        socket_path: &Path,
        runtime_fd: Option<RawFd>,
        shutdown_fd: Option<RawFd>,
    ) -> Self {
        let kq_raw = unsafe { libc::kqueue() };
        if kq_raw < 0 {
            return Self {
                kq: None,
                _dir_fd: None,
                has_dir_watch: false,
                mux_fd,
                runtime_fd,
                shutdown_fd,
            };
        }
        // SAFETY: `kq_raw` is a fresh valid kqueue descriptor.
        let kq = unsafe { OwnedFd::from_raw_fd(kq_raw) };
        unsafe {
            let flags = libc::fcntl(kq.as_raw_fd(), libc::F_GETFD);
            if flags >= 0 {
                libc::fcntl(kq.as_raw_fd(), libc::F_SETFD, flags | libc::FD_CLOEXEC);
            }
        }
        let mut changes: Vec<libc::kevent> = Vec::with_capacity(4);
        let read_ev = |fd: RawFd| libc::kevent {
            ident: fd as usize,
            filter: libc::EVFILT_READ,
            flags: libc::EV_ADD | libc::EV_CLEAR,
            fflags: 0,
            data: 0,
            udata: std::ptr::null_mut(),
        };
        changes.push(read_ev(mux_fd));
        if let Some(fd) = runtime_fd {
            changes.push(read_ev(fd));
        }
        if let Some(fd) = shutdown_fd {
            changes.push(read_ev(fd));
        }

        let dir_fd = open_parent_evtonly(socket_path);
        let mut has_dir_watch = false;
        if let Some(ref dfd) = dir_fd {
            changes.push(libc::kevent {
                ident: dfd.as_raw_fd() as usize,
                filter: libc::EVFILT_VNODE,
                flags: libc::EV_ADD | libc::EV_CLEAR,
                fflags: libc::NOTE_WRITE
                    | libc::NOTE_DELETE
                    | libc::NOTE_RENAME
                    | libc::NOTE_REVOKE,
                data: 0,
                udata: std::ptr::null_mut(),
            });
            has_dir_watch = true;
        }

        // Register filters once up front; if registration fails, fall back to poll().
        let reg = unsafe {
            libc::kevent(
                kq.as_raw_fd(),
                changes.as_ptr(),
                changes.len() as libc::c_int,
                std::ptr::null_mut(),
                0,
                std::ptr::null(),
            )
        };
        if reg < 0 {
            return Self {
                kq: None,
                _dir_fd: None,
                has_dir_watch: false,
                mux_fd,
                runtime_fd,
                shutdown_fd,
            };
        }
        Self { kq: Some(kq), _dir_fd: dir_fd, has_dir_watch, mux_fd, runtime_fd, shutdown_fd }
    }

    #[cfg(target_os = "linux")]
    fn new_linux(
        mux_fd: RawFd,
        socket_path: &Path,
        runtime_fd: Option<RawFd>,
        shutdown_fd: Option<RawFd>,
    ) -> Self {
        let inotify_fd = open_parent_inotify(socket_path);
        let has_dir_watch = inotify_fd.is_some();
        Self { inotify_fd, has_dir_watch, mux_fd, runtime_fd, shutdown_fd }
    }

    /// Blocks until a monitored event occurs or `max_wait` elapses.
    /// Returns `Ok(true)` if an event woke the wait, `Ok(false)` on timeout.
    pub(super) fn wait(&mut self, max_wait: Option<Duration>) -> io::Result<bool> {
        let timeout = match (self.has_dir_watch, max_wait) {
            (true, limit) => limit,
            (false, Some(limit)) => Some(limit.min(FALLBACK_DIR_CHECK)),
            (false, None) => Some(FALLBACK_DIR_CHECK),
        };
        #[cfg(any(
            target_os = "macos",
            target_os = "freebsd",
            target_os = "netbsd",
            target_os = "openbsd",
            target_os = "dragonfly",
        ))]
        if let Some(ref kq) = self.kq {
            let ts = timeout.map(|d| libc::timespec {
                tv_sec: d.as_secs() as libc::time_t,
                tv_nsec: d.subsec_nanos() as libc::c_long,
            });
            let mut events = [unsafe { std::mem::zeroed::<libc::kevent>() }; 4];
            let n = unsafe {
                libc::kevent(
                    kq.as_raw_fd(),
                    std::ptr::null(),
                    0,
                    events.as_mut_ptr(),
                    events.len() as libc::c_int,
                    ts.as_ref().map_or(std::ptr::null(), std::ptr::from_ref),
                )
            };
            if n < 0 {
                let err = io::Error::last_os_error();
                if err.kind() == io::ErrorKind::Interrupted {
                    return Ok(true);
                }
                return Err(err);
            }
            return Ok(n > 0);
        }

        self.wait_poll(timeout)
    }

    fn wait_poll(&mut self, timeout: Option<Duration>) -> io::Result<bool> {
        let mut fds = [libc::pollfd { fd: -1, events: 0, revents: 0 }; 4];
        let mut count = 0usize;
        fds[count] = libc::pollfd { fd: self.mux_fd, events: libc::POLLIN, revents: 0 };
        count += 1;
        if let Some(fd) = self.runtime_fd {
            fds[count] = libc::pollfd { fd, events: libc::POLLIN, revents: 0 };
            count += 1;
        }
        if let Some(fd) = self.shutdown_fd {
            fds[count] = libc::pollfd { fd, events: libc::POLLIN, revents: 0 };
            count += 1;
        }
        #[cfg(target_os = "linux")]
        let inotify_idx = if let Some(ref fd) = self.inotify_fd {
            let idx = count;
            fds[count] = libc::pollfd { fd: fd.as_raw_fd(), events: libc::POLLIN, revents: 0 };
            count += 1;
            Some(idx)
        } else {
            None
        };

        let timeout_ms = match timeout {
            Some(d) => i32::try_from(d.as_millis()).unwrap_or(i32::MAX),
            None => -1,
        };
        let n = unsafe { libc::poll(fds.as_mut_ptr(), count as libc::nfds_t, timeout_ms) };
        if n < 0 {
            let err = io::Error::last_os_error();
            if err.kind() == io::ErrorKind::Interrupted {
                return Ok(true);
            }
            return Err(err);
        }
        #[cfg(target_os = "linux")]
        if let Some(idx) = inotify_idx
            && fds[idx].revents & libc::POLLIN != 0
            && let Some(ref fd) = self.inotify_fd
        {
            drain_fd(fd.as_raw_fd());
        }
        Ok(n > 0)
    }
}

#[cfg(any(
    target_os = "macos",
    target_os = "freebsd",
    target_os = "netbsd",
    target_os = "openbsd",
    target_os = "dragonfly",
))]
fn open_parent_evtonly(socket_path: &Path) -> Option<OwnedFd> {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;
    let parent = socket_path.parent()?;
    let c_path = CString::new(parent.as_os_str().as_bytes()).ok()?;
    #[cfg(target_os = "macos")]
    let flags = libc::O_EVTONLY | libc::O_CLOEXEC;
    #[cfg(not(target_os = "macos"))]
    let flags = libc::O_RDONLY | libc::O_CLOEXEC;
    let fd = unsafe { libc::open(c_path.as_ptr(), flags) };
    if fd < 0 { None } else { Some(unsafe { OwnedFd::from_raw_fd(fd) }) }
}

#[cfg(target_os = "linux")]
fn open_parent_inotify(socket_path: &Path) -> Option<OwnedFd> {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;
    let parent = socket_path.parent()?;
    let c_path = CString::new(parent.as_os_str().as_bytes()).ok()?;
    let raw = unsafe { libc::inotify_init1(libc::IN_NONBLOCK | libc::IN_CLOEXEC) };
    if raw < 0 {
        return None;
    }
    // SAFETY: `raw` is a valid inotify descriptor.
    let fd = unsafe { OwnedFd::from_raw_fd(raw) };
    let mask = libc::IN_DELETE | libc::IN_MOVED_FROM | libc::IN_DELETE_SELF | libc::IN_MOVE_SELF;
    let wd = unsafe { libc::inotify_add_watch(fd.as_raw_fd(), c_path.as_ptr(), mask) };
    if wd < 0 { None } else { Some(fd) }
}

#[cfg(target_os = "linux")]
fn drain_fd(fd: RawFd) {
    let mut buf = [0u8; 512];
    loop {
        let n = unsafe { libc::read(fd, buf.as_mut_ptr().cast(), buf.len()) };
        if n <= 0 {
            break;
        }
    }
}

#[cfg(test)]
#[path = "mux_monitor_tests.rs"]
mod tests;
