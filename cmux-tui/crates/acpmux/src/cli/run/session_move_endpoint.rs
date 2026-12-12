//! Runtime-independent ownership of the known lane-copy relay tools.
use super::{Command, LocalBridge};
use anyhow::{Context as _, Result, bail};
#[cfg(unix)]
use std::os::fd::{AsFd as _, AsRawFd as _};
use std::process::ExitStatus;
use std::time::{Duration, Instant};
use tokio::process::{ChildStderr, ChildStdin, ChildStdout};

pub(super) struct Endpoint {
    pub(super) child: Child,
    bridge: Option<LocalBridge>,
    #[cfg(unix)]
    group: Option<cmux_process::ChildGroup>,
    #[cfg(unix)]
    lifetime: Option<std::fs::File>,
}

/// Async pipes and a cancellation-safe cached receipt from an owned OS waiter.
/// The waiter uses cmux_process, so neither reaping nor cancellation needs Tokio.
pub(super) struct Child {
    pub(super) stdin: Option<ChildStdin>,
    pub(super) stdout: Option<ChildStdout>,
    pub(super) stderr: Option<ChildStderr>,
    id: Option<u32>,
    status: Option<std::result::Result<ExitStatus, String>>,
    done: tokio::sync::oneshot::Receiver<Result<ExitStatus>>,
}

impl Child {
    #[cfg(test)]
    pub(super) fn id(&self) -> Option<u32> {
        self.id
    }

    pub(super) async fn wait(&mut self) -> Result<ExitStatus> {
        drop(self.stdin.take());
        if let Some(status) = &self.status {
            return status.clone().map_err(anyhow::Error::msg);
        }
        let result = match (&mut self.done).await {
            Ok(result) => result,
            Err(error) => Err(error).context("lane-copy waiter ended without a receipt"),
        };
        self.id = None;
        let result = result.map_err(|error| format!("{error:#}"));
        self.status = Some(result.clone());
        result.map_err(anyhow::Error::msg)
    }
}

impl Endpoint {
    pub(super) fn spawn(cmd: Command, bridge: Option<LocalBridge>) -> Result<Self> {
        #[cfg(unix)]
        {
            let group = cmux_process::ChildGroup::new().context("owning the lane-copy group")?;
            let source = cmd.as_std();
            let mut command = cmux_process::Command::new(source.get_program());
            command.args(source.get_args());
            for (key, value) in source.get_envs() {
                if let Some(value) = value {
                    command.env(key, value);
                } else {
                    command.env_remove(key);
                }
            }
            if let Some(directory) = source.get_current_dir() {
                command.current_dir(directory);
            }
            // Build the lifetime reader before spawn: descriptor exhaustion must
            // never leave a running relay without its independent exit proof.
            let (stderr_read, stderr_write) = std::io::pipe()?;
            let lifetime = std::fs::File::from(stderr_read.as_fd().try_clone_to_owned()?);
            let stderr = ChildStderr::from_std(std::process::ChildStderr::from(
                std::os::fd::OwnedFd::from(stderr_read),
            ))?;
            // The copy protocol always owns all three streams. Every known local
            // relay descendant (sh, cat, find, Python archives, rsync, ssh)
            // retains stderr until exit. This is not a lifetime proof for
            // arbitrary daemonizing tools.
            command
                .process_group(group.id())
                .stdin(cmux_process::Stdio::piped())
                .stdout(cmux_process::Stdio::piped())
                .stderr(cmux_process::Stdio::from(std::os::fd::OwnedFd::from(stderr_write)));
            // bounded: the OS waiter below uses the transfer bound; Endpoint Drop
            // independently drains the owned group on cancellation.
            let mut process = command.spawn().context("starting the lane-data rsync endpoint")?;
            drop(command); // No parent-owned lifetime writer may survive spawn.
            let (done, receipt) = tokio::sync::oneshot::channel();
            let mut endpoint = Self {
                child: Child {
                    stdin: None,
                    stdout: None,
                    stderr: Some(stderr),
                    id: Some(process.id()),
                    status: None,
                    done: receipt,
                },
                bridge,
                group: Some(group),
                lifetime: Some(lifetime),
            };
            endpoint.child.stdin = Some(ChildStdin::from_std(
                process.stdin.take().context("lane-copy stdin missing")?,
            )?);
            endpoint.child.stdout = Some(ChildStdout::from_std(
                process.stdout.take().context("lane-copy stdout missing")?,
            )?);
            std::thread::Builder::new()
                .name("lane-copy-wait".into())
                .spawn(move || {
                    let result = (|| {
                        // timeout: give the copy child a short cleanup grace after its transfer bound
                        if let Some(status) =
                            process.wait_timeout(super::COPY_BOUND + Duration::from_secs(5))? // timeout: cleanup grace after the transfer bound
                        let bound = super::COPY_BOUND + Duration::from_secs(5);
                        if let Some(status) = process.wait_timeout(bound)? {
                            return Ok(status);
                        }
                        process.kill().context("ending an overdue lane-copy child")?;
                        let _ = process.wait_timeout(Duration::from_secs(2)); // timeout: reap the killed copy child without blocking the move
                        bail!("lane-copy child exceeded the transfer deadline; source retained")
                    })();
                    // Dropping the managed handle also owns cleanup on wait errors.
                    drop(process);
                    let _ = done.send(result);
                })
                .context("starting the lane-copy status waiter")?;
            Ok(endpoint)
        }
        #[cfg(not(unix))]
        {
            let _ = (cmd, bridge);
            bail!("lane-copy process ownership requires Unix")
        }
    }

    /// Ordinary failures await this before the caller reclaims staged files.
    /// Cancellation leaves the same OS worker owning the group without Tokio.
    pub(super) async fn shutdown(&mut self) -> Result<()> {
        #[cfg(unix)]
        if let Some(done) = self.stop() {
            done.await.context("lane-copy cleanup worker ended without a receipt")??;
        }
        tokio::time::timeout(Duration::from_secs(2), self.child.wait()) // timeout: child reaping is bounded after cancellation
            .await
            .context("reaping the lane-copy child timed out")??;
        Ok(())
    }

    #[cfg(unix)]
    fn stop(&mut self) -> Option<tokio::sync::oneshot::Receiver<Result<()>>> {
        use std::sync::{Arc, Mutex};
        let group = self.group.take()?;
        drop(self.bridge.take());
        let _ = group.signal(libc::SIGKILL);
        let (done, receipt) = tokio::sync::oneshot::channel();
        let owned = Arc::new(Mutex::new(Some((group, self.lifetime.take(), done))));
        let worker_owned = Arc::clone(&owned);
        if let Err(error) = std::thread::Builder::new()
            .name("lane-copy-cleanup".into())
            .spawn(move || complete(worker_owned))
        {
            tracing::warn!(%error, "lane-copy cleanup worker could not start");
            complete(owned);
        }
        Some(receipt)
    }
}

impl Drop for Endpoint {
    fn drop(&mut self) {
        #[cfg(unix)]
        let _ = self.stop();
    }
}

#[cfg(unix)]
type Cleanup = std::sync::Arc<
    std::sync::Mutex<
        Option<(
            cmux_process::ChildGroup,
            Option<std::fs::File>,
            tokio::sync::oneshot::Sender<Result<()>>,
        )>,
    >,
>;

#[cfg(unix)]
fn complete(owned: Cleanup) {
    let work = owned.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take();
    if let Some((group, lifetime, done)) = work {
        let result = drain(&group, lifetime.as_ref());
        if let Err(error) = &result {
            tracing::warn!(%error, "lane-copy cleanup incomplete; source must be retained");
        }
        drop(group);
        let _ = done.send(result);
    }
}

#[cfg(unix)]
fn drain(group: &cmux_process::ChildGroup, lifetime: Option<&std::fs::File>) -> Result<()> {
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        // The separate watchdog stays unreaped even if the status waiter has
        // reaped the endpoint itself. Never signal this ID after releasing it.
        let signal = group.signal(libc::SIGKILL);
        let lifetime = lifetime.context("lane-copy stderr lifetime owner missing")?;
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            bail!("lane-copy descendants did not stop within five seconds; source retained");
        }
        let mut observed =
            libc::pollfd { fd: lifetime.as_raw_fd(), events: libc::POLLHUP, revents: 0 };
        // SAFETY: the worker owns this live descriptor and the pollfd storage.
        // Darwin requires POLLHUP in the requested mask to register its read
        // filter. Omitting POLLIN avoids readiness spins on buffered diagnostics;
        // neither observation nor the independent consumer can hide writer exit.
        let result = unsafe { libc::poll(&mut observed, 1, left.as_millis().min(10) as i32) };
        if result < 0 {
            let error = std::io::Error::last_os_error();
            if error.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return Err(error).context("observing lane-copy stderr lifetime");
        }
        if observed.revents & (libc::POLLNVAL | libc::POLLERR) != 0 {
            bail!("lane-copy stderr lifetime could not be observed; source retained");
        }
        if Instant::now() >= deadline {
            bail!("lane-copy descendant observation exceeded its deadline; source retained");
        }
        if observed.revents & libc::POLLHUP != 0 {
            // Darwin may reject a signal to a group containing only zombies.
            // Writer closure is the independent exit proof; a signal error must
            // still fail cleanup whenever a known relay writer remains alive.
            return Ok(());
        }
        if let Err(error) = signal
            && error.raw_os_error() != Some(libc::ESRCH)
        {
            return Err(error).context("ending the lane-copy process group");
        }
    }
}
