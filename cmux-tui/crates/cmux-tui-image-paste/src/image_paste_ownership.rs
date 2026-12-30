//! Persistent ownership survives inode reuse without claiming replacement files.

use std::ffi::CStr;
use std::fs::File;
use std::io;
use std::os::fd::AsRawFd;

#[cfg(target_vendor = "apple")]
const XATTR_NAME: &CStr = c"com.cmux.image-paste";
#[cfg(not(target_vendor = "apple"))]
const XATTR_NAME: &CStr = c"user.cmux.image-paste";

pub(crate) struct ImagePasteOwnership;

impl ImagePasteOwnership {
    pub(crate) fn mark(file: &File, token: &[u8; 16]) -> io::Result<()> {
        #[cfg(any(target_os = "linux", target_os = "android"))]
        let result = unsafe {
            libc::fsetxattr(
                file.as_raw_fd(),
                XATTR_NAME.as_ptr(),
                token.as_ptr().cast(),
                token.len(),
                libc::XATTR_CREATE,
            )
        };
        #[cfg(target_vendor = "apple")]
        let result = unsafe {
            libc::fsetxattr(
                file.as_raw_fd(),
                XATTR_NAME.as_ptr(),
                token.as_ptr().cast(),
                token.len(),
                0,
                libc::XATTR_CREATE,
            )
        };
        #[cfg(not(any(target_os = "linux", target_os = "android", target_vendor = "apple")))]
        {
            let _ = (file, token, XATTR_NAME);
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "persistent image ownership is unavailable on this platform",
            ));
        }
        #[cfg(any(target_os = "linux", target_os = "android", target_vendor = "apple"))]
        if result == 0 { file.sync_all() } else { Err(io::Error::last_os_error()) }
    }

    pub(crate) fn matches(file: &File, expected: &[u8; 16]) -> bool {
        let mut token = [0u8; 16];
        #[cfg(any(target_os = "linux", target_os = "android"))]
        let size = unsafe {
            libc::fgetxattr(
                file.as_raw_fd(),
                XATTR_NAME.as_ptr(),
                token.as_mut_ptr().cast(),
                token.len(),
            )
        };
        #[cfg(target_vendor = "apple")]
        let size = unsafe {
            libc::fgetxattr(
                file.as_raw_fd(),
                XATTR_NAME.as_ptr(),
                token.as_mut_ptr().cast(),
                token.len(),
                0,
                0,
            )
        };
        #[cfg(not(any(target_os = "linux", target_os = "android", target_vendor = "apple")))]
        let size = {
            let _ = (file, XATTR_NAME);
            -1
        };
        size == 16 && token == *expected
    }
}
