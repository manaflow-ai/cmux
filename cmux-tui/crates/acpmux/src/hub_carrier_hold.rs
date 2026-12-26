//! Held carrier circuits (RFD 0056 part 4, RFD 0061 G5: "0.2 s new, 0 for a held circuit").
//!
//! A kept circuit (`hub_carrier_mux.rs`) opens on the first named-service dial to a machine and
//! closes after [`super::Timings::kept_idle`] with no stream, so the first call to a machine, and
//! the first one after an idle hour, still pays a whole new circuit: ticket, relay, peer join,
//! Noise and the `mux` hello. A held circuit is a kept circuit this carrier opens itself, before
//! any dial, and never lets idle out: every dial to that machine, the first included, is one
//! stream OPEN and its ANSWER on it. One that ends under the carrier (the far machine restarted,
//! the relay dropped it) is opened again by [`super::HubCarrier::keep_reopening`] as any kept
//! circuit is; one that could not open at all is tried again here, backing off to a minute.
//!
//! Off by default: `ACPMUX_HUB_HOLD_CIRCUITS` names the machines (comma or space separated) whose
//! circuits this carrier holds, both lanes each. An idle held circuit costs one keepalive PING
//! every [`super::Timings::keepalive`] on each lane. A machine is named by its hub `daemonId` (its
//! node key) or by its host name, as `acpmux status` lists it (`build-box`): a name is looked up in
//! the hub's address book once it is read ([`resolve_held`]), and again until it resolves, so a drop-in can name the machines
//! without reading their keys, and a machine whose key changes is still held after a restart.
//!
//! `*` ([`HOLD_ALL`]) holds every machine the hub's address book lists, and each one it lists
//! later (RFD 0060, goal weft-first-byte: one persistent multiplexed stream per VM, a command is
//! a channel on it): a carrier on the weft probe's host or a controller opens its circuits before
//! any command, at most [`HOLD_ALL_OPENING`] at a time so a start does not ask the hub for a
//! hundred circuits at once.

use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

use super::{CircuitLane, DialStages, HubCarrier, Path, mux};

/// The machines whose circuits a carrier holds open (`daemonId`s); unset or empty holds none.
pub const HOLD_CIRCUITS_ENV: &str = "ACPMUX_HUB_HOLD_CIRCUITS";

/// The machines `value` (an [`HOLD_CIRCUITS_ENV`] value) names, each once, in order.
pub fn held_machines(value: Option<&str>) -> Vec<String> {
    let mut machines: Vec<String> = Vec::new();
    for machine in value.unwrap_or_default().split([',', ' ', '\n', '\t']) {
        let machine = machine.trim();
        if !machine.is_empty() && !machines.iter().any(|m| m == machine) {
            machines.push(machine.to_owned());
        }
    }
    machines
}

/// The [`HOLD_CIRCUITS_ENV`] entry that holds every machine the address book lists.
pub const HOLD_ALL: &str = "*";

/// How many held circuits a `*` carrier opens at once.
pub const HOLD_ALL_OPENING: usize = 8;

/// How often a `*` carrier looks at the address book for machines it does not hold yet, besides
/// each change the hub reads.
const HOLD_ALL_RESCAN: Duration = Duration::from_secs(60);

/// How long a carrier waits for the hub's first address-book read before it resolves the
/// machine names [`HOLD_CIRCUITS_ENV`] lists (the read comes within seconds of a start).
pub const HOLD_BOOK_WAIT: Duration = Duration::from_secs(60);

/// Whether `entry` is a hub `daemonId` (a node key: 32 bytes of base64) rather than a host name.
pub fn is_daemon_id(entry: &str) -> bool {
    super::key_bytes(entry).is_some()
}

/// The `daemonId`s `entries` (an [`held_machines`] list) name, in order and each once: a key as
/// it is, a host name as every `(daemonId, host)` row of `book` with that host lists it. The
/// second list is the names `book` does not list: nothing can dial them.
pub fn resolve_held(entries: &[String], book: &[(String, String)]) -> (Vec<String>, Vec<String>) {
    let mut keys: Vec<String> = Vec::new();
    let mut unlisted = Vec::new();
    let mut add = |key: &str| {
        if !keys.iter().any(|k| k == key) {
            keys.push(key.to_owned());
        }
    };
    for entry in entries {
        if entry == HOLD_ALL {
            for (key, _) in book {
                add(key);
            }
            continue;
        }
        if is_daemon_id(entry) {
            add(entry);
            continue;
        }
        let mut found = false;
        for (key, host) in book {
            if host == entry {
                add(key);
                found = true;
            }
        }
        if !found {
            unlisted.push(entry.clone());
        }
    }
    (keys, unlisted)
}

/// How soon a carrier reads the address book again while a held name is unresolved.
pub const HOLD_NAME_RETRY: Duration = Duration::from_secs(15);

/// How often a carrier reads the address book again once every held name resolved, so a
/// machine whose key changed (a re-image) is held under its new key.
pub const HOLD_NAME_RECHECK: Duration = Duration::from_secs(300);

/// The keys `names` resolve to in `book` that `held` does not have yet, and the names `book`
/// does not list ([`resolve_held`]).
pub fn next_held(
    names: &[String],
    book: &[(String, String)],
    held: &[String],
) -> (Vec<String>, Vec<String>) {
    let (keys, unlisted) = resolve_held(names, book);
    (keys.into_iter().filter(|k| !held.contains(k)).collect(), unlisted)
}

impl HubCarrier {
    /// Hold the `lane` circuit to `daemon` open: open it now on the relay if none is open, and
    /// keep it (and every circuit opened again on its slot) from idling out. The opened
    /// circuit's set-up stages when this call opened it, None when one was already open.
    pub async fn hold_circuit(
        &self,
        daemon: &str,
        lane: CircuitLane,
    ) -> Result<Option<DialStages>, String> {
        self.keep_circuit(daemon, lane, true).await
    }

    /// Open the `lane` circuit to `daemon` now on the relay if none is open, not held: it idles
    /// out as a dialed one does (`kept_idle`). For a dial this machine is about to make, so it
    /// rides a kept circuit's stream (about 0.07 s) instead of a new circuit's set-up (0.5 to
    /// 0.9 s). The opened circuit's set-up stages, None when one was already open.
    pub async fn warm_circuit(
        &self,
        daemon: &str,
        lane: CircuitLane,
    ) -> Result<Option<DialStages>, String> {
        self.keep_circuit(daemon, lane, false).await
    }

    async fn keep_circuit(
        &self,
        daemon: &str,
        lane: CircuitLane,
        hold: bool,
    ) -> Result<Option<DialStages>, String> {
        if !self.key_current() {
            return Err("the node key was replaced; this carrier is stopped".into());
        }
        // With `irohDirect` on, start the iroh upgrade beside the hold (`hub_carrier_iroh.rs`),
        // so the first dial to a held machine is already off the relay. It waits on this slot
        // for the far machine's address, so it runs after this hold opens the relay circuit.
        let _ = self.iroh_ready(daemon, lane).await;
        let slot = self.kept.slot(daemon, lane);
        let mut kept = slot.lock().await;
        kept.held |= hold;
        if let Some(live) = kept.live.clone().filter(|mux| !mux.is_closed()) {
            if hold {
                live.hold();
            }
            return Ok(None);
        }
        if kept.no_mux_until.is_some_and(|until| Instant::now() < until) {
            return Err("the machine keeps no circuits".into());
        }
        // A warm is for a dial about to be made (a chat that moves).
        let opens = if hold { crate::far_rest::Opens::Own } else { crate::far_rest::Opens::Use };
        let (circuit, said, mut stages) = self.open_kept(daemon, lane, Path::Relay, opens).await?;
        let asked = Instant::now();
        match tokio::time::timeout(self.timings.handshake, said).await {
            Ok(Ok(Ok(()))) => {
                stages.answer = asked.elapsed();
                stages.log(daemon, if hold { "held" } else { "warmed" });
                if kept.held {
                    circuit.hold();
                }
                self.stats.kept_circuits.fetch_add(1, Ordering::Relaxed);
                kept.live = Some(circuit);
                kept.saved_since = None;
                kept.path = Some(Path::Relay);
                kept.reopen_at = None;
                kept.reopen_wait = Duration::ZERO;
                let what = if kept.held { "holding" } else { "warmed" };
                tracing::info!(daemon, lane = lane.name(), "hub carrier: {what} a circuit");
                Ok(Some(stages))
            }
            Ok(Ok(Err(refusal))) => {
                circuit.close().await;
                kept.no_mux_until = Some(Instant::now() + mux::NO_MUX_ASK_AGAIN);
                Err(format!("the machine keeps no circuits: {refusal}"))
            }
            Ok(Err(_)) | Err(_) => {
                circuit.close().await;
                Err(circuit.ended().unwrap_or_else(|| {
                    "the machine did not answer the kept circuit's hello".into()
                }))
            }
        }
    }

    /// Whether the `lane` circuit to `daemon` is open and held now.
    pub fn holds_circuit(&self, daemon: &str, lane: CircuitLane) -> bool {
        self.kept.live_on(daemon, lane).is_some_and(|mux| mux.is_held())
    }

    /// Hold both lanes' circuits to each machine [`HOLD_CIRCUITS_ENV`] names, in the background
    /// until each opened (then [`Self::keep_reopening`] keeps it) or the carrier is gone. Keys
    /// are held at once; host names once `hub`'s address book is read ([`resolve_held`]).
    pub fn hold_configured(self: &Arc<Self>, hub: &Arc<crate::hub::Hub>) {
        let entries = held_machines(std::env::var(HOLD_CIRCUITS_ENV).ok().as_deref());
        if entries.iter().any(|entry| entry == HOLD_ALL) {
            self.hold_every_listed(hub);
            return;
        }
        let (keys, names): (Vec<String>, Vec<String>) =
            entries.into_iter().partition(|entry| is_daemon_id(entry));
        self.hold_machines(keys);
        if names.is_empty() {
            return;
        }
        let carrier = Arc::downgrade(self);
        let hub = Arc::downgrade(hub);
        mux::spawn_reopening(async move {
            // Read the book again until every name resolves, then every [`HOLD_NAME_RECHECK`]:
            // one read at start left a whole daemon's life unheld when the hub's first read
            // came late or a machine was not listed yet.
            let mut held: Vec<String> = Vec::new();
            let mut said: Option<(bool, Vec<String>)> = None;
            loop {
                let book = match hub.upgrade() {
                    Some(hub) => hub.mesh_book_machines_once_read(HOLD_BOOK_WAIT).await,
                    None => return,
                };
                let Some(carrier) = carrier.upgrade() else { return };
                let read = book.is_some();
                let (fresh, unlisted) = match book {
                    None => (Vec::new(), names.clone()),
                    Some(book) => next_held(&names, &book, &held),
                };
                let done = read && unlisted.is_empty();
                // Say each change once, not every retry.
                let state = (read, unlisted.clone());
                if said.as_ref() != Some(&state) {
                    if !state.0 {
                        tracing::warn!(
                            ?names,
                            "hub carrier: the address book was not read in {HOLD_BOOK_WAIT:?}; these held machines are not held yet (reading again)"
                        );
                    } else if !unlisted.is_empty() {
                        tracing::warn!(
                            ?unlisted,
                            "hub carrier: the address book lists no machine by these held names yet (reading again)"
                        );
                    }
                    said = Some(state);
                }
                if !fresh.is_empty() {
                    tracing::info!(
                        ?names,
                        held = fresh.len(),
                        "hub carrier: holding circuits by name"
                    );
                    held.extend(fresh.iter().cloned());
                    carrier.hold_machines(fresh);
                }
                drop(carrier);
                tokio::time::sleep(if done { HOLD_NAME_RECHECK } else { HOLD_NAME_RETRY }).await;
            }
        });
    }

    /// Hold every machine `hub`'s address book lists, and each one it lists later, until the
    /// carrier is gone ([`HOLD_ALL`]). Opens wait on one shared bound of [`HOLD_ALL_OPENING`].
    fn hold_every_listed(self: &Arc<Self>, hub: &Arc<crate::hub::Hub>) {
        let carrier = Arc::downgrade(self);
        let hub = Arc::downgrade(hub);
        let opening = Arc::new(tokio::sync::Semaphore::new(HOLD_ALL_OPENING));
        mux::spawn_reopening(async move {
            let mut held: std::collections::BTreeSet<String> = Default::default();
            loop {
                let book = match hub.upgrade() {
                    Some(hub) => hub.mesh_book_machines_once_read(HOLD_ALL_RESCAN).await,
                    None => return,
                };
                let Some(carrier) = carrier.upgrade() else { return };
                let fresh: Vec<String> = book
                    .unwrap_or_default()
                    .into_iter()
                    .map(|(key, _)| key)
                    .filter(|key| !held.contains(key))
                    .collect();
                if !fresh.is_empty() {
                    tracing::info!(
                        new = fresh.len(),
                        held = held.len() + fresh.len(),
                        "hub carrier: holding circuits to every listed machine"
                    );
                    held.extend(fresh.iter().cloned());
                    carrier.hold_machines_bounded(fresh, Some(opening.clone()));
                }
                drop(carrier);
                tokio::time::sleep(HOLD_ALL_RESCAN).await;
            }
        });
    }

    /// [`Self::hold_configured`] for `machines`.
    pub fn hold_machines(self: &Arc<Self>, machines: Vec<String>) {
        self.hold_machines_bounded(machines, None);
    }

    /// [`Self::hold_machines`], each open (and each retry's) taking a permit of `opening` first.
    fn hold_machines_bounded(
        self: &Arc<Self>,
        machines: Vec<String>,
        opening: Option<Arc<tokio::sync::Semaphore>>,
    ) {
        for daemon in machines {
            for lane in [CircuitLane::Cheap, CircuitLane::Bulk] {
                let carrier = Arc::downgrade(self);
                let daemon = daemon.clone();
                let opening = opening.clone();
                mux::spawn_reopening(async move {
                    let mut wait = Duration::ZERO;
                    loop {
                        if crate::pause_quiet::quiet() {
                            tokio::time::sleep(mux::REOPEN_BACKOFF_MIN).await;
                            continue;
                        }
                        let permit = match &opening {
                            Some(opening) => opening.clone().acquire_owned().await.ok(),
                            None => None,
                        };
                        let Some(carrier) = carrier.upgrade() else { return };
                        let held = carrier.hold_circuit(&daemon, lane).await;
                        drop(permit);
                        match held {
                            Ok(_) => return,
                            Err(e) => {
                                wait = (wait * 2)
                                    .clamp(mux::REOPEN_BACKOFF_MIN, mux::REOPEN_BACKOFF_MAX);
                                tracing::debug!(
                                    daemon,
                                    lane = lane.name(),
                                    "hub carrier: a held circuit did not open ({e}); next try in {wait:?}"
                                );
                            }
                        }
                        drop(carrier);
                        tokio::time::sleep(wait).await;
                    }
                });
            }
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::next_held;

    /// A held name the address book does not list yet is read again until it resolves, and a key
    /// already held is not held twice; a machine re-keyed later is held under its new key.
    #[test]
    fn hub_carrier_held_names_resolve_on_a_later_read() {
        let key_a = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=".to_owned();
        let key_b = "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI=".to_owned();
        let key_b2 = "AwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwM=".to_owned();
        let names: Vec<String> = vec!["cp-1".into(), "cp-2".into()];
        let mut held: Vec<String> = Vec::new();
        // First read: only cp-1 is listed.
        let (fresh, unlisted) = next_held(&names, &[(key_a.clone(), "cp-1".into())], &held);
        assert_eq!((fresh.clone(), unlisted), (vec![key_a.clone()], vec!["cp-2".to_owned()]));
        held.extend(fresh);
        // Later read: cp-2 appears; cp-1 is not held again.
        let book = vec![(key_a.clone(), "cp-1".into()), (key_b.clone(), "cp-2".into())];
        let (fresh, unlisted) = next_held(&names, &book, &held);
        assert_eq!((fresh.clone(), unlisted), (vec![key_b.clone()], Vec::<String>::new()));
        held.extend(fresh);
        // Steady state: nothing new.
        assert_eq!(next_held(&names, &book, &held), (Vec::new(), Vec::new()));
        // cp-2 re-imaged under a new key.
        let book = vec![(key_a, "cp-1".into()), (key_b2.clone(), "cp-2".into())];
        assert_eq!(next_held(&names, &book, &held), (vec![key_b2], Vec::new()));
    }
}
