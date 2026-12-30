//! A private namespace below a trusted temporary-directory ancestry.

use std::ffi::CStr;
use std::fs::{self, File};
use std::io;
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

/// `cmux-image-` (11 bytes) + 32 lowercase hex digits.
const IMAGE_DIR_NAME_LEN: usize = 43;

pub(crate) struct ImagePasteStorage {
    root: PathBuf,
    directory: File,
    uid: u32,
}

impl ImagePasteStorage {
    pub(crate) fn open() -> io::Result<Self> {
        Self::at(&std::env::temp_dir())
    }

    pub(crate) fn at(temporary: &Path) -> io::Result<Self> {
        let temporary = temporary.canonicalize()?;
        // SAFETY: geteuid(2) has no preconditions and never fails.
        let uid = unsafe { libc::geteuid() };
        // A non-sticky writable ancestor would allow another user to redirect
        // a later path lookup even while the final directory fd remains pinned.
        // lstat (symlink_metadata) checks each component without following
        // symlinks and without opening/closing a descriptor per ancestor.
        for ancestor in temporary.ancestors() {
            let metadata = fs::symlink_metadata(ancestor)?;
            if !metadata.is_dir()
                || (metadata.uid() != uid && metadata.uid() != 0)
                || (metadata.mode() & 0o022 != 0 && metadata.mode() & 0o1000 == 0)
            {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "unsafe image temporary directory",
                ));
            }
        }
        let root = temporary.join(format!("cmux-image-paste-{uid}"));
        // Fast path: the per-UID root already exists; avoid a failing mkdir(EEXIST).
        let directory = match Self::open_directory(&root) {
            Ok(directory) => directory,
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                match fs::DirBuilder::new().mode(0o700).create(&root) {
                    Ok(()) => (),
                    Err(err) if err.kind() == io::ErrorKind::AlreadyExists => (),
                    Err(err) => return Err(err),
                }
                Self::open_directory(&root)?
            }
            Err(error) => return Err(error),
        };
        let _ = Self::require_private(&directory, uid)?;
        Ok(Self { root, directory, uid })
    }

    pub(crate) fn root(&self) -> &Path {
        &self.root
    }

    pub(crate) fn entries(&self) -> io::Result<fs::ReadDir> {
        fs::read_dir(self.root())
    }

    /// Creates a private `cmux-image-<32hex>` subdirectory and returns its
    /// path, pinned directory handle, and `(dev, ino)` from the privacy check.
    pub(crate) fn create_directory(&self, name: &str) -> io::Result<(PathBuf, File, u64, u64)> {
        if !name.strip_prefix("cmux-image-").is_some_and(|suffix| {
            suffix.len() == 32 && suffix.bytes().all(|b| b.is_ascii_hexdigit())
        }) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid image directory name",
            ));
        }
        let mut c_buf = [0u8; IMAGE_DIR_NAME_LEN + 1];
        if let Some(dst) = c_buf.get_mut(..name.len()) {
            dst.copy_from_slice(name.as_bytes());
        } else {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid image directory name",
            ));
        }
        let c_name = CStr::from_bytes_until_nul(&c_buf).map_err(|_| {
            io::Error::new(io::ErrorKind::InvalidInput, "invalid image directory name")
        })?;
        // Generated single components are created and opened relative to the
        // pinned namespace, never by following a caller-supplied destination.
        let result = unsafe { libc::mkdirat(self.directory.as_raw_fd(), c_name.as_ptr(), 0o700) };
        if result != 0 {
            return Err(io::Error::last_os_error());
        }
        let descriptor = unsafe {
            libc::openat(
                self.directory.as_raw_fd(),
                c_name.as_ptr(),
                libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
            )
        };
        if descriptor < 0 {
            return Err(io::Error::last_os_error());
        }
        // openat returned a new owned descriptor.
        let directory = unsafe { File::from_raw_fd(descriptor) };
        let (dev, ino) = Self::require_private(&directory, self.uid)?;
        Ok((self.root.join(name), directory, dev, ino))
    }

    fn open_directory(path: &Path) -> io::Result<File> {
        fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC)
            .open(path)
    }

    fn require_private(directory: &File, uid: u32) -> io::Result<(u64, u64)> {
        let metadata = directory.metadata()?;
        if metadata.uid() != uid || metadata.mode() & 0o777 != 0o700 {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "image directory must be private",
            ));
        }
        Ok((metadata.dev(), metadata.ino()))
    }
}

#[cfg(test)]
#[path = "image_paste_storage_tests.rs"]
mod tests;
