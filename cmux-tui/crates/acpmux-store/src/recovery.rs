use std::path::{Path, PathBuf};

/// A full disk or quota anywhere in the error's chain.
pub fn is_out_of_space(error: &anyhow::Error) -> bool {
    error.chain().any(|cause| cause.downcast_ref::<std::io::Error>().is_some_and(io_out_of_space))
}

fn io_out_of_space(error: &std::io::Error) -> bool {
    if matches!(error.kind(), std::io::ErrorKind::StorageFull | std::io::ErrorKind::QuotaExceeded) {
        return true;
    }
    #[cfg(unix)]
    if matches!(error.raw_os_error(), Some(code) if code == libc::ENOSPC || code == libc::EDQUOT) {
        return true;
    }
    false
}

/// One disk's space, as `statvfs` reports it for the nearest folder that exists.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Space {
    pub path: PathBuf,
    pub free: u64,
    pub total: u64,
}

/// The space of the disk holding `path` (or its nearest existing parent).
pub fn space(path: &Path) -> Option<Space> {
    let mut at = path;
    loop {
        if at.exists() {
            let (free, total) = statvfs(at)?;
            return Some(Space { path: path.to_owned(), free, total });
        }
        at = at.parent()?;
    }
}

#[cfg(unix)]
fn statvfs(path: &Path) -> Option<(u64, u64)> {
    use std::os::unix::ffi::OsStrExt as _;
    let c = std::ffi::CString::new(path.as_os_str().as_bytes()).ok()?;
    let mut st: libc::statvfs = unsafe { std::mem::zeroed() };
    // SAFETY: `c` is a valid NUL-terminated path and `st` a writable statvfs.
    if unsafe { libc::statvfs(c.as_ptr(), &mut st) } != 0 {
        return None;
    }
    let block = st.f_frsize as u64;
    Some(((st.f_bavail as u64).saturating_mul(block), (st.f_blocks as u64).saturating_mul(block)))
}

#[cfg(not(unix))]
fn statvfs(_path: &Path) -> Option<(u64, u64)> {
    None
}
