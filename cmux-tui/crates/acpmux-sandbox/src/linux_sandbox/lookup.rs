//! Filesystem lookup verification shared by the resolver and bubblewrap paths.
//!
//! Only filesystems whose case-sensitive lookup semantics can be verified are
//! accepted. Overlayfs and ZFS are deliberately refused because their lookup
//! behavior comes from backing layers or dataset properties outside this fd.
#![allow(dead_code)]

use libc::{self, c_long, c_void};
use std::io;
use std::os::fd::{AsRawFd, BorrowedFd, FromRawFd, OwnedFd};

const EXT_MAGIC: u64 = 0xef53;
const TMPFS_MAGIC: u64 = 0x0102_1994;
const F2FS_MAGIC: u64 = 0xf2f5_2010;
const BTRFS_MAGIC: u64 = 0x9123_683e;
const XFS_MAGIC: u64 = 0x5846_5342;
const OVERLAY_MAGIC: u64 = 0x794c_7630;
const ZFS_MAGIC: u64 = 0x2fc1_2fc1;
const BCACHEFS_MAGIC: u64 = 0xca45_1a4e;
const FS_CASEFOLD_FL: c_long = 0x4000_0000;

const XFS_IOC_FSGEOMETRY_V1: u32 = 0x8070_5864;
const XFS_FSOP_GEOM_FLAGS_DIRV2CI: u32 = 0x1000;

#[repr(C)]
#[derive(Default)]
struct XfsFsopGeomV1 {
    blocksize: u32,
    rtextsize: u32,
    agblocks: u32,
    agcount: u32,
    logblocks: u32,
    sectsize: u32,
    inodesize: u32,
    imaxpct: u32,
    datablocks: u64,
    rtblocks: u64,
    rtextents: u64,
    logstart: u64,
    uuid: [u8; 16],
    sunit: u32,
    swidth: u32,
    version: i32,
    flags: u32,
    logsectsize: u32,
    rtsectsize: u32,
    dirblocksize: u32,
    logsunit: u32,
}

const _: () = assert!(size_of::<XfsFsopGeomV1>() == 112);
const _: () = assert!(std::mem::offset_of!(XfsFsopGeomV1, flags) == 0x5c);

fn errno() -> i32 {
    io::Error::last_os_error().raw_os_error().unwrap_or(libc::EACCES)
}

/// Classify one directory's filesystem from its magic, inode flags, and XFS
/// geometry result. Errors include the magic so refusal diagnostics identify
/// the unverified filesystem. `flags` and `xfs_geometry` use errno values.
pub fn classify(
    magic: u64,
    flags: Result<c_long, i32>,
    xfs_geometry: Result<u32, i32>,
) -> Result<(), String> {
    match magic {
        EXT_MAGIC | TMPFS_MAGIC | F2FS_MAGIC | BCACHEFS_MAGIC => match flags {
            Ok(bits) if bits & FS_CASEFOLD_FL == 0 => Ok(()),
            _ => Err(format!("casefold or unverified directory flags on filesystem {magic:#x}")),
        },
        BTRFS_MAGIC => Ok(()),
        XFS_MAGIC => match xfs_geometry {
            Ok(bits) if bits & XFS_FSOP_GEOM_FLAGS_DIRV2CI == 0 => Ok(()),
            Ok(_) => Err(format!("case-insensitive XFS geometry on filesystem {magic:#x}")),
            Err(_) => Err(format!("unverified XFS geometry on filesystem {magic:#x}")),
        },
        OVERLAY_MAGIC => Err(format!(
            "overlay layer lookup semantics are unverifiable for filesystem {magic:#x}"
        )),
        ZFS_MAGIC => {
            Err(format!("ZFS dataset lookup semantics are unverifiable for filesystem {magic:#x}"))
        }
        _ => Err(format!("unsupported filesystem magic {magic:#x}")),
    }
}

/// Linux `statfs::f_type` integer types across glibc (`i64`/`i32`) and musl (`u64`/`u32`).
pub(crate) trait FsType {
    fn into_fs_magic(self) -> u64;
}

impl FsType for i64 {
    #[inline]
    fn into_fs_magic(self) -> u64 {
        self.cast_unsigned()
    }
}

impl FsType for u64 {
    #[inline]
    fn into_fs_magic(self) -> u64 {
        self
    }
}

impl FsType for i32 {
    #[inline]
    fn into_fs_magic(self) -> u64 {
        u64::from(self.cast_unsigned())
    }
}

impl FsType for u32 {
    #[inline]
    fn into_fs_magic(self) -> u64 {
        u64::from(self)
    }
}

/// Convert a Linux `statfs::f_type` field into a `u64` magic number across
/// signed glibc and unsigned musl 32/64-bit ABIs without lossy casts.
#[inline]
pub(crate) fn fs_magic(f_type: impl FsType) -> u64 {
    f_type.into_fs_magic()
}

/// Verify the filesystem mounted at a held directory fd using an already-read
/// `fstatfs` magic value, avoiding a duplicate `fstatfs(2)` syscall in the
/// supervisor's component-walk loop and skipping `openat(".")` + `ioctl` on
/// filesystems whose lookup semantics depend only on `magic`.
pub(crate) fn verify_dir_with_magic(fd: BorrowedFd<'_>, magic: u64) -> Result<(), String> {
    match magic {
        BTRFS_MAGIC => return Ok(()),
        OVERLAY_MAGIC | ZFS_MAGIC => return classify(magic, Err(libc::ENOTTY), Err(libc::ENOTTY)),
        EXT_MAGIC | TMPFS_MAGIC | F2FS_MAGIC | BCACHEFS_MAGIC | XFS_MAGIC => {}
        _ => return classify(magic, Err(libc::ENOTTY), Err(libc::ENOTTY)),
    }
    // O_PATH is enough for fstatfs, but inode and XFS ioctls need a readable
    // directory description. Reopen the same held object without following a
    // mutable child name.
    let readable = unsafe {
        libc::openat(
            fd.as_raw_fd(),
            c".".as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC | libc::O_NONBLOCK,
        )
    };
    if readable < 0 {
        return Err(format!("cannot reopen directory for lookup verification: errno {}", errno()));
    }
    let readable = unsafe { OwnedFd::from_raw_fd(readable) };
    let readable_fd = readable.as_raw_fd();
    if magic == XFS_MAGIC {
        let mut geom = XfsFsopGeomV1::default();
        let geometry = if unsafe {
            libc::ioctl(
                readable_fd,
                XFS_IOC_FSGEOMETRY_V1 as _,
                (&mut geom as *mut XfsFsopGeomV1).cast::<c_void>(),
            )
        } < 0
        {
            Err(errno())
        } else {
            Ok(geom.flags)
        };
        return classify(magic, Err(libc::ENOTTY), geometry);
    }
    let mut bits: c_long = 0;
    let flags = if unsafe { libc::ioctl(readable_fd, libc::FS_IOC_GETFLAGS as _, &mut bits) } < 0 {
        Err(errno())
    } else {
        Ok(bits)
    };
    classify(magic, flags, Err(libc::ENOTTY))
}

pub fn verify_dir(fd: BorrowedFd<'_>) -> Result<(), String> {
    let mut fs: libc::statfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstatfs(fd.as_raw_fd(), &mut fs) } < 0 {
        return Err(format!("fstatfs failed for directory: errno {}", errno()));
    }
    verify_dir_with_magic(fd, fs_magic(fs.f_type))
}

/// The classifier tests use finite tables; the real checks cover tmpfs and
/// ext4 when available on the runner and report unsupported runner mounts.
#[cfg(test)]
#[path = "lookup_tests.rs"]
mod tests;
