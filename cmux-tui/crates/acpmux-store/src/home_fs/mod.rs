//! File operations under the home this daemon holds, made through the folder it locked
//! (`config::hold_home`), not its path. A writer checks the home first
//! (`config::refuse_lost_home`); a home replaced after that check passed and before the write
//! (moved away, another folder made at the same path) would get a write made by path. Made here,
//! the write lands in the folder this daemon locked, wherever it is now, so the replacement never
//! gets it.
//!
//! Each operation takes the same path a `std::fs` call would. On Unix, a path under the held home
//! is opened as a name in its parent folder, and that folder is reached from the held home's
//! descriptor one name at a time (`openat`), following a folder symlink as a path would; the
//! operation is then the `*at` call on that name. Any other path (a CLI command holds no home, a
//! file outside the home) goes by path, as `std::fs` does.
//!
//! Off Unix there is no `*at` call: each operation goes by path, but first checks the home again
//! ([`held`]: `config::refuse_lost_home`, which on Windows compares the home's file id, its
//! volume serial and file index, with the held home's). A home replaced before that check is
//! refused; the window left is the one call itself. A read ([`held_read`]) checks the home again
//! after it too, so an answer read in a replacement home is never returned: a home replaced
//! before or during the read is an error, never "nothing there" (#41721 review F1).

use std::fs::File;
use std::io;
use std::path::Path;

#[path = "../home_fs_cow.rs"]
mod cow;
#[path = "../home_fs_synced.rs"]
mod synced;
pub use synced::write_synced;

/// `std::fs::OpenOptions`, with `mode` and `custom_flags` as on Unix (ignored elsewhere).
#[derive(Clone, Debug)]
pub struct OpenOptions {
    read: bool,
    write: bool,
    append: bool,
    truncate: bool,
    create: bool,
    create_new: bool,
    mode: u32,
    custom_flags: i32,
}

impl Default for OpenOptions {
    fn default() -> Self {
        Self::new()
    }
}

impl OpenOptions {
    pub fn new() -> Self {
        Self {
            read: false,
            write: false,
            append: false,
            truncate: false,
            create: false,
            create_new: false,
            mode: 0o666,
            custom_flags: 0,
        }
    }

    pub fn read(&mut self, read: bool) -> &mut Self {
        self.read = read;
        self
    }

    pub fn write(&mut self, write: bool) -> &mut Self {
        self.write = write;
        self
    }

    pub fn append(&mut self, append: bool) -> &mut Self {
        self.append = append;
        self
    }

    pub fn truncate(&mut self, truncate: bool) -> &mut Self {
        self.truncate = truncate;
        self
    }

    pub fn create(&mut self, create: bool) -> &mut Self {
        self.create = create;
        self
    }

    pub fn create_new(&mut self, create_new: bool) -> &mut Self {
        self.create_new = create_new;
        self
    }

    pub fn mode(&mut self, mode: u32) -> &mut Self {
        self.mode = mode;
        self
    }

    pub fn custom_flags(&mut self, flags: i32) -> &mut Self {
        self.custom_flags = flags;
        self
    }

    pub fn open(&self, path: impl AsRef<Path>) -> io::Result<File> {
        let path = path.as_ref();
        #[cfg(unix)]
        {
            unix::open(path, self)
        }
        #[cfg(not(unix))]
        {
            held(path)?;
            std::fs::OpenOptions::new()
                .read(self.read)
                .write(self.write)
                .append(self.append)
                .truncate(self.truncate)
                .create(self.create)
                .create_new(self.create_new)
                .open(path)
        }
    }
}

/// `std::fs::DirBuilder::new().recursive(true).mode(mode).create(dir)`.
pub fn create_dir_all(dir: impl AsRef<Path>, mode: u32) -> io::Result<()> {
    let dir = dir.as_ref();
    #[cfg(unix)]
    {
        unix::create_dir_all(dir, mode)
    }
    #[cfg(not(unix))]
    {
        let _ = mode;
        held(dir)?;
        std::fs::create_dir_all(dir)
    }
}

/// Off Unix: refuses an operation on `path` under a home that is no longer the held one (its
/// file id moved on), right before the operation. Built in tests on every platform too: the
/// forced race on [`held_read`] (`lost_home_race_tests.rs`) runs on Linux CI, with the same home
/// check (`config::refuse_lost_home`), which compares the device and inode there.
#[cfg(any(not(unix), test, feature = "test-support"))]
fn held(path: &Path) -> io::Result<()> {
    crate::config::refuse_lost_home(path).map_err(io::Error::other)
}

/// Off Unix: `read` of `path`, made between two checks of the home ([`held`]): the answer is the
/// held home's, or an error when the home was replaced before or during the read. A replacement
/// that lacks a file the held home has then never reads as "not there" (#41721 review F1). The
/// second check runs whatever the read answered: a read that failed in a replacement (a
/// `NotFound`, which `LocalStore::load` reads as "no session") is the lost home's error too
/// (#41915 review F1).
#[cfg(any(not(unix), test, feature = "test-support"))]
pub fn held_read<T, E: From<io::Error>>(
    path: &Path,
    read: impl FnOnce() -> Result<T, E>,
) -> Result<T, E> {
    held(path)?;
    let answer = read();
    held(path)?;
    answer
}

/// [`create_dir_all`] with 0700, and an existing folder of this user narrowed to 0700 (one an
/// older build made under a wider umask); a symlink or another user's folder is left as it is.
pub fn private_dir(dir: &Path) -> io::Result<()> {
    create_dir_all(dir, 0o700)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::{MetadataExt, PermissionsExt};
        let opened = OpenOptions::new()
            .read(true)
            .mode(0o700)
            .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
            .open(dir);
        let Ok(opened) = opened else { return Ok(()) };
        let meta = opened.metadata()?;
        // SAFETY: getuid has no preconditions.
        let mine = meta.uid() == unsafe { libc::getuid() };
        if mine && meta.mode() & 0o077 != 0 {
            opened.set_permissions(std::fs::Permissions::from_mode(0o700))?;
        }
    }
    Ok(())
}

/// `std::fs::set_permissions(path, Permissions::from_mode(mode))`.
#[cfg(unix)]
pub fn set_mode(path: impl AsRef<Path>, mode: u32) -> io::Result<()> {
    let path = path.as_ref();
    unix::set_mode(path, mode)
}

/// `std::fs::rename(from, to)`.
pub fn rename(from: impl AsRef<Path>, to: impl AsRef<Path>) -> io::Result<()> {
    let (from, to) = (from.as_ref(), to.as_ref());
    #[cfg(unix)]
    {
        unix::rename(from, to)
    }
    #[cfg(not(unix))]
    {
        held(from)?;
        held(to)?;
        std::fs::rename(from, to)
    }
}

/// `std::fs::remove_file(path)`.
pub fn remove_file(path: impl AsRef<Path>) -> io::Result<()> {
    let path = path.as_ref();
    #[cfg(unix)]
    {
        unix::remove(path, 0)
    }
    #[cfg(not(unix))]
    {
        held(path)?;
        std::fs::remove_file(path)
    }
}

/// Whether anything is at `path` itself (`std::fs::symlink_metadata(path).is_ok()`), read in the
/// held home when `path` is below it: a writer that decides by what is there reads the folder it
/// writes, not a replacement made at the same path. Any error is "not there", a lost home's too:
/// a read that decides what a writer keeps or removes takes [`try_exists_nofollow`].
pub fn exists_nofollow(path: impl AsRef<Path>) -> bool {
    try_exists_nofollow(path).unwrap_or(false)
}

/// Whether anything is at `path` itself, read in the held home when `path` is below it, on every
/// platform: `Ok(false)` only when nothing is there. Off Unix a home that is no longer the held
/// one ([`held_read`]) is an error, never `Ok(false)`: a replacement home without the file must
/// not hide the held home's (#41721 review F1: a cold rehydrate read "not archived" there).
pub fn try_exists_nofollow(path: impl AsRef<Path>) -> io::Result<bool> {
    let path = path.as_ref();
    #[cfg(unix)]
    {
        unix::try_exists_nofollow(path)
    }
    #[cfg(not(unix))]
    {
        held_read(path, || found(std::fs::symlink_metadata(path)))
    }
}

/// `std::fs::symlink_metadata(path)`, read in the held home when `path` is below it, on every
/// platform: the final name is never followed. Off Unix the read is made between two checks of
/// the home ([`held_read`]), so a home replaced before or during it is an error.
pub fn symlink_metadata(path: impl AsRef<Path>) -> io::Result<std::fs::Metadata> {
    let path = path.as_ref();
    #[cfg(unix)]
    {
        unix::symlink_metadata(path)
    }
    #[cfg(not(unix))]
    {
        held_read(path, || std::fs::symlink_metadata(path))
    }
}

/// `true` for a read that found something, `false` for `NotFound`, any other error as it is.
fn found<T>(read: io::Result<T>) -> io::Result<bool> {
    match read {
        Ok(_) => Ok(true),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error),
    }
}

/// A name in a folder [`read_dir`] listed, and whether it is a regular file itself (a symlink
/// is not).
pub struct DirEntry {
    pub name: std::ffi::OsString,
    pub is_file: bool,
    pub is_dir: bool,
    pub is_symlink: bool,
}

/// `std::fs::read_dir(path)`, read in the held home when `path` is below it: a writer that
/// removes or renames by what a folder holds reads the folder it changes, not a replacement made
/// at the same path (#41462 review F1).
pub fn read_dir(path: impl AsRef<Path>) -> io::Result<Vec<DirEntry>> {
    let path = path.as_ref();
    #[cfg(unix)]
    {
        unix::read_dir(path)
    }
    #[cfg(not(unix))]
    {
        held_read(path, || {
            std::fs::read_dir(path)?
                .map(|entry| {
                    let entry = entry?;
                    let kind = entry.file_type()?;
                    Ok(DirEntry {
                        name: entry.file_name(),
                        is_file: kind.is_file(),
                        is_dir: kind.is_dir(),
                        is_symlink: kind.is_symlink(),
                    })
                })
                .collect()
        })
    }
}

/// The names of at most `limit` entries of the folder `path` (no `.` or `..`, nothing stat'ed),
/// read in the held home when `path` is below it, as [`read_dir`]: a bounded look at one folder.
pub fn read_dir_names(path: impl AsRef<Path>, limit: usize) -> io::Result<Vec<std::ffi::OsString>> {
    let path = path.as_ref();
    #[cfg(unix)]
    {
        unix::read_dir_names(path, limit)
    }
    #[cfg(not(unix))]
    {
        held_read(path, || {
            std::fs::read_dir(path)?.take(limit).map(|entry| Ok(entry?.file_name())).collect()
        })
    }
}

/// `config::private_state_file(path)` (an existing regular file of this user, its final
/// symlink never followed, opened to read), opened in the held home when `path` is below it:
/// what a removal decides by is read from the folder it removes from (#41462 review F1).
pub fn private_state_file(path: impl AsRef<Path>) -> anyhow::Result<File> {
    let path = path.as_ref();
    #[cfg(unix)]
    {
        use anyhow::Context as _;
        let file = OpenOptions::new()
            .read(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(path)
            .with_context(|| format!("open private state file {}", path.display()))?;
        crate::config::validate_private_state_file(&file, path)?;
        Ok(file)
    }
    #[cfg(not(unix))]
    {
        held_read(path, || crate::config::private_state_file(path))
    }
}

/// A private store folder held for one read pass. On Unix children are reached from its
/// descriptor, so replacing an ancestor cannot redirect a later chat read. Elsewhere each
/// operation checks the held home before and after its path read.
pub struct PrivateDir {
    path: std::path::PathBuf,
    #[cfg(unix)]
    file: File,
}

impl PrivateDir {
    pub fn open(path: &Path) -> anyhow::Result<Self> {
        crate::config::refuse_lost_home(path)?;
        #[cfg(unix)]
        {
            crate::config::validate_private_state_ancestors(path)?;
            let open = || {
                OpenOptions::new()
                    .read(true)
                    .mode(0o700)
                    .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
                    .open(path)
            };
            let file = Self::checked(open()?, path, open)?;
            Ok(Self { path: path.to_path_buf(), file })
        }
        #[cfg(not(unix))]
        {
            held_read(path, || -> anyhow::Result<Self> {
                std::fs::symlink_metadata(path)?;
                crate::config::private_state_dir(path)?;
                Ok(Self { path: path.to_path_buf() })
            })
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn names(&self) -> io::Result<Vec<std::ffi::OsString>> {
        #[cfg(unix)]
        {
            use std::os::fd::AsFd as _;
            unix::list(&self.file.as_fd().try_clone_to_owned()?)
        }
        #[cfg(not(unix))]
        {
            held_read(&self.path, || {
                std::fs::read_dir(&self.path)?
                    .map(|entry| entry.map(|entry| entry.file_name()))
                    .collect()
            })
        }
    }

    pub fn entry(&self, name: &std::ffi::OsStr) -> io::Result<DirEntry> {
        Self::check_name(name)?;
        #[cfg(unix)]
        {
            use std::os::fd::AsFd as _;
            unix::read_entry_fd(self.file.as_fd(), name, &self.path)
        }
        #[cfg(not(unix))]
        {
            let path = self.path.join(name);
            #[cfg(test)]
            crate::config::startup_seams::entry_stat_error(&path)?;
            let kind = symlink_metadata(path)?.file_type();
            Ok(DirEntry {
                name: name.to_os_string(),
                is_file: kind.is_file(),
                is_dir: kind.is_dir(),
                is_symlink: kind.is_symlink(),
            })
        }
    }

    pub fn child(&self, name: &std::ffi::OsStr) -> anyhow::Result<Self> {
        Self::check_name(name)?;
        let path = self.path.join(name);
        #[cfg(unix)]
        {
            let open = || self.open_name(name, libc::O_DIRECTORY);
            let file = Self::checked(open()?, &path, open)?;
            Ok(Self { path, file })
        }
        #[cfg(not(unix))]
        {
            Self::open(&path)
        }
    }

    pub fn private_file(&self, name: &std::ffi::OsStr) -> anyhow::Result<File> {
        Self::check_name(name)?;
        #[cfg(unix)]
        {
            let file = self.open_name(name, libc::O_NONBLOCK)?;
            crate::config::validate_private_state_file(&file, &self.path.join(name))?;
            Ok(file)
        }
        #[cfg(not(unix))]
        {
            private_state_file(self.path.join(name))
        }
    }

    fn check_name(name: &std::ffi::OsStr) -> io::Result<()> {
        // Only one child name is accepted: no caller can escape the held parent with `..`.
        let mut parts = Path::new(name).components();
        if !matches!(parts.next(), Some(std::path::Component::Normal(part)) if part == name)
            || parts.next().is_some()
        {
            return Err(io::Error::from(io::ErrorKind::InvalidInput));
        }
        Ok(())
    }

    #[cfg(unix)]
    fn open_name(&self, name: &std::ffi::OsStr, flags: i32) -> io::Result<File> {
        use std::os::fd::AsFd as _;
        unix::open_private_at(self.file.as_fd(), name, flags).map(File::from)
    }

    #[cfg(unix)]
    fn checked(
        file: File,
        path: &Path,
        reopen: impl FnOnce() -> io::Result<File>,
    ) -> anyhow::Result<File> {
        use std::os::unix::fs::MetadataExt as _;
        crate::config::validate_private_state_dir(&file, path)?;
        let before = file.metadata()?;
        #[cfg(test)]
        crate::config::startup_seams::dir_checked(path);
        let after = reopen()?.metadata()?;
        anyhow::ensure!(
            before.dev() == after.dev() && before.ino() == after.ino(),
            "{} changed while its private permissions were checked",
            path.display()
        );
        Ok(file)
    }
}

/// `std::fs::remove_dir(path)`: an empty folder.
pub fn remove_dir(path: impl AsRef<Path>) -> io::Result<()> {
    let path = path.as_ref();
    #[cfg(unix)]
    {
        unix::remove(path, libc::AT_REMOVEDIR)
    }
    #[cfg(not(unix))]
    {
        held(path)?;
        std::fs::remove_dir(path)
    }
}

/// `std::fs::hard_link(original, link)`: `link` becomes another name of `original`, both
/// reached from the held home when they are below it (`linkat`, never following a symlink at
/// `original`). The link is the same file as `original` (one inode, one mode), so it never
/// shows its bytes under wider permissions than `original` has.
pub fn hard_link(original: impl AsRef<Path>, link: impl AsRef<Path>) -> io::Result<()> {
    let (original, link) = (original.as_ref(), link.as_ref());
    #[cfg(unix)]
    {
        unix::hard_link(original, link)
    }
    #[cfg(not(unix))]
    {
        held(original)?;
        held(link)?;
        std::fs::hard_link(original, link)
    }
}

/// `std::fs::remove_dir_all(path)`: a symlink at `path` is removed, never followed, and any other
/// file that is not a folder is refused (`NotADirectory`) and left in place, as `std::fs` does.
pub fn remove_dir_all(path: impl AsRef<Path>) -> io::Result<()> {
    let path = path.as_ref();
    #[cfg(unix)]
    {
        unix::remove_dir_all(path)
    }
    #[cfg(not(unix))]
    {
        held(path)?;
        std::fs::remove_dir_all(path)
    }
}

/// `std::fs::create_dir_all(dir)`: missing folders made with the default mode (0777, less the
/// umask).
pub fn create_dirs(dir: impl AsRef<Path>) -> io::Result<()> {
    create_dir_all(dir, 0o777)
}

// The permission rule for every helper here that makes a file or folder (#41462 review F1): it
// never shows its bytes under wider permissions than their source's, or 0600 when they have no
// source. A file is made new (`O_EXCL`) with its mode narrowed to 0600, given its final mode on
// the open descriptor (`fchmod`) before any byte goes in, and a temporary copy is removed on any
// error. A folder is made 0700 at most. A hard link is the same file as its source (one inode,
// one mode), so it is never wider than its source; a symlink's own mode is never read (access
// goes by its target's), so it shows nothing. On Windows each file is made owner-only
// (`owner_only::create_new`: an access list for this user alone) and each folder too
// (`owner_only::create_dir_all`), the counterpart of 0600 and 0700.

/// Mode bits a made file keeps: the permission bits, never set-id or sticky.
#[cfg(unix)]
const PERMISSION_BITS: u32 = 0o777;

mod ops;
pub use ops::*;

#[cfg(unix)]
mod unix;

#[cfg(test)]
#[path = "../home_fs_stable_copy_name_tests.rs"]
mod stable_copy_name_tests;
