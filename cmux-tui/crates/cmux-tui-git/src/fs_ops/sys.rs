//! Descriptor-relative system calls for the `fs-v1` owner. Every call that
//! names a file takes a directory descriptor and ONE file name (never a
//! path with `/`), so the kernel never resolves a path the resolver did not
//! check. Nothing here follows a symlink unless the caller asks for it.

use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::io;
use std::mem::MaybeUninit;
use std::os::fd::{AsRawFd, BorrowedFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::sync::{Mutex, OnceLock, PoisonError};
use std::time::{Duration, Instant};

/// Most names one directory read collects before it stops.
pub(super) const MAX_DIRECTORY_NAMES: usize = 100_000;
const STACK_C_NAME_BUF: usize = 256;
const USER_NAME_CACHE_CAP: usize = 64;
const USER_NAME_TTL: Duration = Duration::from_secs(60);

/// Invokes `f` with a NUL-terminated single path component, using a 256-byte
/// stack buffer for normal `<= 255`-byte names and spilling to `CString` only
/// when longer.
#[inline]
fn with_c_name<T>(
    name: &str,
    f: impl FnOnce(*const libc::c_char) -> io::Result<T>,
) -> io::Result<T> {
    let bytes = name.as_bytes();
    if bytes.is_empty() || bytes.contains(&b'/') || bytes.contains(&0) {
        return Err(io::Error::from_raw_os_error(libc::EINVAL));
    }
    if bytes.len() < STACK_C_NAME_BUF {
        let mut buf = [0u8; STACK_C_NAME_BUF];
        if let Some(dst) = buf.get_mut(..bytes.len()) {
            dst.copy_from_slice(bytes);
            return f(buf.as_ptr().cast());
        }
    }
    let owned = CString::new(bytes).map_err(|_| io::Error::from_raw_os_error(libc::EINVAL))?;
    f(owned.as_ptr())
}

fn check(rc: libc::c_int) -> io::Result<libc::c_int> {
    if rc < 0 { Err(io::Error::last_os_error()) } else { Ok(rc) }
}

fn owned(fd: libc::c_int) -> OwnedFd {
    // SAFETY: `fd` was just returned by a successful open call and nothing
    // else owns it.
    unsafe { OwnedFd::from_raw_fd(fd) }
}

/// Opens the directory at the absolute `path` (a canonical root), refusing
/// a symlink as its last component.
pub(super) fn open_root(path: &Path) -> io::Result<OwnedFd> {
    let path = CString::new(path.as_os_str().as_bytes())
        .map_err(|_| io::Error::from_raw_os_error(libc::EINVAL))?;
    let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    // SAFETY: `path` is a valid NUL-terminated string for the call.
    check(unsafe { libc::open(path.as_ptr(), flags) }).map(owned)
}

/// `openat(dir, name, flags | O_NOFOLLOW | O_CLOEXEC, mode)`.
pub(super) fn open_at(
    dir: BorrowedFd<'_>,
    name: &str,
    flags: libc::c_int,
    mode: u32,
) -> io::Result<OwnedFd> {
    let flags = flags | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    with_c_name(name, |ptr| {
        // SAFETY: `dir` is an open descriptor and `ptr` a NUL-terminated name.
        check(unsafe { libc::openat(dir.as_raw_fd(), ptr, flags, mode as libc::c_uint) }).map(owned)
    })
}

/// Opens the subdirectory `name` of `dir` without following a symlink.
pub(super) fn open_dir_at(dir: BorrowedFd<'_>, name: &str) -> io::Result<OwnedFd> {
    open_at(dir, name, libc::O_RDONLY | libc::O_DIRECTORY, 0)
}

/// `fstatat(dir, name, AT_SYMLINK_NOFOLLOW)`.
pub(super) fn lstat_at(dir: BorrowedFd<'_>, name: &str) -> io::Result<libc::stat> {
    with_c_name(name, |ptr| {
        let mut stat = MaybeUninit::<libc::stat>::uninit();
        // SAFETY: valid descriptor, NUL-terminated name, writable stat buffer.
        check(unsafe {
            libc::fstatat(dir.as_raw_fd(), ptr, stat.as_mut_ptr(), libc::AT_SYMLINK_NOFOLLOW)
        })?;
        // SAFETY: fstatat succeeded, so it filled the buffer.
        Ok(unsafe { stat.assume_init() })
    })
}

/// `fstat(fd)`.
pub(super) fn stat_fd(fd: BorrowedFd<'_>) -> io::Result<libc::stat> {
    let mut stat = MaybeUninit::<libc::stat>::uninit();
    // SAFETY: valid descriptor and writable stat buffer.
    check(unsafe { libc::fstat(fd.as_raw_fd(), stat.as_mut_ptr()) })?;
    // SAFETY: fstat succeeded, so it filled the buffer.
    Ok(unsafe { stat.assume_init() })
}

/// The target of the symlink `name` in `dir`.
pub(super) fn read_link_at(dir: BorrowedFd<'_>, name: &str) -> io::Result<Vec<u8>> {
    with_c_name(name, |ptr| {
        let mut buffer = vec![0u8; 4096];
        // SAFETY: valid descriptor, NUL-terminated name, writable buffer of the
        // given length.
        let read = unsafe {
            libc::readlinkat(dir.as_raw_fd(), ptr, buffer.as_mut_ptr().cast(), buffer.len())
        };
        let read = usize::try_from(read).map_err(|_| io::Error::last_os_error())?;
        if read >= buffer.len() {
            return Err(io::Error::from_raw_os_error(libc::ENAMETOOLONG));
        }
        buffer.truncate(read);
        Ok(buffer)
    })
}

/// `symlinkat(target, dir, name)`: a new symlink `name` in `dir` whose text
/// is `target`; `EEXIST` when anything is there.
pub(super) fn symlink_at(dir: BorrowedFd<'_>, name: &str, target: &str) -> io::Result<()> {
    let target = CString::new(target).map_err(|_| io::Error::from_raw_os_error(libc::EINVAL))?;
    with_c_name(name, |ptr| {
        // SAFETY: valid descriptor and NUL-terminated strings.
        check(unsafe { libc::symlinkat(target.as_ptr(), dir.as_raw_fd(), ptr) }).map(drop)
    })
}

pub(super) fn mkdir_at(dir: BorrowedFd<'_>, name: &str, mode: u32) -> io::Result<()> {
    with_c_name(name, |ptr| {
        #[allow(clippy::useless_conversion)]
        let raw_mode = libc::mode_t::try_from(mode & 0o7777).unwrap_or(0);
        // SAFETY: valid descriptor and NUL-terminated name.
        check(unsafe { libc::mkdirat(dir.as_raw_fd(), ptr, raw_mode) }).map(drop)
    })
}

/// `unlinkat(dir, name)`; `directory` removes an empty directory.
pub(super) fn unlink_at(dir: BorrowedFd<'_>, name: &str, directory: bool) -> io::Result<()> {
    let flags = if directory { libc::AT_REMOVEDIR } else { 0 };
    with_c_name(name, |ptr| {
        // SAFETY: valid descriptor and NUL-terminated name.
        check(unsafe { libc::unlinkat(dir.as_raw_fd(), ptr, flags) }).map(drop)
    })
}

/// Renames `from` to `to` inside `dir`, replacing `to`.
pub(super) fn rename_at(dir: BorrowedFd<'_>, from: &str, to: &str) -> io::Result<()> {
    let fd = dir.as_raw_fd();
    with_c_name(from, |from_ptr| {
        with_c_name(to, |to_ptr| {
            // SAFETY: valid descriptor and NUL-terminated names.
            check(unsafe { libc::renameat(fd, from_ptr, fd, to_ptr) }).map(drop)
        })
    })
}

/// Renames `from` to `to` inside `dir`; fails with `EEXIST` when `to`
/// exists, atomically where the kernel offers it.
pub(super) fn rename_no_replace(dir: BorrowedFd<'_>, from: &str, to: &str) -> io::Result<()> {
    let fd = dir.as_raw_fd();
    with_c_name(from, |from_ptr| {
        with_c_name(to, |to_ptr| {
            #[cfg(target_os = "linux")]
            {
                // The raw syscall, so musl builds (the release binaries) get the
                // atomic no-replace rename too. 1 = RENAME_NOREPLACE.
                // SAFETY: valid descriptor and NUL-terminated names; renameat2
                // takes (int, const char *, int, const char *, unsigned int).
                let rc = unsafe {
                    libc::syscall(
                        libc::SYS_renameat2,
                        libc::c_long::from(fd),
                        from_ptr,
                        libc::c_long::from(fd),
                        to_ptr,
                        1 as libc::c_uint,
                    )
                };
                if rc == 0 {
                    return Ok(());
                }
                let error = io::Error::last_os_error();
                if !matches!(error.raw_os_error(), Some(libc::ENOSYS | libc::EINVAL)) {
                    return Err(error);
                }
            }
            #[cfg(target_os = "macos")]
            {
                // SAFETY: valid descriptor and NUL-terminated names.
                let rc = unsafe { libc::renameatx_np(fd, from_ptr, fd, to_ptr, libc::RENAME_EXCL) };
                if rc == 0 {
                    return Ok(());
                }
                let error = io::Error::last_os_error();
                if error.raw_os_error() != Some(libc::ENOTSUP) {
                    return Err(error);
                }
            }
            // Fallback on file systems without atomic no-replace: check then rename.
            match lstat_at(dir, to) {
                Ok(_) => return Err(io::Error::from_raw_os_error(libc::EEXIST)),
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => return Err(error),
            }
            rename_at(dir, from, to)
        })
    })
}

pub(super) fn fsync(fd: BorrowedFd<'_>) -> io::Result<()> {
    // SAFETY: valid descriptor.
    check(unsafe { libc::fsync(fd.as_raw_fd()) }).map(drop)
}

pub(super) fn fchmod(fd: BorrowedFd<'_>, mode: u32) -> io::Result<()> {
    #[allow(clippy::useless_conversion)]
    let raw_mode = libc::mode_t::try_from(mode & 0o7777).unwrap_or(0);
    // SAFETY: valid descriptor.
    check(unsafe { libc::fchmod(fd.as_raw_fd(), raw_mode) }).map(drop)
}

/// Bytes an unprivileged writer may still use on the file system of `fd`.
pub(super) fn available_bytes(fd: BorrowedFd<'_>) -> io::Result<u64> {
    let mut stat = MaybeUninit::<libc::statvfs>::uninit();
    // SAFETY: valid descriptor and writable statvfs buffer.
    check(unsafe { libc::fstatvfs(fd.as_raw_fd(), stat.as_mut_ptr()) })?;
    // SAFETY: fstatvfs succeeded, so it filled the buffer.
    let stat = unsafe { stat.assume_init() };
    #[allow(clippy::useless_conversion)]
    Ok(u64::from(stat.f_bavail).saturating_mul(u64::from(stat.f_frsize)))
}

/// Why a directory read stopped early.
#[derive(Debug)]
pub(super) enum ReadDirError {
    Io(io::Error),
    /// More than [`MAX_DIRECTORY_NAMES`] names.
    TooMany,
}

/// The names in the directory `dir` (not `.` and `..`), in the order the
/// file system returns them.
pub(super) fn read_dir_names(dir: BorrowedFd<'_>) -> Result<Vec<Vec<u8>>, ReadDirError> {
    // SAFETY: valid descriptor; F_DUPFD_CLOEXEC returns a new descriptor.
    let copy = check(unsafe { libc::fcntl(dir.as_raw_fd(), libc::F_DUPFD_CLOEXEC, 0) })
        .map_err(ReadDirError::Io)?;
    // SAFETY: `copy` is an open directory descriptor that fdopendir takes
    // ownership of on success.
    let stream = unsafe { libc::fdopendir(copy) };
    if stream.is_null() {
        let error = io::Error::last_os_error();
        drop(owned(copy));
        return Err(ReadDirError::Io(error));
    }
    let _close = CloseDir(stream);
    // SAFETY: `stream` is a valid directory stream.
    unsafe { libc::rewinddir(stream) };
    let mut names = Vec::new();
    loop {
        // SAFETY: `stream` is a valid directory stream.
        let entry = unsafe { libc::readdir(stream) };
        if entry.is_null() {
            return Ok(names);
        }
        // SAFETY: readdir returned a valid entry whose d_name is
        // NUL-terminated and lives until the next readdir call.
        let name = unsafe { CStr::from_ptr((*entry).d_name.as_ptr()) }.to_bytes();
        if name == b"." || name == b".." {
            continue;
        }
        if names.len() >= MAX_DIRECTORY_NAMES {
            return Err(ReadDirError::TooMany);
        }
        names.push(name.to_vec());
    }
}

struct CloseDir(*mut libc::DIR);

impl Drop for CloseDir {
    fn drop(&mut self) {
        // SAFETY: the stream is open and closed only here.
        unsafe { libc::closedir(self.0) };
    }
}

/// The login name of `uid`, cached with a short TTL so repeated `fs.stat` calls
/// avoid re-reading `/etc/passwd` via `getpwuid_r`; lookup failures are not cached.
pub(super) fn user_name(uid: u32) -> Option<String> {
    static CACHE: OnceLock<Mutex<HashMap<u32, (String, Instant)>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    let now = Instant::now();
    if let Some((name, cached_at)) = cache.lock().unwrap_or_else(PoisonError::into_inner).get(&uid)
        && now.saturating_duration_since(*cached_at) < USER_NAME_TTL
    {
        return Some(name.clone());
    }
    let resolved = lookup_user_name(uid)?;
    let mut guard = cache.lock().unwrap_or_else(PoisonError::into_inner);
    if guard.len() >= USER_NAME_CACHE_CAP {
        guard.retain(|_, (_, cached_at)| now.saturating_duration_since(*cached_at) < USER_NAME_TTL);
        if guard.len() >= USER_NAME_CACHE_CAP {
            guard.clear();
        }
    }
    guard.insert(uid, (resolved.clone(), now));
    Some(resolved)
}

fn lookup_user_name(uid: u32) -> Option<String> {
    let mut stack = [0 as libc::c_char; 1024];
    let mut record = MaybeUninit::<libc::passwd>::uninit();
    let mut found: *mut libc::passwd = std::ptr::null_mut();
    // SAFETY: valid pointers and buffer length for getpwuid_r.
    let rc = unsafe {
        libc::getpwuid_r(
            uid as libc::uid_t,
            record.as_mut_ptr(),
            stack.as_mut_ptr(),
            stack.len(),
            &mut found,
        )
    };
    if rc == 0 {
        if found.is_null() {
            return None;
        }
        // SAFETY: getpwuid_r succeeded, so pw_name points into `stack`.
        let name = unsafe { CStr::from_ptr((*found).pw_name) };
        return name.to_str().ok().map(str::to_owned);
    }
    if rc != libc::ERANGE {
        return None;
    }
    let mut buffer = vec![0 as libc::c_char; 4096];
    // SAFETY: every pointer is valid for the call and buffer length matches.
    let rc = unsafe {
        libc::getpwuid_r(
            uid as libc::uid_t,
            record.as_mut_ptr(),
            buffer.as_mut_ptr(),
            buffer.len(),
            &mut found,
        )
    };
    if rc != 0 || found.is_null() {
        return None;
    }
    // SAFETY: getpwuid_r succeeded, so pw_name points into `buffer`.
    let name = unsafe { CStr::from_ptr((*found).pw_name) };
    name.to_str().ok().map(str::to_owned)
}

/// Random lowercase hex of `bytes` bytes (temporary names, listing ids).
pub(super) fn random_hex(bytes: usize) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut stack = [0u8; 32];
    let mut heap = Vec::new();
    let buf: &mut [u8] = if let Some(slice) = stack.get_mut(..bytes) {
        slice
    } else {
        heap.resize(bytes, 0);
        &mut heap
    };
    if getrandom::fill(buf).is_err() {
        // A unique fallback: O_EXCL still refuses a collision.
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |elapsed| elapsed.as_nanos());
        return format!("{nanos:x}{:x}", std::process::id());
    }
    let mut out = String::with_capacity(bytes.saturating_mul(2));
    for &byte in buf.iter() {
        if let Some(&hi) = HEX.get(usize::from(byte >> 4)) {
            out.push(char::from(hi));
        }
        if let Some(&lo) = HEX.get(usize::from(byte & 0x0f)) {
            out.push(char::from(lo));
        }
    }
    out
}
