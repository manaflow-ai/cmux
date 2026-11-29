//! What [`super::move_over_relay`] runs and measures.

/// How [`move_over_relay`] moves the chat.
#[derive(Clone, Copy, PartialEq)]
pub enum Way {
    /// Whole, its control as op `move` to B's hook.
    Whole,
    /// Pre-copied, its control as op `move` to B's hook.
    PreCopiedHub,
    /// Pre-copied, its control from A's `_acpmux/transfer_hub` over B's parked stage circuit.
    PreCopiedCircuit,
}

/// What one move over the relay measured, from its freeze (the begin) to its commit.
#[derive(Debug)]
pub struct MoveRun {
    pub via: String,
    pub dial_ms: Option<u64>,
    pub bundle: u64,
    pub pages: u64,
    /// The pages read from the source inside the freeze: one round trip each.
    pub page_reads: u64,
    /// The pages the `move` body carried (`hub/transfer_inline.rs`): no round trip.
    pub inline_pages: u64,
    pub page_bytes: u64,
    pub pages_ms: u64,
    pub freeze_ms: u128,
    pub carried_in_freeze: u64,
    pub staged_carried: u64,
    pub staging_ms: u128,
}
