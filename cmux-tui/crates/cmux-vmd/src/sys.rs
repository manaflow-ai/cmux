//! Host resource reads: free disk and total RAM.

use std::path::Path;

/// Bytes free to an unprivileged writer on the filesystem holding `path`, or None.
pub(crate) fn disk_free_bytes(path: &Path) -> Option<u64> {
    use std::os::unix::ffi::OsStrExt as _;
    let c = std::ffi::CString::new(path.as_os_str().as_bytes()).ok()?;
    // SAFETY: an all-zero statvfs is a valid out value for statvfs(3) to fill.
    let mut s: libc::statvfs = unsafe { std::mem::zeroed() };
    // SAFETY: `c` is a NUL-terminated path and `s` a valid out pointer for the call's length.
    if unsafe { libc::statvfs(c.as_ptr(), &raw mut s) } != 0 {
        return None;
    }
    #[allow(clippy::useless_conversion, reason = "the field types differ by target")]
    Some(u64::from(s.f_bavail).saturating_mul(u64::from(s.f_frsize)))
}

/// Total RAM in MiB from `/proc/meminfo`, or None when unreadable.
pub(crate) fn mem_total_mib() -> Option<u64> {
    let info = std::fs::read_to_string("/proc/meminfo").ok()?;
    let kb: u64 = info
        .lines()
        .find_map(|l| l.strip_prefix("MemTotal:"))?
        .trim()
        .trim_end_matches("kB")
        .trim()
        .parse()
        .ok()?;
    Some(kb / 1024)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn disk_free_reads_the_filesystem() {
        assert!(disk_free_bytes(&std::env::temp_dir()).is_some());
        assert_eq!(disk_free_bytes(Path::new("/no/such/dir/cmux-vmd")), None);
    }
}
