//! Part of `peer_snapshot.rs`: copies a bound took before they were written, told in one log
//! line a minute rather than one each.

use super::Key;
use std::collections::BTreeMap;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

/// The least time between two lines telling of copies a bound took before they were written.
/// One line per copy came to 2,300 of a daemon's last 3,000 lines, 500 to 800 a minute across 5
/// peers, and buried every other line of its log (Leo's Mac, 2026-11-30).
pub(super) const BOUND_WARN_EVERY: Duration = Duration::from_secs(60);

/// Copies a bound took before they were written (`Store::trim_kept`, `Store::trim_memory`):
/// the first is told at once, the rest in one line per [`BOUND_WARN_EVERY`] with their count and
/// peers; every one is counted in the `peerNotices.snapshotBoundEvictions` gauge.
#[derive(Default)]
pub(super) struct BoundWarns {
    pub(super) last: Option<Instant>,
    /// Since the last line: by bound (`kept`, `memory`), then by peer, how many went.
    pub(super) held: BTreeMap<(&'static str, String), u64>,
}

impl BoundWarns {
    pub(super) fn note(&mut self, bound: &'static str, key: &Key) {
        crate::gauges::peer_notices().snapshot_bound_evictions.fetch_add(1, Ordering::Relaxed);
        let now = Instant::now();
        if self.last.is_some_and(|at| now.duration_since(at) < BOUND_WARN_EVERY) {
            *self.held.entry((bound, key.0.clone())).or_default() += 1;
            return;
        }
        let held = std::mem::take(&mut self.held);
        let before: u64 = held.values().sum();
        self.last = Some(now);
        if before == 0 {
            tracing::warn!(peer = %key.0, session = %key.1, bound, "peer snapshot: unwritten copies past their bound; this one goes (more are told once a minute)");
            return;
        }
        let peers =
            held.iter().map(|((b, p), n)| format!("{p} {n} ({b})")).collect::<Vec<_>>().join(", ");
        tracing::warn!(peer = %key.0, session = %key.1, bound, before, "peer snapshot: unwritten copies past their bound; this one goes, and {before} more in the last minute: {peers}");
    }
}
