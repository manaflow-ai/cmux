//! Removes a folder that another machine filled: item by item, each through the open folder that
//! holds it. No path is read twice and no link is followed, so what a link in it names is not
//! touched, also when the item must first be made removable.

use std::ffi::{CStr, CString};
use std::io::{Error, ErrorKind, Result};
use std::os::fd::{AsRawFd as _, FromRawFd as _, OwnedFd};
use std::os::unix::ffi::OsStrExt as _;
use std::path::Path;

/// A folder by what it is, not by its name.
type Id = (libc::dev_t, libc::ino_t);

/// A folder on the way down: its name in the one above, that one, and the folders in it that are
/// still there.
struct Step {
    name: CString,
    above: Id,
    folders: Vec<CString>,
}

/// Removes `folder` with all in it, also what an access rule, a flag or a mode in it forbids to
/// remove. At most four descriptors are open at a time, however deep it is.
pub(super) fn remove(folder: &Path) -> Result<()> {
    let (Some(above), Some(name)) = (folder.parent(), folder.file_name()) else {
        return Err(ErrorKind::InvalidInput.into());
    };
    let name = CString::new(name.as_bytes())?;
    let mut at: OwnedFd = match std::fs::File::open(above) {
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(()),
        opened => opened?.into(),
    };
    match kind(&at, &name, false) {
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e),
        Ok(false) => return unlink(&at, &name, 0, false),
        Ok(true) => {}
    }
    let mut way: Vec<Step> = Vec::new();
    let mut next = Some(name);
    loop {
        if let Some(name) = next.take() {
            let above = id(&at)?;
            at = enter(&at, &name)?;
            let mut folders = Vec::new();
            for name in names(&at)? {
                if kind(&at, &name, true)? {
                    folders.push(name);
                } else {
                    unlink(&at, &name, 0, true)?;
                }
            }
            way.push(Step { name, above, folders });
        }
        let Some(step) = way.last_mut() else { return Ok(()) };
        next = step.folders.pop();
        if next.is_none()
            && let Some(done) = way.pop()
        {
            // With no right to search it, not even its own way up is open.
            let up = || open(&at, c"..", libc::O_RDONLY | libc::O_DIRECTORY);
            at = up().or_else(|_| loosen_open(&at).and_then(|()| up()))?;
            if id(&at)? != done.above {
                return Err(Error::other("a folder was moved while it was removed"));
            }
            unlink(&at, &done.name, libc::AT_REMOVEDIR, !way.is_empty())?;
        }
    }
}

/// Opens the folder `name` in `at`; never through a link.
fn enter(at: &OwnedFd, name: &CStr) -> Result<OwnedFd> {
    let flags = libc::O_RDONLY | libc::O_DIRECTORY;
    match open(at, name, flags) {
        Err(e) if e.kind() == ErrorKind::PermissionDenied => {
            loosen(at, name)?;
            open(at, name, flags)
        }
        opened => opened,
    }
}

/// `ours`: the folder `at` is to be removed too, so it may be made to let the item go. The one
/// that holds the whole is the person's.
fn unlink(at: &OwnedFd, name: &CStr, flags: libc::c_int, ours: bool) -> Result<()> {
    // SAFETY: an open descriptor and a name that ends with a zero byte.
    let once = || check(unsafe { libc::unlinkat(at.as_raw_fd(), name.as_ptr(), flags) }).map(drop);
    match once() {
        Err(e) if e.kind() == ErrorKind::PermissionDenied => {
            // Its own rule or flag, or the folder's.
            if ours {
                let _ = loosen_open(at);
            }
            let _ = loosen(at, name);
            once()
        }
        done => done,
    }
}

/// Takes the flags and access rules of the item `name` in `at`, and gives its owner all of it. A
/// Mac opens no folder that its rules shut, also not to change them, so there it goes by the name
/// in the open folder. A link is not followed.
#[cfg(target_os = "macos")]
fn loosen(at: &OwnedFd, name: &CStr) -> Result<()> {
    /// `kauth_filesec` with no list of rules.
    #[repr(C)]
    struct NoRules {
        offset: i32,
        length: u32,
        magic: u32,
        owner_and_group: [u32; 8],
        rules: u32,
        flags: u32,
    }
    let mut none = NoRules {
        offset: 8,
        length: 44,
        magic: 0x012c_c16d,
        owner_and_group: [0; 8],
        rules: u32::MAX,
        flags: 0,
    };
    let mut flags = 0u32;
    let set = |attribute, value: *mut libc::c_void, size| {
        // SAFETY: a zeroed `attrlist` names no attribute.
        let mut list: libc::attrlist = unsafe { std::mem::zeroed() };
        list.bitmapcount = libc::ATTR_BIT_MAP_COUNT;
        list.commonattr = attribute;
        let (fd, list) = (at.as_raw_fd(), (&raw mut list).cast());
        // SAFETY: an open descriptor, a name that ends with a zero byte, and `size` bytes that
        // hold what the one attribute of the list takes.
        check(unsafe {
            libc::setattrlistat(fd, name.as_ptr(), list, value, size, libc::FSOPT_NOFOLLOW)
        })
    };
    // The flags first: one can shut the rules.
    let _ = set(libc::ATTR_CMN_FLAGS, (&raw mut flags).cast(), size_of::<u32>());
    let (rules, size) = ((&raw mut none).cast(), size_of::<NoRules>());
    let _ = set(libc::ATTR_CMN_EXTENDED_SECURITY, rules, size);
    // SAFETY: an open descriptor and a name that ends with a zero byte.
    let mode = libc::AT_SYMLINK_NOFOLLOW;
    check(unsafe { libc::fchmodat(at.as_raw_fd(), name.as_ptr(), 0o700, mode) }).map(drop)
}

/// The same for the open folder `at` itself.
#[cfg(target_os = "macos")]
fn loosen_open(at: &OwnedFd) -> Result<()> {
    unsafe extern "C" {
        fn acl_init(count: libc::c_int) -> *mut libc::c_void;
        fn acl_set_fd(fd: libc::c_int, acl: *mut libc::c_void) -> libc::c_int;
        fn acl_free(object: *mut libc::c_void) -> libc::c_int;
    }
    let fd = at.as_raw_fd();
    // SAFETY: `fd` is open; the empty list is freed once, after its only use.
    unsafe {
        libc::fchflags(fd, 0);
        let none = acl_init(1);
        if !none.is_null() {
            acl_set_fd(fd, none);
            acl_free(none);
        }
        check(libc::fchmod(fd, 0o700)).map(drop)
    }
}

/// Gives the owner all of the folder `name` in `at`. A link is not followed.
#[cfg(not(target_os = "macos"))]
fn loosen(at: &OwnedFd, name: &CStr) -> Result<()> {
    let folder = open(at, name, libc::O_PATH)?;
    if !is_folder(&folder)? {
        return Ok(());
    }
    // One opened with `O_PATH` takes no `fchmod`; this names the same open folder.
    let held = CString::new(format!("/proc/self/fd/{}", folder.as_raw_fd()))?;
    // SAFETY: the name ends with a zero byte.
    check(unsafe { libc::chmod(held.as_ptr(), 0o700) }).map(drop)
}

/// The same for the open folder `at` itself.
#[cfg(not(target_os = "macos"))]
fn loosen_open(at: &OwnedFd) -> Result<()> {
    // SAFETY: an open descriptor.
    check(unsafe { libc::fchmod(at.as_raw_fd(), 0o700) }).map(drop)
}

fn open(at: &OwnedFd, name: &CStr, flags: libc::c_int) -> Result<OwnedFd> {
    // SAFETY: an open descriptor and a name that ends with a zero byte; what it opens is owned at
    // once.
    unsafe {
        let flags = flags | libc::O_NOFOLLOW | libc::O_CLOEXEC;
        Ok(OwnedFd::from_raw_fd(check(libc::openat(at.as_raw_fd(), name.as_ptr(), flags))?))
    }
}

fn check(done: libc::c_int) -> Result<libc::c_int> {
    if done < 0 { Err(Error::last_os_error()) } else { Ok(done) }
}

fn stat(at: &OwnedFd) -> Result<libc::stat> {
    // SAFETY: a zeroed `stat` is a value of this plain struct, and the call fills it.
    unsafe {
        let mut found: libc::stat = std::mem::zeroed();
        check(libc::fstat(at.as_raw_fd(), &raw mut found))?;
        Ok(found)
    }
}

fn id(at: &OwnedFd) -> Result<Id> {
    stat(at).map(|found| (found.st_dev, found.st_ino))
}

#[cfg(not(target_os = "macos"))]
fn is_folder(at: &OwnedFd) -> Result<bool> {
    stat(at).map(|found| found.st_mode & libc::S_IFMT == libc::S_IFDIR)
}

/// Whether `name` in `at` is a folder; a link is none. `ours` as in [`unlink`].
fn kind(at: &OwnedFd, name: &CStr, ours: bool) -> Result<bool> {
    let look = || {
        // SAFETY: as in `stat`, with a name that ends with a zero byte.
        let (done, found) = unsafe {
            let mut found: libc::stat = std::mem::zeroed();
            let flags = libc::AT_SYMLINK_NOFOLLOW;
            (libc::fstatat(at.as_raw_fd(), name.as_ptr(), &raw mut found, flags), found)
        };
        check(done).map(|_| found.st_mode & libc::S_IFMT == libc::S_IFDIR)
    };
    match look() {
        Err(e) if ours && e.kind() == ErrorKind::PermissionDenied => {
            loosen_open(at)?;
            look()
        }
        found => found,
    }
}

/// The names in the open folder `at`.
fn names(at: &OwnedFd) -> Result<Vec<CString>> {
    let copy = at.try_clone()?;
    // SAFETY: `fdopendir` owns the copy from here and `closedir` closes it; each entry is read
    // before the next one is asked for.
    unsafe {
        let stream = libc::fdopendir(copy.as_raw_fd());
        if stream.is_null() {
            return Err(Error::last_os_error());
        }
        std::mem::forget(copy);
        libc::rewinddir(stream);
        let mut names = Vec::new();
        loop {
            let entry = libc::readdir(stream);
            if entry.is_null() {
                break;
            }
            let name = CStr::from_ptr((*entry).d_name.as_ptr());
            if !matches!(name.to_bytes(), b"." | b"..") {
                names.push(name.to_owned());
            }
        }
        libc::closedir(stream);
        Ok(names)
    }
}
