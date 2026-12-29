//! The daemon's state for remote-relay peers
//! (plans/cmux-next/server-remote-conversations.md sections 2, 5 and 10):
//! the verified peer of each remote connection, the pairing records that name
//! the server owner, and the offline revocation limits.
//!
//! Every lookup fails closed: a remote connection without a peer record, a
//! server without a pairing record and an install without a good check own
//! nothing and may open no stream.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

pub use cmux_link::stamp::LinkPeer;
use cmux_tui_util::published::{PublishGuard, Published};

/// The verified link peer of each remote connection, by client id.
pub type PeerRecords = BTreeMap<u64, LinkPeer>;

/// Last good check older than this: new streams of the install are refused.
pub const REFUSE_NEW_STREAMS_AFTER: Duration = Duration::from_secs(24 * 60 * 60);
/// Last good check older than this: existing streams are closed too.
pub const CLOSE_STREAMS_AFTER: Duration = Duration::from_secs(72 * 60 * 60);
/// How often the link rechecks each paired install with the control plane.
pub const RECHECK_INTERVAL: Duration = Duration::from_secs(5 * 60);

/// The conversation participant of a paired install (decision D-B). Never
/// `user_local`.
pub fn remote_participant(install: &str) -> String {
    let mut out = String::with_capacity(7usize.saturating_add(install.len()));
    out.push_str("remote_");
    out.push_str(install);
    out
}

/// The stored pairing records of this server (`cmux server pair` writes
/// them). The owner is the `user` of the pairing record.
pub trait PairingRecords: Send + Sync {
    /// The server owner, or `None` when the server is not paired.
    fn owner_user(&self) -> Option<String>;
    /// Delete the pairing record of `install` (revocation).
    fn delete(&self, install: &str);
}

/// The time source of the revocation limits, injected so tests can move it.
pub trait RevocationClock: Send + Sync {
    fn now(&self) -> Instant;
    /// Wall time sampled after `now`, for conservative conversion of a signed Unix timestamp.
    fn unix_time_ms(&self) -> Option<u64> {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .ok()
            .and_then(|age| u64::try_from(age.as_millis()).ok())
    }
}

struct MonotonicClock;

impl RevocationClock for MonotonicClock {
    fn now(&self) -> Instant {
        Instant::now()
    }
}

/// What the revocation state allows for one install right now.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StreamPolicy {
    /// New and existing streams are served.
    Serve,
    /// New streams are refused; existing streams stay (24 hours offline).
    RefuseNew,
    /// Every stream is closed (72 hours offline, revoked, or never checked).
    Close,
}

#[derive(Debug, Clone, Copy)]
enum InstallCheck {
    Good { at: Instant, issued_at_ms: Option<u64> },
    Revoked,
}

/// The offline revocation limits (section 10, decision D-D). A check that
/// could not reach the cloud is not recorded, so it changes nothing.
pub struct Revocation {
    clock: Arc<dyn RevocationClock>,
    checks: BTreeMap<String, InstallCheck>,
}

impl Default for Revocation {
    fn default() -> Self {
        Self { clock: Arc::new(MonotonicClock), checks: BTreeMap::new() }
    }
}

impl Revocation {
    pub fn set_clock(&mut self, clock: Arc<dyn RevocationClock>) {
        self.clock = clock;
    }

    /// The control plane confirmed `install` now.
    pub fn record_good_check(&mut self, install: &str) {
        if let Some(slot) = self.checks.get_mut(install) {
            if !matches!(slot, InstallCheck::Revoked) {
                *slot = InstallCheck::Good {
                    at: self.clock.now(),
                    issued_at_ms: self.clock.unix_time_ms(),
                };
            }
            return;
        }
        self.checks.insert(
            install.to_owned(),
            InstallCheck::Good { at: self.clock.now(), issued_at_ms: self.clock.unix_time_ms() },
        );
    }

    /// Record an accepted token's signed issue time, never its delivery time.
    /// Missing, future or unrepresentable times and final revocation fail closed.
    /// Reordered or repeated tokens cannot move a newer check or renew a deadline.
    pub fn record_good_check_at(&mut self, install: &str, issued_at_ms: u64) -> bool {
        if issued_at_ms == 0 {
            return false;
        }
        let now = self.clock.now();
        let Some(age) = self.clock.unix_time_ms().and_then(|wall| wall.checked_sub(issued_at_ms))
        else {
            return false;
        };
        let Some(at) = now.checked_sub(Duration::from_millis(age)) else { return false };
        if let Some(slot) = self.checks.get_mut(install) {
            match *slot {
                InstallCheck::Revoked => return false,
                InstallCheck::Good { at: previous, issued_at_ms: issued }
                    if previous >= at || issued.is_some_and(|issued| issued >= issued_at_ms) =>
                {
                    return true;
                }
                InstallCheck::Good { .. } => {
                    *slot = InstallCheck::Good { at, issued_at_ms: Some(issued_at_ms) };
                    return true;
                }
            }
        }
        self.checks.insert(
            install.to_owned(),
            InstallCheck::Good { at, issued_at_ms: Some(issued_at_ms) },
        );
        true
    }

    /// The control plane said `install` is revoked. Revocation is final.
    pub fn record_revoked(&mut self, install: &str) {
        if let Some(slot) = self.checks.get_mut(install) {
            *slot = InstallCheck::Revoked;
            return;
        }
        self.checks.insert(install.to_owned(), InstallCheck::Revoked);
    }

    /// The time of `install`'s last good check (tests).
    #[cfg(any(test, feature = "test-support"))]
    pub fn good_check_time(&self, install: &str) -> Option<Instant> {
        match self.checks.get(install) {
            Some(InstallCheck::Good { at, .. }) => Some(*at),
            _ => None,
        }
    }

    /// The policy of `install` at the current clock. An install that was
    /// never checked is closed (fail closed).
    pub fn policy(&self, install: &str) -> StreamPolicy {
        match self.checks.get(install) {
            None | Some(InstallCheck::Revoked) => StreamPolicy::Close,
            Some(InstallCheck::Good { at, .. }) => {
                let age = self.clock.now().saturating_duration_since(*at);
                if age > CLOSE_STREAMS_AFTER {
                    StreamPolicy::Close
                } else if age > REFUSE_NEW_STREAMS_AFTER {
                    StreamPolicy::RefuseNew
                } else {
                    StreamPolicy::Serve
                }
            }
        }
    }
}

/// A remote-relay lock (one field of [`RemoteRelayState`], or the client
/// registry that names remote connections).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RelayLock {
    Peers,
    Pairing,
    Revocation,
    Clients,
    /// The conversation bindings (client to agent participant).
    Bindings,
}

/// Why a remote-relay admission or revocation step did not run as asked.
/// A panic poisoned one of the relay's locks: the state behind it is not
/// trusted, so the step fails closed. An admission is denied; a revocation
/// closes every remote stream, because the poisoned state cannot say which
/// streams belong to the install.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RelayStateError {
    Poisoned(RelayLock),
}

impl std::fmt::Display for RelayStateError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Poisoned(lock) => write!(formatter, "remote relay {lock:?} lock is poisoned"),
        }
    }
}

impl std::error::Error for RelayStateError {}

/// Why a remote stream was not bound to its peer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BindRefused {
    /// The install may not open new streams (revoked, never checked, or past
    /// the 24 h offline limit).
    Policy,
    /// A relay lock is poisoned (fail closed).
    State(RelayStateError),
}

impl From<RelayStateError> for BindRefused {
    fn from(error: RelayStateError) -> Self {
        Self::State(error)
    }
}

/// `mutex` locked for an admission or revocation decision: a poisoned lock
/// is an error, never its possibly half-updated value.
pub fn lock_checked<T>(
    mutex: &Mutex<T>,
    lock: RelayLock,
) -> Result<MutexGuard<'_, T>, RelayStateError> {
    mutex.lock().map_err(|_| RelayStateError::Poisoned(lock))
}

/// The remote-relay state on the conversation host.
#[derive(Default)]
pub struct RemoteRelayState {
    /// The verified link peer of each remote connection (memory only). Every line of every connection asks for its
    /// record (the remote-client check, the request's actor), so with publishing on (R-DAEMON-STATE stage S1) a
    /// reader loads the published copy and never waits for a bind, a disconnect or a revocation sweep.
    pub peers: Published<PeerRecords, PeerRecords>,
    /// Connections whose peer stamp was produced after the Cloud control
    /// plane accepted a link token.  A caller-supplied capability is not
    /// authority; Cloud mobile uses this authenticated admission bit.
    pub cloud_token_clients: Mutex<BTreeSet<u64>>,
    pub pairing: Mutex<Option<Arc<dyn PairingRecords>>>,
    pub revocation: Mutex<Revocation>,
}

impl RemoteRelayState {
    /// The state of a daemon whose stage S1 switch (R-DAEMON-STATE) is `publish_peers`: on, the peer records are
    /// published and [`Self::peer_checked`] never takes their lock.
    pub fn new(publish_peers: bool) -> Self {
        Self {
            peers: Published::new(PeerRecords::new(), PeerRecords::clone, publish_peers),
            ..Self::default()
        }
    }

    /// The peer records, locked for a change or for a read of more than one record; an error when a panic poisoned
    /// them (callers fail closed).
    pub fn peers_checked(
        &self,
    ) -> Result<PublishGuard<'_, PeerRecords, PeerRecords>, RelayStateError> {
        self.peers.lock().map_err(|_| RelayStateError::Poisoned(RelayLock::Peers))
    }

    /// The peer record of `client`; an error when the peers lock is
    /// poisoned (callers fail closed). With publishing on, the published
    /// records: the newest finished bind or removal, no wait.
    pub fn peer_checked(&self, client: u64) -> Result<Option<LinkPeer>, RelayStateError> {
        if self.peers.publishing() {
            let peers =
                self.peers.load().map_err(|_| RelayStateError::Poisoned(RelayLock::Peers))?;
            return Ok(peers.get(&client).cloned());
        }
        Ok(self.peers_checked()?.get(&client).cloned())
    }

    /// The peer record of `client` (tests). A poisoned peers lock gives
    /// `None`.
    #[cfg(any(test, feature = "test-support"))]
    pub fn peer(&self, client: u64) -> Option<LinkPeer> {
        self.peer_checked(client).ok().flatten()
    }

    /// The server owner from the pairing records; an error when the pairing
    /// lock is poisoned (callers deny).
    pub fn owner_user(&self) -> Result<Option<String>, RelayStateError> {
        let pairing = lock_checked(&self.pairing, RelayLock::Pairing)?.clone();
        Ok(pairing.and_then(|records| records.owner_user()))
    }

    /// The remote connections of `install`.
    pub fn clients_of(&self, install: &str) -> Result<Vec<u64>, RelayStateError> {
        let peers = self.peers_checked()?;
        Ok(peers.iter().filter(|(_, peer)| peer.install == install).map(|(c, _)| *c).collect())
    }

    /// Every connection that has a peer record, for a close of all remote
    /// streams.
    pub fn all_peer_clients(&self) -> Vec<u64> {
        // Safety: this list only closes streams; a poisoned map can name a
        // stale id, and closing a stale id does nothing.
        self.peers.lock().unwrap_or_else(PoisonError::into_inner).keys().copied().collect()
    }
}

#[cfg(test)]
#[path = "remote_relay_token_time_tests.rs"]
mod token_issue_time;
