//! One ssh login in flight per host, and no login into a path that does not reach the host.
//!
//! Each login can cost the person something on a managed network: a multi-factor prompt, an
//! alarm in the host's authentication log, a lockout after a burst. So this process never has two
//! logins to one host in flight ([`login_slot`], shared by every share of the process): a second
//! starts only after the first ended (it authenticated, ssh exited, or its ConnectTimeout or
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
//! While the host does not answer, the dial stays in flight and keeps probing, so the path's
//! return is seen whenever it comes; runs that wait give up after [`UNREACHED_WAIT`] with a
//! transient failure the link shows and redials. The probes cannot see every path ssh can take
//! (a bound source address or interface, a name only ssh's own resolver knows): after
//! [`BLIND_LOGIN_AFTER`] without an answer the dial logs in once anyway, and back to probing when
//! that login could not reach the host either.
//!
//! Each probe that connects is one TCP connection the host's sshd logs as closed before
//! authentication.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::atomic::Ordering;
use std::sync::{Arc, LazyLock, Mutex as StdMutex, PoisonError, Weak};
use std::time::Duration;

use futures_util::StreamExt as _;
use futures_util::stream::FuturesUnordered;
use tokio::sync::{OwnedSemaphorePermit, Semaphore, watch};

use super::{
    ControlMaster, MasterProof, SSH_BANNER_TIMEOUT, ShareInner, Shared, SharedTarget,
    SharedTargetInner, SshConnectionError, SshConnectionShare, SshTarget,
    unattended_open_arguments,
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
const CONFIG_TIMEOUT: Duration = Duration::from_secs(2);
/// How often a dial looks the host's name up again while its probes fail: each lookup may hold a
/// thread of the resolver for as long as the name server does not answer.
const RESOLVE_EVERY: Duration = Duration::from_secs(2);
/// How long a run waits for a dial whose probes have not reached the host. It then fails with
/// the last probe's reason (a transient failure the link shows and redials), and the dial goes
/// on for the next run.
pub(super) const UNREACHED_WAIT: Duration = Duration::from_secs(10);
/// How long the dial probes without an answer before it logs in once anyway: the probes may not
/// see a path ssh can take. Shorter than [`UNREACHED_WAIT`], so a run that waits from the dial's
/// start sees that login. Each such login that could not reach the host doubles the time before
/// the next one, up to [`BLIND_LOGIN_SLOWEST`]: a host that stays down gets few login attempts.
pub(super) const BLIND_LOGIN_AFTER: Duration = Duration::from_secs(8);
const BLIND_LOGIN_SLOWEST: Duration = Duration::from_secs(300);

/// Where a dial's probes go: the host and port ssh connects to, and the address family it uses
/// (`ssh -G`).
#[derive(Debug, Clone, PartialEq, Eq)]
struct Endpoint {
    host: String,
    port: u16,
    family: Family,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Family {
    Any,
    V4,
    V6,
}

/// What a share's dial for one target is doing.
#[derive(Clone)]
pub(super) enum DialState {
    /// Waiting for the host's ssh port to answer; the last probe's failure, once one failed.
    Probing { failure: Option<String> },
    /// The host answered; the dial waits for the host's one login slot (another login to the
    /// host is in flight).
    WaitingForSlot,
    /// One ssh is logging in.
    LoggingIn,
    /// The dial ended; a master, when it opened, is in the share's entry.
    Ended(Result<(), Arc<SshConnectionError>>),
}

/// A share's dial for one target, held in the target's entry while it runs. Dropping it (the
/// share went away) cancels the dial's task, which ends its ssh.
pub(super) struct Opening {
    state: watch::Receiver<DialState>,
    task: tokio::task::JoinHandle<Option<()>>,
    owner: cmux_scope::Scope,
}

impl Drop for Opening {
    fn drop(&mut self) {
        // The dial's task ends with its scope, aborted here (a drop cannot wait for it); its
        // ssh ends with it (`kill_on_drop`).
        let _aborted = self.owner.abort();
    }
}

impl Opening {
    pub(super) fn state(&self) -> watch::Receiver<DialState> {
        self.state.clone()
    }

    /// The dial's task is over but left this entry in place (it panicked): the entry is free.
    pub(super) fn abandoned(&self) -> bool {
        self.task.is_finished()
    }
}

/// A dial that has not probed the host yet.
struct Unprobed<'a> {
    target: &'a SshTarget,
    endpoint: Option<Endpoint>,
}

/// A dial whose host answered on its ssh port, or one the probes cannot see (a proxy, a jump
/// host, an `ssh -G` that did not answer), or one that probed [`BLIND_LOGIN_AFTER`] in vain
/// (`verified: false`).
struct Reachable<'a> {
    target: &'a SshTarget,
    verified: bool,
}

impl<'a> Unprobed<'a> {
    /// Waits until the host's ssh port answers a TCP connect, at most [`BLIND_LOGIN_AFTER`].
    /// `woke` is told when a probe answered after one failed.
    async fn reachable(
        self,
        state: &watch::Sender<DialState>,
        woke: &impl Fn(),
        blind_after: Duration,
    ) -> Reachable<'a> {
        let verified = match &self.endpoint {
            // No probes can see this path (a proxy, a jump host): the login goes out at once, and
            // when it fails the dial ends; the link's redial backoff paces the next.
            None => true,
            Some(endpoint) => match probe_until_answered(endpoint, state, blind_after).await {
                Probed::Answered => true,
                Probed::AnsweredAfterFailing => {
                    woke();
                    true
                }
                Probed::Silent => false,
            },
        };
        Reachable { target: self.target, verified }
    }
}

impl Reachable<'_> {
    /// One login, holding the host's login slot until it ended.
    async fn log_in(
        &self,
        _slot: OwnedSemaphorePermit,
        open_args: &[String],
        slow_banner: bool,
    ) -> Result<Option<ControlMaster>, SshConnectionError> {
        let arguments = unattended_open_arguments(self.target, open_args, slow_banner);
        ControlMaster::open(self.target, &arguments, UNATTENDED_LOGIN_TIMEOUT).await
    }
}

/// Starts the share's dial for `target` in `entry` (which the caller holds and stores the
/// returned [`Opening`] in). A master that could not listen ([`Shared::Unavailable`]) is cached
/// under the entry's reconnect generation when the login ends.
pub(super) fn start(
    inner: &Arc<ShareInner>,
    entry: &SharedTarget,
    target: &SshTarget,
    open_args: &[String],
) -> Opening {
    let (state, receiver) = watch::channel(DialState::Probing { failure: None });
    let share = Arc::downgrade(inner);
    let entry = Arc::downgrade(entry);
    let clock = Arc::clone(&inner.clock);
    let target = target.clone();
    let open_args = open_args.to_vec();
    let owner = cmux_scope::Scope::new("cmux-remote ssh dial");
    let task = owner.spawn_until_cancelled("dial", async move {
        let outcome = dial(&share, &target, &open_args, &clock, &state).await;
        finish(&share, &entry, outcome, &state).await;
    });
    Opening { state: receiver, task, owner }
}

/// The dial's loop: probe, log in once; on a login that could not reach the host after probes
/// that never answered, probe again.
async fn dial(
    share: &Weak<ShareInner>,
    target: &SshTarget,
    open_args: &[String],
    clock: &Arc<super::SshAuthClock>,
    state: &watch::Sender<DialState>,
) -> (Result<Option<ControlMaster>, SshConnectionError>, u64) {
    let endpoint = endpoint(target).await;
    let slot = login_slot(target);
    let woke = || {
        if let Some(inner) = share.upgrade() {
            inner.reachable.send_modify(|count| *count = count.wrapping_add(1));
        }
    };
    let mut blind_after = BLIND_LOGIN_AFTER;
    loop {
        let reachable = Unprobed { target, endpoint: endpoint.clone() }
            .reachable(state, &woke, blind_after)
            .await;
        state.send_replace(DialState::WaitingForSlot);
        let slot = Arc::clone(&slot).acquire_owned().await;
        state.send_replace(DialState::LoggingIn);
        let Ok(slot) = slot else {
            return (Err(SshConnectionError::Io(std::io::Error::other("the SSH dial ended"))), 0);
        };
        let _clock = clock.begin(target.clone());
        let network_now =
            || share.upgrade().map_or(0, |inner| SshConnectionShare::of(inner).network_changes());
        let slow_banner =
            share.upgrade().is_some_and(|inner| inner.slow_banner.load(Ordering::Acquire));
        // Read before the login and compared with the count at each later redial
        // (`ControlMaster::reaches_host_for`): a change during the login may have come while
        // ssh's TCP connection was on the old network, so such a master gets no fresh pass.
        let before = network_now();
        let result = reachable.log_in(slot, open_args, slow_banner).await;
        if let Err(SshConnectionError::Exited { stderr, .. }) = &result
            && stderr.to_ascii_lowercase().contains(SSH_BANNER_TIMEOUT)
            && let Some(inner) = share.upgrade()
        {
            inner.slow_banner.store(true, Ordering::Release);
        }
        match result {
            Err(error) if !reachable.verified && error.is_transient() => {
                state.send_replace(DialState::Probing { failure: Some(error.to_string()) });
                blind_after = (blind_after * 2).min(BLIND_LOGIN_SLOWEST);
            }
            result => return (result, before),
        }
    }
}

/// Puts the dial's outcome in the share's entry (when the entry is still this dial's) and tells
/// every run that waits on it.
async fn finish(
    share: &Weak<ShareInner>,
    entry: &Weak<SharedTargetInner>,
    (result, before): (Result<Option<ControlMaster>, SshConnectionError>, u64),
    state: &watch::Sender<DialState>,
) {
    let outcome = match &result {
        Ok(_) => Ok(()),
        Err(error) => Err(Arc::new(error.duplicate())),
    };
    if let Some(entry) = entry.upgrade() {
        let mut shared = entry.shared.lock().await;
        if matches!(*shared, Some(Shared::Opening(_))) {
            let next = match result {
                Ok(Some(mut master)) => {
                    // A change during the login leaves `before` behind the count now, so the
                    // master serves only the redials that waited on it until the host is heard
                    // through it.
                    master.opened_network = before;
                    master.ready_network = share
                        .upgrade()
                        .map_or(0, |inner| SshConnectionShare::of(inner).network_changes());
                    master.proof = MasterProof::following(
                        share.upgrade().and_then(|inner| SshConnectionShare::of(inner).network()),
                    );
                    Some(Shared::Master(Box::new(master)))
                }
                // A reconnect may have begun during the login: the failure is cached under the
                // generation that is current now (base #59474).
                Ok(None) => {
                    Some(Shared::Unavailable(entry.reconnect_generation.load(Ordering::Acquire)))
                }
                Err(_) => None,
            };
            // The waiters hear the outcome first: dropping this dial's own entry cancels its task,
            // which ends right here anyway.
            let own = std::mem::replace(&mut *shared, next);
            state.send_replace(DialState::Ended(outcome));
            drop(own);
            return;
        }
    }
    state.send_replace(DialState::Ended(outcome));
}

/// Waits for the dial behind `state` to end. `Ok(())`: look at the entry again (the dial ended,
/// or its task went away). A dial whose probes have not reached the host within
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
                    return Ok(());
                }
            }
            DialState::Probing { .. } | DialState::WaitingForSlot => {
                tokio::select! {
                    changed = state.changed() => if changed.is_err() {
                        return Ok(());
                    },
                    () = tokio::time::sleep_until(deadline) => {
                        return Err(match current {
                            DialState::Probing { failure } => SshConnectionError::Unreachable {
                                reason: failure.unwrap_or_else(|| {
                                    "ssh: connect to host: Operation timed out".into()
                                }),
                            },
                            // The host answered; another login to it is in flight.
                            _ => SshConnectionError::LoginInFlight,
                        });
                    }
                }
            }
        }
    }
}

/// One login slot per host (the ssh that reaches it, its destination and its port; not the
/// caller's options, so runs with options of their own share it), for every share of this
/// process.
fn login_slot(target: &SshTarget) -> Arc<Semaphore> {
    type HostKey = (String, String, Option<u16>);
    static SLOTS: LazyLock<StdMutex<HashMap<HostKey, Weak<Semaphore>>>> =
        LazyLock::new(Default::default);
    let mut slots = SLOTS.lock().unwrap_or_else(PoisonError::into_inner);
    let key = (target.ssh_binary.clone(), target.destination.clone(), target.port);
    if let Some(slot) = slots.get(&key).and_then(Weak::upgrade) {
        return slot;
    }
    // Slots nobody holds go: a process that reaches many hosts keeps no entry per host forever.
    slots.retain(|_, slot| slot.strong_count() > 0);
    let slot = Arc::new(Semaphore::new(1));
    slots.insert(key, Arc::downgrade(&slot));
    slot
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
    let output = tokio::time::timeout(CONFIG_TIMEOUT, command.output()).await.ok()?.ok()?;
    if !output.status.success() {
        return None;
    }
    parse_endpoint(&String::from_utf8_lossy(&output.stdout))
}

/// Reads `hostname`, `port` and `addressfamily` from `ssh -G` output; `None` when a proxy or a
/// jump host is set.
fn parse_endpoint(config: &str) -> Option<Endpoint> {
    let mut host = None;
    let mut port = None;
    let mut family = Family::Any;
    for line in config.lines() {
        let Some((keyword, value)) = line.trim().split_once(' ') else { continue };
        let value = value.trim();
        match keyword.to_ascii_lowercase().as_str() {
            "hostname" => host = Some(value.to_owned()),
            "port" => port = value.parse().ok(),
            "addressfamily" => {
                family = match value.to_ascii_lowercase().as_str() {
                    "inet" => Family::V4,
                    "inet6" => Family::V6,
                    _ => Family::Any,
                };
            }
            "proxycommand" | "proxyjump" if !value.eq_ignore_ascii_case("none") => return None,
            _ => {}
        }
    }
    Some(Endpoint { host: host?, port: port?, family })
}

/// How a dial's probes ended.
enum Probed {
    Answered,
    AnsweredAfterFailing,
    /// No probe answered within [`BLIND_LOGIN_AFTER`].
    Silent,
}

/// Probes `endpoint` until one probe answers, at most `blind_after`.
async fn probe_until_answered(
    endpoint: &Endpoint,
    state: &watch::Sender<DialState>,
    blind_after: Duration,
) -> Probed {
    let blind_at = tokio::time::Instant::now() + blind_after;
    let mut failed = false;
    let mut probes = FuturesUnordered::new();
    let mut next = tokio::time::Instant::now();
    let mut addresses: Result<Vec<SocketAddr>, String> = Err(String::new());
    let mut resolved_at: Option<tokio::time::Instant> = None;
    loop {
        let now = tokio::time::Instant::now();
        if probes.len() < PROBES_IN_FLIGHT && now >= next {
            if addresses.is_err() && resolved_at.is_none_or(|at| now >= at + RESOLVE_EVERY) {
                addresses = resolve(endpoint).await;
                resolved_at = Some(tokio::time::Instant::now());
            }
            match &addresses {
                Ok(found) => probes.push(probe(endpoint, found.clone())),
                Err(reason) if !reason.is_empty() => {
                    failed = true;
                    state.send_replace(DialState::Probing { failure: Some(reason.clone()) });
                }
                Err(_) => {}
            }
            next = tokio::time::Instant::now() + PROBE_EVERY;
            continue;
        }
        tokio::select! {
            Some(answer) = probes.next(), if !probes.is_empty() => match answer {
                Ok(()) if failed => return Probed::AnsweredAfterFailing,
                Ok(()) => return Probed::Answered,
                Err(reason) => {
                    failed = true;
                    state.send_replace(DialState::Probing { failure: Some(reason) });
                }
            },
            () = tokio::time::sleep_until(next), if probes.len() < PROBES_IN_FLIGHT => {}
            () = tokio::time::sleep_until(blind_at) => return Probed::Silent,
        }
    }
}

fn failure(endpoint: &Endpoint, reason: &dyn std::fmt::Display) -> String {
    format!("ssh: connect to host {} port {}: {reason}", endpoint.host, endpoint.port)
}

/// The addresses of `endpoint` of the family ssh uses.
async fn resolve(endpoint: &Endpoint) -> Result<Vec<SocketAddr>, String> {
    let found = tokio::time::timeout(
        PROBE_TIMEOUT,
        tokio::net::lookup_host((endpoint.host.as_str(), endpoint.port)),
    )
    .await
    .map_err(|_| failure(endpoint, &"Could not resolve hostname: timed out"))?
    .map_err(|error| failure(endpoint, &format!("Could not resolve hostname: {error}")))?
    .filter(|address| match endpoint.family {
        Family::Any => true,
        Family::V4 => address.is_ipv4(),
        Family::V6 => address.is_ipv6(),
    })
    .collect::<Vec<_>>();
    if found.is_empty() {
        return Err(failure(endpoint, &"Could not resolve hostname"));
    }
    Ok(found)
}

/// One TCP connect to every address of `endpoint` at once, closed at once: the first that
/// answers is the probe's answer. A refused connect is an answer: the host is there (its ssh will
/// say why it does not take the login).
async fn probe(endpoint: &Endpoint, addresses: Vec<SocketAddr>) -> Result<(), String> {
    let mut connects = addresses
        .into_iter()
        .map(|address| tokio::time::timeout(PROBE_TIMEOUT, tokio::net::TcpStream::connect(address)))
        .collect::<FuturesUnordered<_>>();
    let mut last = failure(endpoint, &"Operation timed out");
    while let Some(connected) = connects.next().await {
        match connected {
            Ok(Ok(_stream)) => return Ok(()),
            Ok(Err(error)) if error.kind() == std::io::ErrorKind::ConnectionRefused => {
                return Ok(());
            }
            Ok(Err(error)) => last = failure(endpoint, &error),
            Err(_) => {}
        }
    }
    Err(last)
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
            Self::Unreachable { reason } => Self::Unreachable { reason: reason.clone() },
            Self::LoginInFlight => Self::LoginInFlight,
        }
    }
}

impl SshConnectionShare {
    pub(super) fn of(inner: Arc<ShareInner>) -> Self {
        Self { inner: Some(inner) }
    }

    /// The slot a run that logs in on its own takes (ssh could not listen on a control socket,
    /// [`Shared::Unavailable`]): held until its login ended (the host's first frame, or the run
    /// ended). `None` when sharing is off or the caller manages it.
    pub async fn login_slot(&self, target: &SshTarget) -> Option<OwnedSemaphorePermit> {
        self.inner.as_ref()?;
        if crate::ssh_args::caller_manages_connection_sharing(&target.extra_args) {
            return None;
        }
        login_slot(target).acquire_owned().await.ok()
    }

    /// The slot this share's attended master open holds while a person may type into it (`None`
    /// only if the slot were closed, which it never is).
    pub(super) async fn attended_login_slot(
        &self,
        target: &SshTarget,
    ) -> Option<OwnedSemaphorePermit> {
        login_slot(target).acquire_owned().await.ok()
    }

    /// A count that grows each time a dial's probe answered after one failed: the host's path
    /// came back with no network event. `None` when sharing is off.
    pub fn reachability(&self) -> Option<watch::Receiver<u64>> {
        self.inner.as_ref().map(|inner| inner.reachable.subscribe())
    }
}
