//! Reads a daemon lock's holder without taking the lock (`daemon/lock.rs` re-exports these). In
//! base so a client below the daemon can ask who holds a home (RFD 0280).

use std::path::Path;

/// The pid the lock's holder wrote into it (`record_pid` in `daemon/lock.rs`), when that process still runs.
#[cfg(unix)]
pub(crate) fn holder_pid(file: &std::fs::File) -> Option<u32> {
    use std::os::unix::fs::FileExt;
    let mut buf = [0u8; 16];
    let n = file.read_at(&mut buf, 0).ok()?;
    // The first line; the socket follows it (`record_pid` in `daemon/lock.rs`).
    let text = std::str::from_utf8(buf.get(..n)?).ok()?;
    let pid: libc::pid_t = text.lines().next()?.trim().parse().ok()?;
    if pid <= 0 {
        return None;
    }
    // A zombie (exited, not reaped yet) holds nothing: it is not the holder.
    cmux_process::pid::alive(pid).then_some(pid as u32)
}

#[cfg(unix)]
pub(crate) fn lock_is_held(file: &std::fs::File) -> bool {
    use std::os::unix::io::AsRawFd;
    // SAFETY: flock only probes this descriptor and the shared lock is released
    // before returning.
    let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_SH | libc::LOCK_NB) };
    if rc == 0 {
        unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_UN) };
        false
    } else {
        std::io::Error::last_os_error().raw_os_error() == Some(libc::EWOULDBLOCK)
    }
}

/// Whether a live daemon holds the lock at `path`, read from the pid it wrote there, without
/// taking the lock or creating the file: a listing asks this to tell a daemon in a restart's
/// handover (wait for it) from none at all (start none, `running.rs`).
#[cfg(unix)]
pub(crate) fn lock_has_live_holder(path: &Path) -> bool {
    std::fs::File::open(path).is_ok_and(|file| lock_is_held(&file))
}

/// Windows: the lock covers the file, so its holder's pid cannot be read; ask the lock itself. A
/// shared try fails while a daemon holds it exclusively; when none does, it is taken and dropped
/// at once. A daemon that tries the lock in that instant reports `lockHeld`, and both starters
/// try again (`start_and_connect`, `start_keyed`), so the probe can delay a start, never fail it.
#[cfg(windows)]
pub(crate) fn lock_has_live_holder(path: &Path) -> bool {
    let Ok(file) = std::fs::File::open(path) else {
        return false;
    };
    matches!(file.try_lock_shared(), Err(std::fs::TryLockError::WouldBlock))
}

/// The live holder's pid of the lock at `path`, read from the pid it wrote there, without taking
/// the lock or creating the file.
#[cfg(unix)]
pub(crate) fn live_holder_pid(path: &Path) -> Option<u32> {
    let file = std::fs::File::open(path).ok()?;
    let pid = holder_pid(&file)?;
    lock_is_held(&file).then_some(pid)
}
