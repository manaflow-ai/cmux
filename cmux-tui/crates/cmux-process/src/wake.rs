//! Pipe-backed wake pair for [`crate::Child::wait_or_wake`].
//!
//! Lets a child owner thread block indefinitely on the kernel child-exit event
//! (macOS kqueue `EVFILT_PROC` or Linux `pidfd` `poll`) plus this pipe's read
//! descriptor, eliminating 20 Hz polling loops while waking in <1 ms on stop
//! or handle drop.

use std::io;
use std::os::fd::{AsRawFd as _, FromRawFd as _, OwnedFd, RawFd};

/// Write end of a [`wait_wake_pair`]; calling [`Self::wake`] or dropping it
/// immediately wakes any thread blocked in [`crate::Child::wait_or_wake`].
pub struct WaitWaker {
    fd: OwnedFd,
}

/// Read end of a [`wait_wake_pair`]; pass [`Self::as_raw_fd`] to
/// [`crate::Child::wait_or_wake`] and call [`Self::drain`] after waking.
pub struct WaitWakeRx {
    fd: OwnedFd,
}

/// Creates a non-blocking, close-on-exec pipe pair for waking [`crate::Child::wait_or_wake`].
pub fn wait_wake_pair() -> io::Result<(WaitWaker, WaitWakeRx)> {
    let mut fds = [0 as libc::c_int; 2];
    #[cfg(target_os = "linux")]
    {
        // SAFETY: `fds` is a valid 2-int buffer; O_CLOEXEC | O_NONBLOCK are atomic on Linux.
        if unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC | libc::O_NONBLOCK) } != 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: both descriptors were just created by pipe2 and are exclusively owned here.
        let (rx, tx) = unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) };
        return Ok((WaitWaker { fd: tx }, WaitWakeRx { fd: rx }));
    }
    #[cfg(not(target_os = "linux"))]
    {
        // SAFETY: `fds` is a valid 2-int buffer for pipe(2).
        if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: both descriptors were just created by pipe(2); wrap immediately so any error closes them.
        let (rx, tx) = unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) };
        for fd in [rx.as_raw_fd(), tx.as_raw_fd()] {
            // SAFETY: valid owned descriptor and standard fcntl commands.
            if unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } < 0 {
                return Err(io::Error::last_os_error());
            }
            let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
            if flags < 0 || unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0
            {
                return Err(io::Error::last_os_error());
            }
        }
        Ok((WaitWaker { fd: tx }, WaitWakeRx { fd: rx }))
    }
}

impl WaitWaker {
    /// Signals the paired [`WaitWakeRx`] without blocking.
    pub fn wake(&self) {
        let byte = [1u8];
        // SAFETY: `self.fd` is an open non-blocking write end; EAGAIN means a byte is already queued.
        let _ = unsafe { libc::write(self.fd.as_raw_fd(), byte.as_ptr().cast(), byte.len()) };
    }
}

impl WaitWakeRx {
    /// Raw file descriptor to pass to [`crate::Child::wait_or_wake`].
    pub fn as_raw_fd(&self) -> RawFd {
        self.fd.as_raw_fd()
    }

    /// Drains all queued wake bytes without blocking. Returns `true` when the
    /// paired [`WaitWaker`] has been dropped (EOF), so callers know not to
    /// re-register `as_raw_fd()` (which would immediately report readable).
    pub fn drain(&self) -> bool {
        let mut buf = [0u8; 64];
        loop {
            // SAFETY: `self.fd` is an open non-blocking read end and `buf` is valid for writes.
            let n = unsafe { libc::read(self.fd.as_raw_fd(), buf.as_mut_ptr().cast(), buf.len()) };
            if n == 0 {
                return true;
            }
            if n < 0 {
                let err = io::Error::last_os_error();
                if err.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                return false;
            }
        }
    }
}
