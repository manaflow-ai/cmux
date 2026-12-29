use std::ffi::{CStr, CString, OsStr};
use std::fs::File;
use std::io;
use std::os::fd::{AsFd, AsRawFd, BorrowedFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::path::{Component, Path};

/// A name in an open folder (`dir`), or a path (`dir` `None`: `AT_FDCWD`).
pub(super) struct At {
    dir: Option<OwnedFd>,
    pub(super) name: CString,
}

impl At {
    pub(super) fn dirfd(&self) -> libc::c_int {
        self.dir.as_ref().map_or(libc::AT_FDCWD, |dir| dir.as_raw_fd())
    }
}

fn c(name: &OsStr) -> io::Result<CString> {
    CString::new(name.as_bytes()).map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))
}

fn check(result: libc::c_int) -> io::Result<libc::c_int> {
    if result < 0 { Err(io::Error::last_os_error()) } else { Ok(result) }
}

fn owned(fd: libc::c_int) -> io::Result<OwnedFd> {
    let fd = check(fd)?;
    // SAFETY: a descriptor the kernel just returned, owned by nothing else.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

/// The folder `name` in `dir`, following a symlink as a path would.
fn open_dir_at(dir: &OwnedFd, name: &OsStr) -> io::Result<OwnedFd> {
    let name = c(name)?;
    // SAFETY: a valid descriptor and a NUL-terminated name.
    owned(unsafe {
        libc::openat(
            dir.as_raw_fd(),
            name.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC,
        )
    })
}

pub(super) fn open_private_at(
    dir: BorrowedFd<'_>,
    name: &OsStr,
    flags: i32,
) -> io::Result<OwnedFd> {
    let name = c(name)?;
    // SAFETY: a valid descriptor and a NUL-terminated child name.
    owned(unsafe {
        libc::openat(
            dir.as_raw_fd(),
            name.as_ptr(),
            libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_CLOEXEC | flags,
        )
    })
}

fn mkdir_at(dir: libc::c_int, name: &CStr, mode: u32) -> io::Result<()> {
    // SAFETY: a valid descriptor (or AT_FDCWD) and a NUL-terminated name.
    if unsafe { libc::mkdirat(dir, name.as_ptr(), mode as libc::mode_t) } < 0 {
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::AlreadyExists {
            return Err(error);
        }
    }
    Ok(())
}

/// The names of `path` below the held home, when it is below it: `None` for any other path.
fn held_names(path: &Path) -> Option<(OwnedFd, Vec<std::ffi::OsString>)> {
    let (home, relative) = crate::config::held_home_dir(path)?;
    let dir = home.fd().try_clone_to_owned().ok()?;
    let names = relative
        .components()
        .filter_map(|part| match part {
            Component::Normal(name) => Some(name.to_os_string()),
            Component::ParentDir => Some("..".into()),
            _ => None,
        })
        .collect();
    Some((dir, names))
}

/// `path` as a name in its parent folder opened from the held home, when it is below it.
/// `make`: missing parents are made with that mode, as a recursive `mkdir` would.
pub(super) fn at(path: &Path, make: Option<u32>) -> io::Result<At> {
    if let Some((mut dir, names)) = held_names(path)
        && let Some((name, folders)) = names.split_last()
    {
        for folder in folders {
            if let Some(mode) = make {
                mkdir_at(dir.as_raw_fd(), &c(folder)?, mode)?;
            }
            dir = open_dir_at(&dir, folder)?;
        }
        return Ok(At { dir: Some(dir), name: c(name)? });
    }
    if let Some(mode) = make
        && let Some(parent) = path.parent().filter(|parent| !parent.as_os_str().is_empty())
    {
        use std::os::unix::fs::DirBuilderExt;
        std::fs::DirBuilder::new().recursive(true).mode(mode).create(parent)?;
    }
    Ok(At { dir: None, name: c(path.as_os_str())? })
}

pub(super) fn open(path: &Path, options: &super::OpenOptions) -> io::Result<File> {
    let access = match (options.read, options.write || options.append) {
        (true, false) => libc::O_RDONLY,
        (false, true) => libc::O_WRONLY,
        (true, true) => libc::O_RDWR,
        (false, false) => return Err(io::Error::from(io::ErrorKind::InvalidInput)),
    };
    let creation = if options.create_new {
        libc::O_CREAT | libc::O_EXCL
    } else {
        (if options.create { libc::O_CREAT } else { 0 })
            | (if options.truncate { libc::O_TRUNC } else { 0 })
    };
    let append = if options.append { libc::O_APPEND } else { 0 };
    let flags =
        access | creation | append | libc::O_CLOEXEC | (options.custom_flags & !libc::O_ACCMODE);
    let at = at(path, None)?;
    // SAFETY: a valid descriptor (or AT_FDCWD) and a NUL-terminated name.
    let fd = owned(unsafe {
        libc::openat(at.dirfd(), at.name.as_ptr(), flags, options.mode as libc::c_uint)
    })?;
    Ok(File::from(fd))
}

pub(super) fn create_dir_all(dir: &Path, mode: u32) -> io::Result<()> {
    if crate::config::held_home_dir(dir).is_none() {
        use std::os::unix::fs::DirBuilderExt;
        return std::fs::DirBuilder::new().recursive(true).mode(mode).create(dir);
    }
    let at = at(dir, Some(mode))?;
    mkdir_at(at.dirfd(), &at.name, mode)
}

pub(super) fn create_dir(dir: &Path, mode: u32) -> io::Result<()> {
    if crate::config::held_home_dir(dir).is_none() {
        use std::os::unix::fs::DirBuilderExt;
        return std::fs::DirBuilder::new().mode(mode).create(dir);
    }
    let at = at(dir, None)?;
    // SAFETY: a valid descriptor (or AT_FDCWD) and a NUL-terminated name.
    check(unsafe { libc::mkdirat(at.dirfd(), at.name.as_ptr(), mode as libc::mode_t) }).map(drop)
}

pub(super) fn symlink(original: &Path, link: &Path) -> io::Result<()> {
    let target = c(original.as_os_str())?;
    let at = at(link, None)?;
    // SAFETY: a NUL-terminated target, a valid descriptor (or AT_FDCWD) and name.
    check(unsafe { libc::symlinkat(target.as_ptr(), at.dirfd(), at.name.as_ptr()) }).map(drop)
}

pub(super) fn set_mode(path: &Path, mode: u32) -> io::Result<()> {
    let at = at(path, None)?;
    // SAFETY: a valid descriptor (or AT_FDCWD) and a NUL-terminated name.
    check(unsafe { libc::fchmodat(at.dirfd(), at.name.as_ptr(), mode as libc::mode_t, 0) })
        .map(drop)
}

pub(super) fn rename(from: &Path, to: &Path) -> io::Result<()> {
    let (from, to) = (at(from, None)?, at(to, None)?);
    // SAFETY: valid descriptors (or AT_FDCWD) and NUL-terminated names.
    check(unsafe { libc::renameat(from.dirfd(), from.name.as_ptr(), to.dirfd(), to.name.as_ptr()) })
        .map(drop)
}

/// `unlinkat` with `flags` (0: a file; `AT_REMOVEDIR`: an empty folder).
pub(super) fn remove(path: &Path, flags: libc::c_int) -> io::Result<()> {
    let at = at(path, None)?;
    // SAFETY: a valid descriptor (or AT_FDCWD) and a NUL-terminated name.
    check(unsafe { libc::unlinkat(at.dirfd(), at.name.as_ptr(), flags) }).map(drop)
}

pub(super) fn remove_dir_all(path: &Path) -> io::Result<()> {
    if crate::config::held_home_dir(path).is_none() {
        return std::fs::remove_dir_all(path);
    }
    let at = at(path, None)?;
    // SAFETY: a valid descriptor and a NUL-terminated name.
    let folder = owned(unsafe {
        libc::openat(
            at.dirfd(),
            at.name.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        )
    });
    match folder {
        Ok(folder) => empty(&folder)?,
        // Not a folder (`ELOOP`: a symlink on Linux; `ENOTDIR`: a symlink on some systems, or
        // a file): a symlink is removed itself, as `std::fs::remove_dir_all` removes a link;
        // anything else is refused and kept, as `std::fs::remove_dir_all` refuses a file.
        Err(error) if matches!(error.raw_os_error(), Some(libc::ELOOP | libc::ENOTDIR)) => {
            if !is_symlink_at(at.dirfd(), &at.name)? {
                return Err(io::Error::from_raw_os_error(libc::ENOTDIR));
            }
            // SAFETY: as above.
            return check(unsafe { libc::unlinkat(at.dirfd(), at.name.as_ptr(), 0) }).map(drop);
        }
        Err(error) => return Err(error),
    }
    // SAFETY: as above.
    check(unsafe { libc::unlinkat(at.dirfd(), at.name.as_ptr(), libc::AT_REMOVEDIR) }).map(drop)
}

/// Whether `name` in `dir` is a symlink itself (`fstatat` with `AT_SYMLINK_NOFOLLOW`).
fn is_symlink_at(dir: libc::c_int, name: &CStr) -> io::Result<bool> {
    // SAFETY: an all-zero `stat` is a valid value for fstatat to fill.
    let mut stat: libc::stat = unsafe { std::mem::zeroed() };
    // SAFETY: a valid descriptor (or AT_FDCWD), a NUL-terminated name and a `stat` to fill.
    check(unsafe { libc::fstatat(dir, name.as_ptr(), &mut stat, libc::AT_SYMLINK_NOFOLLOW) })?;
    Ok(stat.st_mode & libc::S_IFMT == libc::S_IFLNK)
}

pub(super) fn try_exists_nofollow(path: &Path) -> io::Result<bool> {
    let at = match at(path, None) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(false),
        at => at?,
    };
    super::found(is_symlink_at(at.dirfd(), &at.name))
}

/// Flags that open a name itself (a symlink too, never followed) for its `fstat` only, with
/// no read access asked: `O_PATH` on Linux, `O_EVTONLY | O_SYMLINK` on Apple's systems.
/// Elsewhere none, and a name is read by path.
#[cfg(any(target_os = "linux", target_os = "android"))]
const STAT_ONLY: Option<libc::c_int> = Some(libc::O_PATH | libc::O_NOFOLLOW | libc::O_CLOEXEC);
#[cfg(target_vendor = "apple")]
const STAT_ONLY: Option<libc::c_int> =
    Some(libc::O_EVTONLY | libc::O_SYMLINK | libc::O_NONBLOCK | libc::O_CLOEXEC);
#[cfg(not(any(target_os = "linux", target_os = "android", target_vendor = "apple")))]
const STAT_ONLY: Option<libc::c_int> = None;

/// The name opened in its folder reached from the held home (`STAT_ONLY`), then `fstat`:
/// the metadata `std::fs::symlink_metadata` gives (on Linux both are `statx`, birth time
/// included), of the held home's file.
pub(super) fn symlink_metadata(path: &Path) -> io::Result<std::fs::Metadata> {
    let at = at(path, None)?;
    let (Some(dir), Some(flags)) = (&at.dir, STAT_ONLY) else {
        return std::fs::symlink_metadata(path);
    };
    // SAFETY: a valid descriptor and a NUL-terminated name.
    match owned(unsafe { libc::openat(dir.as_raw_fd(), at.name.as_ptr(), flags) }) {
        Ok(fd) => File::from(fd).metadata(),
        // Apple's systems open no Unix socket (`EOPNOTSUPP`), even for events only: a socket
        // an earlier daemon left (`share-host/device.sock`) then read as "nothing to remove",
        // so the next bind failed and the app's device channel never came up. Its metadata is
        // read by path and kept only when it is the file the held home's folder names (same
        // device and inode), so a replacement at the same path still never answers.
        Err(error) if error.raw_os_error() == Some(libc::EOPNOTSUPP) => {
            use std::os::unix::fs::MetadataExt as _;
            // SAFETY: an all-zero `stat` is a valid value for fstatat to fill.
            let mut stat: libc::stat = unsafe { std::mem::zeroed() };
            // SAFETY: a valid descriptor, a NUL-terminated name and a `stat` to fill.
            check(unsafe {
                libc::fstatat(
                    dir.as_raw_fd(),
                    at.name.as_ptr(),
                    &mut stat,
                    libc::AT_SYMLINK_NOFOLLOW,
                )
            })?;
            let meta = std::fs::symlink_metadata(path)?;
            #[allow(
                clippy::useless_conversion,
                clippy::unnecessary_fallible_conversions,
                reason = "st_dev and st_ino widths differ by system"
            )]
            let same = meta.dev() == u64::try_from(stat.st_dev).unwrap_or(u64::MAX)
                && meta.ino() == u64::from(stat.st_ino);
            if same { Ok(meta) } else { Err(error) }
        }
        Err(error) => Err(error),
    }
}

pub(super) fn read_dir(path: &Path) -> io::Result<Vec<super::DirEntry>> {
    if crate::config::held_home_dir(path).is_none() {
        return std::fs::read_dir(path)?
            .map(|entry| {
                let entry = entry?;
                let kind = entry.file_type()?;
                Ok(super::DirEntry {
                    name: entry.file_name(),
                    is_file: kind.is_file(),
                    is_dir: kind.is_dir(),
                    is_symlink: kind.is_symlink(),
                })
            })
            .collect();
    }
    read_dir_fd(&open_folder(path)?, path)
}

pub(super) fn read_dir_names(path: &Path, limit: usize) -> io::Result<Vec<std::ffi::OsString>> {
    if crate::config::held_home_dir(path).is_none() {
        return std::fs::read_dir(path)?.take(limit).map(|entry| Ok(entry?.file_name())).collect();
    }
    list_up_to(&open_folder(path)?, limit)
}

/// The folder at `path`, opened in the held home when it is below it.
fn open_folder(path: &Path) -> io::Result<OwnedFd> {
    let at = at(path, None)?;
    // SAFETY: a valid descriptor and a NUL-terminated name. A final symlink is followed, as
    // `std::fs::read_dir` follows it.
    owned(unsafe {
        libc::openat(
            at.dirfd(),
            at.name.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC,
        )
    })
}

pub(super) fn read_dir_fd(folder: &OwnedFd, path: &Path) -> io::Result<Vec<super::DirEntry>> {
    let mut out = Vec::new();
    for name in list(folder)? {
        match read_entry_fd(folder.as_fd(), &name, path) {
            Ok(entry) => out.push(entry),
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
    }
    Ok(out)
}

pub(super) fn read_entry_fd(
    folder: BorrowedFd<'_>,
    name: &OsStr,
    _path: &Path,
) -> io::Result<super::DirEntry> {
    #[cfg(test)]
    crate::config::startup_seams::entry_stat_error(&_path.join(name))?;
    // SAFETY: an all-zero `stat` is a valid value for fstatat to fill.
    let mut stat: libc::stat = unsafe { std::mem::zeroed() };
    let c_name = c(name)?;
    // SAFETY: a valid descriptor, a NUL-terminated name and a `stat` to fill.
    check(unsafe {
        libc::fstatat(folder.as_raw_fd(), c_name.as_ptr(), &mut stat, libc::AT_SYMLINK_NOFOLLOW)
    })?;
    Ok(super::DirEntry {
        name: name.to_os_string(),
        is_file: stat.st_mode & libc::S_IFMT == libc::S_IFREG,
        is_dir: stat.st_mode & libc::S_IFMT == libc::S_IFDIR,
        is_symlink: stat.st_mode & libc::S_IFMT == libc::S_IFLNK,
    })
}

pub(super) fn hard_link(original: &Path, link: &Path) -> io::Result<()> {
    let (original, link) = (at(original, None)?, at(link, None)?);
    // SAFETY: valid descriptors (or AT_FDCWD) and NUL-terminated names; flags 0 links a
    // symlink itself, never its target.
    check(unsafe {
        libc::linkat(original.dirfd(), original.name.as_ptr(), link.dirfd(), link.name.as_ptr(), 0)
    })
    .map(drop)
}

/// Removes everything in the open folder `dir`, never through a symlink.
fn empty(dir: &OwnedFd) -> io::Result<()> {
    for name in list(dir)? {
        let c_name = c(&name)?;
        // SAFETY: a valid descriptor and a NUL-terminated name.
        let sub = owned(unsafe {
            libc::openat(
                dir.as_raw_fd(),
                c_name.as_ptr(),
                libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
            )
        });
        let flags = match sub {
            Ok(sub) => {
                empty(&sub)?;
                libc::AT_REMOVEDIR
            }
            Err(error) if matches!(error.raw_os_error(), Some(libc::ELOOP | libc::ENOTDIR)) => 0,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error),
        };
        // SAFETY: as above.
        match check(unsafe { libc::unlinkat(dir.as_raw_fd(), c_name.as_ptr(), flags) }) {
            Ok(_) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

fn directory_errno() -> Option<*mut libc::c_int> {
    // SAFETY: each function returns this thread's errno slot.
    #[cfg(any(target_vendor = "apple", target_os = "freebsd", target_os = "dragonfly"))]
    {
        Some(unsafe { libc::__error() })
    }
    #[cfg(target_os = "linux")]
    {
        Some(unsafe { libc::__errno_location() })
    }
    #[cfg(any(target_os = "android", target_os = "netbsd", target_os = "openbsd"))]
    {
        Some(unsafe { libc::__errno() })
    }
    #[cfg(not(any(
        target_vendor = "apple",
        target_os = "freebsd",
        target_os = "dragonfly",
        target_os = "linux",
        target_os = "android",
        target_os = "netbsd",
        target_os = "openbsd"
    )))]
    {
        None
    }
}

/// The names in `dir`, without `.` and `..`.
pub(super) fn list(dir: &OwnedFd) -> io::Result<Vec<std::ffi::OsString>> {
    list_up_to(dir, usize::MAX)
}

/// [`list`], stopping once `limit` names are read.
pub(super) fn list_up_to(dir: &OwnedFd, limit: usize) -> io::Result<Vec<std::ffi::OsString>> {
    // fdopendir takes the descriptor it is given; it gets its own copy.
    let copy = dir.as_fd().try_clone_to_owned()?;
    // SAFETY: a valid descriptor whose ownership passes to the stream.
    let stream = unsafe { libc::fdopendir(copy.as_raw_fd()) };
    if stream.is_null() {
        return Err(io::Error::last_os_error());
    }
    std::mem::forget(copy); // closedir closes it
    let mut names = Vec::new();
    let errno = directory_errno();
    let done = loop {
        if names.len() >= limit {
            break Ok(names);
        }
        if let Some(errno) = errno {
            // SAFETY: this thread's errno slot. Zero distinguishes EOF from a read error.
            unsafe { *errno = 0 };
        }
        // SAFETY: a valid stream; the entry is read before the next readdir.
        let entry = unsafe { libc::readdir(stream) };
        if entry.is_null() {
            let error = errno.and_then(|errno| {
                // SAFETY: this thread's errno slot, read before another syscall changes it.
                let code = unsafe { *errno };
                (code != 0).then(|| io::Error::from_raw_os_error(code))
            });
            #[cfg(test)]
            let error = crate::config::startup_seams::directory_read_error(error);
            break match error {
                Some(error) => Err(error),
                None => Ok(names),
            };
        }
        // SAFETY: d_name is NUL-terminated.
        let name = unsafe { CStr::from_ptr((*entry).d_name.as_ptr()) }.to_bytes();
        if name != b"." && name != b".." {
            names.push(OsStr::from_bytes(name).to_os_string());
        }
    };
    // SAFETY: a stream fdopendir returned, closed once.
    unsafe { libc::closedir(stream) };
    done
}
