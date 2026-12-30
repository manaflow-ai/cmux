//! Filesystem supervision for Linux remote-chain commands.
//! Every mutation holds the same process-wide
//! mutex and per-uid flock through resolve/check/perform, across all supervisors.
//! Bwrap supplies read-only mounts and masks; this is not a standalone sandbox.
//! Activation requires A2 to reject mounts under writable roots that are not
//! whole filesystems, and G1 to reject group/world-writable roots. Shared-root
//! resolve/check/perform serialization across daemon processes belongs to E1b/F.
//! Stricter than Seatbelt: only the filesystem allowlist below is supported;
//! casefold directories and unverified flags on ext4/f2fs/tmpfs are refused.
//! Device filesystems are traversed only for the existing /dev aliases/devices.
//! Stricter: non-UTF-8 paths and anonymous/deleted proc-fd targets are refused.
//! Opens use O_NONBLOCK while acquiring the fd (a FIFO without a reader fails
//! ENXIO); the requested blocking mode is restored before handing it over.
//! Only regular files, FIFOs and character devices 1:{3,5,7,8,9} may be reopened
//! for writes (plus directories for O_TMPFILE). No tty or block-device opens.
//! Unlike native open, policy-permitted O_TRUNC may take effect before ADDFD
//! reports EMFILE. Creation is exclusive and rolled back on delivery failure
//! only while the name still addresses our inode; no placeholder fd is injected.
#![allow(dead_code)]

use super::{lookup, rules::WritePolicy};
use libc::*;
use std::{
    collections::VecDeque,
    ffi::CString,
    io,
    os::fd::{AsRawFd, BorrowedFd, FromRawFd, OwnedFd, RawFd},
    path::Path,
};

mod locking;
mod mutations;

type Result<T> = std::result::Result<T, i32>;
fn error() -> i32 {
    io::Error::last_os_error().raw_os_error().unwrap_or(EACCES)
}
fn checked(rc: i32) -> Result<i32> {
    if rc < 0 { Err(error()) } else { Ok(rc) }
}

const STACK_PATH_MAX: usize = 4096;

#[inline]
pub(super) fn reg_u32(v: u64) -> u32 {
    u32::try_from(v & u64::from(u32::MAX)).unwrap_or(0)
}

#[inline]
pub(super) fn reg_i32(v: u64) -> i32 {
    reg_u32(v).cast_signed()
}

#[inline]
pub(super) fn checked_long(rc: c_long) -> Result<i32> {
    if rc < 0 { Err(error()) } else { i32::try_from(rc).map_err(|_| EOVERFLOW) }
}

/// Runs `f` with a NUL-terminated C string pointer backed by a stack buffer for
/// paths < 4096 bytes (eliminating heap `CString` allocations on every path step).
#[inline]
fn with_cstr<T>(path: &str, f: impl FnOnce(*const c_char) -> T) -> Result<T> {
    let raw = path.as_bytes();
    if raw.contains(&0) {
        return Err(EACCES);
    }
    if raw.len() < STACK_PATH_MAX {
        let mut stack = [0u8; STACK_PATH_MAX];
        if let Some(dst) = stack.get_mut(..raw.len()) {
            dst.copy_from_slice(raw);
        }
        return Ok(f(stack.as_ptr().cast()));
    }
    let cstr = CString::new(raw).map_err(|_| EACCES)?;
    Ok(f(cstr.as_ptr()))
}

// All syscall pointers below refer to live NUL-terminated strings, initialized C-layout
// structs, or sized buffers. Returned descriptors become owned exactly once.
fn open_at(dir: RawFd, path: &str, flags: i32, mode: u32) -> Result<OwnedFd> {
    let rc = with_cstr(path, |ptr| unsafe { openat(dir, ptr, flags | O_CLOEXEC, mode) })?;
    let fd = checked(rc)?;
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

fn stat(fd: RawFd) -> Result<stat> {
    let mut out = unsafe { std::mem::zeroed() };
    checked(unsafe { fstat(fd, &mut out) }).map_err(|_| EACCES)?;
    Ok(out)
}

fn link_at(dir: RawFd, path: &str) -> Result<String> {
    let mut buf = [0u8; STACK_PATH_MAX];
    let rc =
        with_cstr(path, |ptr| unsafe { readlinkat(dir, ptr, buf.as_mut_ptr().cast(), buf.len()) })?;
    if rc < 0 {
        return Err(error());
    }
    let n = usize::try_from(rc).map_err(|_| EACCES)?;
    if n == buf.len() {
        return Err(ENAMETOOLONG);
    }
    std::str::from_utf8(buf.get(..n).unwrap_or_default()).map(str::to_owned).map_err(|_| EACCES)
}

/// Reads each target byte at most once; stops at NUL, PATH_MAX, or read error.
fn copy_path(pid: u32, address: u64) -> Result<String> {
    let pid_i32 = i32::try_from(pid).map_err(|_| EFAULT)?;
    let mut buf = [0u8; STACK_PATH_MAX];
    let mut used = 0usize;
    while used < buf.len() {
        let local = iovec {
            iov_base: buf.get_mut(used..).unwrap_or_default().as_mut_ptr().cast(),
            iov_len: buf.len().saturating_sub(used),
        };
        let remote = iovec {
            iov_base: address.checked_add(used as u64).ok_or(EFAULT)? as *mut c_void,
            iov_len: local.iov_len,
        };
        let n = unsafe { process_vm_readv(pid_i32, &local, 1, &remote, 1, 0) };
        if n <= 0 {
            return Err(EFAULT);
        }
        let n_usize = usize::try_from(n).map_err(|_| EFAULT)?;
        let end = used.saturating_add(n_usize);
        if let Some(nul) = buf.get(used..end).unwrap_or_default().iter().position(|b| *b == 0) {
            return std::str::from_utf8(buf.get(..used.saturating_add(nul)).unwrap_or_default())
                .map(str::to_owned)
                .map_err(|_| EACCES);
        }
        used = end;
    }
    Err(ENAMETOOLONG)
}

fn components(path: &str) -> VecDeque<String> {
    path.split('/').filter(|s| !s.is_empty()).map(str::to_owned).collect()
}

struct Resolved {
    parent: OwnedFd,
    name: String,
    logical: String,
    object: Option<OwnedFd>,
    directory_required: bool,
}

/// Consumes components; symlink expansion is capped at 40. `..` pops only
/// held directories and cannot leave root. Procfs is recognized by fstatfs,
/// including mounts reached through aliases. Symlinks are read through their
/// pinned O_PATH fd, never through a mutable directory entry a second time.
/// Relative starts, and `/proc/<self>/fd/N/<rest>` with N a directory, use one
/// additional absolute walk to verify cwd/dirfd identity; that walk is nested
/// and never expands a proc-fd directory itself, so the recursion is one level.
fn resolve(task: RawFd, dir: i32, path: &str, flags: i32, nspid: &str) -> Result<Resolved> {
    resolve_inner(task, dir, path, flags, nspid, &directory_flags, true, false)
}

fn proc_fd_number(name: &str) -> Result<u32> {
    if name.is_empty()
        || name.len() > 10
        || (name.len() > 1 && name.starts_with('0'))
        || !name.bytes().all(|byte| byte.is_ascii_digit())
    {
        return Err(ENOENT);
    }
    name.parse::<i32>().ok().and_then(|fd| u32::try_from(fd).ok()).ok_or(ENOENT)
}

// O_PATH descriptors cannot receive GETFLAGS; reopen the pinned directory.
fn directory_flags(fd: RawFd) -> Result<c_long> {
    let readable = open_at(fd, ".", O_RDONLY | O_DIRECTORY | O_NONBLOCK, 0).map_err(|_| EACCES)?;
    let mut flags: c_long = 0;
    checked(unsafe { ioctl(readable.as_raw_fd(), FS_IOC_GETFLAGS, &mut flags) })?;
    Ok(flags)
}

// The injectable reader makes casefold enforcement testable on ordinary CI disks.
fn resolve_with_flags(
    task: RawFd,
    dir: i32,
    path: &str,
    flags: i32,
    nspid: &str,
    read_flags: &dyn Fn(RawFd) -> Result<c_long>,
) -> Result<Resolved> {
    resolve_inner(task, dir, path, flags, nspid, read_flags, false, false)
}

// One flag per caller kind; a struct would only rename the same eight values.
#[allow(clippy::too_many_arguments)]
fn resolve_inner(
    task: RawFd,
    dir: i32,
    path: &str,
    flags: i32,
    nspid: &str,
    read_flags: &dyn Fn(RawFd) -> Result<c_long>,
    verify_filesystem: bool,
    nested: bool,
) -> Result<Resolved> {
    if path.is_empty() {
        return Err(ENOENT);
    }
    let root = open_at(task, "root", O_PATH | O_DIRECTORY, 0).map_err(|_| EACCES)?;
    let check_directory = |fd: RawFd, fs_magic: Option<u64>, device_route: bool| {
        let magic = match fs_magic {
            Some(m) => m,
            None => {
                let mut fs: statfs = unsafe { std::mem::zeroed() };
                checked(unsafe { fstatfs(fd, &mut fs) }).map_err(|_| EACCES)?;
                lookup::fs_magic(fs.f_type)
            }
        };
        if verify_filesystem {
            let verified =
                lookup::verify_dir_with_magic(unsafe { BorrowedFd::borrow_raw(fd) }, magic);
            if verified.is_ok() {
                return Ok(());
            }
            // devtmpfs may lack FS_IOC_GETFLAGS. It is allowed only on the
            // already-special-cased /dev routes; all other mounts fail closed.
            if device_route && magic == 0x0102_1994 {
                return Ok(());
            }
            return Err(EACCES);
        }
        lookup::classify(magic, read_flags(fd), Err(ENOTTY)).map_err(|reason| {
            eprintln!("sandbox directory refused: {reason}");
            EACCES
        })
    };
    check_directory(root.as_raw_fd(), None, false)?;
    // The rooted path of the task's cwd or one of its directory fds (`at` is
    // "cwd" or "fd/N"), verified by one absolute walk that must reach the same
    // inode. That walk is `nested`: it never expands a proc-fd directory
    // prefix itself, so this recursion is at most one level deep.
    let held_directory = |at: &str| -> Result<String> {
        let actual = open_at(task, at, O_PATH, 0).map_err(|_| EACCES)?;
        let actual = stat(actual.as_raw_fd())?;
        if actual.st_mode & S_IFMT != S_IFDIR {
            return Err(ENOTDIR);
        }
        let current = link_at(task, at).map_err(|_| EACCES)?;
        if !current.starts_with('/') || current.ends_with(" (deleted)") {
            return Err(EACCES);
        }
        let walked = resolve_inner(
            task,
            AT_FDCWD,
            &current,
            O_DIRECTORY,
            nspid,
            read_flags,
            verify_filesystem,
            true,
        )?;
        let pin = open_at(walked.parent.as_raw_fd(), &walked.name, O_PATH | O_NOFOLLOW, 0)?;
        let walked_stat = stat(pin.as_raw_fd())?;
        if (actual.st_dev, actual.st_ino) != (walked_stat.st_dev, walked_stat.st_ino) {
            return Err(EACCES);
        }
        Ok(walked.logical)
    };
    let mut directory_required = path.ends_with('/');
    let start = if path.starts_with('/') {
        path.to_owned()
    } else {
        let at = if dir == AT_FDCWD { "cwd".to_owned() } else { format!("fd/{dir}") };
        format!("{}/{path}", held_directory(&at)?)
    };
    let mut queue = components(&start);
    let mut stack = vec![root];
    let mut logical = std::path::PathBuf::from("/");
    let mut links = 0usize;
    let mut magic = None;
    while let Some(name) = queue.pop_front() {
        if name == "." {
            continue;
        }
        if name == ".." {
            if stack.len() > 1 {
                stack.pop();
                logical.pop();
            }
            continue;
        }
        let parent = stack.last().ok_or(EACCES)?.as_raw_fd();
        let target = logical.join(&name);
        let pin = match open_at(parent, &name, O_PATH | O_NOFOLLOW, 0) {
            Ok(fd) => fd,
            Err(ENOENT) if queue.is_empty() && magic.is_none() => {
                return Ok(Resolved {
                    parent: stack.pop().ok_or(EACCES)?,
                    name,
                    logical: target.to_str().ok_or(EACCES)?.into(),
                    object: None,
                    directory_required,
                });
            }
            Err(e) => return Err(e),
        };
        let mut fs: statfs = unsafe { std::mem::zeroed() };
        checked(unsafe { fstatfs(pin.as_raw_fd(), &mut fs) }).map_err(|_| EACCES)?;
        // libc's statfs field and PROC_SUPER_MAGIC use architecture-dependent
        // integer aliases; normalize both before comparing across Linux ABIs.
        let pin_magic = lookup::fs_magic(fs.f_type);
        #[allow(clippy::useless_conversion)]
        let is_proc = i64::try_from(fs.f_type).map_err(|_| EACCES)?
            == i64::try_from(PROC_SUPER_MAGIC).map_err(|_| EACCES)?;
        if is_proc {
            let (Some(first), Some(second), Some(fd)) = (queue.front(), queue.get(1), queue.get(2))
            else {
                return Err(EACCES);
            };
            if target != Path::new("/proc")
                || queue.len() < 3
                || magic.is_some()
                || !matches!(first.as_str(), "self" | "thread-self") && *first != nspid
                || *second != "fd"
            {
                return Err(EACCES);
            }
            let number = proc_fd_number(fd)?;
            if queue.len() > 3 {
                // `/proc/self/fd/N/rest` (Claude Code's scratch folders): the
                // rest is relative to directory fd N, exactly like
                // `openat(N, rest)`. The fd's real path is verified by inode
                // and the whole path is walked again from root, so policy sees
                // only where the walk lands, never this spelling. Each
                // expansion counts as a symlink, bounding loops through it.
                links = links.saturating_add(1);
                if nested || links > 40 {
                    return Err(if nested { EACCES } else { ELOOP });
                }
                let held = held_directory(&format!("fd/{number}"))?;
                let mut next = components(&held);
                next.extend(queue.drain(3..));
                queue = next;
                stack.truncate(1);
                logical = "/".into();
                continue;
            }
            if flags & O_NOFOLLOW != 0 {
                return Err(EACCES);
            }
            let object = open_at(task, &format!("fd/{number}"), O_PATH, 0)?;
            let current = link_at(AT_FDCWD, &format!("/proc/self/fd/{}", object.as_raw_fd()))
                .map_err(|_| EACCES)?;
            if !current.starts_with('/') || current.ends_with(" (deleted)") {
                return Err(EACCES);
            }
            magic = Some(object);
            queue = components(&current);
            stack.truncate(1);
            logical = "/".into();
            continue;
        }
        let metadata = stat(pin.as_raw_fd())?;
        if metadata.st_mode & S_IFMT == S_IFLNK {
            // Mutation operations address a directory entry without following it.
            if queue.is_empty() && flags & (O_PATH | O_NOFOLLOW) == (O_PATH | O_NOFOLLOW) {
                if directory_required {
                    return Err(ENOTDIR);
                }
                return Ok(Resolved {
                    parent: stack.pop().ok_or(EACCES)?,
                    name,
                    logical: target.to_str().ok_or(EACCES)?.into(),
                    object: None,
                    directory_required,
                });
            }
            if queue.is_empty() && flags & O_NOFOLLOW != 0 {
                return Err(ELOOP);
            }
            if queue.is_empty() && flags & (O_CREAT | O_EXCL) == (O_CREAT | O_EXCL) {
                return Err(EEXIST);
            }
            links = links.saturating_add(1);
            if links > 40 {
                return Err(ELOOP);
            }
            let target = link_at(pin.as_raw_fd(), "")?;
            if queue.is_empty() && target.ends_with('/') {
                directory_required = true;
            }
            if target.starts_with('/') {
                stack.truncate(1);
                logical = "/".into();
            }
            let mut next = components(&target);
            next.append(&mut queue);
            queue = next;
            continue;
        }
        if metadata.st_mode & S_IFMT == S_IFDIR {
            let device_route = target == Path::new("/dev")
                && (queue.is_empty()
                    || (queue.len() == 1
                        && matches!(
                            queue.front().map(String::as_str),
                            Some(
                                "null"
                                    | "zero"
                                    | "full"
                                    | "random"
                                    | "urandom"
                                    | "tty"
                                    | "stdout"
                                    | "stderr"
                            )
                        ))
                    || (queue.len() >= 2 && queue.front().is_some_and(|c| c == "fd")));
            check_directory(pin.as_raw_fd(), Some(pin_magic), device_route)?;
        } else if queue.is_empty() && directory_required {
            return Err(ENOTDIR);
        }
        logical = target;
        if queue.is_empty() {
            if let Some(original) = magic {
                let original = stat(original.as_raw_fd())?;
                if (original.st_dev, original.st_ino) != (metadata.st_dev, metadata.st_ino) {
                    return Err(EACCES);
                }
                // Reopen the walked object: its mount is the sandbox's mount,
                // even if the inherited target fd came from a writable host bind.
                return Ok(Resolved {
                    parent: stack.pop().ok_or(EACCES)?,
                    name,
                    logical: logical.to_str().ok_or(EACCES)?.into(),
                    object: Some(pin),
                    directory_required,
                });
            }
            return Ok(Resolved {
                parent: stack.pop().ok_or(EACCES)?,
                name,
                logical: logical.to_str().ok_or(EACCES)?.into(),
                object: None,
                directory_required,
            });
        }
        if metadata.st_mode & S_IFMT != S_IFDIR {
            return Err(ENOTDIR);
        }
        stack.push(pin);
    }
    if magic.is_some() {
        return Err(EACCES);
    }
    Ok(Resolved {
        parent: stack.pop().ok_or(EACCES)?,
        name: ".".into(),
        logical: logical.to_str().ok_or(EACCES)?.into(),
        object: None,
        directory_required,
    })
}

fn arguments(data: &seccomp_data) -> Result<(i32, u64, i32, u32)> {
    let a = data.args;
    if data.nr as c_long == SYS_openat {
        return Ok((reg_i32(a[0]), a[1], reg_i32(a[2]), reg_u32(a[3])));
    }
    #[cfg(target_arch = "x86_64")]
    {
        const SYS_OPEN: c_long = SYS_open;
        const SYS_CREAT: c_long = SYS_creat;
        match data.nr as c_long {
            n if n == SYS_OPEN => return Ok((AT_FDCWD, a[0], reg_i32(a[1]), reg_u32(a[2]))),
            n if n == SYS_CREAT => {
                return Ok((AT_FDCWD, a[0], O_WRONLY | O_CREAT | O_TRUNC, reg_u32(a[1])));
            }
            _ => {}
        }
    }
    Err(EACCES)
}

fn valid_errno(errno: i32) -> Result<bool> {
    match errno {
        EINTR => Ok(true),
        ENOENT => Ok(false),
        _ => Err(EACCES),
    }
}

/// Checks the notification id, retrying EINTR until the stop fd is readable.
fn valid(fd: RawFd, id: &u64, stop: RawFd) -> Result<bool> {
    loop {
        if unsafe { ioctl(fd, SECCOMP_IOCTL_NOTIF_ID_VALID, id) } == 0 {
            return Ok(true);
        }
        let errno = error();
        match valid_errno(errno) {
            Ok(true) => {
                let mut pollfd = pollfd { fd: stop, events: POLLIN, revents: 0 };
                let rc = unsafe { poll(&mut pollfd, 1, 10) };
                if rc < 0 && error() != EINTR {
                    return Err(EACCES);
                }
                if pollfd.revents & POLLIN != 0 {
                    return Err(ECANCELED);
                }
            }
            Ok(false) => return Ok(false),
            Err(errno) => return Err(errno),
        }
    }
}

fn reject_write_device(mode: mode_t, rdev: dev_t) -> Result<()> {
    match mode & S_IFMT {
        S_IFREG | S_IFIFO => Ok(()),
        S_IFDIR => Err(EISDIR),
        S_IFLNK => Err(ELOOP),
        S_IFCHR if [3, 5, 7, 8, 9].iter().any(|minor| rdev == makedev(1, *minor)) => Ok(()),
        _ => Err(EACCES),
    }
}

fn open_mode(mode: u32, _mask: u32) -> u32 {
    mode
}

/// Pins and inspects the inode actually reopened. A competing creator gets
/// one retry (two attempts total), then EAGAIN. The test hook models a leaf
/// replacement after inspection; it cannot redirect the pinned proc-fd reopen.
fn open_leaf(
    resolved: &Resolved,
    flags: i32,
    mode: u32,
    after_inspect: impl FnOnce(),
) -> Result<(OwnedFd, bool)> {
    let mut hook = Some(after_inspect);
    for attempt in 0..2 {
        let pin = match resolved.object.as_ref() {
            Some(object) => object.try_clone().map_err(|_| EACCES),
            None => open_at(resolved.parent.as_raw_fd(), &resolved.name, O_PATH | O_NOFOLLOW, 0),
        };
        match pin {
            Ok(pin) => {
                if flags & (O_CREAT | O_EXCL) == (O_CREAT | O_EXCL) {
                    return Err(EEXIST);
                }
                let info = stat(pin.as_raw_fd())?;
                let tmpfile = flags & O_TMPFILE == O_TMPFILE;
                if !tmpfile || info.st_mode & S_IFMT != S_IFDIR {
                    reject_write_device(info.st_mode, info.st_rdev)?;
                }
                if let Some(hook) = hook.take() {
                    hook();
                }
                // The pinned inode, never the mutable leaf name, is reopened.
                // O_EXCL has independent meaning for anonymous O_TMPFILE files.
                let acquired = (flags & !(O_CREAT | O_NOFOLLOW | if tmpfile { 0 } else { O_EXCL }))
                    | O_NONBLOCK
                    | O_NOCTTY;
                let suffix = if resolved.directory_required { "/" } else { "" };
                let opened = open_at(
                    AT_FDCWD,
                    &format!("/proc/self/fd/{}{suffix}", pin.as_raw_fd()),
                    acquired,
                    mode,
                )?;
                return Ok((opened, false));
            }
            Err(ENOENT) if attempt != 0 => return Err(EAGAIN),
            Err(ENOENT) if flags & O_CREAT != 0 => {
                if let Some(hook) = hook.take() {
                    hook();
                }
                match open_at(
                    resolved.parent.as_raw_fd(),
                    &resolved.name,
                    flags | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_NOCTTY,
                    mode,
                ) {
                    Ok(opened) => return Ok((opened, true)),
                    Err(EEXIST) if flags & O_EXCL == 0 => {}
                    Err(errno) => return Err(errno),
                }
            }
            Err(errno) => return Err(errno),
        }
    }
    Err(EAGAIN)
}

// Called under both transaction locks; never remove a replacement inode.
fn rollback_created(resolved: &Resolved, opened: &OwnedFd) {
    let Ok(info) = stat(opened.as_raw_fd()) else { return };
    let Ok(name) = CString::new(resolved.name.as_str()) else { return };
    let mut current: stat = unsafe { std::mem::zeroed() };
    if unsafe {
        fstatat(resolved.parent.as_raw_fd(), name.as_ptr(), &mut current, AT_SYMLINK_NOFOLLOW)
    } == 0
        && (current.st_dev, current.st_ino) == (info.st_dev, info.st_ino)
    {
        unsafe {
            unlinkat(resolved.parent.as_raw_fd(), name.as_ptr(), 0);
        }
    }
}

fn emulate(fd: RawFd, request: &seccomp_notif, policy: &WritePolicy, stop: RawFd) -> Result<()> {
    let (dir, address, flags, mode) = arguments(&request.data)?;
    // Pin this task's proc directory before copying memory; PID reuse cannot
    // redirect later root/cwd/fd/status lookups to another process.
    let task = open_at(AT_FDCWD, &format!("/proc/{}", request.pid), O_PATH | O_DIRECTORY, 0)
        .map_err(|_| EACCES)?;
    let path = copy_path(request.pid, address);
    if !valid(fd, &request.id, stop)? {
        return Ok(());
    }
    let path = path?;
    let mut status_stack = [0u8; 4096];
    let mut status_overflow = Vec::new();
    let status_bytes: &[u8] = {
        let status_fd = open_at(task.as_raw_fd(), "status", O_RDONLY, 0).map_err(|_| EACCES)?;
        let n = loop {
            let rc = unsafe {
                read(status_fd.as_raw_fd(), status_stack.as_mut_ptr().cast(), status_stack.len())
            };
            if rc < 0 && error() == EINTR {
                continue;
            }
            break rc;
        };
        let n = usize::try_from(n).map_err(|_| EACCES)?;
        if n < status_stack.len() {
            status_stack.get(..n).unwrap_or_default()
        } else {
            status_overflow.extend_from_slice(&status_stack);
            loop {
                let mut chunk = [0u8; 4096];
                let rc =
                    unsafe { read(status_fd.as_raw_fd(), chunk.as_mut_ptr().cast(), chunk.len()) };
                if rc < 0 {
                    if error() == EINTR {
                        continue;
                    }
                    return Err(EACCES);
                }
                let k = usize::try_from(rc).map_err(|_| EACCES)?;
                if k == 0 {
                    break;
                }
                status_overflow.extend_from_slice(chunk.get(..k).unwrap_or_default());
                if status_overflow.len() > 65536 {
                    return Err(EACCES);
                }
            }
            &status_overflow
        }
    };
    let status = std::str::from_utf8(status_bytes).map_err(|_| EACCES)?;
    let mut mask_str: Option<&str> = None;
    let mut nspid_str: Option<&str> = None;
    for line in status.lines() {
        if mask_str.is_none()
            && let Some(v) = line.strip_prefix("Umask:")
        {
            mask_str = Some(v.trim());
        } else if nspid_str.is_none()
            && let Some(v) = line.strip_prefix("NSpid:")
        {
            nspid_str = v.split_whitespace().last();
        }
        if mask_str.is_some() && nspid_str.is_some() {
            break;
        }
    }
    let mask = u32::from_str_radix(mask_str.ok_or(EACCES)?, 8).map_err(|_| EACCES)?;
    let nspid = nspid_str.ok_or(EACCES)?;
    let mut resolved = resolve(task.as_raw_fd(), dir, &path, flags, nspid)?;
    if resolved.directory_required {
        resolved.name.push('/');
    }
    policy.check(Path::new(&resolved.logical)).map_err(|_| EACCES)?;
    if !valid(fd, &request.id, stop)? {
        return Ok(());
    }
    let opened_result = if flags & (O_CREAT | O_TMPFILE) != 0 {
        let previous_umask = unsafe { umask(mask as mode_t) };
        let res = open_leaf(&resolved, flags, open_mode(mode, mask), || {});
        unsafe { umask(previous_umask) };
        res
    } else {
        open_leaf(&resolved, flags, open_mode(mode, mask), || {})
    };
    let (opened, created) = opened_result?;
    let delivery = (|| {
        if flags & (O_NONBLOCK | O_PATH) == 0 {
            let current = checked(unsafe { fcntl(opened.as_raw_fd(), F_GETFL) })?;
            checked(unsafe { fcntl(opened.as_raw_fd(), F_SETFL, current & !O_NONBLOCK) })?;
        }
        let add = seccomp_notif_addfd {
            id: request.id,
            flags: u32::try_from(SECCOMP_ADDFD_FLAG_SEND).unwrap_or(0),
            srcfd: u32::try_from(opened.as_raw_fd()).map_err(|_| EACCES)?,
            newfd: 0,
            newfd_flags: (flags & O_CLOEXEC).cast_unsigned(),
        };
        checked(unsafe { ioctl(fd, SECCOMP_IOCTL_NOTIF_ADDFD, &add) }).map(|_| ())
    })();
    if delivery.is_err() && created {
        rollback_created(&resolved, &opened);
    }
    delivery
}

/// Dedicated thread and sole listener receiver: unshares CLONE_FS before
/// clearing its own umask.
/// Stops on listener POLLHUP (all filtered processes exited), readable stop
/// eventfd, or a fatal I/O error. Every checked operation is emulated; response
/// flags are always zero, never CONTINUE. Policy/internal failures use EACCES.
/// Dropping the last listener (including acpmux death) fails pending and later
/// notified syscalls with ENOSYS: fail closed. All inner loops consume bounded
/// paths/collections; poll/RECV retries end on stop, HUP, or fatal I/O error.
pub fn run(notify_fd: OwnedFd, policy: WritePolicy, stop: OwnedFd) -> io::Result<()> {
    checked(unsafe { unshare(CLONE_FS) }).map_err(io::Error::from_raw_os_error)?;
    unsafe {
        umask(0);
    }
    let lock = locking::open(&policy).map_err(io::Error::from_raw_os_error)?;
    let mut sizes: seccomp_notif_sizes = unsafe { std::mem::zeroed() };
    checked_long(unsafe { syscall(SYS_seccomp, SECCOMP_GET_NOTIF_SIZES, 0, &mut sizes) })
        .map_err(io::Error::from_raw_os_error)?;
    if (sizes.seccomp_notif as usize) < size_of::<seccomp_notif>()
        || (sizes.seccomp_notif_resp as usize) < size_of::<seccomp_notif_resp>()
        || (sizes.seccomp_data as usize) < size_of::<seccomp_data>()
    {
        return Err(io::Error::from_raw_os_error(EACCES));
    }
    let mut receive = vec![0u64; (sizes.seccomp_notif as usize).div_ceil(8)];
    let mut response = vec![0u64; (sizes.seccomp_notif_resp as usize).div_ceil(8)];
    let fd = notify_fd.as_raw_fd();
    let mut polls = [
        pollfd { fd, events: POLLIN, revents: 0 },
        pollfd { fd: stop.as_raw_fd(), events: POLLIN, revents: 0 },
    ];
    loop {
        if unsafe { poll(polls.as_mut_ptr(), 2, -1) } < 0 {
            if error() == EINTR {
                continue;
            }
            return Err(io::Error::last_os_error());
        }
        if polls[0].revents & POLLHUP != 0 || polls[1].revents & POLLIN != 0 {
            return Ok(());
        }
        if polls.iter().any(|p| p.revents & (POLLERR | POLLNVAL | POLLHUP) != 0) {
            return Err(io::Error::from_raw_os_error(EACCES));
        }
        if polls[0].revents & POLLIN == 0 {
            continue;
        }
        receive.fill(0);
        if unsafe { ioctl(fd, SECCOMP_IOCTL_NOTIF_RECV, receive.as_mut_ptr()) } < 0 {
            if matches!(error(), EINTR | ENOENT | EAGAIN) {
                continue;
            }
            return Err(io::Error::last_os_error());
        }
        let request = unsafe { receive.as_ptr().cast::<seccomp_notif>().read() };
        let _transaction = match locking::acquire(&lock, stop.as_raw_fd(), fd) {
            Ok(guard) => guard,
            Err(ECANCELED) => return Ok(()),
            Err(errno) => return Err(io::Error::from_raw_os_error(errno)),
        };
        let result = if arguments(&request.data).is_ok() {
            emulate(fd, &request, &policy, stop.as_raw_fd()).map(|()| None)
        } else {
            mutations::emulate(fd, &request, &policy, stop.as_raw_fd())
        };
        let (value, errno) = match result {
            Ok(None) => continue,
            Ok(Some(value)) => (value, 0),
            Err(errno) => (0, errno),
        };
        let reply = seccomp_notif_resp {
            id: request.id,
            val: value,
            error: errno.saturating_neg(),
            flags: 0,
        };
        unsafe {
            response.as_mut_ptr().cast::<seccomp_notif_resp>().write(reply);
        }
        if unsafe { ioctl(fd, SECCOMP_IOCTL_NOTIF_SEND, response.as_ptr()) } < 0
            && error() != ENOENT
        {
            return Err(io::Error::last_os_error());
        }
    }
}

/// Resolver regression loops terminate at the end of their fixed input tables.
#[cfg(test)]
#[path = "supervisor_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "supervisor/notification_tests.rs"]
mod notification_tests;
