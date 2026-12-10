//! Kept circuits on a fallback relay move back onto the first in their dial order.
//!
//! A dial tries the nearest placed relay first, then the platform's (`hub_carrier_circuit.rs`).
//! While the far machine's registration on the first is down (it dropped and is registering
//! again, 2026-12-10: datapacket-1's on the placed GCP relay), a kept circuit opens on the next,
//! the platform's Durable Object relay, and stays there as long as it lives: kept circuits are
//! never closed while they work. From cmux22, cmux23 and cmux33 to datapacket-1 that was about
//! 300 ms a round trip against 17 to 23 ms on the placed relay, for hours, until the circuits
//! happened to reopen (`acpmux machine echo`, 04:55 to 06:41Z). Now a kept circuit that fell
//! back is tried again on the dial order after [`REHOME_FIRST`]: a fresh circuit that lands on
//! the first relay takes its slot and the old one is retired (closed once its streams end, none
//! cut); one that falls back again is closed and the next try waits twice as long, up to
//! [`REHOME_MOST`].

use super::*;

/// How long a kept circuit rides a fallback relay before the first try at moving it back.
pub(crate) const REHOME_FIRST: Duration = Duration::from_secs(30);

/// The longest wait between two tries at moving a kept circuit back.
pub(crate) const REHOME_MOST: Duration = Duration::from_secs(15 * 60);

impl HubCarrier {
    /// One try at moving `slot`'s live kept circuit off its fallback relay. The slot is not
    /// held while the fresh circuit opens, so dials keep using the old one meanwhile. True when
    /// a fresh circuit on the first relay took its place.
    pub(super) async fn rehome(
        &self,
        daemon: &str,
        lane: CircuitLane,
        slot: &tokio::sync::Mutex<mux::Kept>,
    ) -> bool {
        let Some(old) = slot.lock().await.live.clone().filter(|mux| mux.rehome_due()) else {
            return false;
        };
        let fresh = match self.open_kept(daemon, lane, Path::Relay).await {
            Ok((mux, _, stages)) if stages.fell_back => {
                mux.close().await;
                None
            }
            Ok((mux, said, _)) => match tokio::time::timeout(self.timings.handshake, said).await {
                Ok(Ok(Ok(()))) => Some(mux),
                _ => {
                    mux.close().await;
                    None
                }
            },
            Err(_) => None,
        };
        let Some(fresh) = fresh else {
            old.rehome_later(REHOME_MOST);
            return false;
        };
        let mut kept = slot.lock().await;
        // Another dial replaced or lost the old circuit meanwhile: leave the slot as it is.
        if !kept.live.as_ref().is_some_and(|live| Arc::ptr_eq(live, &old)) {
            fresh.close().await;
            return false;
        }
        if kept.held {
            fresh.hold();
        }
        self.stats.kept_circuits.fetch_add(1, Ordering::Relaxed);
        kept.live = Some(fresh);
        kept.path = Some(Path::Relay);
        kept.reopen_at = None;
        drop(kept);
        old.retire();
        tracing::info!(
            daemon,
            "hub carrier: moved a kept circuit off a fallback relay onto the first in its dial order"
        );
        true
    }
}
