//! Unix side of the terminal-host platform seams (cx-ko2e): today's code,
//! moved out of `mod unix` unchanged.

use std::ffi::CString;
use std::fs::{self, File, OpenOptions};
use std::io as std_io;
use std::os::fd::AsRawFd;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::Instant;

use super::super::{HOST_CONNECT_RETRY_INTERVAL, HOST_CONNECT_RETRY_WINDOW};
use super::{HostStream, LeaseProbe, PrivateOpen};

pub(crate) use super::super::unix::PtyCustody;
pub(crate) use super::super::unix::StandbyTerminalHost;
pub(crate) use super::super::unix::remove_released as remove_released_pty_lock;
pub(crate) use super::super::unix::serve_pty_custody;
pub(crate) use super::super::unix::{HostChild, adopt_launch, host_signals};
use cmux_tui_runtime::terminal_host_sys::unix::barrier_sync;
use cmux_tui_runtime::terminal_host_sys::unix::lease;
use cmux_tui_runtime::terminal_host_sys::unix::listener;
use cmux_tui_runtime::terminal_host_sys::unix::process;
use cmux_tui_runtime::terminal_host_sys::unix::pty_readiness;
#[cfg(any(target_vendor = "apple", target_os = "linux"))]
mod record_root_watch;
pub(crate) use crate::terminal_loss_log::remove_signals as remove_terminal_loss_signals;
pub(crate) use barrier_sync::{barrier_sync, barrier_sync_dir};
use cmux_tui_runtime::terminal_host_sys::unix::spawned_host;
use cmux_tui_runtime::terminal_host_sys::unix::waker;
pub(crate) use lease::*;
pub(crate) use listener::HostListener;
pub(crate) use process::{
    kill_process_group, process_definitely_absent as process_definitely_gone,
};
pub(crate) use pty_readiness::{
    pty_readable_now, pty_reads_without_waiting, wait_for_pty_readable_or_forced_drain,
};
#[cfg(any(target_vendor = "apple", target_os = "linux"))]
pub(crate) use record_root_watch::follow_record_root_removal;

/// Other Unix targets do not watch their record directory yet (#36625):
/// their hosts keep the build's orphan grace only.
#[cfg(not(any(target_vendor = "apple", target_os = "linux")))]
pub(crate) fn follow_record_root_removal(
    _dir: &std::path::Path,
    _on_removed: impl FnOnce() + Send + 'static,
) -> std::io::Result<()> {
    Ok(())
}
pub(crate) use spawned_host::SpawnedHostProcess;
pub(crate) use waker::AcceptWaker;

/// Kernel send buffer of a host's client connection. macOS gives a Unix
/// stream socket 8 KiB, and on macOS the sender's buffer alone bounds what a
/// write may queue (a larger receive buffer at the daemon changes nothing), so
/// a batch of queued Output frames took one write and one daemon wake per
/// 8 KiB. 256 KiB holds one whole writer batch (`MAX_BATCH_BYTES`); the
/// kernel holds it only while the daemon lags.
pub(crate) const CLIENT_SEND_BUFFER_BYTES: libc::c_int = 256 * 1024;

/// Sizes `stream`'s kernel send buffer ([`CLIENT_SEND_BUFFER_BYTES`]). Best
/// effort: a socket that refuses keeps its default, which only costs more
/// writes.
pub(crate) fn size_client_send_buffer(stream: &HostStream) {
    let size = CLIENT_SEND_BUFFER_BYTES;
    // SAFETY: the descriptor is `stream`'s open socket for this call, and
    // setsockopt reads one c_int from a live local of the given length.
    unsafe {
        libc::setsockopt(
            stream.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_SNDBUF,
            (&raw const size).cast(),
            size_of::<libc::c_int>() as libc::socklen_t,
        );
    }
}

/// The host process's bootstrap streams: its private stdin and stdout pipes.
pub(crate) fn host_bootstrap_streams(
    _args: &[String],
) -> std_io::Result<(Box<dyn std_io::Read>, Box<dyn std_io::Write>)> {
    Ok((Box::new(std_io::stdin().lock()), Box::new(std_io::stdout().lock())))
}

/// Unix hosts hand their PTY to a replacement host (`pty_custody.rs`).
pub(crate) const SUPPORTS_PTY_CUSTODY: bool = true;

/// The PTY master descriptor the reader polls.
pub(crate) type PtyPollHandle = std::os::fd::RawFd;

pub(crate) fn pty_poll_handle(master: &dyn cmux_pty::MasterPty) -> anyhow::Result<PtyPollHandle> {
    use anyhow::Context;

    master.as_raw_fd().context("open terminal-host PTY poll fd")
}

/// Sets the PTY non-blocking and returns its input writer, which waits for
/// room the way a blocking write did. `O_NONBLOCK` belongs to the open file
/// description that the reader, the writer and every dup share, so once the
/// reader drains without polling the writer must wait on `WouldBlock`: a
/// paste is never cut.
pub(crate) fn nonblocking_pty_writer(
    pty: PtyPollHandle,
    writer: Box<dyn std::io::Write + Send>,
) -> anyhow::Result<Box<dyn std::io::Write + Send>> {
    use std::os::fd::BorrowedFd;

    // SAFETY: fcntl on the live master the caller owns.
    let flags = unsafe { libc::fcntl(pty, libc::F_GETFL) };
    if flags < 0 || unsafe { libc::fcntl(pty, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    // SAFETY: the caller keeps the master open for this call; the dup is owned.
    let master = unsafe { BorrowedFd::borrow_raw(pty) }.try_clone_to_owned()?;
    Ok(Box::new(crate::pty_write::WaitingWriter { inner: writer, master }))
}

/// The session id of an adopted (non-child) process.
pub(crate) type SessionId = libc::pid_t;

/// The owner of a file: its uid.
pub(crate) type FileOwner = u32;

pub(crate) fn file_owner(path: &Path) -> std_io::Result<FileOwner> {
    Ok(fs::metadata(path)?.uid())
}

/// A regular file owned by `owner` that no group or other user can access.
pub(crate) fn is_private_file(metadata: &fs::Metadata, owner: FileOwner) -> bool {
    metadata.file_type().is_file() && metadata.uid() == owner && metadata.mode() & 0o077 == 0
}

pub(crate) fn has_single_link(metadata: &fs::Metadata) -> bool {
    metadata.nlink() == 1
}

/// The shared directory that holds `owner`'s host sockets. macOS limits
/// sockaddr_un paths to about one hundred bytes, so it stays short.
pub(crate) fn endpoint_dir(owner: FileOwner) -> PathBuf {
    PathBuf::from("/tmp").join(format!("cmux-th-{owner}"))
}

/// The legacy flat endpoint of `owner`'s host (hosts from before cx-t2sqm.13).
pub(crate) fn canonical_endpoint(owner: FileOwner, terminal_id: &str) -> PathBuf {
    PathBuf::from("/tmp").join(format!("cmux-th-{owner}")).join(format!("{terminal_id}.sock"))
}

/// The per-install socket directory of the records in `record_root`
/// (cx-t2sqm.13): `/tmp/cmux-th-<uid>/<install>/`, where `<install>` is the
/// 16-hex token of the record directory's session (`terminal-hosts-<token>`,
/// one per build: the app session names the bundle id and tag), else a
/// token of the record directory's path. A build's cleanup of its own socket
/// directory cannot touch another build's sockets.
pub(crate) fn install_endpoint_dir(owner: FileOwner, record_root: &Path) -> PathBuf {
    let token = record_root
        .file_name()
        .and_then(|name| name.to_str())
        .and_then(|name| name.strip_prefix("terminal-hosts-"))
        .filter(|token| token.len() == 16 && token.bytes().all(|b| b.is_ascii_hexdigit()))
        .map(str::to_owned)
        .unwrap_or_else(|| {
            // Components, so `/x/root/` and `/x/root` name one directory.
            let path: PathBuf = record_root.components().collect();
            super::super::shared::codec::stable_token(&path.to_string_lossy())
        });
    endpoint_dir(owner).join(token)
}

/// Where a new host of `record_root` binds its socket.
///
/// Two phases, so a rollback never strands a live terminal: this build
/// ACCEPTS records that name the per-install path but still BINDS new hosts
/// in the flat directory, which every older build accepts. A later build
/// switches the bind (cx-t2sqm.18) once builds without this acceptance are
/// out of the rollback window. Debug builds bind per-install when
/// `CMUX_TUI_TEST_HOST_INSTALL_ENDPOINT=1` (behavior tests).
pub(crate) fn host_endpoint(owner: FileOwner, record_root: &Path, terminal_id: &str) -> PathBuf {
    if bind_per_install() {
        install_endpoint_dir(owner, record_root).join(format!("{terminal_id}.sock"))
    } else {
        canonical_endpoint(owner, terminal_id)
    }
}

/// The directory [`host_endpoint`] binds in.
pub(crate) fn host_endpoint_dir(owner: FileOwner, record_root: &Path) -> PathBuf {
    if bind_per_install() { install_endpoint_dir(owner, record_root) } else { endpoint_dir(owner) }
}

fn bind_per_install() -> bool {
    #[cfg(debug_assertions)]
    {
        std::env::var_os("CMUX_TUI_TEST_HOST_INSTALL_ENDPOINT").is_some_and(|value| value == "1")
    }
    #[cfg(not(debug_assertions))]
    {
        false
    }
}

/// The endpoints a record in `record_root` may name: its install's
/// directory, or the legacy flat directory (a host an older build spawned
/// keeps working after an update).
pub(crate) fn canonical_endpoints(
    owner: FileOwner,
    record_root: &Path,
    terminal_id: &str,
) -> [PathBuf; 2] {
    [
        install_endpoint_dir(owner, record_root).join(format!("{terminal_id}.sock")),
        canonical_endpoint(owner, terminal_id),
    ]
}

pub(crate) fn is_endpoint_file(metadata: &fs::Metadata) -> bool {
    metadata.file_type().is_socket()
}

pub(crate) fn open_private(path: &Path, how: PrivateOpen) -> std_io::Result<File> {
    match how {
        PrivateOpen::ExistingNoFollow => OpenOptions::new()
            .read(true)
            .write(true)
            .custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW)
            .open(path),
        PrivateOpen::CreateNew => {
            OpenOptions::new().write(true).create_new(true).mode(0o600).open(path)
        }
        PrivateOpen::CreateNewNoFollow => OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
            .open(path),
        PrivateOpen::TruncateNoFollow => OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
            .open(path),
    }
}

/// Try the exclusive lease on `file` without waiting, and drop it at once.
pub(crate) fn probe_lease(file: &File) -> LeaseProbe {
    loop {
        // SAFETY: flock only observes/changes the advisory lock associated
        // with this valid, owned file descriptor.
        let result = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
        if result == 0 {
            // SAFETY: same valid descriptor as above. Unlock before the
            // temporary probe descriptor is closed.
            let _ = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_UN) };
            return LeaseProbe::Free;
        }
        let error = std::io::Error::last_os_error();
        if error.kind() == std::io::ErrorKind::Interrupted {
            continue;
        }
        return if error
            .raw_os_error()
            .is_some_and(|code| code == libc::EWOULDBLOCK || code == libc::EAGAIN)
        {
            LeaseProbe::Held
        } else {
            LeaseProbe::Unknown
        };
    }
}

/// Make the directory entry changes in `dir` durable.
pub(crate) fn sync_dir(dir: &Path) -> std_io::Result<()> {
    File::open(dir)?.sync_all()
}

#[cfg(target_vendor = "apple")]
pub(crate) fn rename_no_replace(from: &Path, to: &Path) -> std_io::Result<()> {
    let from = CString::new(from.as_os_str().as_bytes()).map_err(|_| {
        std_io::Error::new(std_io::ErrorKind::InvalidInput, "temporary path has NUL")
    })?;
    let to = CString::new(to.as_os_str().as_bytes())
        .map_err(|_| std_io::Error::new(std_io::ErrorKind::InvalidInput, "exit path has NUL"))?;
    // SAFETY: both pointers reference live NUL-terminated path strings,
    // and RENAME_EXCL asks the kernel to leave an existing target intact.
    if unsafe { libc::renamex_np(from.as_ptr(), to.as_ptr(), libc::RENAME_EXCL) } == 0 {
        Ok(())
    } else {
        Err(std_io::Error::last_os_error())
    }
}

#[cfg(any(target_os = "linux", target_os = "android"))]
pub(crate) fn rename_no_replace(from: &Path, to: &Path) -> std_io::Result<()> {
    let from = CString::new(from.as_os_str().as_bytes()).map_err(|_| {
        std_io::Error::new(std_io::ErrorKind::InvalidInput, "temporary path has NUL")
    })?;
    let to = CString::new(to.as_os_str().as_bytes())
        .map_err(|_| std_io::Error::new(std_io::ErrorKind::InvalidInput, "exit path has NUL"))?;
    // SAFETY: both pointers reference live NUL-terminated path strings,
    // and RENAME_NOREPLACE asks the kernel to leave an existing target intact.
    // Call the syscall directly because musl does not export a `renameat2`
    // wrapper symbol.
    if unsafe {
        libc::syscall(
            libc::SYS_renameat2,
            libc::AT_FDCWD,
            from.as_ptr(),
            libc::AT_FDCWD,
            to.as_ptr(),
            libc::RENAME_NOREPLACE,
        )
    } == 0
    {
        Ok(())
    } else {
        Err(std_io::Error::last_os_error())
    }
}

pub(crate) use cmux_tui_runtime::terminal_host_sys::unix::prepare_private_dir;

/// The shared `/tmp` directory that holds host sockets. Every user can
/// create names there, so the directory must be a real one this user owns.
pub(crate) fn prepare_endpoint_dir(path: &Path) -> anyhow::Result<()> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.file_type().is_symlink() || !metadata.is_dir() => {
            anyhow::bail!(
                "terminal host endpoint directory is not a directory: {}",
                path.display()
            );
        }
        Ok(_) => {}
        Err(error) if error.kind() == std_io::ErrorKind::NotFound => fs::create_dir_all(path)?,
        Err(error) => return Err(error.into()),
    }
    let metadata = fs::symlink_metadata(path)?;
    if metadata.file_type().is_symlink()
        || !metadata.is_dir()
        || metadata.uid() != crate::platform::effective_uid()
    {
        anyhow::bail!("terminal host endpoint directory is not this user's: {}", path.display());
    }
    if metadata.mode() & 0o077 != 0 {
        fs::set_permissions(path, fs::Permissions::from_mode(0o700))?;
        if fs::symlink_metadata(path)?.mode() & 0o077 != 0 {
            anyhow::bail!("terminal host endpoint directory is not private: {}", path.display());
        }
    }
    Ok(())
}

/// Connect to a host endpoint. Hosts run as this user, so a listener
/// owned by anyone else never receives the owner capability.
pub(crate) fn connect_with_retry(path: &Path) -> anyhow::Result<HostStream> {
    let deadline = Instant::now() + HOST_CONNECT_RETRY_WINDOW;
    loop {
        match HostStream::connect(path) {
            Ok(stream) => {
                crate::platform::require_unix_peer_uid(&stream, crate::platform::effective_uid())?;
                return Ok(stream);
            }
            Err(error) => {
                let now = Instant::now();
                if now >= deadline {
                    return Err(error.into());
                }
                std::thread::sleep(HOST_CONNECT_RETRY_INTERVAL.min(deadline - now));
            }
        }
    }
}
