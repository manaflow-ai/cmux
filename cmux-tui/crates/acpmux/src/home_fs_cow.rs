//! Copy-on-write cloning for [`super::copy`]: instant O(1) clones sharing physical extents on a new
//! inode (`nlink == 1`) on macOS APFS (`fclonefileat`) and Linux XFS/Btrfs/bcachefs (`FICLONE`),
//! falling back cleanly to atomic byte copying across filesystems or on non-reflink volumes.

use std::fs::File;
use std::io::{self, Read as _, Write as _};
use std::path::Path;

/// Copies `from` to `to` atomically with `from`'s permissions, using a copy-on-write clone when
/// the filesystem supports it and falling back to streaming byte copy otherwise.
pub(super) fn copy(from: &Path, to: &Path) -> io::Result<u64> {
    let mut source = super::OpenOptions::new().read(true).mode(0o600).open(from)?;
    let meta = source.metadata()?;
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    let is_regular = meta.is_file();
    let permissions = meta.permissions();
    #[cfg(unix)]
    let mode = {
        use std::os::unix::fs::PermissionsExt as _;
        permissions.mode() & super::PERMISSION_BITS
    };
    #[cfg(not(unix))]
    let mode = 0o600;

    #[cfg(target_os = "macos")]
    if is_regular && let Some(len) = try_clone_macos(&source, to, mode)? {
        return Ok(len);
    }

    super::replace_with(to, mode, |target, tmp| {
        #[cfg(target_os = "linux")]
        if is_regular && try_reflink_linux(&source, target) {
            #[cfg(test)]
            crate::config::seams::mid_write(tmp)?;
            let _ = tmp;
            return Ok(target.metadata()?.len());
        }
        // The first block, then the rest: a test fails the copy in between.
        let mut block = vec![0; 64 << 10];
        let first = source.read(&mut block)?;
        block.truncate(first);
        target.write_all(&block)?;
        #[cfg(test)]
        crate::config::seams::mid_write(tmp)?;
        let _ = tmp;
        let rest = io::copy(&mut source, target)?;
        #[cfg(not(unix))]
        target.set_permissions(permissions)?;
        Ok((first as u64).saturating_add(rest))
    })
}

/// Reflinks `source` into the already-created empty `target` via Linux `FICLONE` ioctl.
/// Returns `false` when the volume or cross-device pair does not support reflinks.
#[cfg(target_os = "linux")]
fn try_reflink_linux(source: &File, target: &File) -> bool {
    use std::os::fd::AsRawFd as _;
    // `_IOW(0x94, 9, int)` from `<linux/fs.h>`.
    const FICLONE: libc::c_ulong = 0x4004_9409;
    // SAFETY: both descriptors are valid open files; `FICLONE` takes `src_fd` by value as `c_int`.
    unsafe { libc::ioctl(target.as_raw_fd(), FICLONE as _, source.as_raw_fd()) == 0 }
}

/// Clones `source` into a temporary sibling via macOS `fclonefileat` (through the held home's
/// directory descriptor) and atomically renames it over `to`. Returns `Ok(None)` when the volume
/// does not support APFS clones (e.g. cross-volume `EXDEV` or non-APFS `ENOTSUP`).
#[cfg(target_os = "macos")]
fn try_clone_macos(source: &File, to: &Path, mode: u32) -> io::Result<Option<u64>> {
    use std::os::fd::AsRawFd as _;
    let tmp = super::aside(to)?;
    let done: io::Result<Option<u64>> = {
        let _turn = crate::dead_temps::hold(&tmp);
        let _ = super::remove_file(&tmp);
        let dst = super::unix::at(&tmp, None)?;
        // SAFETY: `source` and `dst.dirfd()` are valid descriptors and `dst.name` is NUL-terminated.
        let rc =
            unsafe { libc::fclonefileat(source.as_raw_fd(), dst.dirfd(), dst.name.as_ptr(), 0) };
        if rc != 0 {
            let _ = super::remove_file(&tmp);
            return Ok(None);
        }
        let cloned = (|| {
            super::unix::set_mode(&tmp, mode)?;
            #[cfg(test)]
            crate::config::seams::mid_write(&tmp)?;
            let len = super::unix::symlink_metadata(&tmp)?.len();
            super::rename(&tmp, to)?;
            Ok(Some(len))
        })();
        if cloned.is_err() {
            let _ = super::remove_file(&tmp);
        }
        cloned
    };
    if let (Some(dir), Some(name)) = (to.parent(), to.file_name()) {
        crate::dead_temps::remove(dir, &format!(".{}.tmp-", name.to_string_lossy()));
    }
    done
}
