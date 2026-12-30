use std::cell::Cell;
use std::ffi::{CStr, CString, OsStr, OsString};
use std::fs::File;
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, RawFd};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::time::Duration;

use anyhow::{Context, bail};

use super::{Child, MasterPty, PtyCommand, PtyOpenError, PtySize};

#[cfg(target_vendor = "apple")]
unsafe extern "C" {
    fn ptsname_r(
        descriptor: libc::c_int,
        buffer: *mut libc::c_char,
        length: libc::size_t,
    ) -> libc::c_int;
}

pub(crate) struct Slave(File);

struct DescriptorCleanup {
    /// Optional explicit descriptor limit. `None` on Linux defers querying
    /// `getdtablesize()` unless both `close_range` and `/proc/self/fd` fail.
    descriptor_limit: Option<RawFd>,
    /// Room for the child's descriptor list, allocated before fork (no
    /// allocation is allowed between fork and exec).
    #[cfg(target_vendor = "apple")]
    listed: Vec<libc::proc_fdinfo>,
}

#[cfg(target_os = "linux")]
const MAX_INDIVIDUAL_DESCRIPTOR_LIMIT: RawFd = 65_536;

impl DescriptorCleanup {
    #[cfg(any(test, not(target_os = "linux")))]
    fn new(descriptor_limit: RawFd) -> Self {
        Self {
            descriptor_limit: Some(descriptor_limit),
            #[cfg(target_vendor = "apple")]
            listed: descriptor_list_buffer(),
        }
    }

    #[cfg(target_os = "linux")]
    fn for_spawn() -> Self {
        Self { descriptor_limit: None }
    }

    #[cfg(not(target_os = "linux"))]
    fn for_spawn() -> anyhow::Result<Self> {
        let descriptor_limit = unsafe { libc::getdtablesize() };
        if descriptor_limit < 3 {
            bail!("failed to determine the process descriptor limit");
        }
        Ok(Self::new(descriptor_limit))
    }
}

/// A buffer for this process's descriptor list with headroom for the
/// descriptors opened before fork; empty when the count is unknown.
#[cfg(target_vendor = "apple")]
fn descriptor_list_buffer() -> Vec<libc::proc_fdinfo> {
    const HEADROOM: usize = 256;
    // SAFETY: a null buffer asks only for the size the list needs now.
    let bytes = unsafe {
        libc::proc_pidinfo(libc::getpid(), libc::PROC_PIDLISTFDS, 0, std::ptr::null_mut(), 0)
    };
    let Ok(bytes) = usize::try_from(bytes) else { return Vec::new() };
    if bytes == 0 {
        return Vec::new();
    }
    let entries =
        bytes.checked_div(size_of::<libc::proc_fdinfo>()).unwrap_or(0).saturating_add(HEADROOM);
    vec![libc::proc_fdinfo { proc_fd: -1, proc_fdtype: 0 }; entries]
}

/// Mark the child's open descriptors (from `PROC_PIDLISTFDS`) close-on-exec.
/// None when the list is unavailable or may be cut short by the buffer: the
/// caller then examines every descriptor number.
#[cfg(target_vendor = "apple")]
fn mark_listed_descriptors_close_on_exec(
    listed: &mut [libc::proc_fdinfo],
) -> io::Result<Option<usize>> {
    let entry = size_of::<libc::proc_fdinfo>();
    let Ok(capacity) = libc::c_int::try_from(size_of_val(listed)) else { return Ok(None) };
    if capacity == 0 {
        return Ok(None);
    }
    // SAFETY: a raw proc_info syscall into memory allocated before fork; it
    // takes no lock and allocates nothing, so it is safe between fork and exec.
    let filled = unsafe {
        libc::proc_pidinfo(
            libc::getpid(),
            libc::PROC_PIDLISTFDS,
            0,
            listed.as_mut_ptr().cast(),
            capacity,
        )
    };
    if filled <= 0 || filled >= capacity {
        return Ok(None);
    }
    let count = usize::try_from(filled).unwrap_or(0).checked_div(entry).unwrap_or(0);
    let Some(slice) = listed.get(..count) else {
        return Ok(None);
    };
    for info in slice {
        if info.proc_fd < 3 {
            continue;
        }
        match mark_descriptor_close_on_exec(info.proc_fd) {
            Err(error) if error.raw_os_error() == Some(libc::EBADF) => {}
            result => result?,
        }
    }
    Ok(Some(count))
}

pub(crate) fn open(size: PtySize) -> anyhow::Result<(Box<dyn MasterPty + Send>, Slave)> {
    let master = open_pty_master()?;
    let slave = open_pty_slave_for_master(master.as_raw_fd())?;
    set_window_size(&slave, size)?;

    let master = MacOsMasterPty { file: master, took_writer: Cell::new(false), eof_on_drop: true };
    Ok((Box::new(master), Slave(slave)))
}

#[cfg(target_os = "linux")]
fn open_pty_slave_for_master(master_fd: RawFd) -> anyhow::Result<File> {
    // Unlock the slave PTY directly (`TIOCSPTLCK = 0`), then open the peer
    // slave descriptor via `TIOCGPTPEER` in one ioctl — avoiding `grantpt`,
    // `ptsname_r`, `/dev/pts/N` path lookup, `stat`, and heap allocation.
    let unlock: libc::c_int = 0;
    loop {
        if unsafe { libc::ioctl(master_fd, libc::TIOCSPTLCK, &unlock) } == 0 {
            break;
        }
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(libc::EINTR) {
            return Err(error).context("failed to unlock PTY slave");
        }
    }
    let flags = libc::O_RDWR | libc::O_NOCTTY | libc::O_CLOEXEC;
    loop {
        let fd = unsafe { libc::ioctl(master_fd, libc::TIOCGPTPEER, flags) };
        if fd >= 0 {
            // SAFETY: TIOCGPTPEER returns a new owned O_CLOEXEC descriptor.
            return Ok(unsafe { File::from_raw_fd(fd) });
        }
        let error = io::Error::last_os_error();
        if error.raw_os_error() == Some(libc::EINTR) {
            continue;
        }
        if matches!(
            error.raw_os_error(),
            Some(libc::ENOTTY | libc::EINVAL | libc::ENOSYS | libc::EPERM)
        ) {
            break;
        }
        return Err(PtyOpenError::from_io(error).into());
    }
    retry_pty_control(master_fd, libc::grantpt).context("failed to grant PTY slave")?;
    open_pty_slave_by_name(master_fd)
}

#[cfg(not(target_os = "linux"))]
fn open_pty_slave_for_master(master_fd: RawFd) -> anyhow::Result<File> {
    retry_pty_control(master_fd, libc::grantpt).context("failed to grant PTY slave")?;
    retry_pty_control(master_fd, libc::unlockpt).context("failed to unlock PTY slave")?;
    open_pty_slave_by_name(master_fd)
}

/// Wrap an inherited PTY master whose session another process started.
/// Its writer never sends the end-of-file sequence on drop: the session
/// belongs to whoever spawned it, not to this process.
pub(crate) fn adopt_master(
    master: std::os::fd::OwnedFd,
) -> anyhow::Result<Box<dyn MasterPty + Send>> {
    let file = File::from(master);
    if unsafe { libc::isatty(file.as_raw_fd()) } != 1 {
        bail!("inherited descriptor is not a PTY master: {}", io::Error::last_os_error());
    }
    let flags = unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETFD) };
    if flags < 0
        || unsafe { libc::fcntl(file.as_raw_fd(), libc::F_SETFD, flags | libc::FD_CLOEXEC) } < 0
    {
        bail!("failed to mark the PTY master close-on-exec: {}", io::Error::last_os_error());
    }
    Ok(Box::new(MacOsMasterPty { file, took_writer: Cell::new(false), eof_on_drop: false }))
}

/// The code of a PTY master open that macOS refused for a moment: when many
/// masters are opened at the same time (a burst of terminal launches, such as
/// the restore of 170 kept terminals after an update), `posix_openpt` fails
/// with -6, far below `kern.tty.ptmx_max`. -6 is not a POSIX errno: it is a
/// code the kernel uses inside itself to say "drive this open again"
/// (`EREDRIVEOPEN` in XNU's `bsd/sys/errno.h`), and here it reaches the
/// caller. Measured with opens at the same moment and no second try: 44 of
/// 64 failed on macOS 26.5.2, 38 of 64 on 27.0.1. With the waits below every
/// one of 170 opened, the slowest on its 4th try.
const MASTER_OPEN_REFUSED_FOR_A_MOMENT: i32 = -6;

/// A refused master open is tried again this many times, after 1, 2, 4, 8,
/// 16, 32 ms and then 64 ms each: about 0.3 s in sum. After that the failure
/// is the caller's.
const MASTER_OPEN_SECOND_TRIES: u32 = 10;

fn open_pty_master() -> anyhow::Result<File> {
    let flags = libc::O_RDWR | libc::O_NOCTTY | libc::O_CLOEXEC;
    let mut second_tries: u32 = 0;
    loop {
        let descriptor = unsafe { libc::posix_openpt(flags) };
        if descriptor >= 0 {
            let master = unsafe { File::from_raw_fd(descriptor) };
            #[cfg(debug_assertions)]
            require_cloexec(&master, "PTY master")?;
            return Ok(master);
        }
        let error = io::Error::last_os_error();
        if error.raw_os_error() == Some(libc::EINTR) {
            continue;
        }
        if error.raw_os_error() == Some(MASTER_OPEN_REFUSED_FOR_A_MOMENT)
            && second_tries < MASTER_OPEN_SECOND_TRIES
        {
            std::thread::sleep(Duration::from_millis(1 << second_tries.min(6)));
            second_tries = second_tries.saturating_add(1);
            continue;
        }
        return Err(PtyOpenError::from_io(error).into());
    }
}

fn retry_pty_control(
    descriptor: RawFd,
    operation: unsafe extern "C" fn(RawFd) -> libc::c_int,
) -> io::Result<()> {
    loop {
        if unsafe { operation(descriptor) } == 0 {
            return Ok(());
        }
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(libc::EINTR) {
            return Err(error);
        }
    }
}

fn open_pty_slave_by_name(descriptor: RawFd) -> anyhow::Result<File> {
    let mut buffer = [0 as libc::c_char; 128];
    loop {
        let status = platform_ptsname_r(descriptor, buffer.as_mut_ptr(), buffer.len());
        if status == 0 {
            // SAFETY: ptsname_r NUL-terminated `buffer` on success.
            let name = unsafe { CStr::from_ptr(buffer.as_ptr()) };
            anyhow::ensure!(!name.to_bytes().is_empty(), "PTY slave name is empty");
            return open_pty_slave(name);
        }
        let error = ptsname_error(status);
        if error.raw_os_error() != Some(libc::EINTR) {
            return Err(error).context("failed to resolve PTY slave name");
        }
    }
}

#[cfg(target_vendor = "apple")]
fn platform_ptsname_r(descriptor: RawFd, buffer: *mut libc::c_char, length: usize) -> libc::c_int {
    unsafe { ptsname_r(descriptor, buffer, length) }
}

#[cfg(target_os = "linux")]
fn platform_ptsname_r(descriptor: RawFd, buffer: *mut libc::c_char, length: usize) -> libc::c_int {
    unsafe { libc::ptsname_r(descriptor, buffer, length) }
}

#[cfg(target_vendor = "apple")]
fn ptsname_error(_status: libc::c_int) -> io::Error {
    io::Error::last_os_error()
}

#[cfg(target_os = "linux")]
fn ptsname_error(status: libc::c_int) -> io::Error {
    io::Error::from_raw_os_error(status)
}

fn open_pty_slave(name: &CStr) -> anyhow::Result<File> {
    let flags = libc::O_RDWR | libc::O_NOCTTY | libc::O_CLOEXEC;
    loop {
        let descriptor = unsafe { libc::open(name.as_ptr(), flags) };
        if descriptor >= 0 {
            let slave = unsafe { File::from_raw_fd(descriptor) };
            #[cfg(debug_assertions)]
            require_cloexec(&slave, "PTY slave")?;
            return Ok(slave);
        }
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(libc::EINTR) {
            return Err(PtyOpenError::from_io(error).into());
        }
    }
}

#[cfg(debug_assertions)]
fn require_cloexec(file: &File, role: &str) -> anyhow::Result<()> {
    let flags = unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETFD) };
    if flags == -1 {
        return Err(io::Error::last_os_error())
            .with_context(|| format!("failed to inspect {role}"));
    }
    anyhow::ensure!(flags & libc::FD_CLOEXEC != 0, "{role} was not opened close-on-exec");
    Ok(())
}

fn set_window_size(slave: &File, size: PtySize) -> anyhow::Result<()> {
    set_fd_window_size(slave.as_raw_fd(), size).context("failed to configure PTY window size")
}

/// TIOCSWINSZ on `fd`, retried on EINTR.
fn set_fd_window_size(fd: RawFd, size: PtySize) -> io::Result<()> {
    let window_size = libc::winsize {
        ws_row: size.rows,
        ws_col: size.cols,
        ws_xpixel: size.pixel_width,
        ws_ypixel: size.pixel_height,
    };
    loop {
        if unsafe { libc::ioctl(fd, libc::TIOCSWINSZ as _, &window_size as *const libc::winsize) }
            == 0
        {
            return Ok(());
        }
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(libc::EINTR) {
            return Err(error);
        }
    }
}

pub(crate) fn spawn(
    slave: Slave,
    command: PtyCommand,
) -> anyhow::Result<Box<dyn Child + Send + Sync>> {
    let mut process = Command::new(&command.program);
    process.args(&command.args);
    if command.cwd_descriptor.is_none()
        && let Some(cwd) = command.cwd.as_deref()
    {
        process.current_dir(cwd);
    }
    if command.clean_environment {
        process.env_clear();
    }
    process.envs(&command.environment);
    // `PWD` names the directory as the caller spelled it. A shell keeps an
    // inherited `PWD` only when it names its working directory; otherwise
    // it shows getcwd(3), the real path, so a terminal started in /tmp read
    // /private/tmp on macOS (REOPEN-F3). A caller's own `PWD` (set or
    // removed) wins.
    if command.cwd_descriptor.is_none()
        && let Some(cwd) = command.cwd.as_deref().filter(|cwd| cwd.is_absolute())
        && !command.environment.contains_key("PWD")
        && !command.removed_environment.contains("PWD")
    {
        process.env("PWD", cwd);
    }
    // Skip resolving `SHELL` (which may query `getpwuid_r` / `/etc/passwd`)
    // when the caller explicitly requested `SHELL` be removed.
    if !command.removed_environment.contains("SHELL") {
        process.env("SHELL", resolved_shell(&command));
    }
    for key in &command.removed_environment {
        process.env_remove(key);
    }
    let cwd_descriptor = command.cwd_descriptor;

    // Move `slave.0` directly into stderr so we only dup twice instead of three times.
    let stdin = slave.0.try_clone().context("failed to clone PTY slave for stdin")?;
    let stdout = slave.0.try_clone().context("failed to clone PTY slave for stdout")?;
    process.stdin(Stdio::from(stdin)).stdout(Stdio::from(stdout)).stderr(Stdio::from(slave.0));
    #[cfg(target_os = "linux")]
    let mut descriptor_cleanup = DescriptorCleanup::for_spawn();
    #[cfg(not(target_os = "linux"))]
    let mut descriptor_cleanup = DescriptorCleanup::for_spawn()?;
    unsafe {
        process.pre_exec(move || {
            for signal in [
                libc::SIGCHLD,
                libc::SIGHUP,
                libc::SIGINT,
                libc::SIGQUIT,
                libc::SIGTERM,
                libc::SIGALRM,
                libc::SIGPIPE,
            ] {
                libc::signal(signal, libc::SIG_DFL);
            }

            let mut empty_set = std::mem::MaybeUninit::<libc::sigset_t>::uninit();
            if libc::sigemptyset(empty_set.as_mut_ptr()) != 0 {
                return Err(io::Error::last_os_error());
            }
            if libc::sigprocmask(libc::SIG_SETMASK, empty_set.as_ptr(), std::ptr::null_mut()) != 0 {
                return Err(io::Error::last_os_error());
            }
            if libc::setsid() == -1 {
                return Err(io::Error::last_os_error());
            }
            #[allow(clippy::cast_lossless)]
            if libc::ioctl(libc::STDIN_FILENO, libc::TIOCSCTTY as _, 0) == -1 {
                return Err(io::Error::last_os_error());
            }
            if let Some(directory) = cwd_descriptor.as_ref()
                && libc::fchdir(directory.as_raw_fd()) == -1
            {
                return Err(io::Error::last_os_error());
            }
            crate::open_files::restore_open_file_limit_in_child()?;
            mark_inherited_descriptors_close_on_exec(&mut descriptor_cleanup)?;
            Ok(())
        });
    }

    let child = process.spawn().context("failed to spawn PTY command")?;
    Ok(Box::new(child))
}

/// Mark every inherited descriptor above stderr close-on-exec in a forked
/// child. Returns how many descriptor numbers it examined one by one (0 when
/// a kernel fast path did it).
fn mark_inherited_descriptors_close_on_exec(cleanup: &mut DescriptorCleanup) -> io::Result<usize> {
    // `Command::spawn` installs a private CLOEXEC pipe so the child can
    // report pre-exec and exec failures. Closing every descriptor here would
    // close that pipe and make a failed exec look successful. Marking the
    // child copies CLOEXEC preserves error reporting and still closes every
    // inherited descriptor when exec succeeds.
    #[cfg(target_os = "linux")]
    {
        const CLOSE_RANGE_CLOEXEC: libc::c_uint = 1 << 2;
        // SAFETY: this affects only the child-side descriptor table between
        // fork and exec. CLOEXEC preserves Rust's private exec-error pipe.
        let result = unsafe {
            libc::syscall(
                libc::SYS_close_range,
                3 as libc::c_uint,
                libc::c_uint::MAX,
                CLOSE_RANGE_CLOEXEC,
            )
        };
        if result == 0 {
            return Ok(0);
        }
        let error = io::Error::last_os_error();
        if !matches!(
            error.raw_os_error(),
            Some(libc::ENOSYS) | Some(libc::EINVAL) | Some(libc::EPERM)
        ) {
            return Err(error);
        }
        if let Ok(directory_fd) = open_child_proc_descriptor_directory() {
            let result = mark_proc_descriptors_close_on_exec(directory_fd);
            // The directory is already CLOEXEC, so a failed close cannot leak
            // through exec. Do not retry close after EINTR because the fd may
            // already have been reused.
            unsafe { libc::close(directory_fd) };
            return result.map(|()| 0);
        }
        let descriptor_limit =
            cleanup.descriptor_limit.unwrap_or_else(|| unsafe { libc::getdtablesize() });
        if descriptor_limit < 3 {
            return Err(io::Error::from_raw_os_error(libc::EBADF));
        }
        // Never turn an adversarial or unusually large descriptor limit into
        // hundreds of thousands of syscalls in the post-fork child. Returning
        // an error aborts the spawn before exec, so failing closed preserves
        // descriptor isolation without stalling the parent.
        if descriptor_limit > MAX_INDIVIDUAL_DESCRIPTOR_LIMIT {
            return Err(io::Error::from_raw_os_error(libc::EOVERFLOW));
        }
        mark_descriptors_close_on_exec_individually(descriptor_limit)
    }
    #[cfg(not(target_os = "linux"))]
    {
        #[cfg(target_vendor = "apple")]
        if let Some(examined) = mark_listed_descriptors_close_on_exec(&mut cleanup.listed)? {
            return Ok(examined);
        }
        let descriptor_limit =
            cleanup.descriptor_limit.unwrap_or_else(|| unsafe { libc::getdtablesize() });
        mark_descriptors_close_on_exec_individually(descriptor_limit)
    }
}

#[cfg(target_os = "linux")]
fn open_child_proc_descriptor_directory() -> io::Result<RawFd> {
    const PROC_SELF_FD: &CStr = c"/proc/self/fd";
    loop {
        // Open after fork so `/proc/self/fd` resolves to the child's table.
        // Raw syscalls avoid allocator and libc lock state in `pre_exec`.
        let descriptor = unsafe {
            libc::syscall(
                libc::SYS_openat,
                libc::AT_FDCWD,
                PROC_SELF_FD.as_ptr(),
                libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC | libc::O_NOFOLLOW,
                0,
            )
        };
        if descriptor >= 0 {
            return RawFd::try_from(descriptor)
                .map_err(|_| io::Error::from_raw_os_error(libc::EOVERFLOW));
        }
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(libc::EINTR) {
            return Err(error);
        }
    }
}

fn mark_descriptors_close_on_exec_individually(descriptor_limit: RawFd) -> io::Result<usize> {
    for descriptor in 3..descriptor_limit {
        match mark_descriptor_close_on_exec(descriptor) {
            Err(error) if error.raw_os_error() == Some(libc::EBADF) => {}
            result => result?,
        }
    }
    Ok(usize::try_from(descriptor_limit.saturating_sub(3)).unwrap_or(0))
}

fn mark_descriptor_close_on_exec(descriptor: RawFd) -> io::Result<()> {
    let flags = loop {
        let flags = unsafe { libc::fcntl(descriptor, libc::F_GETFD) };
        if flags != -1 {
            break flags;
        }
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(libc::EINTR) {
            return Err(error);
        }
    };
    if flags & libc::FD_CLOEXEC != 0 {
        return Ok(());
    }
    loop {
        if unsafe { libc::fcntl(descriptor, libc::F_SETFD, flags | libc::FD_CLOEXEC) } != -1 {
            return Ok(());
        }
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(libc::EINTR) {
            return Err(error);
        }
    }
}

#[cfg(target_os = "linux")]
fn mark_proc_descriptors_close_on_exec(directory_fd: RawFd) -> io::Result<()> {
    const DIRENT_NAME_OFFSET: usize = 19;
    let mut entries = [0_u8; 4096];
    loop {
        let count = loop {
            let count = unsafe {
                libc::syscall(
                    libc::SYS_getdents64,
                    directory_fd,
                    entries.as_mut_ptr(),
                    entries.len(),
                )
            };
            if count >= 0 {
                break usize::try_from(count)
                    .map_err(|_| io::Error::from_raw_os_error(libc::EIO))?;
            }
            let error = io::Error::last_os_error();
            if error.raw_os_error() != Some(libc::EINTR) {
                return Err(error);
            }
        };
        if count == 0 {
            return Ok(());
        }

        let mut offset = 0usize;
        while offset < count {
            let Some(remaining) = entries.get(offset..count) else {
                return Err(io::Error::from_raw_os_error(libc::EIO));
            };
            let (Some(&lo), Some(&hi)) = (remaining.get(16), remaining.get(17)) else {
                return Err(io::Error::from_raw_os_error(libc::EIO));
            };
            let record_length = usize::from(u16::from_ne_bytes([lo, hi]));
            if record_length <= DIRENT_NAME_OFFSET || record_length > remaining.len() {
                return Err(io::Error::from_raw_os_error(libc::EIO));
            }
            let Some(raw_name) = remaining.get(DIRENT_NAME_OFFSET..record_length) else {
                return Err(io::Error::from_raw_os_error(libc::EIO));
            };
            let name_len = raw_name.iter().position(|byte| *byte == 0).unwrap_or(raw_name.len());
            let name = raw_name.get(..name_len).unwrap_or(raw_name);
            if let Some(descriptor) = parse_decimal_descriptor(name)
                && descriptor >= 3
                && descriptor != directory_fd
            {
                match mark_descriptor_close_on_exec(descriptor) {
                    Err(error) if error.raw_os_error() == Some(libc::EBADF) => {}
                    result => result?,
                }
            }
            offset = offset.saturating_add(record_length);
        }
    }
}

#[cfg(target_os = "linux")]
fn parse_decimal_descriptor(name: &[u8]) -> Option<RawFd> {
    if name.is_empty() {
        return None;
    }
    name.iter().try_fold(0_i32, |value, &byte| {
        let digit = byte.checked_sub(b'0')?;
        (digit <= 9).then(|| value.checked_mul(10)?.checked_add(i32::from(digit))).flatten()
    })
}

struct MacOsMasterPty {
    file: File,
    took_writer: Cell<bool>,
    /// Whether the writer sends end-of-file to the child when dropped.
    eof_on_drop: bool,
}

impl MasterPty for MacOsMasterPty {
    fn resize(&self, size: PtySize) -> anyhow::Result<()> {
        set_fd_window_size(self.file.as_raw_fd(), size)
            .map_err(|error| anyhow::anyhow!("failed to resize PTY: {error}"))
    }

    fn get_size(&self) -> anyhow::Result<PtySize> {
        let mut size = std::mem::MaybeUninit::<libc::winsize>::zeroed();
        if unsafe { libc::ioctl(self.file.as_raw_fd(), libc::TIOCGWINSZ as _, size.as_mut_ptr()) }
            != 0
        {
            bail!("failed to read PTY size: {}", io::Error::last_os_error());
        }
        let size = unsafe { size.assume_init() };
        Ok(PtySize {
            rows: size.ws_row,
            cols: size.ws_col,
            pixel_width: size.ws_xpixel,
            pixel_height: size.ws_ypixel,
        })
    }

    fn try_clone_reader(&self) -> anyhow::Result<Box<dyn Read + Send>> {
        Ok(Box::new(MacOsMasterReader { file: self.file.try_clone()? }))
    }

    fn take_writer(&self) -> anyhow::Result<Box<dyn Write + Send>> {
        if self.took_writer.replace(true) {
            bail!("cannot take PTY writer more than once");
        }
        Ok(Box::new(MacOsMasterWriter {
            file: self.file.try_clone()?,
            eof_on_drop: self.eof_on_drop,
        }))
    }

    fn process_group_leader(&self) -> Option<libc::pid_t> {
        match unsafe { libc::tcgetpgrp(self.file.as_raw_fd()) } {
            pid if pid > 0 => Some(pid),
            _ => None,
        }
    }

    fn as_raw_fd(&self) -> Option<RawFd> {
        Some(self.file.as_raw_fd())
    }

    fn tty_name(&self) -> Option<PathBuf> {
        None
    }
}

struct MacOsMasterReader {
    file: File,
}

impl Read for MacOsMasterReader {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        match self.file.read(buffer) {
            Err(error) if error.raw_os_error() == Some(libc::EIO) => Ok(0),
            result => result,
        }
    }
}

struct MacOsMasterWriter {
    file: File,
    eof_on_drop: bool,
}

impl Write for MacOsMasterWriter {
    /// Never leaves the program's input queue ending right after an ESC (#22265).
    #[cfg(target_vendor = "apple")]
    fn write(&mut self, buffer: &[u8]) -> io::Result<usize> {
        crate::input_queue::write(&mut self.file, buffer)
    }

    #[cfg(not(target_vendor = "apple"))]
    fn write(&mut self, buffer: &[u8]) -> io::Result<usize> {
        self.file.write(buffer)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.file.flush()
    }
}

impl Drop for MacOsMasterWriter {
    fn drop(&mut self) {
        if !self.eof_on_drop {
            return;
        }
        let mut termios = std::mem::MaybeUninit::<libc::termios>::zeroed();
        if unsafe { libc::tcgetattr(self.file.as_raw_fd(), termios.as_mut_ptr()) } == 0 {
            let termios = unsafe { termios.assume_init() };
            let end_of_transmission = termios.c_cc.get(libc::VEOF).copied().unwrap_or(0);
            if end_of_transmission != 0 {
                let _ = self.file.write_all(&[b'\n', end_of_transmission]);
            }
        }
    }
}

fn resolved_shell(command: &PtyCommand) -> OsString {
    let configured = command
        .environment
        .get("SHELL")
        .map(OsString::from)
        .or_else(|| (!command.clean_environment).then(|| std::env::var_os("SHELL")).flatten());
    if let Some(shell) = configured
        && is_executable(&shell)
    {
        return shell;
    }

    if let Some(shell) = account_shell(unsafe { libc::getuid() }) {
        return shell;
    }
    OsString::from("/bin/sh")
}

fn account_shell(uid: libc::uid_t) -> Option<OsString> {
    const STACK_BUFFER_SIZE: usize = 1_024;
    const MAX_BUFFER_SIZE: usize = 64 * 1_024;

    // Fast path: stack buffer avoids `sysconf(_SC_GETPW_R_SIZE_MAX)` and heap allocation.
    let mut stack_buf = [0_u8; STACK_BUFFER_SIZE];
    match account_shell_with_buf(uid, &mut stack_buf) {
        Ok(shell) => return shell,
        Err(status) if status != libc::ERANGE => return None,
        Err(_) => {}
    }

    let suggested_size = unsafe { libc::sysconf(libc::_SC_GETPW_R_SIZE_MAX) };
    let initial_size = usize::try_from(suggested_size)
        .unwrap_or(STACK_BUFFER_SIZE.saturating_mul(2))
        .clamp(STACK_BUFFER_SIZE.saturating_mul(2), MAX_BUFFER_SIZE);
    let mut buffer = vec![0_u8; initial_size];

    loop {
        match account_shell_with_buf(uid, &mut buffer) {
            Ok(shell) => return shell,
            Err(status) if status != libc::ERANGE || buffer.len() == MAX_BUFFER_SIZE => {
                return None;
            }
            Err(_) => {
                buffer.resize(buffer.len().saturating_mul(2).min(MAX_BUFFER_SIZE), 0);
            }
        }
    }
}

fn account_shell_with_buf(uid: libc::uid_t, buffer: &mut [u8]) -> Result<Option<OsString>, i32> {
    let mut password_entry = std::mem::MaybeUninit::<libc::passwd>::uninit();
    let mut result = std::ptr::null_mut();
    let status = unsafe {
        libc::getpwuid_r(
            uid,
            password_entry.as_mut_ptr(),
            buffer.as_mut_ptr().cast(),
            buffer.len(),
            &mut result,
        )
    };
    if status != 0 {
        return Err(status);
    }
    if result.is_null() {
        return Ok(None);
    }
    let shell_pointer = unsafe { (*result).pw_shell };
    if shell_pointer.is_null() {
        return Ok(None);
    }
    let shell = unsafe { CStr::from_ptr(shell_pointer) };
    Ok((!shell.to_bytes().is_empty()).then(|| OsString::from_vec(shell.to_bytes().to_vec())))
}

fn is_executable(path: &OsStr) -> bool {
    let bytes = path.as_bytes();
    if bytes.is_empty() || bytes.contains(&0) {
        return false;
    }
    // Stack fast path avoids heap CString allocation for normal shell paths.
    let mut stack = [0_u8; 256];
    if bytes.len() < stack.len()
        && let Some(dst) = stack.get_mut(..bytes.len())
    {
        dst.copy_from_slice(bytes);
        return unsafe { libc::access(stack.as_ptr().cast(), libc::X_OK) == 0 };
    }
    let Ok(path) = CString::new(bytes) else { return false };
    unsafe { libc::access(path.as_ptr(), libc::X_OK) == 0 }
}

#[cfg(test)]
#[path = "macos_shell_tests.rs"]
mod shell_tests;

#[cfg(all(test, target_os = "linux"))]
#[path = "macos_linux_tests.rs"]
mod linux_tests;

#[cfg(all(test, target_vendor = "apple"))]
#[path = "macos_input_queue_tests.rs"]
mod input_queue_tests;

#[cfg(all(test, target_vendor = "apple"))]
#[path = "macos_descriptor_cleanup_tests.rs"]
mod descriptor_cleanup_tests;
