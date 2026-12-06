//! Part of `Hub`; see `hub/mod.rs`. Small entry points the crate's other modules, its tests
//! and debug builds reach hub internals through, kept out of `mod.rs`.

use serde_json::Value;

/// Whether a prompt block is acpmux's lead mark of who wrote it (`prompt_attribution.rs`).
pub fn prompt_attribution_lead(block: &Value) -> bool {
    super::prompt_attribution::is_lead(block)
}
/// Adds acpmux's marks of who wrote a prompt to `params` (`prompt_attribution.rs`), for tests
/// of the readers that pick its blocks.
#[cfg(any(test, feature = "test-support"))]
pub fn prompt_attribution_mark(
    params: &mut Value,
    sender: Option<&str>,
    provenance: Option<&Value>,
) {
    super::prompt_attribution::mark(params, sender, provenance);
}

/// Debug builds only: the next `n` reads of whether a copy of `peer` is ahead fail, as a timed
/// out or dead store would (`peer_snapshot/restore.rs`).
#[cfg(debug_assertions)]
#[doc(hidden)]
pub fn peer_snapshot_reads_fail(peer: &str, n: u32) {
    super::peer_snapshot::reads_fail(peer, n);
}

/// Debug builds only: each copy keeps at most `n` records from its next change on (0: the
/// bound as built), as a turn past the bound would leave it (`peer_snapshot.rs` `bound`).
#[cfg(debug_assertions)]
#[doc(hidden)]
pub fn peer_snapshot_bound(n: usize) {
    super::peer_snapshot::BOUND_EVENTS.store(n, std::sync::atomic::Ordering::SeqCst);
}
