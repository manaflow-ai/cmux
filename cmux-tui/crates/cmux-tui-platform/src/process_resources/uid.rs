//! The user a process runs as (OSC 7577 owner checks, docs/program-resume.md).

/// The real user id process `pid` runs as; `None` when it is gone or on a
/// platform where this reads no process.
pub fn process_uid(pid: u32) -> Option<u32> {
    #[cfg(target_os = "linux")]
    {
        use std::os::unix::fs::MetadataExt as _;
        std::fs::metadata(format!("/proc/{pid}")).ok().map(|meta| meta.uid())
    }
    #[cfg(target_os = "macos")]
    {
        let pid = libc::c_int::try_from(pid).ok()?;
        // SAFETY: proc_bsdinfo is plain old data; all-zero is valid.
        let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
        let size = libc::c_int::try_from(size_of::<libc::proc_bsdinfo>()).ok()?;
        // SAFETY: `info` is a writable buffer of `size` bytes for this flavor.
        let written = unsafe {
            libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, (&raw mut info).cast(), size)
        };
        (written == size).then_some(info.pbi_ruid)
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        None::<u32>.filter(|_| pid != 0)
    }
}
