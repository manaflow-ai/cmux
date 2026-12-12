//! Open-file checks on macOS read in this process through libproc
//! (`proc_listallpids`, `proc_pidinfo`, `proc_pidfdinfo`), not a forked
//! `lsof`. The care pass asks once per folder it is about to remove; a forked
//! lsof there walked every process of the machine from a fresh process each
//! time, which on a host with thousands of processes was a steady stream of
//! multi-second lsof children of the acpmux daemon. The answer is the one lsof
//! gave: every process this user may read, its working folder and every vnode
//! it has open, by real path; a process that cannot be read is skipped (lsof
//! -w did the same).

use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// `PROC_PIDFDVNODEPATHINFO` from `<sys/proc_info.h>` (absent from libc).
const PROC_PIDFDVNODEPATHINFO: libc::c_int = 2;

/// `struct proc_fileinfo` from `<sys/proc_info.h>`.
#[repr(C)]
struct ProcFileinfo {
    fi_openflags: u32,
    fi_status: u32,
    fi_offset: i64,
    fi_type: i32,
    fi_guardflags: u32,
}

/// `struct vnode_fdinfowithpath` from `<sys/proc_info.h>`.
#[repr(C)]
struct VnodeFdinfoWithPath {
    pfi: ProcFileinfo,
    pvip: libc::vnode_info_path,
}

fn path_of(raw: &[[libc::c_char; 32]; 32]) -> Option<PathBuf> {
    // SAFETY: a [[c_char; 32]; 32] is 1024 contiguous bytes.
    let bytes: &[u8] = unsafe { std::slice::from_raw_parts(raw.as_ptr().cast::<u8>(), 32 * 32) };
    let end = bytes.iter().position(|b| *b == 0).unwrap_or(bytes.len());
    (end > 0).then(|| PathBuf::from(OsStr::from_bytes(&bytes[..end])))
}

/// Every pid on the machine.
fn all_pids() -> Result<Vec<libc::pid_t>, String> {
    let mut capacity = 4096usize;
    loop {
        let mut pids: Vec<libc::pid_t> = vec![0; capacity];
        let bytes = (capacity * std::mem::size_of::<libc::pid_t>()) as libc::c_int;
        // SAFETY: the buffer holds `bytes` bytes.
        let count = unsafe { libc::proc_listallpids(pids.as_mut_ptr().cast(), bytes) };
        if count < 0 {
            return Err(format!("proc_listallpids: {}", std::io::Error::last_os_error()));
        }
        let count = count as usize;
        if count < capacity {
            pids.truncate(count);
            pids.retain(|pid| *pid > 0);
            return Ok(pids);
        }
        capacity *= 2;
    }
}

fn cwd_of(pid: libc::pid_t) -> Option<PathBuf> {
    // SAFETY: proc_vnodepathinfo is plain data; zeroed is a valid value.
    let mut info: libc::proc_vnodepathinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of::<libc::proc_vnodepathinfo>() as libc::c_int;
    // SAFETY: `info` holds `size` bytes.
    let got = unsafe {
        libc::proc_pidinfo(pid, libc::PROC_PIDVNODEPATHINFO, 0, (&raw mut info).cast(), size)
    };
    (got == size).then(|| path_of(&info.pvi_cdir.vip_path)).flatten()
}

/// The paths of the vnodes `pid` has open.
fn vnode_paths(pid: libc::pid_t, mut visit: impl FnMut(PathBuf) -> bool) -> bool {
    // SAFETY: a null buffer asks for the size.
    let need =
        unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, std::ptr::null_mut(), 0) };
    if need <= 0 {
        return false;
    }
    let entry = std::mem::size_of::<libc::proc_fdinfo>();
    // Room for fds opened between the two calls.
    let slots = need as usize / entry + 32;
    // SAFETY: proc_fdinfo is plain data; zeroed is a valid value.
    let mut fds: Vec<libc::proc_fdinfo> = vec![unsafe { std::mem::zeroed() }; slots];
    // SAFETY: the buffer holds `slots * entry` bytes.
    let got = unsafe {
        libc::proc_pidinfo(
            pid,
            libc::PROC_PIDLISTFDS,
            0,
            fds.as_mut_ptr().cast(),
            (slots * entry) as libc::c_int,
        )
    };
    if got <= 0 {
        return false;
    }
    fds.truncate(got as usize / entry);
    let size = std::mem::size_of::<VnodeFdinfoWithPath>() as libc::c_int;
    for fd in fds.iter().filter(|fd| fd.proc_fdtype == libc::PROX_FDTYPE_VNODE as u32) {
        // SAFETY: plain data; zeroed is a valid value.
        let mut info: VnodeFdinfoWithPath = unsafe { std::mem::zeroed() };
        // SAFETY: `info` holds `size` bytes.
        let read = unsafe {
            libc::proc_pidfdinfo(
                pid,
                fd.proc_fd,
                PROC_PIDFDVNODEPATHINFO,
                (&raw mut info).cast(),
                size,
            )
        };
        if read == size
            && let Some(path) = path_of(&info.pvip.vip_path)
            && visit(path)
        {
            return true;
        }
    }
    false
}

/// Calls `visit` with each (pid, path) of every readable process but this
/// one: its working folder first, then each open vnode. Stops at the first
/// `true`. Past `limit` it is an error, so a caller keeps what it would act on.
pub(crate) fn each_open(
    limit: Duration,
    mut visit: impl FnMut(u32, PathBuf) -> bool,
) -> Result<(), String> {
    let start = Instant::now();
    let own = std::process::id() as libc::pid_t;
    for pid in all_pids()? {
        if pid == own {
            continue;
        }
        if start.elapsed() > limit {
            return Err(format!("open-file scan: timed out after {limit:?}"));
        }
        if let Some(cwd) = cwd_of(pid)
            && visit(pid as u32, cwd)
        {
            return Ok(());
        }
        if vnode_paths(pid, |path| visit(pid as u32, path)) {
            return Ok(());
        }
    }
    Ok(())
}
