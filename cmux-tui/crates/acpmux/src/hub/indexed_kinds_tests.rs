//! The hub's log-load kinds are all in the store's copies (`store/kind_index.rs`); here, not in the
//! store's tests, so base tests name nothing of the hub (RFD 0280).

use super::Hub;

/// The kinds the log load reads are all copied.
#[test]
fn the_log_loads_kinds_are_indexed() {
    let hub = Hub::QUEUE_KINDS.iter().chain(Hub::INBOX_KINDS);
    for kind in hub.chain(Hub::TRANSFER_KINDS).chain(&[
        "turn_started",
        "turn_result",
        "forked",
        "_acpmux/message",
    ]) {
        assert!(crate::store::INDEXED_KINDS.contains(kind), "{kind}");
    }
}

// Base modules' tests that need a hub live here for the same reason (RFD 0280).
#[path = "abi_hello_tests.rs"]
mod abi_hello_tests;
#[path = "base_seam_tests.rs"]
mod base_seam_tests;
