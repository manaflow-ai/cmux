//! Split-brain ownership-epoch fencing and `afterHash` delta sync for live Home migrations.

use super::{Hub, Session};
use crate::rpc::RpcError;
use crate::store::EventRecord;
use anyhow::Result;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::fmt::{self, Write as _};
use std::sync::atomic::{AtomicU64, Ordering};

/// SHA-256 chain digest of an empty session log (`seq == 0`).
pub const GENESIS_HASH: &str = "0000000000000000000000000000000000000000000000000000000000000000";

/// Structured error returned when an operation carries a stale `ownership_epoch`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StaleEpochError {
    pub current_epoch: u64,
    pub incoming_epoch: u64,
}

impl StaleEpochError {
    pub fn into_rpc_error(self) -> RpcError {
        RpcError::new(-32000, self.to_string()).with_data(json!({
            "reason": "stale_ownership_epoch",
            "currentEpoch": self.current_epoch,
            "incomingEpoch": self.incoming_epoch,
        }))
    }
}

impl fmt::Display for StaleEpochError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "stale_ownership_epoch: incoming epoch {} < current epoch {}",
            self.incoming_epoch, self.current_epoch
        )
    }
}

impl std::error::Error for StaleEpochError {}

/// Monotonic atomic ownership-epoch fence preventing split-brain zombie writes or heartbeats.
#[derive(Debug, Default)]
pub struct OwnershipEpochFence {
    epoch: AtomicU64,
}

impl OwnershipEpochFence {
    pub fn new(initial: u64) -> Self {
        Self { epoch: AtomicU64::new(initial) }
    }

    pub fn current(&self) -> u64 {
        self.epoch.load(Ordering::Acquire)
    }

    /// Fails closed when `incoming_epoch < current_epoch`; returns `Ok(current_epoch)` otherwise.
    pub fn validate_epoch(&self, incoming_epoch: u64) -> Result<u64, StaleEpochError> {
        let current = self.epoch.load(Ordering::Acquire);
        if incoming_epoch < current {
            return Err(StaleEpochError { current_epoch: current, incoming_epoch });
        }
        Ok(current)
    }

    /// Monotonically advances the fence to `new_epoch` (idempotent when `new_epoch == current`).
    pub fn advance_epoch(&self, new_epoch: u64) -> Result<u64, StaleEpochError> {
        match self.epoch.fetch_update(Ordering::AcqRel, Ordering::Acquire, |current| {
            (new_epoch >= current).then_some(new_epoch)
        }) {
            Ok(_) => Ok(new_epoch),
            Err(current) => {
                Err(StaleEpochError { current_epoch: current, incoming_epoch: new_epoch })
            }
        }
    }

    /// Increments the epoch by `1`, returning `None` at `u64::MAX` (never wraps to `0`).
    pub fn bump_epoch(&self) -> Option<u64> {
        self.epoch
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |cur| cur.checked_add(1))
            .ok()
            .and_then(|prev| prev.checked_add(1))
    }
}

/// Client or peer delta-sync cursor carrying the last synced sequence number and chain digest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeltaSyncCursor {
    pub after_seq: u64,
    pub after_hash: String,
}

/// Fail-closed reason a delta sync cannot splice onto the caller's cursor.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DeltaResetReason {
    HashMismatch,
    Pruned,
}

impl DeltaResetReason {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::HashMismatch => "hash_mismatch",
            Self::Pruned => "pruned",
        }
    }
}

/// Outcome of verifying a [`DeltaSyncCursor`] against a session's ordered event log.
#[derive(Debug, Clone)]
pub enum DeltaResult {
    InSync { head_seq: u64, head_hash: String },
    Delta { from_seq: u64, events: Vec<EventRecord>, head_seq: u64, head_hash: String },
    ResetRequired { reason: DeltaResetReason, head_seq: u64, head_hash: String },
}

fn chain_step(prev: &[u8; 32], event: &EventRecord) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(prev);
    hasher.update(event.seq.to_be_bytes());
    for bytes in [event.dir.as_bytes(), event.kind.as_bytes()] {
        hasher.update(u64::try_from(bytes.len()).unwrap_or(u64::MAX).to_be_bytes());
        hasher.update(bytes);
    }
    if let Ok(payload) = serde_json::to_vec(&event.msg) {
        hasher.update(u64::try_from(payload.len()).unwrap_or(u64::MAX).to_be_bytes());
        hasher.update(&payload);
    }
    hasher.finalize().into()
}

fn encode_hex(digest: &[u8; 32]) -> String {
    let mut out = String::with_capacity(64);
    for byte in digest {
        let _ = write!(out, "{byte:02x}");
    }
    out
}

/// Computes the deterministic SHA-256 chain digest over an ordered slice of events.
pub fn chain_hash_of(events: &[EventRecord]) -> String {
    if events.is_empty() {
        return GENESIS_HASH.to_owned();
    }
    let digest = events.iter().fold([0u8; 32], |acc, ev| chain_step(&acc, ev));
    encode_hex(&digest)
}

/// Computes the delta between `events` (in ascending `seq` order) and `cursor`.
pub fn compute_delta(events: &[EventRecord], cursor: &DeltaSyncCursor) -> DeltaResult {
    let reset =
        |reason, head_seq, head_hash| DeltaResult::ResetRequired { reason, head_seq, head_hash };
    let Some(first) = events.first() else {
        let head_hash = GENESIS_HASH.to_owned();
        return if cursor.after_seq > 0 {
            reset(DeltaResetReason::Pruned, 0, head_hash)
        } else if cursor.after_hash.eq_ignore_ascii_case(GENESIS_HASH) {
            DeltaResult::InSync { head_seq: 0, head_hash }
        } else {
            reset(DeltaResetReason::HashMismatch, 0, head_hash)
        };
    };

    let head_seq = events.last().map_or(first.seq, |e| e.seq);
    let mut digest = [0u8; 32];
    let mut matched: Option<(usize, String)> = None;
    for (idx, event) in events.iter().enumerate() {
        digest = chain_step(&digest, event);
        if event.seq == cursor.after_seq {
            matched = Some((idx, encode_hex(&digest)));
        }
    }
    let head_hash = encode_hex(&digest);

    // Prefix events before `first.seq` were pruned; fail closed instead of splicing unanchored logs.
    if first.seq > 1 || cursor.after_seq > head_seq {
        return reset(DeltaResetReason::Pruned, head_seq, head_hash);
    }
    if cursor.after_seq == 0 {
        return if cursor.after_hash.eq_ignore_ascii_case(GENESIS_HASH) {
            DeltaResult::Delta { from_seq: first.seq, events: events.to_vec(), head_seq, head_hash }
        } else {
            reset(DeltaResetReason::HashMismatch, head_seq, head_hash)
        };
    }
    let Some((matched_idx, matched_hash)) = matched else {
        return reset(DeltaResetReason::Pruned, head_seq, head_hash);
    };
    if !matched_hash.eq_ignore_ascii_case(&cursor.after_hash) {
        return reset(DeltaResetReason::HashMismatch, head_seq, head_hash);
    }
    if cursor.after_seq == head_seq {
        return DeltaResult::InSync { head_seq, head_hash };
    }
    let tail: Vec<EventRecord> =
        events.iter().skip(matched_idx.saturating_add(1)).cloned().collect();
    let from_seq = tail.first().map_or(head_seq, |e| e.seq);
    DeltaResult::Delta { from_seq, events: tail, head_seq, head_hash }
}

impl Hub {
    /// Current monotonic daemon ownership epoch (`0` by default).
    pub fn ownership_epoch(&self) -> u64 {
        self.migration_fence.current()
    }

    /// Validates an incoming operation's ownership epoch, failing closed when stale.
    pub fn validate_ownership_epoch(&self, incoming_epoch: u64) -> Result<u64, StaleEpochError> {
        self.migration_fence.validate_epoch(incoming_epoch)
    }

    /// Advances the daemon's monotonic ownership epoch (e.g., on live Home migration).
    pub fn advance_ownership_epoch(&self, new_epoch: u64) -> Result<u64, StaleEpochError> {
        self.migration_fence.advance_epoch(new_epoch)
    }

    /// Appends an event only if `incoming_epoch >= self.ownership_epoch()`, failing closed with
    /// [`StaleEpochError`] for stale split-brain zombie writers.
    pub fn append_fenced(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
        incoming_epoch: u64,
    ) -> Result<EventRecord, StaleEpochError> {
        self.migration_fence.validate_epoch(incoming_epoch)?;
        Ok(self.append(session, dir, kind, msg))
    }

    /// Computes an `afterHash` delta sync against session `id`'s stored event log.
    pub fn delta_events(&self, id: &str, cursor: &DeltaSyncCursor) -> Result<DeltaResult> {
        let records = self.events(id, 0, usize::MAX)?;
        Ok(compute_delta(&records, cursor))
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "migration_fence_tests.rs"]
mod tests;
