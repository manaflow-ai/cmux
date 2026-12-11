//! One ssh login in flight per host, and no login into a path that does not reach the host.
//!
//! Each login can cost the person something on a managed network: a multi-factor prompt, an
//! alarm in the host's authentication log, a lockout after a burst. So a share never has two
//! logins to one host in flight ([`SshConnectionShare::login_slot`]): a second starts only after
//! the first ended (it authenticated, ssh exited, or its ConnectTimeout or
//! [`UNATTENDED_LOGIN_TIMEOUT`] ended it).
//!
//! An unattended master open ([`SshConnectionShare::fresh_dials`]) is a dial the share owns
//! ([`Opening`]), not the run that asked for it: a redial round's racers come and go (a wave
//! takes the oldest one's place, a round ends at its attempt timeout), and every one of them
//! waits on the same dial. Dropping a racer never ends the login in flight, so it never costs a
//! second one.
//!
//! The dial goes through three states, each a type ([`Unprobed`], [`Reachable`], then the
//! master): before it logs in it waits until a plain TCP connect to the host's ssh port answers
//! ([`Unprobed::reachable`]: no authentication, a fresh SYN every [`PROBE_EVERY`]). A single ssh
//! sent into a black-holed path waits out TCP's SYN backoff (1, 2, 4 s) after the path comes
//! back; a fresh probe every [`PROBE_EVERY`] sees the path within that time, and the one login
//! goes out then. When a probe answers after one failed, the share says so
//! ([`SshConnectionShare::reachability`]): a link that waits in its backoff dials at once, with
//! no network event (a path that came back by itself: a tunnel, a lift, a long cut).
//!
//! Each probe that connects is one TCP connection the host's sshd logs as closed before
//! authentication.

use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

use futures_util::StreamExt as _;
use futures_util::stream::FuturesUnordered;
use tokio::sync::{OwnedSemaphorePermit, watch};

use super::{
    ControlMaster, MasterProof, SSH_BANNER_TIMEOUT, ShareInner, Shared, SharedTarget,
    SshConnectionError, SshConnectionShare, SshTarget, unattended_open_arguments,
};
use crate::ssh_args::private_master_ssh_arguments;

/// The longest an unattended login may take. No person types anything into it, so a login that
/// has not finished by then is stuck (a host that hangs in its authentication), and the next
/// one may start.
pub(super) const UNATTENDED_LOGIN_TIMEOUT: Duration = Duration::from_secs(30);
/// How often the dial sends a fresh probe while none answered.
const PROBE_EVERY: Duration = Duration::from_millis(250);
/// How long one probe waits for the host's answer.
const PROBE_TIMEOUT: Duration = Duration::from_secs(1);
/// The most probes in flight at once.
const PROBES_IN_FLIGHT: usize = 4;
/// How long `ssh -G` may take to say where the host is.
const RESOLVE_TIMEOUT: Duration = Duration::from_secs(2);
/// How long a run waits for a dial that has not reached the host. It then fails with the last
/// probe's reason (a transient failure the link shows and redials), and the dial goes on for the
/// next run.
pub(super) const UNREACHED_WAIT: Duration = Duration::from_secs(10);

/// Where a dial's probes go: the host and port ssh connects to (`ssh -G`).
#[derive(Debug, Clone)]
struct Endpoint {
    host: String,
    port: u16,
}

/// What a share's dial for one target is doing.
#[derive(Clone)]
pub(super) enum DialState {
    /// Waiting for the host's ssh port to answer; the last probe's failure, once one failed.
    Probing { failure: Option<String> },
    /// One ssh is logging in.
    LoggingIn,
    /// The dial ended; a master, when it opened, is in the share's entry.
    Ended(Result<(), Arc<SshConnectionError>>),
}

/// A share's dial for one target, held in the target's entry while it runs. Dropping it (the
/// share went away) ends the dial and its ssh.
pub(super) struct Opening {
    state: watch::Receiver<DialState>,
    task: Option<tokio::task::JoinHandle<()>>,
}

impl Opening {
    pub(super) fn state(&self) -> watch::Receiver<DialState> {
        self.state.clone()
    }

    /// The dial itself replaced this entry: let it finish.
    fn disarm(&mut self) {
        self.task.take();
    }
}

impl Drop for Opening {
    fn drop(&mut self) {
        if let Some(task) = self.task.take() {
            task.abort();
        }
    }
}

/// A dial that has not probed the host yet.
struct Unprobed {
    target: SshTarget,
}

/// A dial whose host answered on its ssh port (or one the probes cannot see: a proxy, a jump
/// host, a name `ssh -G` could not resolve).
struct Reachable {
    target: SshTarget,
}

impl Unprobed {
    /// Waits until the host's ssh port answers a TCP connect. `woke` is told when a probe
    /// answered after one failed.
    async fn reachable(self, state: &watch::Sender<DialState>, woke: impl FnOnce()) -> Reachable {
        if let Some(endpoint) = endpoint(&self.target).await
            && probe_until_answered(&endpoint, state).await
        {
            woke();
        }
        Reachable { target: self.target }
    }
}

impl Reachable {
    /// One login, holding the host's login slot until it ended.
    async fn log_in(
        self,
        _slot: OwnedSemaphorePermit,
        open_args: &[String],
        slow_banner: bool,
    ) -> Result<Option<ControlMaster>, SshConnectionError> {
        let arguments = unattended_open_arguments(&self.target, open_args, slow_banner);
        ControlMaster::open(&self.target, &arguments, UNATTENDED_LOGIN_TIMEOUT).await
    }
}

/// Starts the share's dial for `target` in `entry` (which the caller holds and stores the
/// returned [`Opening`] in). `generation`: the share's reconnect generation, for a master that
/// could not listen ([`Shared::Unavailable`]).
pub(super) fn start(
    inner: &Arc<ShareInner>,
    entry: &SharedTarget,
    target: &SshTarget,
    open_args: &[String],
    generation: u64,
) -> Opening {
    let (state, receiver) = watch::channel(DialState::Probing { failure: None });
    let share = Arc::downgrade(inner);
    let entry = Arc::downgrade(entry);
    let slot = inner.login_slot(target);
    let clock = Arc::clone(&inner.clock);
    let target = target.clone();
    let open_args = open_args.to_vec();
    let task = tokio::spawn(async move {
        let reachable = Unprobed { target }
            .reachable(&state, || {
                if let Some(inner) = share.upgrade() {
                    inner.reachable.send_modify(|count| *count = count.wrapping_add(1));
                }
            })
            .await;
        let Ok(slot) = slot.acquire_owned().await else { return };
        state.send_replace(DialState::LoggingIn);
        let _clock = clock.begin();
        let network_now =
            || share.upgrade().map_or(0, |inner| SshConnectionShare::of(inner).network_changes());
        let slow_banner =
            share.upgrade().is_some_and(|inner| inner.slow_banner.load(Ordering::Acquire));
        // Read before the login and compared with the count at each later redial
        // (`ControlMaster::reaches_host_for`): a change during the login may have come while
        // ssh's TCP connection was on the old network, so such a master gets no fresh pass.
        let before = network_now();
        let result = reachable.log_in(slot, &open_args, slow_banner).await;
        if let Err(SshConnectionError::Exited { stderr, .. }) = &result
            && stderr.to_ascii_lowercase().contains(SSH_BANNER_TIMEOUT)
            && let Some(inner) = share.upgrade()
        {
            inner.slow_banner.store(true, Ordering::Release);
        }
        let Some(entry) = entry.upgrade() else { return };
        let mut shared = entry.lock().await;
        if !matches!(*shared, Some(Shared::Opening(_))) {
            return;
        }
        let (next, outcome) = match result {
            Ok(Some(mut master)) => {
                // A change during the login leaves `before` behind the count now, so the
                // master serves a redial only once the host was heard through it.
                master.opened_network = before;
                master.proof = MasterProof::following(
                    share.upgrade().and_then(|inner| SshConnectionShare::of(inner).network()),
                );
                (Some(Shared::Master(Box::new(master))), Ok(()))
            }
            Ok(None) => (Some(Shared::Unavailable(generation)), Ok(())),
            Err(error) => (None, Err(Arc::new(error))),
        };
        if let Some(Shared::Opening(mut opening)) = std::mem::replace(&mut *shared, next) {
            opening.disarm();
        }
        state.send_replace(DialState::Ended(outcome));
    });
    Opening { state: receiver, task: Some(task) }
}

/// Waits for the dial behind `state` to end. A dial that has not reached the host within
/// [`UNREACHED_WAIT`] of `since` fails this run with the last probe's reason, and goes on.
pub(super) async fn wait(
    mut state: watch::Receiver<DialState>,
    since: tokio::time::Instant,
) -> Result<(), SshConnectionError> {
    let deadline = since + UNREACHED_WAIT;
    loop {
        let current = state.borrow_and_update().clone();
        match current {
            DialState::Ended(Ok(())) => return Ok(()),
            DialState::Ended(Err(error)) => return Err(error.duplicate()),
            DialState::LoggingIn => {
                if state.changed().await.is_err() {
                    return Err(dial_ended());
                }
            }
            DialState::Probing { failure } => {
                tokio::select! {
                    changed = state.changed() => if changed.is_err() {
                        return Err(dial_ended());
                    },
                    () = tokio::time::sleep_until(deadline) => {
                        return Err(SshConnectionError::Exited {
                            status: Some(255),
                            stderr: failure.unwrap_or_else(|| {
                                "ssh: connect to host: Operation timed out".into()
                            }),
                        });
                    }
                }
            }
        }
    }
}

/// The dial's task ended without an outcome (the runtime is shutting down).
fn dial_ended() -> SshConnectionError {
    SshConnectionError::Io(std::io::Error::other("the SSH dial ended"))
}

/// Where `target`'s ssh connects, from `ssh -G`. `None` (no probes) when ssh goes through a
/// proxy or a jump host (the probes would not see that path), or `ssh -G` did not answer.
async fn endpoint(target: &SshTarget) -> Option<Endpoint> {
    let mut command = tokio::process::Command::new(&target.ssh_binary);
    command
        .arg("-G")
        .args(private_master_ssh_arguments(target.port, &target.extra_args, &target.destination))
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    let output = tokio::time::timeout(RESOLVE_TIMEOUT, command.output()).await.ok()?.ok()?;
    if !output.status.success() {
        return None;
    }
    parse_endpoint(&String::from_utf8_lossy(&output.stdout))
}

/// Reads `hostname` and `port` from `ssh -G` output; `None` when a proxy or a jump host is set.
fn parse_endpoint(config: &str) -> Option<Endpoint> {
    let mut host = None;
    let mut port = None;
    for line in config.lines() {
        let Some((keyword, value)) = line.trim().split_once(' ') else { continue };
        let value = value.trim();
        match keyword.to_ascii_lowercase().as_str() {
            "hostname" => host = Some(value.to_owned()),
            "port" => port = value.parse().ok(),
            "proxycommand" | "proxyjump" if !value.eq_ignore_ascii_case("none") => return None,
            _ => {}
        }
    }
    Some(Endpoint { host: host?, port: port? })
}

/// Probes `endpoint` until one probe answers. Returns whether a probe failed first.
async fn probe_until_answered(endpoint: &Endpoint, state: &watch::Sender<DialState>) -> bool {
    let mut failed = false;
    let mut probes = FuturesUnordered::new();
    let mut next = tokio::time::Instant::now();
    loop {
        if probes.len() < PROBES_IN_FLIGHT && tokio::time::Instant::now() >= next {
            probes.push(probe(endpoint));
            next = tokio::time::Instant::now() + PROBE_EVERY;
            continue;
        }
        tokio::select! {
            Some(answer) = probes.next(), if !probes.is_empty() => match answer {
                Ok(()) => return failed,
                Err(reason) => {
                    failed = true;
                    state.send_replace(DialState::Probing { failure: Some(reason) });
                }
            },
            () = tokio::time::sleep_until(next), if probes.len() < PROBES_IN_FLIGHT => {}
        }
    }
}

/// One TCP connect to `endpoint`, closed at once. A refused connect is an answer: the host is
/// there (its ssh will say why it does not take the login).
async fn probe(endpoint: &Endpoint) -> Result<(), String> {
    let began = Instant::now();
    let failure = |reason: &dyn std::fmt::Display| {
        format!("ssh: connect to host {} port {}: {reason}", endpoint.host, endpoint.port)
    };
    let addresses = tokio::time::timeout(
        PROBE_TIMEOUT,
        tokio::net::lookup_host((endpoint.host.as_str(), endpoint.port)),
    )
    .await
    .map_err(|_| failure(&"Operation timed out"))?
    .map_err(|error| failure(&error))?
    .collect::<Vec<_>>();
    let Some(address) = addresses.first().copied() else {
        return Err(failure(&"Could not resolve hostname"));
    };
    let left = PROBE_TIMEOUT.saturating_sub(began.elapsed());
    match tokio::time::timeout(left, tokio::net::TcpStream::connect(address)).await {
        Ok(Ok(_stream)) => Ok(()),
        Ok(Err(error)) if error.kind() == std::io::ErrorKind::ConnectionRefused => Ok(()),
        Ok(Err(error)) => Err(failure(&error)),
        Err(_) => Err(failure(&"Operation timed out")),
    }
}

impl SshConnectionError {
    /// The same failure for another run that waited on one dial.
    pub(super) fn duplicate(&self) -> Self {
        match self {
            Self::Io(error) => Self::Io(std::io::Error::new(error.kind(), error.to_string())),
            Self::Exited { status, stderr } => {
                Self::Exited { status: *status, stderr: stderr.clone() }
            }
            Self::Timeout => Self::Timeout,
        }
    }
}

impl ShareInner {
    /// The login slot for `target`'s host (the ssh that reaches it, its destination and its
    /// port; not the caller's options, so a run with options of its own shares the slot): one
    /// login in flight.
    pub(super) fn login_slot(&self, target: &SshTarget) -> Arc<tokio::sync::Semaphore> {
        let mut slots = self.logins.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        Arc::clone(
            slots
                .entry((target.ssh_binary.clone(), target.destination.clone(), target.port))
                .or_insert_with(|| Arc::new(tokio::sync::Semaphore::new(1))),
        )
    }
}

impl SshConnectionShare {
    fn of(inner: Arc<ShareInner>) -> Self {
        Self { inner: Some(inner) }
    }

    /// The slot a run that logs in on its own takes (ssh could not listen on a control socket,
    /// [`Shared::Unavailable`]): held until its login ended (the host's first frame, or the run
    /// ended). `None` when sharing is off or the caller manages it.
    pub async fn login_slot(&self, target: &SshTarget) -> Option<OwnedSemaphorePermit> {
        let inner = self.inner.as_ref()?;
        if crate::ssh_args::caller_manages_connection_sharing(&target.extra_args) {
            return None;
        }
        inner.login_slot(target).acquire_owned().await.ok()
    }

    /// A count that grows each time a dial's probe answered after one failed: the host's path
    /// came back with no network event. `None` when sharing is off.
    pub fn reachability(&self) -> Option<watch::Receiver<u64>> {
        self.inner.as_ref().map(|inner| inner.reachable.subscribe())
    }
}
