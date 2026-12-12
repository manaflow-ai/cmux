//! Make-before-break across a take-over (RFD 0082 path 5): the old daemon's carrier keeps its
//! relay registration while the next daemon starts, and stops only once that daemon's carrier
//! registered the same slot (the relay replaces the old registration) or [`HANDOVER_BOUND`] passed.
//!
//! The old carrier frees what the next one needs at once ([`super::begin_handover`]): the key
//! lock (its [`super::KeyLease`]), the direct port and the iroh endpoint. It goes on serving on the
//! Noise key alone, as it does where the cmux link holds the key. Its circuits bridge to the
//! WebSocket listener the old daemon handed over (`daemon/listener_handover.rs`), whose queue the
//! next daemon serves: a phone dialing meanwhile reaches the next daemon through the old carrier,
//! and never sees the machine go offline.

use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

/// How long the old carrier waits for the next daemon's registration before it unregisters anyway
/// (a take-over that failed to start, a relay that is down).
// timeout: an exiting daemon must not wait on a successor that never registers.
pub const HANDOVER_BOUND: Duration = Duration::from_secs(5);

/// A carrier's hand-over to the next daemon's: on from [`Self::begin`], ended when the relay
/// replaced this registration ([`Self::end`]).
#[derive(Default)]
pub(crate) struct Handover {
    on: AtomicBool,
    ended: AtomicBool,
    notify: tokio::sync::Notify,
}

impl Handover {
    pub(crate) fn begin(&self) {
        self.on.store(true, Ordering::SeqCst);
    }

    pub(crate) fn on(&self) -> bool {
        self.on.load(Ordering::SeqCst)
    }

    /// The relay no longer holds this registration: the next daemon's took the slot.
    pub(crate) fn end(&self) {
        self.ended.store(true, Ordering::SeqCst);
        self.notify.notify_waiters();
    }

    /// True once [`Self::end`] ran, within `bound`.
    pub(crate) async fn ended_within(&self, bound: Duration) -> bool {
        let ended = async {
            loop {
                let next = self.notify.notified();
                if self.ended.load(Ordering::SeqCst) {
                    return;
                }
                next.await;
            }
        };
        // timeout: HANDOVER_BOUND, above.
        tokio::time::timeout(bound, ended).await.is_ok()
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    #[tokio::test]
    async fn an_end_wakes_the_wait_and_none_times_out() {
        let h = std::sync::Arc::new(Handover::default());
        assert!(!h.on());
        h.begin();
        assert!(h.on());
        assert!(!h.ended_within(Duration::from_millis(20)).await);
        let ender = h.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(10)).await;
            ender.end();
        });
        assert!(h.ended_within(Duration::from_secs(5)).await);
        assert!(h.ended_within(Duration::from_millis(1)).await);
    }
}
