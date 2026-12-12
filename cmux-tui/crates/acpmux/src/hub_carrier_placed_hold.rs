//! Holding this machine's slot on the placed relays (`hub_carrier_placed.rs`), leaving a full
//! one for the next nearest.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::Arc;

use cmux_remote::provider::RegistrationState;

use super::{CarrierAnswer, HubCarrier, placed, rehome};

/// How long the hold waits before asking the platform again when a fresh answer failed.
const REPLAN_WAIT: std::time::Duration = std::time::Duration::from_secs(30);

impl HubCarrier {
    /// Keeps this machine's slot registered on the nearest of the placed `ranked` relays that
    /// takes it. A placed relay that answers busy (503, 429: its WebSocket limit) is left at
    /// once for the next nearest, and not asked again before its `Retry-After`; the one
    /// registration's own retries honour that word too (cmux-remote). With one placed relay it
    /// stays on it and waits. Dropping the guard unregisters.
    ///
    /// The hold follows the platform's placement: a registration that can get no ticket for its
    /// relay (`CredentialUnavailable`: the platform stopped placing it, as MESH_PLACED_RELAYS
    /// does for a relay that does not answer from outside) is dropped, and the hold asks for a
    /// fresh answer and registers on the nearest relay placed now ([`placed::replan`]).
    /// Before, a machine that measured the relay on its local machine nearest kept retrying it after the
    /// platform stopped placing it, while every other machine dialled a different placed relay,
    /// missed there, and fell back to the platform's relay: the long way on every dial.
    pub(super) fn hold_placed(
        self: Arc<Self>,
        websocket: SocketAddr,
        ranked: Vec<String>,
        answer: CarrierAnswer,
    ) -> AbortOnDrop {
        let task = placed::scope().spawn_named("hub carrier placed relay hold", async move {
            let (mut ranked, mut answer) = (ranked, answer);
            let mut full: HashMap<String, tokio::time::Instant> = HashMap::new();
            let mut at = 0_usize;
            'placed: loop {
                crate::pause_quiet::awake().await;
                // Nothing placed measured reachable (a probe missed at start, on a loaded Mac
                // that just restarted its daemon): measure again in a while rather than leave
                // the platform's longer relay to carry this machine for the registration's life.
                if ranked.is_empty() {
                    tokio::time::sleep(REPLAN_WAIT).await;
                    self.nearest.nearest(&answer.placed).await;
                    ranked = self.nearest.ranked(&answer.placed);
                    at = 0;
                    continue;
                }
                let relay = ranked[at % ranked.len()].clone();
                if let Some(until) = full.get(&relay).copied() {
                    tokio::select! {
                        () = tokio::time::sleep_until(until) => {}
                        () = crate::pause_quiet::entered() => continue 'placed,
                    }
                }
                let Some(registration) = self.clone().register_placed(websocket, &relay, &answer)
                else {
                    // A relay this carrier would not dial: the next one, or nothing more.
                    if ranked.len() < 2 {
                        return;
                    }
                    at += 1;
                    continue;
                };
                let mut state = registration.state();
                let mut unplaced = false;
                let mut faulted = false;
                self.slot_faults.clear(&relay);
                loop {
                    let (busy, no_ticket) = match &*state.borrow_and_update() {
                        RegistrationState::RelayBusy { retry_after, .. } => {
                            (Some(*retry_after), false)
                        }
                        RegistrationState::CredentialUnavailable { .. } => (None, true),
                        _ => (None, false),
                    };
                    if no_ticket {
                        unplaced = true;
                        break;
                    }
                    if let Some(retry_after) = busy
                        && ranked.len() > 1
                    {
                        tracing::warn!(
                            "hub carrier: the placed relay is full; trying the next nearest"
                        );
                        full.insert(
                            relay.clone(),
                            tokio::time::Instant::now()
                                + rehome::busy_wait(retry_after, crate::peer_link::jitter()),
                        );
                        break;
                    }
                    tokio::select! {
                        () = crate::pause_quiet::entered() => {
                            tracing::info!(
                                "hub carrier: closing placed relay registration while machine pauses"
                            );
                            let _ = tokio::time::timeout(
                                // timeout: best-effort close of a registration the pause already abandons; it re-registers on wake, so a slow close is cut at 300 ms
                                std::time::Duration::from_millis(300),
                                registration.shutdown(),
                            )
                            .await;
                            continue 'placed;
                        }
                        changed = state.changed() => {
                            if changed.is_err() {
                                return;
                            }
                        }
                        () = self.slot_faults.wait_due(&relay) => {
                            tracing::warn!(
                                relay = %relay,
                                "hub carrier: {} circuits to this slot failed at the join within {:?} (relay circuit became unavailable); registering on the placed relay again",
                                super::slot_faults::FAULTS_TO_REREGISTER,
                                super::slot_faults::FAULT_WINDOW
                            );
                            faulted = true;
                            break;
                        }
                    }
                }
                drop(registration);
                if faulted {
                    self.slot_faults.clear(&relay);
                    continue;
                }
                if unplaced {
                    match self.tickets.register().await {
                        Ok(fresh) => {
                            self.nearest.nearest(&fresh.placed).await;
                            let Some(next) = placed::replan(&self.nearest, &fresh.placed) else {
                                tracing::info!(
                                    "hub carrier: no placed relay is reachable now; the platform's relay carries this machine alone"
                                );
                                return;
                            };
                            tracing::info!(
                                "hub carrier: the placed relay gives no ticket; registering on the nearest one placed now"
                            );
                            ranked = next;
                            answer = fresh;
                            full.clear();
                            at = 0;
                        }
                        Err(e) => {
                            tracing::debug!("hub carrier: placed relay hold: no fresh answer yet: {e}");
                            tokio::time::sleep(REPLAN_WAIT).await;
                        }
                    }
                    continue;
                }
                at += 1;
            }
        });
        AbortOnDrop(task)
    }
}

/// A task that ends when this drops.
pub(super) struct AbortOnDrop(tokio::task::JoinHandle<()>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}
