//! This user's TCP LISTEN sockets and the processes that hold them, read
//! with libproc (`proc_listpids` for the uid, `PROC_PIDLISTFDS`,
//! `PROC_PIDFDSOCKETINFO`) without spawning a process: what `lsof -nP
//! -iTCP -sTCP:LISTEN` shows an unprivileged user. Shared by the browser
//! host's egress service check and the daemon's `machine-listening-tcp`.
//!
//! Any libproc error other than an exited process (`ESRCH`, `EBADF`) makes
//! the sweep unreadable (`None`); callers decide what that means.
//!
//! The `socket_fdinfo` offsets are `offsetof` values from the SDK header
//! `sys/proc_info.h`, measured equal on macOS 26.5 and 27.0.1; a reply of
//! another size is unreadable.

use crate::{INP_IPV4, INP_IPV6, Listener, local_addr, u32_at};

const SFI_SIZE: usize = 792;
const SFI_KIND: usize = 256;
const SFI_LPORT: usize = 268;
const SFI_VFLAG: usize = 288;
const SFI_LADDR: usize = 312;
const SFI_LADDR_END: usize = 328;
const SFI_LPORT_LO: usize = 269;
const SFI_STATE: usize = 344;

/// A LISTEN socket of this user and one process descriptor that holds it.
#[derive(Clone, Debug, PartialEq)]
pub struct OwnListener {
    pub listener: Listener,
    pub pid: i32,
    pub fd: i32,
}

/// This user's TCP LISTEN sockets with the process and descriptor that
/// hold each (a socket shared by several processes appears once per
/// holder); `None` when the sweep cannot be read.
pub fn own_listeners(uid: u32) -> Option<Vec<OwnListener>> {
    let mut out = Vec::new();
    for pid in pids_of(uid)? {
        for fd in socket_fds(pid)? {
            if let Some(mut listener) = listening(pid, fd)? {
                listener.uid = uid;
                out.push(OwnListener { listener, pid, fd });
            }
        }
    }
    Some(out)
}

/// The short command name of `pid` (`proc_name`), or `None` when it exited
/// or cannot be read.
pub fn process_name(pid: i32) -> Option<String> {
    let mut buffer = [0u8; 256];
    // SAFETY: the buffer is writable for its length, which is passed.
    let filled = unsafe { libc::proc_name(pid, buffer.as_mut_ptr().cast(), buffer.len() as u32) };
    if filled <= 0 {
        return None;
    }
    let name = String::from_utf8_lossy(buffer.get(..filled as usize)?).into_owned();
    (!name.is_empty()).then_some(name)
}

/// Clears errno before a libproc call, so that `gone` reads that call's.
fn clear_errno() {
    // SAFETY: __error returns this thread's errno location.
    unsafe { *libc::__error() = 0 };
}

/// After a libproc call returned nothing: an exited process, a closed
/// descriptor, no error at all, or one of `also`; skipped, not an error.
fn gone(also: &[i32]) -> bool {
    match std::io::Error::last_os_error().raw_os_error() {
        Some(0 | libc::ESRCH | libc::EBADF) | None => true,
        Some(code) => also.contains(&code),
    }
}

/// The pids of `uid`'s processes; grows the buffer until it is not full.
fn pids_of(uid: u32) -> Option<Vec<i32>> {
    const PROC_UID_ONLY: u32 = 4;
    // SAFETY: a size query (null buffer).
    let bytes = unsafe { libc::proc_listpids(PROC_UID_ONLY, uid, std::ptr::null_mut(), 0) };
    if bytes <= 0 {
        return None;
    }
    let mut room = bytes as usize / 4 + 64;
    for _ in 0..4 {
        let mut pids = vec![0i32; room];
        let size = (pids.len() * 4) as libc::c_int;
        // SAFETY: the buffer is writable for `size` bytes, which is passed.
        let filled =
            unsafe { libc::proc_listpids(PROC_UID_ONLY, uid, pids.as_mut_ptr().cast(), size) };
        if filled <= 0 {
            return None;
        }
        if filled < size {
            pids.truncate(filled as usize / 4);
            pids.retain(|pid| *pid > 0);
            return Some(pids);
        }
        room *= 2;
    }
    None
}

/// The socket descriptors of `pid` (empty when it exited); `None` on any
/// other error. Grows the buffer until it is not full.
fn socket_fds(pid: i32) -> Option<Vec<i32>> {
    const PROX_FDTYPE_SOCKET: u32 = 2;
    clear_errno();
    // SAFETY: a size query (null buffer).
    let bytes =
        unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, std::ptr::null_mut(), 0) };
    if bytes <= 0 {
        return gone(&[]).then(Vec::new);
    }
    let size = size_of::<libc::proc_fdinfo>();
    let mut count = bytes as usize / size + 16;
    for _ in 0..4 {
        let mut fds = vec![libc::proc_fdinfo { proc_fd: 0, proc_fdtype: 0 }; count];
        let room = (fds.len() * size) as libc::c_int;
        clear_errno();
        // SAFETY: the buffer is writable for `room` bytes, which is passed.
        let filled = unsafe {
            libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, fds.as_mut_ptr().cast(), room)
        };
        if filled <= 0 {
            return gone(&[]).then(Vec::new);
        }
        if filled < room {
            fds.truncate(filled as usize / size);
            return Some(
                fds.into_iter()
                    .filter(|fd| fd.proc_fdtype == PROX_FDTYPE_SOCKET)
                    .map(|fd| fd.proc_fd)
                    .collect(),
            );
        }
        count *= 2;
    }
    None
}

/// Socket `fd` of `pid` as a TCP LISTEN socket (`Some(None)`: another kind
/// of socket, or closed meanwhile); `None` on any other error.
fn listening(pid: i32, fd: i32) -> Option<Option<Listener>> {
    const PROC_PIDFDSOCKETINFO: libc::c_int = 3;
    const SOCKINFO_TCP: u32 = 2;
    const TSI_S_LISTEN: u32 = 1;
    let mut info = vec![0u8; SFI_SIZE];
    clear_errno();
    // SAFETY: the buffer is writable for SFI_SIZE bytes, which is passed.
    let filled = unsafe {
        libc::proc_pidfdinfo(
            pid,
            fd,
            PROC_PIDFDSOCKETINFO,
            info.as_mut_ptr().cast(),
            SFI_SIZE as libc::c_int,
        )
    };
    if filled <= 0 {
        // ENOTSOCK: the descriptor was reopened as another kind meanwhile.
        return gone(&[libc::ENOTSOCK]).then_some(None);
    }
    if filled as usize != SFI_SIZE {
        return None;
    }
    if u32_at(&info, SFI_KIND) != Some(SOCKINFO_TCP)
        || u32_at(&info, SFI_STATE) != Some(TSI_S_LISTEN)
    {
        return Some(None);
    }
    // The reply is SFI_SIZE bytes (checked above), so these reads are in
    // range; a short one would read as unreadable, not panic.
    let vflag = *info.get(SFI_VFLAG)?;
    let Some(addr) = local_addr(vflag, info.get(SFI_LADDR..SFI_LADDR_END)?) else {
        return Some(None);
    };
    let port = u16::from_be_bytes([*info.get(SFI_LPORT)?, *info.get(SFI_LPORT_LO)?]);
    Some(Some(Listener {
        addr,
        port,
        uid: 0,
        // A dual-stack socket carries both vflags.
        v4_too: addr.is_unspecified() && vflag & INP_IPV6 != 0 && vflag & INP_IPV4 != 0,
    }))
}
