//! Kept-circuit registry and dialer/server entrypoints (child of `hub_carrier_mux.rs`).

use super::*;

/// Run the carrier's reopen loop ([`super::super::HubCarrier::keep_reopening`]) under this scope.
pub(crate) fn spawn_reopening(task: impl std::future::Future<Output = ()> + Send + 'static) {
    scope().spawn_named("hub carrier kept circuit reopen", task);
}

/// Start the dialer's end of a kept circuit whose `mux` hello was just sent: streams may open on
/// it at once, and the hello's answer comes on the returned receiver.
pub(crate) fn start_dialer(
    link: Box<dyn FrameLink>,
    stats: Arc<Stats>,
    owner: Weak<()>,
    every: Duration,
    idle: Duration,
) -> (Arc<Mux>, HelloAnswer) {
    let mux = Mux::new(link, Role::Dialer, stats);
    dialing(&mux);
    let (said, answer) = oneshot::channel();
    *mux.hello.lock().unwrap_or_else(|e| e.into_inner()) = Some(said);
    scope().spawn_named("hub carrier kept circuit reader", mux.clone().read(None));
    scope().spawn_named("hub carrier kept circuit keepalive", mux.clone().keep(owner, every, idle));
    (mux, answer)
}

/// Serve a kept circuit whose `mux` hello this machine answered, until it ends.
pub(crate) async fn serve(
    link: Box<dyn FrameLink>,
    incoming: Arc<Incoming>,
    from: Option<String>,
    stats: Arc<Stats>,
) {
    let mux = Mux::new(link, Role::Server, stats);
    debug_assert!(mux.role == Role::Server);
    serving(&mux);
    mux.read(Some((incoming, from))).await;
}

/// The kept circuit to one machine, or why there is none.
#[derive(Default)]
pub(crate) struct Kept {
    pub(crate) live: Option<Arc<Mux>>,
    /// Set when the machine answered the `mux` hello `service.unknown`.
    pub(crate) no_mux_until: Option<Instant>,
    /// Set when the machine's kept circuit refused an acpmux stream `service.unknown` (it
    /// predates them): acpmux dials go plain to it until then.
    pub(crate) no_acpmux_until: Option<Instant>,
    /// The path `live` runs on, so a circuit that ends under it is opened again on the same one.
    pub(crate) path: Option<super::super::Path>,
    /// A failed reopen waits until then, doubling to [`REOPEN_BACKOFF_MAX`].
    pub(crate) reopen_at: Option<Instant>,
    pub(crate) reopen_wait: Duration,
    /// The slot is held (`hub_carrier_hold.rs`): every circuit opened on it is held.
    pub(crate) held: bool,
    /// A kept circuit from before this daemon's restart that did not open again at start
    /// (`hub_carrier_kept_saved.rs`), as the instant its last stream ended: the reopen pass
    /// keeps trying it on `path`, backing off as for a circuit that ended under it, until it
    /// would have idled out. Before, one failed try at start lost it for good, and the next call
    /// to that machine paid a whole new circuit (2026-11-27: 17 of 84 after one restart).
    pub(crate) saved_since: Option<Instant>,
}

impl Kept {
    /// A saved circuit still to open: no circuit in the slot, and one waiting from before.
    pub(crate) fn saved_waiting(&self) -> bool {
        self.live.is_none() && self.saved_since.is_some() && self.path.is_some()
    }
}

/// The longest wait between two tries to open a kept circuit again that ended under its dialer.
pub(crate) const REOPEN_BACKOFF_MAX: Duration = Duration::from_secs(60);
/// The first wait after a failed reopen.
pub(crate) const REOPEN_BACKOFF_MIN: Duration = Duration::from_secs(1);

/// Every kept circuit of a carrier, by machine (`daemonId`) and [`Lane`](super::super::CircuitLane).
#[derive(Default)]
pub(crate) struct KeptCircuits {
    by_machine: Mutex<HashMap<(String, Lane), Arc<tokio::sync::Mutex<Kept>>>>,
}

impl KeptCircuits {
    pub(crate) fn slot(&self, daemon: &str, lane: Lane) -> Arc<tokio::sync::Mutex<Kept>> {
        self.by_machine
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .entry((daemon.to_owned(), lane))
            .or_default()
            .clone()
    }

    /// Whether a kept circuit to `daemon` on `lane` is open now, so a stream on it costs the
    /// relay no new circuit. A slot mid-open (locked) counts as not open; no slot is made.
    pub(crate) fn has_live(&self, daemon: &str, lane: Lane) -> bool {
        let slot = {
            let by_machine = self.by_machine.lock().unwrap_or_else(|e| e.into_inner());
            match by_machine.get(&(daemon.to_owned(), lane)) {
                Some(slot) => slot.clone(),
                None => return false,
            }
        };
        slot.try_lock().is_ok_and(|kept| kept.live.as_ref().is_some_and(|mux| !mux.is_closed()))
    }

    /// Drop every kept circuit (a rekey: the far machines pinned the old key).
    pub(crate) fn clear(&self) {
        let all = std::mem::take(&mut *self.by_machine.lock().unwrap_or_else(|e| e.into_inner()));
        for slot in all.into_values() {
            if let Ok(kept) = slot.try_lock()
                && let Some(mux) = kept.live.clone()
            {
                scope().spawn_named(
                    "hub carrier kept circuit close",
                    async move { mux.close().await },
                );
            }
        }
    }

    /// Machines with a slot, live circuit or not.
    #[cfg(test)]
    pub(crate) fn slots(&self) -> usize {
        self.by_machine.lock().unwrap_or_else(|e| e.into_inner()).len()
    }

    /// Drop every slot that holds nothing a dial would read: no circuit, or one closed for good
    /// (idled out, its carrier gone: never opened again), no hold, and no refusal or reopen wait
    /// still running. A slot a dial holds now (locked, or its `Arc` taken) stays.
    ///
    /// Without it a slot stayed for every machine ever dialed, its closed circuit and that
    /// circuit's link with it: on a daemon that brokers for short-lived VMs, every VM ever made
    /// is one (2026-11-27: a control host's daemon at 2.5 GB, VMs recreated all day). A dropped slot is
    /// made again, empty, by the next dial, as the first dial made it, so nothing but memory
    /// changes. Returns how many went.
    pub(crate) fn prune(&self) -> usize {
        let now = Instant::now();
        let mut by_machine = self.by_machine.lock().unwrap_or_else(|e| e.into_inner());
        let before = by_machine.len();
        by_machine.retain(|_, slot| {
            // `by_machine`'s own reference is the one; any other is a dial or a pass using it.
            if Arc::strong_count(slot) > 1 {
                return true;
            }
            let Ok(mut kept) = slot.try_lock() else { return true };
            if kept.live.as_ref().is_some_and(|mux| mux.is_closed() && !mux.wants_reopen()) {
                kept.live = None;
            }
            let waiting = |until: Option<Instant>| until.is_some_and(|at| now < at);
            kept.live.is_some()
                || kept.held
                || kept.saved_waiting()
                || waiting(kept.no_mux_until)
                || waiting(kept.no_acpmux_until)
                || waiting(kept.reopen_at)
        });
        before - by_machine.len()
    }

    /// Every machine's slot whose live kept circuit rides a fallback relay and is due a try at
    /// moving back ([`Mux::rehome_due`]).
    pub(crate) fn to_rehome(&self) -> Vec<(String, Lane, Arc<tokio::sync::Mutex<Kept>>)> {
        let by_machine = self.by_machine.lock().unwrap_or_else(|e| e.into_inner());
        by_machine
            .iter()
            .filter(|(_, slot)| {
                slot.try_lock()
                    .is_ok_and(|kept| kept.live.as_ref().is_some_and(|mux| mux.rehome_due()))
            })
            .map(|((daemon, lane), slot)| (daemon.clone(), *lane, slot.clone()))
            .collect()
    }

    /// Every machine's slot whose kept circuit ended under it and wants opening again.
    pub(crate) fn to_reopen(&self) -> Vec<(String, Lane, Arc<tokio::sync::Mutex<Kept>>)> {
        let by_machine = self.by_machine.lock().unwrap_or_else(|e| e.into_inner());
        by_machine
            .iter()
            .filter(|(_, slot)| {
                slot.try_lock().is_ok_and(|kept| {
                    kept.live.as_ref().is_some_and(|mux| mux.wants_reopen()) || kept.saved_waiting()
                })
            })
            .map(|((daemon, lane), slot)| (daemon.clone(), *lane, slot.clone()))
            .collect()
    }

    /// The live kept circuits to `daemon` that heard no record at all for `silent`: no byte on
    /// any stream, no keepalive PONG.
    pub(crate) fn silent_for(&self, daemon: &str, silent: Duration) -> Vec<Arc<Mux>> {
        self.live(daemon).into_iter().filter(|mux| mux.heard().elapsed() >= silent).collect()
    }

    /// Take the kept circuit to `daemon` on `lane` out of its slot when it ended because the far
    /// machine closed it ([`Mux::far_closed`]): true then. A slot a dial holds now is left.
    pub(crate) fn take_far_closed(&self, daemon: &str, lane: Lane) -> bool {
        let Some(slot) = self
            .by_machine
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&(daemon.to_owned(), lane))
            .cloned()
        else {
            return false;
        };
        let Ok(mut kept) = slot.try_lock() else { return false };
        if kept.live.as_ref().is_some_and(|mux| mux.is_closed() && mux.far_closed()) {
            kept.live = None;
            return true;
        }
        false
    }

    /// The live kept circuit to `daemon` on `lane`, when one is open now.
    pub(crate) fn live_on(&self, daemon: &str, lane: Lane) -> Option<Arc<Mux>> {
        let slot = self
            .by_machine
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&(daemon.to_owned(), lane))
            .cloned()?;
        slot.try_lock().ok()?.live.clone().filter(|mux| !mux.is_closed())
    }

    /// Every live kept circuit with the path it runs on and how long it has carried no stream:
    /// what [`super::super::saved`] writes down so a restart of this daemon opens them again.
    pub(crate) fn kept_now(&self) -> Vec<(String, Lane, super::super::Path, Duration)> {
        let by_machine = self.by_machine.lock().unwrap_or_else(|e| e.into_inner());
        by_machine
            .iter()
            .filter_map(|((daemon, lane), slot)| {
                let kept = slot.try_lock().ok()?;
                // One from before still opening is written down again, so a second restart
                // meanwhile does not lose it either.
                if kept.saved_waiting() {
                    return Some((daemon.clone(), *lane, kept.path?, kept.saved_since?.elapsed()));
                }
                let mux = kept.live.as_ref().filter(|mux| !mux.is_closed())?;
                Some((daemon.clone(), *lane, kept.path?, mux.quiet_for()))
            })
            .collect()
    }

    /// The live kept circuits to `daemon` open now, cheap first.
    pub(crate) fn live(&self, daemon: &str) -> Vec<Arc<Mux>> {
        let by_machine = self.by_machine.lock().unwrap_or_else(|e| e.into_inner());
        [Lane::Cheap, Lane::Bulk]
            .into_iter()
            .filter_map(|lane| by_machine.get(&(daemon.to_owned(), lane)).cloned())
            .filter_map(|slot| slot.try_lock().ok()?.live.clone())
            .filter(|mux| !mux.is_closed())
            .collect()
    }
}
