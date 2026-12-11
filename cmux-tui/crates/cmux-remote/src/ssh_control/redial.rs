//! A redial's run goes through a control master that reaches the host now.
//!
//! A redial must not ride a master that the network dropped: such a master still looks alive
//! until its keepalive gives up (45 s), and a run sent through it waits that long. A redial that
//! dialed on its own (`ControlMaster=no`, `ControlPath=none`) avoided that, but it cost one ssh
//! login each time, and the relink after it (the host no longer had the session: a cut longer
//! than the daemon's resume lease, a daemon restart, an update) cost a second login, because the
//! master it found was the old, dead one.
//!
//! So a redial opens a new master (hedged, as a first connect does: [`super::open_master`]) and
//! runs through it, and what runs next (the relink's probe and link, in one remote exec) rides
//! the same master: one login for each recovery, whatever the lease.
//!
//! A redial keeps the master it finds only when that master is known to reach the host now:
//! - it authenticated at most [`OPENED_FRESH`] before, and the network did not change since
//!   ([`SshConnectionShare::follow_network`]). A redial round starts a dial every wave, and each
//!   lane dials, while none has finished its handshake; the next round starts when the last one
//!   ran out of time. All of them ride the master the first of them opened, instead of ending
//!   the handshakes in flight through it with a new login each; or
//! - the host was heard through it at most [`FRESH`] before the redial began, and the network
//!   did not change since ([`MasterProof`]: a frame from the host, or a run that ended with the
//!   remote command's own exit status). A daemon restart or an update ends the link in that way
//!   while the network is good, so the redial and the relink after it cost no login; a round
//!   whose handshakes the host answers (it refuses a session it no longer has) keeps its master.

use std::sync::{Arc, Mutex as StdMutex, PoisonError};
use std::time::{Duration, Instant};

use tokio::sync::watch;

use super::{
    ControlMaster, SharedTarget, SshConnectionError, SshConnectionShare, SshTarget, open_master,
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

/// When the host was last heard through one master, and the network change count then: a
/// frame from the host, or a run that ended with the remote command's own exit status (ssh
/// exits 255 for its own failures: the master's connection died, the control socket is gone;
/// any other status came from the host, over the master's connection, at that moment).
#[derive(Clone, Default, Debug)]
pub struct MasterProof(Arc<ProofInner>);

#[derive(Default, Debug)]
struct ProofInner {
    heard: StdMutex<Option<(Instant, u64)>>,
    network: Option<watch::Receiver<u64>>,
}

impl MasterProof {
    fn following(network: Option<watch::Receiver<u64>>) -> Self {
        Self(Arc::new(ProofInner { heard: StdMutex::new(None), network }))
    }

    /// A frame from the host came through the master.
    pub fn heard(&self) {
        let network = self.0.network.as_ref().map_or(0, |changes| *changes.borrow());
        *self.0.heard.lock().unwrap_or_else(PoisonError::into_inner) =
            Some((Instant::now(), network));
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
        self.0
            .heard
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .is_some_and(|(heard, changes)| heard >= at && changes == network)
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
        let fresh = self.opened_network == network && self.opened_at.elapsed() < OPENED_FRESH;
        let proven =
            began.checked_sub(FRESH).is_none_or(|since| self.proof.proven_since(since, network));
        fresh || proven
    }

    fn run(&self) -> SharedRun {
        SharedRun { arguments: self.client_arguments(), proof: self.proof.clone() }
    }
}

impl SshConnectionShare {
    /// Network changes, so that a redial round's later dials stop riding a master the round
    /// opened on a network that went away (a wake from sleep counts as a change). Without it a
    /// round's master serves the round for [`ROUND_FRESH`].
    pub fn follow_network(&self, changes: watch::Receiver<u64>) {
        if let Some(inner) = &self.inner {
            *inner.network.lock().unwrap_or_else(PoisonError::into_inner) = Some(changes);
        }
    }

    fn network(&self) -> Option<watch::Receiver<u64>> {
        self.inner
            .as_ref()
            .and_then(|inner| inner.network.lock().unwrap_or_else(PoisonError::into_inner).clone())
    }

    fn network_changes(&self) -> u64 {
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
        // Only runs for the same target wait for its authentication. Never
        // hold the map lock while a person is typing a password.
        let entry: SharedTarget = {
            let mut masters = inner.masters.lock().await;
            Arc::clone(masters.entry(target.clone()).or_default())
        };
        let mut shared = entry.lock().await;
        let generation = inner.reconnect_generation.load(std::sync::atomic::Ordering::Acquire);
        let network = self.network_changes();
        let serving = match shared.as_mut() {
            Some(super::Shared::Master(master)) => (master.is_alive()
                && redial_began.is_none_or(|began| master.reaches_host_for(began, network)))
            .then(|| master.run()),
            Some(super::Shared::Unavailable(failed)) if *failed == generation => return Ok(None),
            _ => None,
        };
        if serving.is_some() {
            return Ok(serving);
        }
        // Dropping a master ends its ssh.
        *shared = None;
        let _clock = inner.clock.begin();
        match open_master(
            target,
            open_args,
            inner.unattended,
            &inner.slow_banner,
            &inner.last_login,
        )
        .await?
        {
            Some(mut master) => {
                // Counted when it authenticated: a master that authenticated after a change
                // (the network came back while it dialed) reaches the host on the new network.
                master.opened_network = self.network_changes();
                master.proof = MasterProof::following(self.network());
                let run = master.run();
                *shared = Some(super::Shared::Master(Box::new(master)));
                Ok(Some(run))
            }
            None => {
                *shared = Some(super::Shared::Unavailable(generation));
                Ok(None)
            }
        }
    }
}
