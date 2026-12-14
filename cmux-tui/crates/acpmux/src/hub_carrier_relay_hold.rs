//! A relay that just took no socket is held down: dials go past it, and no kept circuit is
//! moved back onto it, until its hold ends.
//!
//! A dial gives every relay but the last [`super::FALLBACK_RELAY_CONNECT`] to take its socket
//! (`hub_carrier_circuit.rs`). On 2026-12-14 the nearest placed relay stopped taking sockets
//! within that bound while its `/healthz` still answered: every dial paid the 2 s and fell back
//! to the platform's relay, and each kept circuit that fell back was moved back onto the first
//! relay 30 s later (`hub_carrier_kept_fallback.rs`), died there and fell back again. Three
//! machines read their lane-gh home at 900-1,000 ms against 150 ms on the standby, one after
//! another, for about 40 minutes. Now a relay that took no socket is held down for
//! [`HOLD_FIRST`], twice as long on each failure in a row up to [`HOLD_MOST`]: a dial tries it
//! last, and a move back waits for the hold to end.

use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// How long a relay that took no socket is held down the first time.
pub(crate) const HOLD_FIRST: Duration = Duration::from_secs(60);
/// The longest hold; each failure in a row doubles the last one up to this.
pub(crate) const HOLD_MOST: Duration = Duration::from_secs(15 * 60);

/// The start of a dial's error when a relay took no socket within its bound.
pub(crate) const NO_SOCKET: &str = "the relay took no socket within";

/// Whether a dial's `error` on a relay is that relay taking no socket: the relay's own fault,
/// the same for every far machine (a `slot-offline` refusal is one machine's, never held).
pub(crate) fn is_no_socket(error: &str) -> bool {
    error.starts_with(NO_SOCKET)
}

#[derive(Default)]
pub(crate) struct RelayHold {
    /// relay -> (held until, the hold that set it)
    held: Mutex<HashMap<String, (Instant, Duration)>>,
}

impl RelayHold {
    /// `relay` took no socket now.
    pub(crate) fn failed(&self, relay: &str) {
        self.failed_at(relay, Instant::now());
    }

    pub(crate) fn failed_at(&self, relay: &str, now: Instant) {
        let mut held = self.held.lock().unwrap_or_else(|e| e.into_inner());
        // A failure soon after the last hold ended is the same fault: the hold doubles. One long
        // after starts again at HOLD_FIRST.
        let hold = match held.get(relay) {
            Some((until, last)) if now.saturating_duration_since(*until) <= HOLD_MOST => {
                (*last * 2).min(HOLD_MOST)
            }
            _ => HOLD_FIRST,
        };
        held.insert(relay.to_owned(), (now + hold, hold));
    }

    /// `relay` carried a circuit: its hold ends now (the doubling is kept for a new failure soon).
    pub(crate) fn carried(&self, relay: &str) {
        let now = Instant::now();
        let mut held = self.held.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((until, _)) = held.get_mut(relay) {
            if *until > now {
                *until = now;
            }
        }
    }

    pub(crate) fn is_held_at(&self, relay: &str, now: Instant) -> bool {
        let held = self.held.lock().unwrap_or_else(|e| e.into_inner());
        held.get(relay).is_some_and(|(until, _)| now < *until)
    }

    pub(crate) fn is_held(&self, relay: &str) -> bool {
        self.is_held_at(relay, Instant::now())
    }

    /// Whether any relay is held down now.
    pub(crate) fn any_held(&self) -> bool {
        let now = Instant::now();
        let held = self.held.lock().unwrap_or_else(|e| e.into_inner());
        held.values().any(|(until, _)| now < *until)
    }

    /// `order` with the relays held down now moved last, each group in its own order, and
    /// whether a held relay was moved behind one that is not.
    pub(crate) fn order(&self, order: Vec<String>) -> (Vec<String>, bool) {
        self.order_at(order, Instant::now())
    }

    pub(crate) fn order_at(&self, order: Vec<String>, now: Instant) -> (Vec<String>, bool) {
        let (held, free): (Vec<String>, Vec<String>) =
            order.into_iter().partition(|relay| self.is_held_at(relay, now));
        let moved = !held.is_empty() && !free.is_empty();
        (free.into_iter().chain(held).collect(), moved)
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    const PLACED: &str = "relay+wss://placed.example.test";
    const PLATFORM: &str = "relay+do://platform.example.test";

    #[test]
    fn only_a_relay_that_took_no_socket_is_held() {
        assert!(is_no_socket("the relay took no socket within 2000 ms; the next relay is tried"));
        assert!(!is_no_socket("slot-offline: that machine left this relay"));
    }

    #[test]
    fn a_held_relay_is_dialed_last_until_its_hold_ends() {
        let hold = RelayHold::default();
        let now = Instant::now();
        let order = vec![PLACED.to_owned(), PLATFORM.to_owned()];
        assert_eq!(hold.order_at(order.clone(), now), (order.clone(), false));
        hold.failed_at(PLACED, now);
        assert_eq!(
            hold.order_at(order.clone(), now),
            (vec![PLATFORM.to_owned(), PLACED.to_owned()], true)
        );
        assert!(hold.is_held_at(PLACED, now + HOLD_FIRST - Duration::from_secs(1)));
        assert_eq!(hold.order_at(order.clone(), now + HOLD_FIRST), (order, false));
    }

    #[test]
    fn failures_in_a_row_double_the_hold_up_to_its_bound() {
        let hold = RelayHold::default();
        let mut now = Instant::now();
        let mut want = HOLD_FIRST;
        for _ in 0..8 {
            hold.failed_at(PLACED, now);
            assert!(hold.is_held_at(PLACED, now + want - Duration::from_millis(1)));
            assert!(!hold.is_held_at(PLACED, now + want));
            now += want;
            want = (want * 2).min(HOLD_MOST);
        }
        // Long after the last hold, a failure starts again at the first hold.
        let later = now + HOLD_MOST * 3;
        hold.failed_at(PLACED, later);
        assert!(!hold.is_held_at(PLACED, later + HOLD_FIRST));
    }

    #[test]
    fn a_relay_that_carried_is_not_held() {
        let hold = RelayHold::default();
        hold.failed(PLACED);
        assert!(hold.is_held(PLACED) && hold.any_held());
        hold.carried(PLACED);
        assert!(!hold.is_held(PLACED) && !hold.any_held());
    }
}
