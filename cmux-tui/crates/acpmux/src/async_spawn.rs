//! Async child wrapper over `cmux_process::Command` for Unix.
//!
//! Spawns through `cmux_process::Command` (`posix_spawn` with `POSIX_SPAWN_CLOEXEC_DEFAULT` on
//! macOS — zero `fork()`), wraps piped stdio in nonblocking `tokio::net::unix::pipe` handles, and
//! awaits exit via `SIGCHLD` + `try_wait()` with zero per-child blocking threads.

#![cfg(unix)]

use std::io;
use std::os::fd::{AsRawFd, OwnedFd};
use std::process::ExitStatus;

use tokio::net::unix::pipe::{Receiver, Sender};
use tokio::signal::unix::{SignalKind, signal};

/// Asynchronous child handle backed by [`cmux_process::Child`].
#[derive(Debug)]
pub(crate) struct AsyncChild {
    pub stdin: Option<Sender>,
    pub stdout: Option<Receiver>,
    pub stderr: Option<Receiver>,
    inner: cmux_process::Child,
    kill_on_drop: bool,
    reaped: bool,
}

impl AsyncChild {
    /// Spawns `cmd` through `cmux_process::Command` (`posix_spawn` on macOS).
    /// When `kill_on_drop` is false, the child is detached on drop (matching
    /// `tokio::process::Command::kill_on_drop(false)`).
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
        if !kill_on_drop {
            child.detach(detach_reason);
        }
        Ok(Self { stdin, stdout, stderr, inner: child, kill_on_drop, reaped: false })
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
        let _ = self.start_kill();
        let _ = self.wait().await;
        Ok(())
    }

    pub(crate) fn try_wait(&mut self) -> io::Result<Option<ExitStatus>> {
        let status = self.inner.try_wait()?;
        if status.is_some() {
            self.reaped = true;
        }
        Ok(status)
    }

    /// Closes stdin (matching `tokio::process::Child::wait`) and awaits exit via `SIGCHLD`
    /// without dedicating a blocking thread per child.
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
                return self.inner.wait().inspect(|_| {
                    self.reaped = true;
                });
            }
        }
    }
}

impl Drop for AsyncChild {
    fn drop(&mut self) {
        if !self.kill_on_drop && self.inner.detached().is_none() {
            self.inner.detach("async child outlives handle");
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
