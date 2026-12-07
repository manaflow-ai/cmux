//! What the holder tells outside processes about itself: who links it
//! (its daemon's pid, for the title in `title.rs`) and who sent it a
//! SIGTERM it refused (`holder-signals.log`); and who a connecting peer
//! is (its uid, for the same-user check).

use std::io;
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::sync::atomic::{AtomicI32, AtomicU32, Ordering};
use std::time::SystemTime;

use super::Holder;

impl Holder {
    /// Say in the process's own command line whether a daemon uses the
    /// holder now (`title.rs`).
    pub(crate) fn set_title(&mut self, title: crate::title::Title) {
        self.title = Some(title);
        self.tell_presence();
    }

    /// At the end of each loop turn: the title, and a refused SIGTERM.
    pub(super) fn tell_presence(&mut self) {
        let linked = self.link.as_ref().map(|link| link.peer_pid);
        let status = crate::title::Status { linked, terminals: self.terminals.len() };
        if let Some(title) = self.title.as_mut() {
            title.show(status);
        }
        log_refused_sigterm(self.token_file.as_deref(), self.terminals.len(), linked.flatten());
    }
}

/// No refused SIGTERM since the loop last looked: a pid no sender has
/// (`si_pid` is 0 for a sender in another pid namespace).
const NO_SENDER: i32 = i32::MIN;
/// The sender of the last SIGTERM the holder refused ([`NO_SENDER`]: none
/// since the loop last read it); the loop writes it to [`SIGNALS_LOG`]. Two
/// senders within one turn: the last one is logged, with the count.
static REFUSED_SIGTERM_FROM: AtomicI32 = AtomicI32::new(NO_SENDER);
static REFUSED_SIGTERMS: AtomicU32 = AtomicU32::new(0);

/// Beside the session's token file: one line per turn in which the holder
/// refused a SIGTERM, with the sender's pid and program, so a kill that
/// follows has a name. At most [`SIGNALS_LOG_MAX`] bytes.
pub const SIGNALS_LOG: &str = "holder-signals.log";
const SIGNALS_LOG_MAX: u64 = 64 * 1024;

/// Called from the SIGTERM handler for a sender other than launchd:
/// async-signal-safe (two atomic stores).
pub(super) fn refused_sigterm(sender: i32) {
    REFUSED_SIGTERM_FROM.store(sender, Ordering::Relaxed);
    REFUSED_SIGTERMS.fetch_add(1, Ordering::Relaxed);
}

/// Write who sent the SIGTERM the holder just refused to [`SIGNALS_LOG`]
/// beside its token file, once per loop turn. Best effort.
fn log_refused_sigterm(token_file: Option<&Path>, n: usize, linked: Option<i32>) {
    let sender = REFUSED_SIGTERM_FROM.swap(NO_SENDER, Ordering::Relaxed);
    let count = REFUSED_SIGTERMS.swap(0, Ordering::Relaxed);
    if sender == NO_SENDER {
        return;
    }
    let Some(dir) = token_file.and_then(Path::parent) else { return };
    let log = dir.join(SIGNALS_LOG);
    if std::fs::metadata(&log).is_ok_and(|meta| meta.len() >= SIGNALS_LOG_MAX) {
        return;
    }
    let wall = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).unwrap_or_default();
    let line = format!(
        "{} refused SIGTERM from pid {sender} ({}){}; {n} open terminal{}; linked cmux pid {}\n",
        wall.as_secs(),
        program_of(sender).unwrap_or_else(|| "?".to_owned()),
        if count > 1 { format!(", {count} this turn") } else { String::new() },
        if n == 1 { "" } else { "s" },
        linked.map_or_else(|| "none".to_owned(), |pid| pid.to_string()),
    );
    let _ = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log)
        .and_then(|mut file| io::Write::write_all(&mut file, line.as_bytes()));
}

/// The executable of process `pid`, for the signals log.
#[cfg(target_vendor = "apple")]
fn program_of(pid: i32) -> Option<String> {
    let mut buffer = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    // SAFETY: the buffer is PROC_PIDPATHINFO_MAXSIZE bytes.
    let len = unsafe { libc::proc_pidpath(pid, buffer.as_mut_ptr().cast(), buffer.len() as u32) };
    buffer.truncate(usize::try_from(len).ok().filter(|len| *len > 0)?);
    Some(String::from_utf8_lossy(&buffer).into_owned())
}

#[cfg(target_os = "linux")]
fn program_of(pid: i32) -> Option<String> {
    std::fs::read_link(format!("/proc/{pid}/exe")).ok().map(|path| path.display().to_string())
}

#[cfg(not(any(target_vendor = "apple", target_os = "linux")))]
fn program_of(_pid: i32) -> Option<String> {
    None
}

/// The pid of the process at the other end of a Unix socket.
#[cfg(target_vendor = "apple")]
pub(super) fn peer_pid(fd: RawFd) -> Option<i32> {
    let mut pid: libc::pid_t = 0;
    let mut len = size_of::<libc::pid_t>() as libc::socklen_t;
    // SAFETY: LOCAL_PEERPID fills one pid_t.
    let ok = unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_LOCAL,
            libc::LOCAL_PEERPID,
            (&mut pid as *mut libc::pid_t).cast(),
            &mut len,
        )
    } == 0;
    (ok && pid > 0).then_some(pid)
}

#[cfg(target_os = "linux")]
pub(super) fn peer_pid(fd: RawFd) -> Option<i32> {
    // SAFETY: zeroed ucred is a valid out-buffer.
    let mut cred: libc::ucred = unsafe { std::mem::zeroed() };
    let mut len = size_of::<libc::ucred>() as libc::socklen_t;
    // SAFETY: SO_PEERCRED fills one ucred.
    let ok = unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_PEERCRED,
            (&mut cred as *mut libc::ucred).cast(),
            &mut len,
        )
    } == 0;
    (ok && cred.pid > 0).then_some(cred.pid)
}

#[cfg(not(any(target_vendor = "apple", target_os = "linux")))]
pub(super) fn peer_pid(_fd: RawFd) -> Option<i32> {
    None
}

/// The peer runs as this process's user (the threat model: other users only).
pub(super) fn same_user(stream: &UnixStream) -> bool {
    peer_uid(stream.as_raw_fd()).is_some_and(|uid| {
        // SAFETY: getuid has no failure mode.
        uid == unsafe { libc::getuid() }
    })
}

#[cfg(any(target_os = "macos", target_os = "freebsd"))]
fn peer_uid(fd: RawFd) -> Option<libc::uid_t> {
    let (mut uid, mut gid) = (0, 0);
    // SAFETY: out-pointers to live locals.
    (unsafe { libc::getpeereid(fd, &mut uid, &mut gid) } == 0).then_some(uid)
}

#[cfg(target_os = "linux")]
fn peer_uid(fd: RawFd) -> Option<libc::uid_t> {
    // SAFETY: zeroed ucred is a valid out-buffer.
    let mut cred: libc::ucred = unsafe { std::mem::zeroed() };
    let mut len = size_of::<libc::ucred>() as libc::socklen_t;
    // SAFETY: SO_PEERCRED fills one ucred.
    let ok = unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_PEERCRED,
            (&mut cred as *mut libc::ucred).cast(),
            &mut len,
        )
    } == 0;
    ok.then_some(cred.uid)
}
