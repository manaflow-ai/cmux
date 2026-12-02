//! One writer per chat (section 2): the process listens on a Unix socket
//! named `lock` in the chat directory for its whole life. A second process
//! that can connect knows the chat is taken. A socket that refuses
//! connections is stale (the OS closes it when its owner dies): it is
//! deleted and taken over. No PID files, no timeouts.
//!
//! Deviation (audit round 1): the takeover itself is serialized by an flock
//! on `takeover.flock`, held only while a process binds or takes over. Without
//! it, a takeover had to move the path aside and put a live socket back, and a
//! third process could bind in the gap, so two processes held the chat. Under
//! the flock a stale socket is deleted and rebound with no gap anyone else can
//! use. The socket stays the lifetime lock, as the spec says; the flock is
//! never held for the chat's life.
//!
//! A chat directory whose `lock` path does not fit `sun_path` (a long home:
//! a long user name, build tag or bundle id) binds the socket at its short
//! alias (short_socket.rs), named from the directory's canonical path, so
//! every spelling of one directory reaches one socket. The takeover flock
//! stays in the chat directory. `lock.alias` there names the alias, for a
//! person reading the folder; nothing reads it.

use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};

/// Why the lock was not taken.
#[derive(Debug)]
pub enum LockError {
    /// Another live process (or another `OptChat` in this one) holds the chat.
    Held,
    Io(io::Error),
}

/// The held lock. Dropping it closes the socket and removes its file (a
/// crashed owner leaves the file for the next owner to find stale).
pub struct ChatLock {
    /// The chat directory (its takeover flock).
    dir: PathBuf,
    /// The socket: `<dir>/lock`, or its short alias.
    path: PathBuf,
    /// The bound socket file's (device, inode): drop removes only its own.
    id: (u64, u64),
    stop: Arc<AtomicBool>,
    acceptor: Option<JoinHandle<()>>,
}

/// An exclusive flock, released when dropped (the file closes).
struct Guard(#[allow(dead_code)] File);

impl Guard {
    fn take(path: &Path) -> io::Result<Guard> {
        let file = OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .mode(0o600)
            .open(path)?;
        loop {
            // SAFETY: flock on a descriptor this function owns.
            if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) } == 0 {
                return Ok(Guard(file));
            }
            let e = io::Error::last_os_error();
            if e.kind() != io::ErrorKind::Interrupted {
                return Err(e);
            }
        }
    }
}

impl ChatLock {
    pub fn acquire(dir: &Path) -> Result<ChatLock, LockError> {
        let _guard = Guard::take(&dir.join("takeover.flock")).map_err(LockError::Io)?;
        let path = socket_path(dir);
        crate::short_socket::prepare(&path).map_err(LockError::Io)?;
        if crate::short_socket::is_alias(&path) {
            // A host from before the alias binds `<dir>/lock` by the spelling
            // it was given, when that fits: a live one there holds the chat.
            let plain = dir.join("lock");
            if crate::short_socket::fits(&plain) && UnixStream::connect(&plain).is_ok() {
                return Err(LockError::Held);
            }
            // Best effort: only a person reads it.
            let _ = fs::write(dir.join("lock.alias"), format!("{}\n", path.display()));
        }
        loop {
            // bind creates the socket file and fails if the path exists.
            match UnixListener::bind(&path) {
                Ok(listener) => return ChatLock::hold(dir.to_owned(), path, listener),
                Err(e) if e.kind() == io::ErrorKind::AddrInUse => {}
                Err(e) => return Err(LockError::Io(e)),
            }
            match UnixStream::connect(&path) {
                Ok(_) => return Err(LockError::Held),
                Err(e) if e.kind() == io::ErrorKind::ConnectionRefused => {}
                Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
                Err(e) => return Err(LockError::Io(e)),
            }
            // Stale, and every other acquirer waits on the guard: deleting it
            // by name cannot delete a socket someone else just bound.
            match fs::remove_file(&path) {
                Ok(()) => {}
                Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                Err(e) => return Err(LockError::Io(e)),
            }
        }
    }

    fn hold(dir: PathBuf, path: PathBuf, listener: UnixListener) -> Result<ChatLock, LockError> {
        let meta = fs::symlink_metadata(&path).map_err(LockError::Io)?;
        let id = (meta.dev(), meta.ino());
        let stop = Arc::new(AtomicBool::new(false));
        let flag = stop.clone();
        // Accept and drop every probe: unaccepted connections fill the listen
        // backlog, and a full backlog refuses connections, which would make a
        // live lock look stale.
        let acceptor = thread::Builder::new()
            .name("optchat-lock".into())
            .spawn(move || {
                for conn in listener.incoming() {
                    drop(conn);
                    if flag.load(Ordering::SeqCst) {
                        break;
                    }
                }
            })
            // Without the acceptor the listener is gone with its closure, so
            // the chat would look stale to the next opener: fail instead.
            .map_err(LockError::Io)?;
        Ok(ChatLock {
            dir,
            path,
            id,
            stop,
            acceptor: Some(acceptor),
        })
    }
}

impl Drop for ChatLock {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        // Wake the acceptor so it closes the listener now; join only when the
        // wake reached it (otherwise our path is gone and nothing can).
        if UnixStream::connect(&self.path).is_ok() {
            if let Some(t) = self.acceptor.take() {
                let _ = t.join();
            }
        }
        // A process forked while the chat was open keeps a copy of the
        // listening socket until it execs or exits, and a probe connects to
        // that copy: the closed chat would look taken. Removing the file
        // frees the name at once. Under the takeover flock, and only our own
        // socket file: no acquirer can bind in between.
        if let Ok(_guard) = Guard::take(&self.dir.join("takeover.flock")) {
            if let Ok(meta) = fs::symlink_metadata(&self.path) {
                if (meta.dev(), meta.ino()) == self.id {
                    let _ = fs::remove_file(&self.path);
                }
            }
        }
    }
}

/// The lock socket of chat directory `dir`: `<dir>/lock` by the directory's
/// canonical path, so a symlinked spelling and the real one pick the same
/// socket (one holder); its short alias when that does not fit `sun_path`.
fn socket_path(dir: &Path) -> PathBuf {
    let real = fs::canonicalize(dir).unwrap_or_else(|_| dir.to_owned());
    crate::short_socket::path(&real.join("lock"))
}
