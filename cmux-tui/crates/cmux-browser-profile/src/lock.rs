//! The root's single-writer lock: `lifecycle.lock` in the sibling lifecycle folder, held with
//! `flock(LOCK_EX | LOCK_NB)`. The kernel releases it when the holder's descriptor closes, so a crashed or
//! SIGKILLed holder never leaves a stale lock; the file's contents only name the holder for the one who waits.

use serde::{Deserialize, Serialize};
use std::fs::{File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// Who holds a root.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Holder {
    pub pid: u32,
    pub bundle_id: String,
    pub app_version: String,
    /// RFC 3339 UTC.
    pub started_at: String,
}

/// Another process holds the root; `holder` is what it wrote (default when it had not written yet).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HeldElsewhere {
    pub holder: Holder,
}

/// A held lock. Dropping it closes the descriptor, which releases the lock.
#[derive(Debug)]
pub struct RootLock {
    file: File,
    path: PathBuf,
}

fn open_lock_file(path: &Path) -> io::Result<File> {
    OpenOptions::new().read(true).write(true).create(true).truncate(false).mode(0o600).open(path)
}

fn read_holder(file: &mut File) -> Holder {
    let mut text = String::new();
    let _ = file.seek(SeekFrom::Start(0)).and_then(|_| file.read_to_string(&mut text));
    serde_json::from_str(&text).unwrap_or_default()
}

/// The outcome of one try.
#[derive(Debug)]
pub enum TryLock {
    Held(RootLock),
    Elsewhere(HeldElsewhere),
}

impl RootLock {
    /// Tries once to take the lock at `path` and, when taken, writes `holder` into it.
    pub fn try_acquire(path: &Path, holder: &Holder) -> io::Result<TryLock> {
        let mut file = open_lock_file(path)?;
        // SAFETY: flock on a descriptor this function owns.
        let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
        if rc != 0 {
            let err = io::Error::last_os_error();
            if err.raw_os_error() == Some(libc::EWOULDBLOCK) {
                return Ok(TryLock::Elsewhere(HeldElsewhere { holder: read_holder(&mut file) }));
            }
            return Err(err);
        }
        let json = serde_json::to_vec(holder).map_err(io::Error::other)?;
        file.set_len(0)?;
        file.seek(SeekFrom::Start(0))?;
        file.write_all(&json)?;
        file.sync_data()?;
        Ok(TryLock::Held(RootLock { file, path: path.to_path_buf() }))
    }

    /// Tries until the lock is free or `timeout` passes (every 25 ms): the handoff from a closing instance.
    pub fn wait_for_release(
        path: &Path,
        holder: &Holder,
        timeout: Duration,
    ) -> io::Result<TryLock> {
        let deadline = Instant::now() + timeout;
        loop {
            match Self::try_acquire(path, holder)? {
                TryLock::Held(lock) => return Ok(TryLock::Held(lock)),
                TryLock::Elsewhere(other) if Instant::now() >= deadline => {
                    return Ok(TryLock::Elsewhere(other));
                }
                TryLock::Elsewhere(_) => std::thread::sleep(Duration::from_millis(25)),
            }
        }
    }

    /// The lock file's path.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Empties the holder record and releases the lock (dropping does the same without emptying).
    pub fn release(self) {
        let _ = self.file.set_len(0);
        // SAFETY: unlock our own descriptor; closing it below would release it too.
        unsafe { libc::flock(self.file.as_raw_fd(), libc::LOCK_UN) };
    }
}
