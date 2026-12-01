//! File-descriptor calls the overlay makes (chmod, chown, utimes), errno on failure.

use std::fs;
use std::os::fd::AsRawFd;

use libc::EIO;

use crate::upper::SetTime;

pub(super) fn check(ret: libc::c_int) -> Result<(), i32> {
    if ret < 0 {
        Err(std::io::Error::last_os_error().raw_os_error().unwrap_or(EIO))
    } else {
        Ok(())
    }
}

pub(super) fn fd_chmod(file: &fs::File, mode: u32) -> Result<(), i32> {
    // SAFETY: the descriptor is open for the call.
    check(unsafe { libc::fchmod(file.as_raw_fd(), crate::upper::mode_t(mode & 0o7777)) })
}

pub(super) fn fd_chown(file: &fs::File, uid: u32, gid: u32) -> Result<(), i32> {
    // SAFETY: the descriptor is open for the call.
    check(unsafe { libc::fchown(file.as_raw_fd(), uid, gid) })
}

pub(super) fn fd_utimes(
    file: &fs::File,
    atime: Option<SetTime>,
    mtime: Option<SetTime>,
) -> Result<(), i32> {
    let spec = |time: Option<SetTime>| match time {
        None => libc::timespec { tv_sec: 0, tv_nsec: libc::UTIME_OMIT },
        Some(SetTime::Now) => libc::timespec { tv_sec: 0, tv_nsec: libc::UTIME_NOW },
        Some(SetTime::At(ns)) => libc::timespec {
            tv_sec: ns.div_euclid(1_000_000_000),
            tv_nsec: ns.rem_euclid(1_000_000_000),
        },
    };
    let times = [spec(atime), spec(mtime)];
    // SAFETY: the descriptor is open and `times` has the two elements futimens reads.
    check(unsafe { libc::futimens(file.as_raw_fd(), times.as_ptr()) })
}
