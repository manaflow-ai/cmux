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
//! A redial keeps the master it finds only when that master is known to reach the host now: it
//! became ready moments before ([`FRESH`]: another dial of the same round opened it, and a round
//! starts a dial every wave while none has finished its handshake), or a run through it ended
//! moments before with the remote command's own exit status ([`MasterProof`]). A daemon restart
//! or an update ends the link in that way while the network is good, so the redial and the
//! relink after it cost no login.

use std::sync::{Arc, Mutex as StdMutex, PoisonError};
use std::time::{Duration, Instant};

use super::{
    ControlMaster, SharedTarget, SshConnectionError, SshConnectionShare, SshTarget, open_master,
};
use crate::ssh_args::caller_manages_connection_sharing;

/// How recently a master must have become ready, or been proven ([`MasterProof`]), for a redial
/// to keep it. Longer than a redial wave (a round's next dial must not replace the master its
/// first dial opened) and short enough that a later round opens a new one. A network that dies
/// inside this window costs one attempt's deadline on the master, then a new master.
pub(super) const FRESH: Duration = Duration::from_secs(2);

/// When a run through one master last ended with the remote command's own exit status. ssh
/// exits 255 for its own failures (the master's connection died, the control socket is gone);
/// any other status came from the host, over the master's connection, at that moment.
#[derive(Clone, Default, Debug)]
pub struct MasterProof(Arc<StdMutex<Option<Instant>>>);

impl MasterProof {
    /// A run through the master exited with `code`. Only a status from the host proves the
    /// master.
    pub fn run_exited(&self, code: i32) {
        if code != 255 {
            *self.0.lock().unwrap_or_else(PoisonError::into_inner) = Some(Instant::now());
        }
    }

    fn proven_since(&self, at: Instant) -> bool {
        self.0.lock().unwrap_or_else(PoisonError::into_inner).is_some_and(|proven| proven >= at)
    }
}

/// The options of one ssh run that goes through a shared master, and that master's proof.
#[derive(Debug)]
pub struct SharedRun {
    pub arguments: Vec<String>,
    pub proof: MasterProof,
}

impl ControlMaster {
    /// Whether a redial that began at `began` may keep this master.
    fn reaches_host_since(&self, began: Instant) -> bool {
        let Some(since) = began.checked_sub(FRESH) else { return true };
        self.opened_at >= since || self.proof.proven_since(since)
    }

    fn run(&self) -> SharedRun {
        SharedRun { arguments: self.client_arguments(), proof: self.proof.clone() }
    }
}

impl SshConnectionShare {
    /// One run for `target` through the shared master, opening it first when none serves.
    /// `redial_began`: the run is a redial that began then, and keeps a live master only when
    /// it is known to reach the host now (this module's docs); otherwise a new master replaces
    /// it. `None`: any live master serves (a first connect, a relink, a bootstrap step).
    /// `Ok(None)`: no master serves this run (sharing is off, the caller set up connection
    /// sharing itself, or ssh could not listen on a control socket); the run connects on its
    /// own.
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
        let serving = match shared.as_mut() {
            Some(super::Shared::Master(master)) => (master.is_alive()
                && redial_began.is_none_or(|began| master.reaches_host_since(began)))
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
        match open_master(target, open_args, inner.unattended, &inner.slow_banner).await? {
            Some(master) => {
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
