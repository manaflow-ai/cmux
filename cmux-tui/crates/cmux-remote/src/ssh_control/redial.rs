//! A redial's run goes through a control master that reaches the host now.
//!
//! A redial must not ride a master that the network dropped: such a master still looks alive
//! until its keepalive gives up (45 s), and a run sent through it waits that long. A redial that
//! dialed on its own (`ControlMaster=no`, `ControlPath=none`) avoided that, but it cost one ssh
//! login each time, and the relink after it (the host no longer had the session: a cut longer
//! than the daemon's resume lease, a daemon restart, an update) cost a second login, because the
//! master it found was the old, dead one.
//!
//! So a redial opens a new master (the share's one dial for the host, as a first connect does:
//! [`super::dial`]) and runs through it, and what runs next (the relink's probe and link, in one
//! remote exec) rides the same master: one login for each recovery, whatever the lease.
//!
//! A redial keeps the master it finds only when that master is known to reach the host now:
//! - it authenticated after the redial began, and the network did not change since it was ready:
//!   the redial waited on its login (the network may have changed during that login: macOS
//!   sends several change events as Wi-Fi comes back, and each one starts a wave; dropping the
//!   master for each would cost a login each);
//! - it authenticated at most [`OPENED_FRESH`] before, and the network did not change since
//!   ([`SshConnectionShare::follow_network`]). A redial round starts a dial every wave, and each
//!   lane dials, while none has finished its handshake; the next round starts when the last one
//!   ran out of time. All of them ride the master the first of them opened, instead of ending
//!   the handshakes in flight through it with a new login each. A change during the master's
//!   login counts as a change since; or
//! - the host was heard through it at most [`FRESH`] before the redial began, and the network
//!   did not change since ([`MasterProof`]: a frame from the host, or a run that ended with the
//!   remote command's own exit status). A daemon restart or an update ends the link in that way
//!   while the network is good, so the redial and the relink after it cost no login; a round
//!   whose handshakes the host answers (it refuses a session it no longer has) keeps its master.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, PoisonError};
use std::time::{Duration, Instant};

use tokio::sync::watch;

use super::{
    ControlMaster, SSH_MASTER_AUTH_TIMEOUT, Shared, SharedTarget, SshConnectionError,
    SshConnectionShare, SshTarget, dial, remove_unused_entry, ssh_can_prompt,
};
use crate::ssh_args::caller_manages_connection_sharing;

/// How long before a redial began the host must have been heard through the master for the
/// redial to keep it ([`MasterProof`]). The link's end and the redial that follows it are
/// moments apart; a link that a silent network cut is noticed later than this.
pub(super) const FRESH: Duration = Duration::from_secs(2);

/// How long a master that just authenticated serves redials with no proof (on the network it
/// authenticated on). Longer than any sane handshake through it (a later wave must not replace
/// the master an earlier dial still runs through: each replacement is one more login), short
/// enough that a master that went silent soon stops taking redials.
pub(super) const OPENED_FRESH: Duration = Duration::from_secs(10);

/// The most dials one run starts ([`SshConnectionShare::shared_run`]).
const MAX_DIALS_PER_RUN: usize = 3;

/// When the host was last heard through one master, and the network change count then: a
/// frame from the host, or a run that ended with the remote command's own exit status (ssh
/// exits 255 for its own failures: the master's connection died, the control socket is gone;
/// any other status came from the host, over the master's connection, at that moment).
#[derive(Clone, Default, Debug)]
pub struct MasterProof(Arc<ProofInner>);

#[derive(Debug)]
struct ProofInner {
    /// The proof's own clock: `heard_ns` counts from it.
    base: Instant,
    /// Nanoseconds after `base` the host was last heard plus one (0: never). Atomics, not a
    /// lock: every frame a link receives writes it.
    heard_ns: AtomicU64,
    /// The network change count then.
    heard_network: AtomicU64,
    network: Option<watch::Receiver<u64>>,
}

impl Default for ProofInner {
    fn default() -> Self {
        Self {
            base: Instant::now(),
            heard_ns: AtomicU64::new(0),
            heard_network: AtomicU64::new(0),
            network: None,
        }
    }
}

impl MasterProof {
    pub(super) fn following(network: Option<watch::Receiver<u64>>) -> Self {
        Self(Arc::new(ProofInner { network, ..ProofInner::default() }))
    }

    /// A frame from the host came through the master.
    pub fn heard(&self) {
        let network = self.0.network.as_ref().map_or(0, |changes| *changes.borrow());
        let since = u64::try_from(self.0.base.elapsed().as_nanos()).unwrap_or(u64::MAX - 1);
        self.0.heard_network.store(network, Ordering::Relaxed);
        self.0.heard_ns.store(since + 1, Ordering::Release);
    }

    /// A run through the master exited with `code`. Only a status from the host proves the
    /// master.
    pub fn run_exited(&self, code: i32) {
        if code != 255 {
            self.heard();
        }
    }

    /// The host was heard at `at` or later, with the network change count `network`.
    fn proven_since(&self, at: Instant, network: u64) -> bool {
        let heard = self.0.heard_ns.load(Ordering::Acquire);
        let Some(heard) = heard.checked_sub(1) else { return false };
        let heard_at = self.0.base + Duration::from_nanos(heard);
        heard_at >= at && self.0.heard_network.load(Ordering::Relaxed) == network
    }
}

/// The options of one ssh run that goes through a shared master, and that master's proof.
#[derive(Debug)]
pub struct SharedRun {
    pub arguments: Vec<String>,
    pub proof: MasterProof,
}

impl ControlMaster {
    /// Whether a redial that began at `began` may keep this master (this module's docs).
    /// `network`: the network change count now.
    fn reaches_host_for(&self, began: Instant, network: u64) -> bool {
        let born_for = self.opened_at >= began && self.ready_network == network;
        let fresh = self.opened_network == network && self.opened_at.elapsed() < OPENED_FRESH;
        let proven =
            began.checked_sub(FRESH).is_none_or(|since| self.proof.proven_since(since, network));
        born_for || fresh || proven
    }

    fn run(&self) -> SharedRun {
        SharedRun { arguments: self.client_arguments(), proof: self.proof.clone() }
    }
}

impl SshConnectionShare {
    /// Network changes, so that a redial round's later dials stop riding a master the round
    /// opened on a network that went away (a wake from sleep counts as a change). Without it a
    /// master that just authenticated serves redials for [`OPENED_FRESH`] whatever the network.
    pub fn follow_network(&self, changes: watch::Receiver<u64>) {
        if let Some(inner) = &self.inner {
            *inner.network.lock().unwrap_or_else(PoisonError::into_inner) = Some(changes);
        }
    }

    pub(super) fn network(&self) -> Option<watch::Receiver<u64>> {
        self.inner
            .as_ref()
            .and_then(|inner| inner.network.lock().unwrap_or_else(PoisonError::into_inner).clone())
    }

    pub(super) fn network_changes(&self) -> u64 {
        self.network().map_or(0, |changes| *changes.borrow())
    }

    /// One run for `target` through the shared master, opening it first when none serves.
    /// `redial_began`: the run is a redial that began then, and keeps a live master only when it
    /// is known to reach the host now (this module's docs); otherwise a new master replaces it.
    /// `None`: any live master serves (a first connect, a relink, a bootstrap step). `Ok(None)`: no master serves
    /// this run (sharing is off, the caller set up connection sharing itself, or ssh could not
    /// listen on a control socket); the run connects on its own.
    pub async fn shared_run(
        &self,
        target: &SshTarget,
        open_args: &[String],
        redial_began: Option<Instant>,
    ) -> Result<Option<SharedRun>, SshConnectionError> {
        let Some(inner) = &self.inner else { return Ok(None) };
        if caller_manages_connection_sharing(&target.extra_args) {
            return Ok(None);
        }
        // Only runs for the same target wait for its authentication (its own entry and
        // reconnect generation). Never hold the map lock while a person is typing a password.
        let entry: SharedTarget = {
            let mut masters = inner.masters.lock().await;
            Arc::clone(masters.entry(target.clone()).or_default())
        };
        let waiting_since = tokio::time::Instant::now();
        // Dials this run started: each one that opened a master that still does not serve it
        // (it died at once, or the network changed during its login) costs one more login, so
        // a run starts few.
        let mut dials = 0_usize;
        loop {
            let mut shared = entry.shared.lock().await;
            let generation = entry.reconnect_generation.load(Ordering::Acquire);
            let network = self.network_changes();
            let serving = match shared.as_mut() {
                Some(Shared::Master(master)) => (master.is_alive()
                    && redial_began.is_none_or(|began| master.reaches_host_for(began, network)))
                .then(|| master.run()),
                Some(Shared::Unavailable(failed)) if *failed == generation => return Ok(None),
                Some(Shared::Opening(opening)) if !opening.abandoned() => {
                    let state = opening.state();
                    drop(shared);
                    if let Err(error) = dial::wait(state, waiting_since).await {
                        // A dial that ended in a failure leaves the entry empty: a later run must not
                        // find it forever. One that goes on (the host does not answer yet) keeps it.
                        remove_unused_entry(inner, target, &entry).await;
                        return Err(error);
                    }
                    // The dial's task may end just after its state did: let it.
                    tokio::task::yield_now().await;
                    continue;
                }
                _ => None,
            };
            if serving.is_some() {
                return Ok(serving);
            }
            // Dropping a master ends its ssh.
            *shared = None;
            if inner.unattended && !ssh_can_prompt() {
                if dials == MAX_DIALS_PER_RUN {
                    drop(shared);
                    remove_unused_entry(inner, target, &entry).await;
                    return Err(SshConnectionError::Exited {
                        status: None,
                        stderr: "the shared SSH connection did not stay open for this run".into(),
                    });
                }
                dials += 1;
                *shared = Some(Shared::Opening(dial::start(inner, &entry, target, open_args)));
                continue;
            }
            // A person may answer ssh: this run opens the master itself, holding the entry, so a
            // dropped run (Ctrl-C, a timeout) ends ssh and its prompt with it.
            let _slot = self.attended_login_slot(target).await;
            let _clock = inner.clock.begin(target.clone());
            let before = self.network_changes();
            let opened = match ControlMaster::open(target, open_args, SSH_MASTER_AUTH_TIMEOUT).await
            {
                Ok(opened) => opened,
                Err(error) => {
                    drop(shared);
                    remove_unused_entry(inner, target, &entry).await;
                    return Err(error);
                }
            };
            return match opened {
                Some(mut master) => {
                    master.opened_network = before;
                    master.ready_network = self.network_changes();
                    master.proof = MasterProof::following(self.network());
                    let run = master.run();
                    *shared = Some(Shared::Master(Box::new(master)));
                    Ok(Some(run))
                }
                None => {
                    // A reconnect may have begun while the person typed: cache the failure under
                    // the generation that is current now (base #59474).
                    let now = entry.reconnect_generation.load(Ordering::Acquire);
                    *shared = Some(Shared::Unavailable(now));
                    Ok(None)
                }
            };
        }
    }
}
