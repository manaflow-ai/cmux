//! The folder a harness must exec in, by identity (device and inode): a sub-session's folder as
//! its start checked it (`hub/subsession_guard.rs` `CheckedFolder`). The harness process checks
//! it itself, after it changed into its folder by path and right before it execs, so a folder
//! renamed or a link swapped at any point after the start's check fails the spawn instead of
//! running the harness there. A start carries it to every spawn it makes: a direct child
//! (`agent/command.rs`, through a task-local [`CwdPin::scope`]), an agent host (`SpawnSpec`), and
//! the fresh host that replaces one that did not answer. Unix only; Windows spawns as before.

use serde::{Deserialize, Serialize};
use std::future::Future;
use std::path::Path;

/// A folder's device and inode, as `std::os::unix::fs::MetadataExt` reads them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CwdPin {
    pub dev: u64,
    pub ino: u64,
}

tokio::task_local! {
    static PIN: CwdPin;
}

impl CwdPin {
    /// The pin of the folder `dir` leads to now; None when it cannot be read, or off unix.
    pub fn of(dir: &Path) -> Option<Self> {
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            std::fs::metadata(dir).ok().map(|m| Self { dev: m.dev(), ino: m.ino() })
        }
        #[cfg(not(unix))]
        {
            let _ = dir;
            None
        }
    }

    /// Runs `f` with every harness command it builds pinned to `pin` (none: as before).
    pub async fn scope<F: Future>(pin: Option<Self>, f: F) -> F::Output {
        match pin {
            Some(pin) => PIN.scope(pin, f).await,
            None => f.await,
        }
    }

    /// The pin of the [`CwdPin::scope`] this task runs in, if any.
    pub fn current() -> Option<Self> {
        PIN.try_with(|pin| *pin).ok()
    }

    /// Opens `dir` and verifies via `fstat(2)` that its `(dev, ino)` matches `pin` (else `ESTALE`).
    /// The returned descriptor is passed to `cmux_process::Command::current_dir_fd` (`addfchdir_np`
    /// on macOS), giving strictly stronger zero-TOCTOU pinning with zero `fork()` / `pre_exec`.
    #[cfg(unix)]
    pub fn open_pinned_dir(
        dir: &Path,
        pin: Option<Self>,
    ) -> std::io::Result<Option<std::os::fd::OwnedFd>> {
        use std::ffi::CString;
        use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
        use std::os::unix::ffi::OsStrExt;
        let Some(Self { dev, ino }) = pin else { return Ok(None) };
        let c_dir = CString::new(dir.as_os_str().as_bytes())
            .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidInput, "NUL in path"))?;
        #[cfg(target_os = "macos")]
        let raw = {
            // `O_SEARCH` (0x4000_0000 on Darwin) opens execute-only directories too.
            const O_SEARCH: libc::c_int = 0x4000_0000;
            // SAFETY: NUL-terminated path and valid open(2) flags.
            let fd = unsafe {
                libc::open(c_dir.as_ptr(), O_SEARCH | libc::O_DIRECTORY | libc::O_CLOEXEC)
            };
            if fd < 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::EINVAL) {
                unsafe {
                    libc::open(c_dir.as_ptr(), libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC)
                }
            } else {
                fd
            }
        };
        #[cfg(target_os = "linux")]
        // `O_PATH | O_DIRECTORY` opens execute-only (`0111`) directories on Linux without requiring
        // read permission, and supports both `fstat` and `fchdir` (Linux >= 3.5).
        // SAFETY: NUL-terminated path and valid open(2) flags.
        let raw = unsafe {
            libc::open(c_dir.as_ptr(), libc::O_PATH | libc::O_DIRECTORY | libc::O_CLOEXEC)
        };
        #[cfg(not(any(target_os = "macos", target_os = "linux")))]
        // SAFETY: NUL-terminated path and valid open(2) flags.
        let raw = unsafe {
            libc::open(c_dir.as_ptr(), libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC)
        };
        if raw < 0 {
            return Err(std::io::Error::last_os_error());
        }
        // SAFETY: `open` returned a fresh descriptor owned here.
        let fd = unsafe { OwnedFd::from_raw_fd(raw) };
        let mut st = std::mem::MaybeUninit::<libc::stat>::uninit();
        // SAFETY: `fstat` writes into `st` for our open descriptor.
        if unsafe { libc::fstat(fd.as_raw_fd(), st.as_mut_ptr()) } != 0 {
            return Err(std::io::Error::last_os_error());
        }
        // SAFETY: `fstat` succeeded and initialized `st`.
        let st = unsafe { st.assume_init() };
        #[allow(clippy::unnecessary_cast)]
        let here = (st.st_dev as u64, st.st_ino as u64);
        if here == (dev, ino) {
            Ok(Some(fd))
        } else {
            Err(std::io::Error::from_raw_os_error(libc::ESTALE))
        }
    }

    /// Makes `cmd` fail its spawn (`ESTALE`) unless the folder it changed into is `pin`'s. The
    /// check runs in the child after its `chdir` and before its `exec` (non-macOS Unix fallback).
    #[cfg(all(unix, not(target_os = "macos")))]
    pub fn pin(pin: Option<Self>, cmd: &mut tokio::process::Command) {
        let Some(Self { dev, ino }) = pin else { return };
        // SAFETY: the hook runs in the child between fork and exec. It calls only stat(2) on a
        // static C string and compares integers: no allocation, no lock, async-signal-safe.
        unsafe {
            cmd.pre_exec(move || {
                let mut st = std::mem::MaybeUninit::<libc::stat>::uninit();
                if libc::stat(c".".as_ptr(), st.as_mut_ptr()) != 0 {
                    return Err(std::io::Error::last_os_error());
                }
                let st = st.assume_init();
                // As `MetadataExt` widens them: `dev_t` is i32 on macOS.
                #[allow(clippy::unnecessary_cast)]
                let here = (st.st_dev as u64, st.st_ino as u64);
                if here == (dev, ino) {
                    Ok(())
                } else {
                    Err(std::io::Error::from_raw_os_error(libc::ESTALE))
                }
            });
        }
    }

    /// A command for `program`, pinned to `pin` ([`CwdPin::pin`]).
    #[cfg(all(unix, not(target_os = "macos")))]
    pub fn command(program: &str, pin: Option<Self>) -> tokio::process::Command {
        let mut cmd = tokio::process::Command::new(program);
        Self::pin(pin, &mut cmd);
        cmd
    }
}
