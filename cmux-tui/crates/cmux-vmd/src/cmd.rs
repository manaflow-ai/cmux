//! Processes the daemon runs: short commands (`ip`, `nft`, `cp`) on the blocking pool, and the
//! Firecracker processes it owns.
//!
//! A Firecracker outlives the daemon on purpose (a restart reattaches), so its pid is checked
//! through its API socket's peer credentials before any signal: a recycled pid is never touched,
//! and nothing reads `/proc`.

use std::io::Write as _;
use std::os::fd::{FromRawFd as _, OwnedFd};
use std::path::Path;
use std::process::Output;
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use cmux_process::{Command, Stdio};

/// Run `cmd` to its end on the blocking pool, feeding it `stdin` when given.
pub async fn output(mut cmd: Command, stdin: Option<Vec<u8>>) -> Result<Output> {
    tokio::task::spawn_blocking(move || -> Result<Output> {
        let Some(input) = stdin else {
            return Ok(cmd.output()?);
        };
        cmd.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
        let mut child = cmd.spawn()?;
        if let Some(mut pipe) = child.stdin.take() {
            pipe.write_all(&input)?;
        }
        Ok(child.wait_with_output()?)
    })
    .await
    .context("command task")?
}

/// Connect to the Unix socket at `sock`, served by the uid that owns its directory.
///
/// A jailed Firecracker owns its socket directory (`run/` in its chroot) and can put anything
/// there, a symlink to a host socket or to another machine's included. The directory's owner is
/// set by root and the jail can't change it, so a socket whose server is any other uid (root's
/// services, another machine's VMM) is refused. Unjailed, root owns the directory and serves it.
pub async fn connect_owned(sock: &Path) -> Result<tokio::net::UnixStream> {
    use std::os::unix::fs::{FileTypeExt as _, MetadataExt as _};
    let st =
        std::fs::symlink_metadata(sock).with_context(|| format!("lstat {}", sock.display()))?;
    anyhow::ensure!(st.file_type().is_socket(), "{} is not a socket", sock.display());
    let parent = sock.parent().context("socket path has no directory")?;
    let owner = std::fs::symlink_metadata(parent)
        .with_context(|| format!("lstat {}", parent.display()))?
        .uid();
    let stream = tokio::net::UnixStream::connect(sock)
        .await
        .with_context(|| format!("connect {}", sock.display()))?;
    let peer = stream.peer_cred().context("peer credentials")?.uid();
    anyhow::ensure!(
        peer == owner,
        "{} is served by uid {peer}, not its directory's owner {owner}; refused",
        sock.display()
    );
    Ok(stream)
}

/// The pid of the Firecracker listening on API socket `api`, from the socket's peer credentials.
pub async fn firecracker_pid(api: &Path) -> Option<u32> {
    let stream =
        tokio::time::timeout(Duration::from_secs(1), connect_owned(api)).await.ok()?.ok()?;
    stream.peer_cred().ok()?.pid().and_then(|p| u32::try_from(p).ok())
}

/// Reap `pid` if it is our exited child. True when it was reaped.
pub fn reap(pid: u32) -> bool {
    let Ok(p) = libc::pid_t::try_from(pid) else { return false };
    let mut status = 0;
    // SAFETY: waitpid(2) on one pid with WNOHANG; `status` is a valid out pointer.
    unsafe { libc::waitpid(p, &raw mut status, libc::WNOHANG) == p }
}

fn gone(pid: libc::pid_t) -> bool {
    // SAFETY: kill(2) with signal 0 sends nothing; it only reports whether the pid exists.
    let rc = unsafe { libc::kill(pid, 0) };
    rc != 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH)
}

/// A Firecracker that was sent SIGKILL and has not exited yet. It still holds its tap device
/// and memory, so nothing may start in its slot until [`Exiting::wait`] says it is gone. The
/// pidfd pins the process: a recycled pid is never mistaken for it.
pub struct Exiting {
    pid: u32,
    fd: tokio::io::unix::AsyncFd<OwnedFd>,
}

impl Exiting {
    /// Wait (`bound` at most) for the process to exit; true when it did.
    pub async fn wait(&self, bound: Duration) -> bool {
        let done = tokio::time::timeout(bound, self.fd.readable()).await.is_ok();
        if done {
            reap(self.pid);
        }
        done
    }

    pub fn pid(&self) -> u32 {
        self.pid
    }
}

fn pidfd_open(pid: libc::pid_t) -> Option<OwnedFd> {
    // SAFETY: pidfd_open(2) with no flags; a non-negative return is a new fd we now own.
    let fd = unsafe { libc::syscall(libc::SYS_pidfd_open, pid, 0) };
    let fd = i32::try_from(fd).ok().filter(|f| *f >= 0)?;
    // SAFETY: `fd` was just returned by the kernel and nothing else holds it.
    Some(unsafe { OwnedFd::from_raw_fd(fd) })
}

/// How long the kill waits before handing the exit to whoever next needs the slot.
const KILL_WAIT: Duration = Duration::from_secs(3);

/// SIGKILL the Firecracker behind API socket `api` when it is still `pid`, then wait (3 s at most) for it to
/// go. A large guest can take longer than that to tear down, and until it has, its tap device is
/// busy (a new Firecracker in the slot fails with EBUSY): that case returns the [`Exiting`]
/// process for the next start in the slot to wait on.
pub async fn kill_firecracker(api: &Path, pid: u32) -> Option<Exiting> {
    if firecracker_pid(api).await != Some(pid) {
        return None;
    }
    let p = libc::pid_t::try_from(pid).ok()?;
    let pidfd = pidfd_open(p);
    // SAFETY: kill(2) on the pid that serves this machine's API socket right now.
    unsafe {
        libc::kill(p, libc::SIGKILL);
    }
    if let Some(fd) = pidfd.and_then(|fd| tokio::io::unix::AsyncFd::new(fd).ok()) {
        let exiting = Exiting { pid, fd };
        return if exiting.wait(KILL_WAIT).await { None } else { Some(exiting) };
    }
    // No pidfd (a kernel before 5.3): poll the pid.
    let start = Instant::now();
    while start.elapsed() < KILL_WAIT {
        if reap(pid) || gone(p) {
            return None;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn exiting_waits_for_the_process_not_the_pid_check() {
        let mut child = std::process::Command::new("sleep").arg("30").spawn().unwrap();
        let pid = child.id();
        let p = libc::pid_t::try_from(pid).unwrap();
        let fd = tokio::io::unix::AsyncFd::new(pidfd_open(p).expect("pidfd_open")).unwrap();
        let exiting = Exiting { pid, fd };
        assert!(!exiting.wait(Duration::from_millis(100)).await, "a live process is not gone");
        // SAFETY: kill(2) on the child this test just started.
        unsafe {
            libc::kill(p, libc::SIGKILL);
        }
        assert!(exiting.wait(Duration::from_secs(5)).await, "a killed process is gone");
        // wait() reaped it, so the handle's own wait finds nothing left (ECHILD) or its status.
        let _ = child.try_wait();
    }
}
