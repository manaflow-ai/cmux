//! Child-process owner for `cmux carrier hub`, using event-driven
//! [`cmux_process::Child::wait_or_wake`] so an idle tunnel sleeps with zero
//! timer wakeups while still reacting in <1 ms to stop requests or drop.

use super::{HubLauncher, RunningHub};
use async_trait::async_trait;
use cmux_scope::ThreadBuilderExt as _;
use ring::rand::{SecureRandom as _, SystemRandom};
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::time::Duration;
use tokio::sync::watch;
use zeroize::Zeroizing;

/// The real hub: `cmux wg hub --config - --socket S --client-token-stdin
/// --exit-with-parent`, the token and config on its stdin, ready when it
/// prints its `hub-ready` line.
pub(crate) struct ProcessHubLauncher {
    exe: PathBuf,
    token: Zeroizing<String>,
    ready_timeout: Duration,
    /// How long a hub gets after SIGTERM before SIGKILL.
    pub(super) kill_after: Duration,
}

impl ProcessHubLauncher {
    /// `exe` is this cmux binary. The hub token is random per supervisor; ssh
    /// (port 22) needs none, anything else through the hub does.
    pub(crate) fn new(exe: PathBuf) -> Result<Self, String> {
        let mut bytes = Zeroizing::new([0u8; 24]);
        SystemRandom::new().fill(bytes.as_mut()).map_err(|_| "no random source".to_owned())?;
        let token = Zeroizing::new(bytes.iter().map(|b| format!("{b:02x}")).collect::<String>());
        // Covers endpoint resolution and the first handshake inside `wg hub`.
        Ok(Self { exe, token, ready_timeout: Duration::from_secs(45), kill_after: HUB_KILL_AFTER })
    }
}

/// What the hub's owner thread is asked to do with its child.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum HubSignal {
    /// SIGTERM: the hub removes its socket and exits.
    Term,
    /// SIGKILL, through the owned `Child`.
    Kill,
}

/// How often the owner thread looks for a signal request while it waits on
/// the child's exit event (the wait itself is an event, not a poll).
const HUB_OWNER_TICK: Duration = Duration::from_millis(50);

/// SIGTERM to SIGKILL, for a stop and for an abandoned hub alike.
const HUB_KILL_AFTER: Duration = Duration::from_secs(5);

/// The owner thread: the one place that holds the `Child`, waits on it, and
/// signals it. A signal goes out only after `try_wait` said the child still
/// runs and before this same thread reaps it, so its pid cannot have been
/// reused; nothing else ever signals the hub. A dropped `ProcessHub` (its
/// sender gone) counts as `Term`.
/// What the owner thread needs of the hub's child; a seam so a test can
/// make the exit-event wait fail.
pub(super) trait HubChild {
    fn id(&self) -> u32;
    fn try_wait(&mut self) -> std::io::Result<Option<std::process::ExitStatus>>;
    fn wait_timeout(
        &mut self,
        limit: Duration,
    ) -> std::io::Result<Option<std::process::ExitStatus>>;
    fn wait_or_wake(
        &mut self,
        limit: Option<Duration>,
        wake_fd: Option<std::os::fd::RawFd>,
    ) -> std::io::Result<Option<std::process::ExitStatus>> {
        let _ = wake_fd;
        self.wait_timeout(limit.unwrap_or(HUB_OWNER_TICK))
    }
    fn kill(&mut self) -> std::io::Result<()>;
    fn wait(&mut self) -> std::io::Result<std::process::ExitStatus>;
}

impl HubChild for cmux_process::Child {
    fn id(&self) -> u32 {
        cmux_process::Child::id(self)
    }
    fn try_wait(&mut self) -> std::io::Result<Option<std::process::ExitStatus>> {
        cmux_process::Child::try_wait(self)
    }
    fn wait_timeout(
        &mut self,
        limit: Duration,
    ) -> std::io::Result<Option<std::process::ExitStatus>> {
        cmux_process::Child::wait_timeout(self, limit)
    }
    fn wait_or_wake(
        &mut self,
        limit: Option<Duration>,
        wake_fd: Option<std::os::fd::RawFd>,
    ) -> std::io::Result<Option<std::process::ExitStatus>> {
        cmux_process::Child::wait_or_wake(self, limit, wake_fd)
    }
    fn kill(&mut self) -> std::io::Result<()> {
        cmux_process::Child::kill(self)
    }
    fn wait(&mut self) -> std::io::Result<std::process::ExitStatus> {
        cmux_process::Child::wait(self)
    }
}

/// The child can no longer be watched (its exit event could not be set up,
/// say with no descriptors left): it is still this thread's, so it is killed
/// and reaped here, and only then reported ended. Dropping it instead would
/// leave a live hub no stop could reach, holding its socket's lock.
///
/// `ECHILD` is the one exception: the child was already reaped elsewhere (an
/// inherited `SIGCHLD = SIG_IGN` makes the kernel reap it), so this thread no
/// longer owns its pid, which may now be another process's. It is never
/// signaled; the hub is reported ended as it is.
fn kill_and_reap(child: &mut impl HubChild, why: &std::io::Error) -> String {
    if why.raw_os_error() == Some(libc::ECHILD) {
        // `carrier tunnel` resets SIGCHLD at start (`reap_own_children`), so
        // this should never happen.
        eprintln!("carrier tunnel: hub reaped elsewhere (unexpected); not signaled");
        return format!("{:?} (reaped elsewhere)", why.kind());
    }
    eprintln!("carrier tunnel: hub wait failed ({:?}); killing and reaping it", why.kind());
    let _ = child.kill();
    match child.wait() {
        Ok(status) => format!("{status} (after {:?})", why.kind()),
        Err(e) => format!("{:?} (after {:?})", e.kind(), why.kind()),
    }
}

/// Takes back the default `SIGCHLD` disposition for this process. A parent
/// that ran us with `SIGCHLD = SIG_IGN` (inherited across exec) would make the
/// kernel reap the hub the moment it exits, behind the owner thread's back;
/// its pid could then be reused, and any pid-based signal (the stop's SIGTERM,
/// the SIGKILL after a failed wait) could hit an unrelated process. With the
/// default disposition an exited hub stays a zombie until its owner thread
/// reaps it, so while that thread holds the `Child` its pid is the hub's and
/// kill-then-wait is safe on every path. Call it before the first hub spawn.
pub(crate) fn reap_own_children() -> bool {
    // SAFETY: `signal` with `SIG_DFL` installs no handler code; it only
    // changes this process's disposition, before any hub is spawned.
    unsafe { libc::signal(libc::SIGCHLD, libc::SIG_DFL) != libc::SIG_ERR }
}

pub(super) fn own_hub(
    child: impl HubChild,
    requests: std::sync::mpsc::Receiver<HubSignal>,
    done: watch::Sender<Option<String>>,
    kill_after: Duration,
) {
    own_hub_with_wake(child, requests, done, kill_after, None);
}

fn own_hub_with_wake(
    mut child: impl HubChild,
    requests: std::sync::mpsc::Receiver<HubSignal>,
    done: watch::Sender<Option<String>>,
    kill_after: Duration,
    wake: Option<cmux_process::WaitWakeRx>,
) {
    use std::sync::mpsc::TryRecvError;
    let (mut asked_term, mut asked_kill, mut wake_eof) = (false, false, false);
    let mut orphaned_at: Option<std::time::Instant> = None;
    let why = loop {
        // Drain the wake pipe BEFORE reading `requests` so a signal sent right after `try_recv`
        // leaves its wake byte unread for `wait_or_wake` (no lost-wakeup race).
        if !wake_eof && let Some(rx) = &wake {
            wake_eof = rx.drain();
        }
        let request = match requests.try_recv() {
            Ok(signal) => Some(signal),
            Err(TryRecvError::Disconnected) => {
                let since = *orphaned_at.get_or_insert_with(std::time::Instant::now);
                if !asked_term {
                    Some(HubSignal::Term)
                } else if !asked_kill && since.elapsed() >= kill_after {
                    Some(HubSignal::Kill)
                } else {
                    None
                }
            }
            Err(TryRecvError::Empty) => None,
        };
        if let Some(signal) = request {
            match child.try_wait() {
                Ok(Some(status)) => break status.to_string(),
                Err(e) => break kill_and_reap(&mut child, &e),
                Ok(None) => match signal {
                    HubSignal::Kill => {
                        asked_kill = true;
                        let _ = child.kill();
                    }
                    HubSignal::Term if !asked_term => {
                        asked_term = true;
                        if let Ok(pid) = libc::pid_t::try_from(child.id()) {
                            // SAFETY: unreaped owned child; this thread alone reaps it.
                            unsafe { libc::kill(pid, libc::SIGTERM) };
                        }
                    }
                    HubSignal::Term => {}
                },
            }
            continue;
        }
        let (limit, wake_fd) = match orphaned_at {
            Some(since) if !asked_kill => (Some(kill_after.saturating_sub(since.elapsed())), None),
            Some(_) => (None, None),
            None if !wake_eof && wake.is_some() => (None, wake.as_ref().map(|r| r.as_raw_fd())),
            None => (Some(HUB_OWNER_TICK), None),
        };
        match child.wait_or_wake(limit, wake_fd) {
            Ok(Some(status)) => break status.to_string(),
            Ok(None) => {}
            Err(e) => break kill_and_reap(&mut child, &e),
        }
    };
    done.send_replace(Some(why));
}

struct ProcessHub {
    requests: std::sync::mpsc::Sender<HubSignal>,
    waker: Option<cmux_process::WaitWaker>,
    ended: watch::Receiver<Option<String>>,
}

impl ProcessHub {
    fn signal(&self, sig: HubSignal) {
        let _ = self.requests.send(sig);
        if let Some(w) = &self.waker {
            w.wake();
        }
    }

    async fn wait_ended(&mut self) -> String {
        match self.ended.wait_for(Option::is_some).await {
            Ok(why) => why.clone().unwrap_or_default(),
            Err(_) => "the hub's owner ended".into(),
        }
    }
}

#[async_trait]
impl RunningHub for ProcessHub {
    async fn exited(&mut self) -> String {
        self.wait_ended().await
    }

    async fn stop(mut self: Box<Self>) {
        self.signal(HubSignal::Term);
        if tokio::time::timeout(HUB_KILL_AFTER, self.wait_ended()).await.is_err() {
            self.signal(HubSignal::Kill);
            self.wait_ended().await;
        }
    }
}

#[async_trait]
impl HubLauncher for ProcessHubLauncher {
    async fn launch(
        &self,
        config: Zeroizing<String>,
        socket: &Path,
    ) -> Result<Box<dyn RunningHub>, String> {
        use std::io::{BufRead as _, Write as _};
        let mut child = cmux_process::Command::new(&self.exe)
            .args(["wg", "hub", "--config", "-", "--socket"])
            .arg(socket)
            .args(["--client-token-stdin", "--exit-with-parent"])
            .stdin(cmux_process::Stdio::piped())
            .stdout(cmux_process::Stdio::piped())
            .stderr(cmux_process::Stdio::inherit())
            .spawn()
            .map_err(|e| format!("could not start wg hub ({:?})", e.kind()))?;
        // Both pipes leave the child before its owner thread waits on it
        // (a wait closes stdin, and the config still has to go in).
        let stdin = child.stdin.take();
        let stdout = child.stdout.take();
        let (done, ended) = watch::channel(None);
        let (requests, asked) = std::sync::mpsc::channel();
        let kill_after = self.kill_after;
        let (waker, wake_rx) = cmux_process::wait_wake_pair().ok().unzip();
        std::thread::Builder::new()
            .name("carrier-hub-owner".into())
            .spawn_erased(move || own_hub_with_wake(child, asked, done, kill_after, wake_rx))
            .map_err(|e| format!("spawn hub owner thread: {e}"))?;
        let hub = ProcessHub { requests, waker, ended };
        let mut input = Zeroizing::new(Vec::with_capacity(self.token.len() + 1 + config.len()));
        input.extend_from_slice(self.token.as_bytes());
        input.push(b'\n');
        input.extend_from_slice(config.as_bytes());
        // Pipes block: both ends run off the runtime. A hub that never answers
        // is killed at the deadline, which ends the read with EOF.
        let ready = tokio::task::spawn_blocking(move || {
            let (Some(mut stdin), Some(stdout)) = (stdin, stdout) else { return false };
            if stdin.write_all(&input).is_err() {
                return false;
            }
            drop(stdin);
            let mut line = String::new();
            let read = std::io::BufReader::new(stdout).read_line(&mut line);
            matches!(read, Ok(n) if n > 0)
                && serde_json::from_str::<Value>(&line)
                    .is_ok_and(|v| v.get("event").and_then(Value::as_str) == Some("hub-ready"))
        });
        let ready = matches!(tokio::time::timeout(self.ready_timeout, ready).await, Ok(Ok(true)));
        if !ready {
            Box::new(hub).stop().await;
            return Err("wg hub did not become ready".into());
        }
        Ok(Box::new(hub))
    }
}
