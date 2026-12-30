/// Files and folders reached one name at a time from a folder handle,
/// never through a link: a folder swapped for a link fails the step
/// instead of carrying a read or a write out of its tree.
#[cfg(unix)]
mod imp {
    use std::ffi::{CString, OsStr};
    use std::fs::File;
    use std::io;
    use std::os::fd::{AsRawFd as _, FromRawFd as _, OwnedFd};
    use std::os::unix::ffi::{OsStrExt as _, OsStringExt as _};
    use std::os::unix::fs::PermissionsExt as _;
    use std::path::{Component, Path};

    const FOLDER_FLAGS: libc::c_int =
        libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;

    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub enum Kind {
        Folder,
        File,
        Link,
        Other,
    }

    /// An open folder.
    pub struct Folder(OwnedFd);

    fn c_name(name: &OsStr) -> io::Result<CString> {
        CString::new(name.as_bytes()).map_err(|_| io::ErrorKind::InvalidInput.into())
    }

    fn opened(fd: libc::c_int) -> io::Result<OwnedFd> {
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: a descriptor the system just returned, owned by no one else.
        Ok(unsafe { OwnedFd::from_raw_fd(fd) })
    }

    /// A folder's permission bits via direct `fstat` (avoids `dup` + `close`).
    fn mode_of(folder: &OwnedFd) -> io::Result<u32> {
        // SAFETY: plain stat struct filled by fstat.
        let mut stat: libc::stat = unsafe { std::mem::zeroed() };
        // SAFETY: valid open descriptor and writable stat buffer.
        checked(unsafe { libc::fstat(folder.as_raw_fd(), &raw mut stat) })?;
        #[cfg(target_os = "macos")]
        let mode = u32::from(stat.st_mode);
        #[cfg(not(target_os = "macos"))]
        let mode = stat.st_mode;
        Ok(mode & 0o7777)
    }

    fn checked(result: libc::c_int) -> io::Result<()> {
        if result < 0 { Err(io::Error::last_os_error()) } else { Ok(()) }
    }

    /// The folder at `path` (canonical), held for the whole copy. Each part
    /// is opened through its parent and refuses a link, so a folder swapped
    /// for a link after the path was resolved fails here.
    pub fn root(path: &Path) -> io::Result<Folder> {
        let relative =
            path.strip_prefix("/").map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
        let slash = c_name(OsStr::new("/"))?;
        // SAFETY: a NUL-terminated path; the result is checked.
        let top = opened(unsafe { libc::open(slash.as_ptr(), FOLDER_FLAGS) }).map(Folder)?;
        top.folder(relative, None)
    }

    impl Folder {
        /// The folder `relative` names under this one. With `like`, the
        /// missing ones are made, each private at first and then given the
        /// mode of the folder at the same place under `like`, so a copy never
        /// opens up a folder the repository keeps private.
        pub fn folder(&self, relative: &Path, like: Option<&Folder>) -> io::Result<Folder> {
            let dot = c_name(OsStr::new("."))?;
            let reopen = |folder: &OwnedFd| {
                // SAFETY: a live descriptor and a NUL-terminated name.
                opened(unsafe { libc::openat(folder.as_raw_fd(), dot.as_ptr(), FOLDER_FLAGS) })
            };
            let mut folder = reopen(&self.0)?;
            let mut source = like.map(|like| reopen(&like.0)).transpose()?;
            for component in relative.components() {
                let Component::Normal(part) = component else {
                    return Err(io::ErrorKind::InvalidInput.into());
                };
                let part = c_name(part)?;
                let mut made = false;
                if let Some(parent) = &source {
                    // SAFETY: as above; O_NOFOLLOW refuses a link in the folder's place.
                    let next = opened(unsafe {
                        libc::openat(parent.as_raw_fd(), part.as_ptr(), FOLDER_FLAGS)
                    })?;
                    // SAFETY: as above.
                    match checked(unsafe {
                        libc::mkdirat(folder.as_raw_fd(), part.as_ptr(), 0o700)
                    }) {
                        Ok(()) => made = true,
                        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
                        Err(error) => return Err(error),
                    }
                    source = Some(next);
                }
                // SAFETY: as above; O_NOFOLLOW refuses a link in the folder's place.
                folder = opened(unsafe {
                    libc::openat(folder.as_raw_fd(), part.as_ptr(), FOLDER_FLAGS)
                })?;
                if let Some(source) = &source {
                    let there = mode_of(source)?;
                    // A folder made here takes the repository's mode, and the owner keeps
                    // writing into it, so a read-only folder still gets its files; one the
                    // worktree already has only loses what the repository denies others.
                    let mode =
                        if made { there | 0o700 } else { mode_of(&folder)? & (there | 0o7700) };
                    #[allow(clippy::useless_conversion)]
                    let raw_mode = libc::mode_t::try_from(mode & 0o7777).unwrap_or(0);
                    // SAFETY: a live descriptor.
                    checked(unsafe { libc::fchmod(folder.as_raw_fd(), raw_mode) })?;
                }
            }
            Ok(Folder(folder))
        }

        /// Takes all access from others, so a file the repository keeps
        /// private by any folder above it (the repository's or its
        /// parents') stays private in the worktree.
        pub fn make_private(&self) -> io::Result<()> {
            let here = mode_of(&self.0)?;
            let narrowed = here & 0o7700;
            if narrowed == here {
                return Ok(());
            }
            // SAFETY: a live descriptor; the mode only narrows.
            checked(unsafe { libc::fchmod(self.0.as_raw_fd(), narrowed as libc::mode_t) })
        }

        /// What `name` is here, without following a link.
        pub fn kind(&self, name: &OsStr) -> io::Result<Kind> {
            let name = c_name(name)?;
            // SAFETY: plain data the call fills.
            let mut stat: libc::stat = unsafe { std::mem::zeroed() };
            // SAFETY: a live descriptor, a NUL-terminated name and a live buffer.
            checked(unsafe {
                libc::fstatat(
                    self.0.as_raw_fd(),
                    name.as_ptr(),
                    &raw mut stat,
                    libc::AT_SYMLINK_NOFOLLOW,
                )
            })?;
            Ok(match stat.st_mode & libc::S_IFMT {
                libc::S_IFDIR => Kind::Folder,
                libc::S_IFREG => Kind::File,
                libc::S_IFLNK => Kind::Link,
                _ => Kind::Other,
            })
        }

        /// Where the link `name` points.
        pub fn read_link(&self, name: &OsStr) -> io::Result<std::path::PathBuf> {
            let name = c_name(name)?;
            let mut buffer = vec![0_u8; libc::PATH_MAX as usize];
            // SAFETY: a live descriptor, a NUL-terminated name and a buffer of that length.
            let length = unsafe {
                libc::readlinkat(
                    self.0.as_raw_fd(),
                    name.as_ptr(),
                    buffer.as_mut_ptr().cast(),
                    buffer.len(),
                )
            };
            let length = usize::try_from(length).map_err(|_| io::Error::last_os_error())?;
            buffer.truncate(length);
            Ok(std::path::PathBuf::from(std::ffi::OsString::from_vec(buffer)))
        }

        /// A new link `name` to `target`; one already there is kept.
        pub fn link(&self, name: &OsStr, target: &Path) -> io::Result<()> {
            let (name, target) = (c_name(name)?, c_name(target.as_os_str())?);
            // SAFETY: a live descriptor and NUL-terminated strings.
            checked(unsafe { libc::symlinkat(target.as_ptr(), self.0.as_raw_fd(), name.as_ptr()) })
        }

        /// A new file `name` here with the bytes and mode of `name` in
        /// `source`. It is written under a name of its own and then linked
        /// into place, which fails when a file is there: one already there,
        /// or saved meanwhile, is kept, and a failed copy removes only its
        /// own file.
        /// Copies `name` from `source`, a chunk at a time, so a removal
        /// stops even a large file's copy at once.
        pub fn copy_from(
            &self,
            source: &Folder,
            name: &OsStr,
            cancelled: &dyn Fn() -> bool,
            chunk: &mut Vec<u8>,
        ) -> io::Result<()> {
            use std::io::{Read as _, Write as _};
            use std::sync::OnceLock;
            use std::sync::atomic::{AtomicU64, Ordering};
            const HEX: &[u8; 16] = b"0123456789abcdef";
            static SEED: OnceLock<u64> = OnceLock::new();
            static COUNTER: AtomicU64 = AtomicU64::new(0);
            let c = c_name(name)?;
            // Non-blocking, so a FIFO put in the file's place cannot hang the copy.
            let flags = libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC;
            // SAFETY: a live descriptor and a NUL-terminated name.
            let mut reader = File::from(opened(unsafe {
                libc::openat(source.0.as_raw_fd(), c.as_ptr(), flags)
            })?);
            let metadata = reader.metadata()?;
            if !metadata.is_file() {
                return Err(io::Error::other("not a regular file"));
            }
            let seed = *SEED.get_or_init(|| {
                let mut raw = [0u8; 8];
                let _ = getrandom::fill(&mut raw);
                u64::from_ne_bytes(raw)
            });
            let nonce =
                seed ^ COUNTER.fetch_add(1, Ordering::Relaxed).wrapping_mul(0x9e37_79b9_7f4a_7c15);
            let mut staged_buf = [0u8; 24];
            if let Some(prefix) = staged_buf.get_mut(..11) {
                prefix.copy_from_slice(".cmux-copy-".as_bytes());
            }
            let nonce_bytes = nonce.to_le_bytes();
            for (i, &byte) in nonce_bytes.iter().take(6).enumerate() {
                let base = 11usize.saturating_add(i.saturating_mul(2));
                if let (Some(dst), Some(&hi), Some(&lo)) = (
                    staged_buf.get_mut(base..base.saturating_add(2)),
                    HEX.get(usize::from(byte >> 4)),
                    HEX.get(usize::from(byte & 0x0f)),
                ) {
                    dst.copy_from_slice(&[hi, lo]);
                }
            }
            let staged_ptr: *const libc::c_char = staged_buf.as_ptr().cast();
            let mode = metadata.permissions().mode() & 0o7777;
            let flags =
                libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW | libc::O_CLOEXEC;
            // SAFETY: as above; the result is checked.
            let mut writer = File::from(opened(unsafe {
                libc::openat(self.0.as_raw_fd(), staged_ptr, flags, mode as libc::c_uint)
            })?);
            let want = if metadata.len() > 64 * 1024 { 1 << 20 } else { 64 * 1024 };
            if chunk.len() < want {
                chunk.resize(want, 0);
            }
            let copied = loop {
                if cancelled() {
                    break Err(io::Error::new(io::ErrorKind::Interrupted, "stopped"));
                }
                match reader.read(chunk) {
                    Ok(0) => break Ok(()),
                    Ok(read) => {
                        if let Err(error) = writer.write_all(chunk.get(..read).unwrap_or_default())
                        {
                            break Err(error);
                        }
                    }
                    Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                    Err(error) => break Err(error),
                }
            };
            let installed = copied.and_then(|()| {
                drop(writer);
                // SAFETY: a live descriptor and NUL-terminated names.
                checked(unsafe {
                    libc::linkat(self.0.as_raw_fd(), staged_ptr, self.0.as_raw_fd(), c.as_ptr(), 0)
                })
            });
            // SAFETY: as above; removes only the file this copy made.
            unsafe { libc::unlinkat(self.0.as_raw_fd(), staged_ptr, 0) };
            installed
        }
    }

    /// The error a link where a folder should be gives.
    pub fn is_link_error(error: &io::Error) -> bool {
        matches!(error.raw_os_error(), Some(libc::ELOOP | libc::ENOTDIR))
    }
}

/// Copying needs folder handles that refuse links; elsewhere nothing is
/// copied.
#[cfg(not(unix))]
mod imp {
    use std::ffi::OsStr;
    use std::io;
    use std::path::{Path, PathBuf};

    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub enum Kind {
        Folder,
        File,
        Link,
        Other,
    }

    pub struct Folder;

    pub fn root(_path: &Path) -> io::Result<Folder> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "files are not copied into a worktree on this platform",
        ))
    }

    impl Folder {
        pub fn folder(&self, _relative: &Path, _like: Option<&Folder>) -> io::Result<Folder> {
            Err(io::ErrorKind::Unsupported.into())
        }

        pub fn make_private(&self) -> io::Result<()> {
            Err(io::ErrorKind::Unsupported.into())
        }

        pub fn kind(&self, _name: &OsStr) -> io::Result<Kind> {
            Err(io::ErrorKind::Unsupported.into())
        }

        pub fn read_link(&self, _name: &OsStr) -> io::Result<PathBuf> {
            Err(io::ErrorKind::Unsupported.into())
        }

        pub fn link(&self, _name: &OsStr, _target: &Path) -> io::Result<()> {
            Err(io::ErrorKind::Unsupported.into())
        }

        pub fn copy_from(
            &self,
            _source: &Folder,
            _name: &OsStr,
            _cancelled: &dyn Fn() -> bool,
            _chunk: &mut Vec<u8>,
        ) -> io::Result<()> {
            Err(io::ErrorKind::Unsupported.into())
        }
    }

    pub fn is_link_error(_error: &io::Error) -> bool {
        false
    }
}

pub use imp::*;
