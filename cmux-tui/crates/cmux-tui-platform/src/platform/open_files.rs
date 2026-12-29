//! The files one process holds open: how the daemon learns the session of an
//! agent CLI that reports no hooks, from the session file it keeps open
//! (agy's `presence/<conversation>.lock`, `relaunch_store::hookless_agents`).
//!
//! One process, never an enumeration of processes. macOS lists the process's
//! descriptors (`PROC_PIDLISTFDS`) and asks the path of each file one
//! (`PROC_PIDFDVNODEPATHINFO`); Linux reads the links in `/proc/<pid>/fd`.
//! Both answer only for the same user's processes.

use std::path::PathBuf;

/// The paths of the regular files and folders process `pid` holds open.
/// `None` when the process is gone, belongs to another user, or the platform
/// refuses. A descriptor closed while it is read is left out.
#[cfg(target_os = "macos")]
pub fn open_file_paths(pid: u32) -> Option<Vec<PathBuf>> {
    use std::os::unix::ffi::OsStrExt as _;

    let pid = libc::c_int::try_from(pid).ok()?;
    let size = libc::c_int::try_from(size_of::<VnodeFdInfoWithPath>()).ok()?;
    let mut paths = Vec::new();
    for fd in vnode_fds(pid)? {
        let mut info = std::mem::MaybeUninit::<VnodeFdInfoWithPath>::zeroed();
        // SAFETY: proc_pidfdinfo writes at most `size` bytes into `info` and
        // returns the initialized byte count.
        let written = unsafe {
            libc::proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEPATHINFO, info.as_mut_ptr().cast(), size)
        };
        if written != size {
            continue;
        }
        // SAFETY: proc_pidfdinfo initialized the full structure (zeroed
        // before), and vip_path is a MAXPATHLEN buffer of plain bytes.
        let info = unsafe { info.assume_init() };
        let path = std::ptr::from_ref(&info.pvip.vip_path).cast::<u8>();
        // SAFETY: the cast covers the complete fixed-size vip_path buffer.
        let bytes = unsafe { std::slice::from_raw_parts(path, size_of_val(&info.pvip.vip_path)) };
        let Ok(path) = std::ffi::CStr::from_bytes_until_nul(bytes) else { continue };
        if !path.is_empty() {
            paths.push(PathBuf::from(std::ffi::OsStr::from_bytes(path.to_bytes())));
        }
    }
    Some(paths)
}

#[cfg(target_os = "linux")]
pub fn open_file_paths(pid: u32) -> Option<Vec<PathBuf>> {
    let entries = std::fs::read_dir(format!("/proc/{pid}/fd")).ok()?;
    Some(
        entries
            .flatten()
            .filter_map(|entry| std::fs::read_link(entry.path()).ok())
            .filter(|path| path.is_absolute())
            .collect(),
    )
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
pub fn open_file_paths(_pid: u32) -> Option<Vec<PathBuf>> {
    None
}

/// `struct proc_fileinfo` of `<sys/proc_info.h>`.
#[cfg(target_os = "macos")]
#[repr(C)]
struct ProcFileInfo {
    fi_openflags: u32,
    fi_status: u32,
    fi_offset: i64,
    fi_type: i32,
    fi_guardflags: u32,
}

/// `struct vnode_fdinfowithpath` of `<sys/proc_info.h>`.
#[cfg(target_os = "macos")]
#[repr(C)]
struct VnodeFdInfoWithPath {
    pfi: ProcFileInfo,
    pvip: libc::vnode_info_path,
}

#[cfg(target_os = "macos")]
const PROC_PIDFDVNODEPATHINFO: libc::c_int = 2;

/// The descriptors of `pid` that name a file or folder (`PROX_FDTYPE_VNODE`).
/// Grows the buffer until it is not full.
#[cfg(target_os = "macos")]
fn vnode_fds(pid: libc::c_int) -> Option<Vec<i32>> {
    const PROX_FDTYPE_VNODE: u32 = 1;
    // SAFETY: a size query (null buffer).
    let bytes =
        unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, std::ptr::null_mut(), 0) };
    if bytes <= 0 {
        return None;
    }
    let size = size_of::<libc::proc_fdinfo>();
    let mut count = usize::try_from(bytes).ok()?.checked_div(size)?.saturating_add(16);
    for _ in 0..4 {
        let mut fds = vec![libc::proc_fdinfo { proc_fd: 0, proc_fdtype: 0 }; count];
        let room = libc::c_int::try_from(fds.len().checked_mul(size)?).ok()?;
        // SAFETY: the buffer is writable for `room` bytes, which is passed.
        let filled = unsafe {
            libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, fds.as_mut_ptr().cast(), room)
        };
        if filled <= 0 {
            return None;
        }
        if filled < room {
            fds.truncate(usize::try_from(filled).ok()?.checked_div(size)?);
            return Some(
                fds.into_iter()
                    .filter(|fd| fd.proc_fdtype == PROX_FDTYPE_VNODE)
                    .map(|fd| fd.proc_fd)
                    .collect(),
            );
        }
        count = count.saturating_mul(2);
    }
    None
}
