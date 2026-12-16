//! A long-lived acpmux child hands over to the build an update installed (RFD 0224, "drain,
//! hand over, then exit"; cmuxterm-hq `docs/design/carrier-circuit-host.md`, "updates only when
//! it holds no circuits").
//!
//! Leo, 2026-11-23: "we ought to have more graceful handoffs... similar to network drains".
//!
//! The daemon restarts on an update; its long-lived children did not. The pipe host
//! (`__pipe-host`) and `machine broker-forward` are each started once and serve a socket for
//! days, so after an update replaced the binary they kept the old build (`/proc/PID/exe`
//! `(deleted)`) and kept the socket from a process on the new one: a pipe host on an old build
//! dropped one of two streams through it.
//!
//! One mechanism for every such child:
//!
//! 1. **Notice.** [`ExeWatch`] remembers the file the process runs from as it was at start.
//!    At each new connection, and every [`EXE_CHECK`] while none comes, the child reads it
//!    again; a new inode, size or mtime at the path (or no file) is an update.
//! 2. **Stop taking new work on the old build**, finish what is in flight.
//! 3. **The new build takes the socket.** A child that holds no state across connections (the
//!    broker forward) execs the new build in place on the same listening socket
//!    ([`exec_keeping`], [`inherited_listener`]): no connect ever finds the socket gone, and no
//!    supervisor has to start it again. A child whose connections hold state the new build
//!    cannot take (the pipe host's parked pipes) moves its socket aside and drains, and the
//!    next dial starts a host on the new build (`hub_carrier_pipe_host.rs`).
//!
//! This fits RFD 0237's ControlMaster forwards and RFD 0127's carrier streams as they are: both
//! end in a `connect()` to one of these sockets, and the path always has a listener on some
//! build.

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::time::Duration;

/// How often a child with no new connection reads its binary again.
pub const EXE_CHECK: Duration = Duration::from_secs(5);
/// The env that hands a listening socket to the next build ([`exec_keeping`]): `FD:PATH`.
pub const LISTEN_FD_ENV: &str = "ACPMUX_INHERITED_LISTENER";

/// The file a process runs from, as it was when the watch began.
#[derive(Debug, Clone)]
pub struct ExeWatch {
    path: PathBuf,
    seen: Option<FileId>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct FileId {
    dev: u64,
    ino: u64,
    len: u64,
    mtime: i64,
    mtime_nsec: i64,
}

fn file_id(path: &Path) -> Option<FileId> {
    use std::os::unix::fs::MetadataExt as _;
    let meta = std::fs::metadata(path).ok()?;
    Some(FileId {
        dev: meta.dev(),
        ino: meta.ino(),
        len: meta.len(),
        mtime: meta.mtime(),
        mtime_nsec: meta.mtime_nsec(),
    })
}

impl ExeWatch {
    /// Watch `path` from now on.
    pub fn new(path: PathBuf) -> Self {
        let seen = file_id(&path);
        Self { path, seen }
    }

    /// This process's own binary, by its installed path (never `/proc/self/exe`, which is the
    /// open inode and so never changes).
    pub fn current() -> Option<Self> {
        crate::self_command::SelfCommand::current().ok().map(|me| Self::new(me.exe))
    }

    /// The path watched.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Whether the file was replaced or removed since the watch began.
    pub fn replaced(&self) -> bool {
        self.seen.is_some_and(|seen| file_id(&self.path) != Some(seen))
    }
}

/// Run the build now at `watch`'s path in place of this process, with this process's own
/// arguments, keeping `listener` (bound at `socket`) open for it: the new build takes it with
/// [`inherited_listener`]. Returns only when the exec failed, with why; the listener is then
/// still this process's.
pub fn exec_keeping(
    watch: &ExeWatch,
    listener: &std::os::unix::net::UnixListener,
    socket: &Path,
) -> std::io::Error {
    use std::os::fd::AsRawFd as _;
    use std::os::unix::process::CommandExt as _;
    let fd = listener.as_raw_fd();
    // SAFETY: fcntl reads the flags of a descriptor this process owns.
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
    if flags < 0 {
        return std::io::Error::last_os_error();
    }
    // SAFETY: as above; only FD_CLOEXEC changes, so the next build keeps the listener.
    if unsafe { libc::fcntl(fd, libc::F_SETFD, flags & !libc::FD_CLOEXEC) } < 0 {
        return std::io::Error::last_os_error();
    }
    let mut args = std::env::args_os();
    let argv0: OsString = args.next().unwrap_or_else(|| watch.path.clone().into_os_string());
    let mut handed = OsString::from(format!("{fd}:"));
    handed.push(socket.as_os_str());
    let err = std::process::Command::new(&watch.path)
        .arg0(argv0)
        .args(args)
        .env(LISTEN_FD_ENV, handed)
        .exec();
    // SAFETY: as above; the exec failed, so the descriptor stays this process's alone.
    unsafe { libc::fcntl(fd, libc::F_SETFD, flags) };
    err
}

/// The listener the build before this one handed over for `socket` ([`exec_keeping`]), taken
/// once; None when none was handed, or the one handed is not a socket bound at `socket`.
pub fn inherited_listener(socket: &Path) -> Option<std::os::unix::net::UnixListener> {
    use std::os::fd::FromRawFd as _;
    let handed = std::env::var_os(LISTEN_FD_ENV)?;
    // SAFETY: called while this process starts, before any thread reads the env.
    unsafe { std::env::remove_var(LISTEN_FD_ENV) };
    let handed = handed.to_string_lossy().into_owned();
    let (fd, path) = handed.split_once(':')?;
    let fd: i32 = fd.parse().ok()?;
    if Path::new(path) != socket || fd < 0 {
        return None;
    }
    // SAFETY: fcntl F_GETFD reads a descriptor's flags; it fails on one not open.
    if unsafe { libc::fcntl(fd, libc::F_GETFD) } < 0 {
        return None;
    }
    // SAFETY: the build before this one kept `fd` open across exec for this socket; nothing
    // else in this process owns it.
    let listener = unsafe { std::os::unix::net::UnixListener::from_raw_fd(fd) };
    let bound = listener.local_addr().ok()?.as_pathname().map(Path::to_path_buf);
    if bound.as_deref() != Some(socket) {
        return None;
    }
    // SAFETY: as above.
    unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) };
    listener.set_nonblocking(true).ok()?;
    Some(listener)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "exe_handover_tests.rs"]
mod tests;
