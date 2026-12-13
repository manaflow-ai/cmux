//! A placed relay slot that stopped carrying circuits in is registered again.
//!
//! The relay can keep a machine's registration open while circuits to its slot fail at the join
//! ("relay circuit became unavailable"): every dialer then falls back to the platform's longer
//! relay, and only a restart of the machine's daemon cleared it. Now each such refusal on a placed
//! relay is counted per relay, and [`FAULTS_TO_REREGISTER`] within [`FAULT_WINDOW`] make the
//! placed hold drop its registration and register on that relay again
//! (`hub_carrier_placed_hold.rs`).

use std::collections::{HashMap, VecDeque};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use tokio::sync::Notify;

/// Refusals on one relay, within [`FAULT_WINDOW`], that make its registration start again.
pub(crate) const FAULTS_TO_REREGISTER: usize = 5;
/// How far back the refusals count.
pub(crate) const FAULT_WINDOW: Duration = Duration::from_secs(120);

/// The relay's error for a circuit that failed at the join on this machine's slot.
pub(crate) fn is_slot_fault(error: &str) -> bool {
    error.contains("relay circuit became unavailable")
}

/// The host a relay URL (`relay+wss://host`) or a link description (`wss://host/`) names.
pub(crate) fn host_of(relay: &str) -> Option<String> {
    let bare = relay.trim_start_matches("relay+");
    let url = url::Url::parse(bare).ok()?;
    Some(url.host_str()?.to_ascii_lowercase())
}

#[derive(Default)]
pub(crate) struct SlotFaults {
    seen: Mutex<HashMap<String, VecDeque<Instant>>>,
    changed: Notify,
}

impl SlotFaults {
    /// A circuit that came in over `via` failed at the join.
    pub(crate) fn fault(&self, via: &str) {
        let Some(host) = host_of(via) else { return };
        let now = Instant::now();
        {
            let mut seen = self.seen.lock().unwrap_or_else(|e| e.into_inner());
            let times = seen.entry(host).or_default();
            times.push_back(now);
            while times.front().is_some_and(|at| now.duration_since(*at) > FAULT_WINDOW) {
                times.pop_front();
            }
            while times.len() > FAULTS_TO_REREGISTER {
                times.pop_front();
            }
        }
        self.changed.notify_waiters();
    }

    /// Whether `relay` saw [`FAULTS_TO_REREGISTER`] refusals within [`FAULT_WINDOW`].
    pub(crate) fn due(&self, relay: &str) -> bool {
        let Some(host) = host_of(relay) else { return false };
        let now = Instant::now();
        let seen = self.seen.lock().unwrap_or_else(|e| e.into_inner());
        seen.get(&host).is_some_and(|times| {
            times.iter().filter(|at| now.duration_since(**at) <= FAULT_WINDOW).count()
                >= FAULTS_TO_REREGISTER
        })
    }

    /// A circuit that came in over `via` joined: the slot carries circuits in, so the refusals
    /// before it (a dialer hanging up mid-handshake says the same "relay circuit became
    /// unavailable (peer-disconnected)") never drop it. Only a slot no circuit joins for
    /// [`FAULTS_TO_REREGISTER`] refusals in a row is registered again.
    pub(crate) fn joined(&self, via: &str) {
        if let Some(host) = host_of(via) {
            self.seen.lock().unwrap_or_else(|e| e.into_inner()).remove(&host);
        }
    }

    /// Forget `relay`'s refusals (its registration starts again).
    pub(crate) fn clear(&self, relay: &str) {
        if let Some(host) = host_of(relay) {
            self.seen.lock().unwrap_or_else(|e| e.into_inner()).remove(&host);
        }
    }

    /// Returns once `relay` is [`Self::due`].
    pub(crate) async fn wait_due(&self, relay: &str) {
        loop {
            let next = self.changed.notified();
            if self.due(relay) {
                return;
            }
            next.await;
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    const RELAY: &str = "relay+wss://relay-a.example.test";
    const VIA: &str = "wss://relay-a.example.test/";

    #[test]
    fn the_link_description_and_the_relay_url_name_one_relay() {
        assert_eq!(host_of(RELAY), host_of(VIA));
        assert_eq!(host_of(RELAY).as_deref(), Some("relay-a.example.test"));
        assert_eq!(host_of("hub carrier punched from 1.2.3.4:5"), None);
    }

    #[test]
    fn only_the_join_failure_counts() {
        assert!(is_slot_fault("link transport failed: relay circuit became unavailable"));
        assert!(!is_slot_fault("link closed during handshake"));
    }

    #[tokio::test]
    async fn enough_refusals_on_one_relay_make_it_due_and_wake_the_hold() {
        let faults = std::sync::Arc::new(SlotFaults::default());
        let waiting = {
            let faults = faults.clone();
            tokio::spawn(async move { faults.wait_due(RELAY).await })
        };
        for _ in 0..FAULTS_TO_REREGISTER - 1 {
            faults.fault(VIA);
        }
        // Another relay's refusals never count here.
        faults.fault("wss://other.example/");
        assert!(!faults.due(RELAY));
        tokio::task::yield_now().await;
        assert!(!waiting.is_finished());
        faults.fault(VIA);
        assert!(faults.due(RELAY));
        tokio::time::timeout(Duration::from_secs(5), waiting).await.unwrap().unwrap();
        faults.clear(RELAY);
        assert!(!faults.due(RELAY));
    }

    /// datapacket-1, 2026-12-13: every refusal counted was "relay circuit became unavailable
    /// (peer-disconnected)", a dialer that hung up during the handshake, while other circuits
    /// joined the same slot between them. Five such hang-ups in 120 s dropped a slot that was
    /// carrying circuits (21 registrations again in 2 h), and each drop cut the kept circuits
    /// riding it: lane-gh calls from hetzner-1 lost their answer ("the broker sent no answer").
    /// A circuit that joins proves the slot carries circuits in, so the count starts again.
    #[test]
    fn a_circuit_that_joins_the_slot_starts_the_count_again() {
        let faults = SlotFaults::default();
        for _ in 0..FAULTS_TO_REREGISTER - 1 {
            faults.fault(VIA);
        }
        faults.joined(VIA);
        faults.fault(VIA);
        assert!(!faults.due(RELAY), "a slot that carried a circuit in was dropped");
        for _ in 0..FAULTS_TO_REREGISTER - 1 {
            faults.fault(VIA);
        }
        assert!(faults.due(RELAY), "a slot no circuit joins is still registered again");
    }
}
