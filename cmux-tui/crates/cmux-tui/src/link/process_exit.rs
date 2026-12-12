//! Waiting for another process to exit, by an exit event (kqueue
//! `NOTE_EXIT` on macOS, a pidfd on Linux), never by polling. `cmux link
//! stop` uses it so a stopped link is really gone before `ensure` starts
//! the next one.

use std::io;
use std::time::Duration;

/// Waits until `pid` exits, at most `budget`: true when it exited (or was
/// already gone), false when it still runs after `budget`.
pub(super) fn wait_exit(pid: libc::pid_t, budget: Duration) -> io::Result<bool> {
    imp::wait_exit(pid, budget)
}

fn gone(error: &io::Error) -> bool {
    error.raw_os_error() == Some(libc::ESRCH)
}

#[cfg(target_os = "macos")]
mod imp {
    use std::io;
    use std::os::fd::{FromRawFd as _, OwnedFd};
    use std::time::Duration;

    pub(super) fn wait_exit(pid: libc::pid_t, budget: Duration) -> io::Result<bool> {
        // SAFETY: kqueue has no preconditions.
        let raw = unsafe { libc::kqueue() };
        if raw < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: `raw` is a new descriptor this function owns.
        let queue = unsafe { OwnedFd::from_raw_fd(raw) };
        // SAFETY: kevent is plain data; all-zero is a valid value.
        let mut change: libc::kevent = unsafe { std::mem::zeroed() };
        change.ident = pid as usize;
        change.filter = libc::EVFILT_PROC;
        change.flags = libc::EV_ADD | libc::EV_ONESHOT;
        change.fflags = libc::NOTE_EXIT;
        // SAFETY: as above.
        let mut event: libc::kevent = unsafe { std::mem::zeroed() };
        let timeout = libc::timespec {
            tv_sec: budget.as_secs() as libc::time_t,
            tv_nsec: budget.subsec_nanos() as libc::c_long,
        };
        loop {
            // SAFETY: one change and one event slot, both valid for the call.
            let n = unsafe {
                libc::kevent(
                    std::os::fd::AsRawFd::as_raw_fd(&queue),
                    &change,
                    1,
                    &mut event,
                    1,
                    &timeout,
                )
            };
            if n < 0 {
                let error = io::Error::last_os_error();
                if error.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                // ESRCH: the process was gone before the watch was added.
                return if super::gone(&error) { Ok(true) } else { Err(error) };
            }
            if n > 0 && event.flags & libc::EV_ERROR != 0 {
                let error = io::Error::from_raw_os_error(event.data as i32);
                return if super::gone(&error) { Ok(true) } else { Err(error) };
            }
            return Ok(n > 0);
        }
    }
}

#[cfg(any(target_os = "linux", target_os = "android"))]
mod imp {
    use std::io;
    use std::os::fd::{AsRawFd as _, FromRawFd as _, OwnedFd};
    use std::time::Duration;

    pub(super) fn wait_exit(pid: libc::pid_t, budget: Duration) -> io::Result<bool> {
        // SAFETY: pidfd_open takes a pid and flags 0.
        let raw = unsafe { libc::syscall(libc::SYS_pidfd_open, pid, 0) };
        if raw < 0 {
            let error = io::Error::last_os_error();
            return if super::gone(&error) { Ok(true) } else { Err(error) };
        }
        // SAFETY: `raw` is a new descriptor this function owns.
        let fd = unsafe { OwnedFd::from_raw_fd(raw as i32) };
        let mut poll = libc::pollfd { fd: fd.as_raw_fd(), events: libc::POLLIN, revents: 0 };
        let millis = i32::try_from(budget.as_millis()).unwrap_or(i32::MAX);
        loop {
            // SAFETY: one pollfd, valid for the call.
            let n = unsafe { libc::poll(&mut poll, 1, millis) };
            if n < 0 {
                let error = io::Error::last_os_error();
                if error.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(error);
            }
            // The pidfd is readable once the process has exited.
            return Ok(n > 0);
        }
    }
}

#[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "android")))]
mod imp {
    use std::io;
    use std::time::Duration;

    /// No exit event here: the process is gone when signal 0 finds no such pid, or finds a
    /// zombie.
    pub(super) fn wait_exit(pid: libc::pid_t, _budget: Duration) -> io::Result<bool> {
        use cmux_process::pid::PidState;
        match cmux_process::pid::state(pid) {
            PidState::Running => Ok(false),
            PidState::Gone => Ok(true),
            PidState::NotPermitted => Err(io::Error::from_raw_os_error(libc::EPERM)),
            PidState::Unknown => Err(io::Error::other(format!("cannot probe pid {pid}"))),
        }
    }
}
