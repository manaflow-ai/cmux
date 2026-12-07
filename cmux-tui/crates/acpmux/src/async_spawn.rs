//! Async child wrapper over `cmux_process::Command` for Unix.
//!
//! Spawns through `cmux_process::Command` (`posix_spawn` with `POSIX_SPAWN_CLOEXEC_DEFAULT` on
//! macOS — zero `fork()`), wraps piped stdio in nonblocking `tokio::net::unix::pipe` handles, and
//! awaits exit via `SIGCHLD` + `try_wait()` with zero per-child blocking threads.

#![cfg(unix)]

use std::io;
use std::os::fd::{AsRawFd, OwnedFd};
use std::process::ExitStatus;
use std::sync::{LazyLock, Mutex};

use tokio::net::unix::pipe::{Receiver, Sender};
use tokio::signal::unix::{SignalKind, signal};
use tokio::sync::Notify;

#[derive(Default)]
struct OrphanState {
    pids: Vec<libc::pid_t>,
    /// Generation of the active reaper task (`0` when no task is running).
    running_gen: u64,
    next_gen: u64,
}

/// Process-wide `SIGCHLD`-driven orphan reaper for dropped unwaited [`AsyncChild`] handles.
/// Matches `tokio::process`'s orphan queue semantics: zero zombies for both `kill_on_drop = false`
/// (reaped without killing) and `kill_on_drop = true` (SIGKILL + async reap), with at most one
/// shared Tokio task and zero per-drop OS threads.
struct OrphanQueue {
    state: Mutex<OrphanState>,
    wake: Notify,
}

static ORPHANS: LazyLock<OrphanQueue> = LazyLock::new(|| OrphanQueue {
    state: Mutex::new(OrphanState::default()),
    wake: Notify::new(),
});

/// Reap any already-exited PIDs in `pids` without blocking (`WNOHANG`).
fn reap_ready(pids: &mut Vec<libc::pid_t>) {
    pids.retain(|&pid| {
        let mut status: libc::c_int = 0;
        loop {
            // SAFETY: `pid` is an unreaped child spawned by this process.
            let rc = unsafe { libc::waitpid(pid, &mut status, libc::WNOHANG) };
            if rc == 0 {
                return true; // still running
            }
            if rc < 0 && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
                continue;
            }
            // rc == pid (reaped) or ECHILD (already reaped)
            return false;
        }
    });
}

impl OrphanQueue {
    fn enqueue(&'static self, pid: libc::pid_t, runtime: Option<&tokio::runtime::Handle>) {
        if pid <= 0 {
            return;
        }
        let handle = runtime.cloned().or_else(|| tokio::runtime::Handle::try_current().ok());
        let (still_pending, spawn_gen) = {
            let mut guard = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            guard.pids.push(pid);
            reap_ready(&mut guard.pids);
            if guard.pids.is_empty() {
                (false, None)
            } else if guard.running_gen == 0 && handle.is_some() {
                guard.next_gen = guard.next_gen.wrapping_add(1).max(1);
                let my_gen = guard.next_gen;
                guard.running_gen = my_gen;
                (true, Some(my_gen))
            } else {
                (true, None)
            }
        };
        if !still_pending {
            return;
        }
        self.wake.notify_one();
        if let (Some(my_gen), Some(handle)) = (spawn_gen, handle) {
            struct Reset<'a>(&'a Mutex<OrphanState>, u64);
            impl Drop for Reset<'_> {
                fn drop(&mut self) {
                    let mut guard =
                        self.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                    if guard.running_gen == self.1 {
                        guard.running_gen = 0;
                    }
                }
            }
            // Construct before `spawn` so even if the runtime is shutting down and drops
            // the future without ever polling it, `running_gen` is still cleared.
            let reset = Reset(&self.state, my_gen);
            handle.spawn(async move {
                let _reset = reset;
                let Ok(mut sigchld) = signal(SignalKind::child()) else {
                    return;
                };
                loop {
                    let empty = {
                        let mut guard =
                            self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                        reap_ready(&mut guard.pids);
                        if guard.pids.is_empty() {
                            if guard.running_gen == my_gen {
                                guard.running_gen = 0;
                            }
                            true
                        } else {
                            false
                        }
                    };
                    if empty {
                        return;
                    }
                    tokio::select! {
                        got = sigchld.recv() => {
                            if got.is_none() {
                                return;
                            }
                        }
                        () = self.wake.notified() => {}
                    }
                }
            });
        }
    }
}

/// Asynchronous child handle backed by [`cmux_process::Child`].
#[derive(Debug)]
pub(crate) struct AsyncChild {
    pub stdin: Option<Sender>,
    pub stdout: Option<Receiver>,
    pub stderr: Option<Receiver>,
    inner: cmux_process::Child,
    runtime: Option<tokio::runtime::Handle>,
    kill_on_drop: bool,
    reaped: bool,
}

impl AsyncChild {
    /// Spawns `cmd` through `cmux_process::Command` (`posix_spawn` on macOS).
    /// Always detaches `inner` from `cmux_process::Child`'s 500ms-thread dropper; `AsyncChild`
    /// owns drop cleanup via [`ORPHANS`] (`SIGCHLD`-driven, zero per-drop OS threads, zero zombies).
    pub(crate) fn spawn(
        cmd: &mut cmux_process::Command,
        kill_on_drop: bool,
        detach_reason: &'static str,
    ) -> io::Result<Self> {
        let mut child = cmux_process::Command::spawn(cmd)?;
        let stdin = match child.stdin.take() {
            Some(pipe) => Some(into_async_sender(OwnedFd::from(pipe))?),
            None => None,
        };
        let stdout = match child.stdout.take() {
            Some(pipe) => Some(into_async_receiver(OwnedFd::from(pipe))?),
            None => None,
        };
        let stderr = match child.stderr.take() {
            Some(pipe) => Some(into_async_receiver(OwnedFd::from(pipe))?),
            None => None,
        };
        child.detach(detach_reason);
        let runtime = tokio::runtime::Handle::try_current().ok();
        Ok(Self { stdin, stdout, stderr, inner: child, runtime, kill_on_drop, reaped: false })
    }

    pub(crate) fn id(&self) -> Option<u32> {
        if self.reaped { None } else { Some(self.inner.id()) }
    }

    pub(crate) fn start_kill(&mut self) -> io::Result<()> {
        if self.reaped {
            return Ok(());
        }
        self.inner.kill()
    }

    pub(crate) async fn kill(&mut self) -> io::Result<()> {
        if let Err(err) = self.start_kill()
            && err.raw_os_error() != Some(libc::ESRCH)
            && err.kind() != io::ErrorKind::InvalidInput
        {
            return Err(err);
        }
        self.wait().await.map(|_| ())
    }

    pub(crate) fn try_wait(&mut self) -> io::Result<Option<ExitStatus>> {
        let status = self.inner.try_wait()?;
        if status.is_some() {
            self.reaped = true;
        }
        Ok(status)
    }

    /// Closes stdin (matching `tokio::process::Child::wait`) and awaits exit via `SIGCHLD`
    /// without dedicating a blocking thread per child or blocking a Tokio worker.
    pub(crate) async fn wait(&mut self) -> io::Result<ExitStatus> {
        drop(self.stdin.take());
        if let Some(status) = self.try_wait()? {
            return Ok(status);
        }
        let mut sigchld = signal(SignalKind::child())?;
        loop {
            if let Some(status) = self.try_wait()? {
                return Ok(status);
            }
            if sigchld.recv().await.is_none() {
                if let Some(status) = self.try_wait()? {
                    return Ok(status);
                }
                return Err(io::Error::new(
                    io::ErrorKind::BrokenPipe,
                    "SIGCHLD signal stream closed while waiting for child",
                ));
            }
        }
    }
}

impl Drop for AsyncChild {
    fn drop(&mut self) {
        drop((self.stdin.take(), self.stdout.take(), self.stderr.take()));
        if self.reaped {
            return;
        }
        if self.kill_on_drop {
            let _ = self.inner.kill();
        }
        if matches!(self.inner.try_wait(), Ok(Some(_))) {
            self.reaped = true;
            return;
        }
        if let Ok(pid) = libc::pid_t::try_from(self.inner.id()) {
            ORPHANS.enqueue(pid, self.runtime.as_ref());
        }
    }
}

/// Builds a [`cmux_process::Command`] from the program, args, env, and current_dir of a
/// `std::process::Command` (such as `tokio_cmd.as_std()`).
pub(crate) fn from_std(src: &std::process::Command, env_clear: bool) -> cmux_process::Command {
    let mut dst = cmux_process::Command::new(src.get_program());
    dst.args(src.get_args());
    if env_clear {
        dst.env_clear();
    }
    for (key, value) in src.get_envs() {
        match value {
            Some(v) => {
                dst.env(key, v);
            }
            None => {
                dst.env_remove(key);
            }
        }
    }
    if let Some(dir) = src.get_current_dir() {
        dst.current_dir(dir);
    }
    dst
}

fn set_nonblocking(fd: &OwnedFd) -> io::Result<()> {
    // SAFETY: F_GETFL/F_SETFL on a descriptor this function owns.
    let flags = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_GETFL) };
    if flags < 0 {
        return Err(io::Error::last_os_error());
    }
    if flags & libc::O_NONBLOCK == 0
        && unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn into_async_sender(fd: OwnedFd) -> io::Result<Sender> {
    set_nonblocking(&fd)?;
    Sender::from_owned_fd(fd)
}

fn into_async_receiver(fd: OwnedFd) -> io::Result<Receiver> {
    set_nonblocking(&fd)?;
    Receiver::from_owned_fd(fd)
}

/// Spawns a direct harness from a prepared `tokio::process::Command` on macOS via `posix_spawn`
/// (`addfchdir_np` for `cwd_pin` + `POSIX_SPAWN_START_SUSPENDED` nice/bg clear; zero `fork()`).
#[cfg(target_os = "macos")]
pub(crate) fn spawn_direct_agent(
    name: &str,
    cmd: &tokio::process::Command,
    cwd: &std::path::Path,
    profile_env: &std::collections::BTreeMap<String, String>,
) -> anyhow::Result<AsyncChild> {
    let env_clear =
        profile_env.get(crate::agent::REMOTE_ENV_POLICY_KEY).map(String::as_str) == Some("1");
    let mut cmux_cmd = from_std(cmd.as_std(), env_clear);
    cmux_cmd
        .stdin(cmux_process::Stdio::piped())
        .stdout(cmux_process::Stdio::piped())
        .stderr(cmux_process::Stdio::piped())
        .process_group(0);
    if let Some(dir_fd) =
        crate::cwd_pin::CwdPin::open_pinned_dir(cwd, crate::cwd_pin::CwdPin::current())
            .map_err(|e| crate::agent::spawn_error(&format!("spawn agent {name}"), e))?
    {
        use std::os::fd::AsFd;
        cmux_cmd
            .current_dir_fd(dir_fd.as_fd())
            .map_err(|e| crate::agent::spawn_error(&format!("spawn agent {name}"), e))?;
    }
    crate::cpu_class::start_at_normal_cmux(&mut cmux_cmd);
    AsyncChild::spawn(&mut cmux_cmd, true, "direct agent")
        .map_err(|e| crate::agent::spawn_error(&format!("spawn agent {name}"), e))
}

/// Spawns a durable host's harness through `cmux_process::Command` (zero `fork()` on macOS).
pub(crate) fn spawn_host_harness(
    program: &str,
    args: &[String],
    env: &[(String, String)],
    nonce: &str,
    cwd: &std::path::Path,
    cwd_pin: Option<crate::cwd_pin::CwdPin>,
) -> io::Result<AsyncChild> {
    let mut cmd = cmux_process::Command::new(program);
    cmd.args(args)
        .env_clear()
        .envs(env.iter().map(|(k, v)| (k, v)))
        .env_remove(crate::agent_credentials::LOCAL_REDACTION)
        .env(crate::agent_host::HOST_MARK, nonce)
        .stdin(cmux_process::Stdio::piped())
        .stdout(cmux_process::Stdio::piped())
        .stderr(cmux_process::Stdio::piped())
        .process_group(0);
    if let Some(dir_fd) = crate::cwd_pin::CwdPin::open_pinned_dir(cwd, cwd_pin)? {
        use std::os::fd::AsFd;
        cmd.current_dir_fd(dir_fd.as_fd())?;
    } else {
        cmd.current_dir(cwd);
    }
    crate::cpu_class::start_at_normal_cmux(&mut cmd);
    AsyncChild::spawn(&mut cmd, false, "agent host harness")
}

/// Spawns a standalone background-task runner in its own session (`hub/bg_tasks.rs`).
pub(crate) fn spawn_bg_runner(
    runner: &crate::self_command::SelfCommand,
    arg: &str,
) -> io::Result<AsyncChild> {
    let mut cmd = runner.process_command(&[arg]);
    cmd.stdin(cmux_process::Stdio::piped())
        .stdout(cmux_process::Stdio::piped())
        .stderr(cmux_process::Stdio::null())
        .new_session();
    AsyncChild::spawn(&mut cmd, false, "bg task runner outlives daemon")
}

/// Spawns the login shell probe in its own session without `fork()` on macOS (`login_env.rs`).
pub(crate) fn spawn_login_shell(shell: &str, script: &str) -> io::Result<AsyncChild> {
    let mut cmd = cmux_process::Command::new(shell);
    cmd.args(["-l", "-i", "-c", script])
        .stdin(cmux_process::Stdio::null())
        .stdout(cmux_process::Stdio::piped())
        .stderr(cmux_process::Stdio::null())
        .new_session()
        .env_clear();
    for key in ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"] {
        if let Some(v) = std::env::var_os(key) {
            cmd.env(key, v);
        }
    }
    for (key, v) in std::env::vars_os() {
        if key.to_str().is_some_and(|k| k.starts_with("LC_")) {
            cmd.env(key, v);
        }
    }
    cmd.env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
        .env("SHELL", shell)
        .env("ACPMUX_LOGIN_ENV", "0");
    AsyncChild::spawn(&mut cmd, true, "login env probe")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    fn pid_reaped(pid: libc::pid_t) -> bool {
        // SAFETY: probe child status with `kill(pid, 0)` — once reaped, ESRCH is returned
        // (whereas a zombie still returns 0 for `kill(pid, 0)`!).
        unsafe {
            libc::kill(pid, 0) != 0
                && io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH)
        }
    }

    async fn wait_for_reap(pid: libc::pid_t) -> bool {
        for _ in 0..100 {
            if pid_reaped(pid) {
                return true;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        pid_reaped(pid)
    }

    #[tokio::test]
    async fn async_child_pipes_and_wait() {
        let mut cmd = cmux_process::Command::new("/bin/sh");
        cmd.args(["-c", "read line; echo \"got:$line\""])
            .stdin(cmux_process::Stdio::piped())
            .stdout(cmux_process::Stdio::piped())
            .stderr(cmux_process::Stdio::null());
        let mut child = AsyncChild::spawn(&mut cmd, true, "test").expect("spawn");
        assert!(child.id().is_some());
        let mut stdin = child.stdin.take().expect("stdin");
        stdin.write_all(b"hello\n").await.expect("write");
        drop(stdin);
        let mut stdout = child.stdout.take().expect("stdout");
        let mut out = String::new();
        stdout.read_to_string(&mut out).await.expect("read");
        let status = child.wait().await.expect("wait");
        assert!(status.success());
        assert_eq!(out.trim(), "got:hello");
        assert_eq!(child.id(), None);
    }

    #[tokio::test]
    async fn async_child_fast_exit_before_wait() {
        let mut cmd = cmux_process::Command::new("/bin/sh");
        cmd.args(["-c", "exit 7"])
            .stdin(cmux_process::Stdio::null())
            .stdout(cmux_process::Stdio::null())
            .stderr(cmux_process::Stdio::null());
        let mut child = AsyncChild::spawn(&mut cmd, false, "test").expect("spawn");
        tokio::time::sleep(Duration::from_millis(50)).await;
        let status = child.wait().await.expect("wait");
        assert_eq!(status.code(), Some(7));
    }

    #[tokio::test]
    async fn async_child_drop_kill_on_drop_false_reaps_without_zombie() {
        let mut cmd = cmux_process::Command::new("/bin/sh");
        cmd.args(["-c", "sleep 0.05; exit 0"])
            .stdin(cmux_process::Stdio::null())
            .stdout(cmux_process::Stdio::null())
            .stderr(cmux_process::Stdio::null());
        let child = AsyncChild::spawn(&mut cmd, false, "test orphan reap").expect("spawn");
        let pid = child.id().expect("pid") as libc::pid_t;
        // Drop without waiting: orphan reaper must reap the child once it exits (zero zombies!).
        drop(child);
        assert!(
            wait_for_reap(pid).await,
            "dropped kill_on_drop=false child pid {pid} leaked as a zombie"
        );
    }

    #[tokio::test]
    async fn async_child_drop_kill_on_drop_true_kills_and_reaps_promptly() {
        let mut cmd = cmux_process::Command::new("/bin/sleep");
        cmd.arg("30")
            .stdin(cmux_process::Stdio::null())
            .stdout(cmux_process::Stdio::null())
            .stderr(cmux_process::Stdio::null());
        let child = AsyncChild::spawn(&mut cmd, true, "test kill on drop").expect("spawn");
        let pid = child.id().expect("pid") as libc::pid_t;
        drop(child);
        assert!(
            wait_for_reap(pid).await,
            "dropped kill_on_drop=true child pid {pid} was not killed and reaped"
        );
    }

    #[tokio::test]
    async fn async_child_explicit_kill_reaps_child() {
        let mut cmd = cmux_process::Command::new("/bin/sleep");
        cmd.arg("30")
            .stdin(cmux_process::Stdio::null())
            .stdout(cmux_process::Stdio::null())
            .stderr(cmux_process::Stdio::null());
        let mut child = AsyncChild::spawn(&mut cmd, false, "test explicit kill").expect("spawn");
        let pid = child.id().expect("pid") as libc::pid_t;
        child.kill().await.expect("kill");
        assert!(pid_reaped(pid), "explicitly killed child pid {pid} must be reaped");
    }
}
