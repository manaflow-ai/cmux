//! Wire version 6 ([`wire::SUSPEND_VERSION`], RFD 0202): the guest a holder
//! runs in is a lane microVM, and its provider snapshots and restores it.
//!
//! Before the snapshot the daemon sends [`Kind::SuspendNotice`]; the holder
//! answers with the same nonce once it read every frame before it, so the
//! snapshot holds no half-handled request. After the restore the daemon sends
//! [`Kind::Resumed`] with how long the guest was paused and how far the wall
//! clock jumped; the holder rereads what it caches against the wall clock.
//! A holder older than version 6 never gets either: it sees a long pause,
//! which it already survives (its orphan wait counts both clocks).

use std::io;

use crate::wire::{self, In, Kind, Out};

/// Why the provider snapshots the guest (`LaneVmSuspendReason` in
/// `cmux-tui-machine-protocol`, the provider's `lane_vm_suspend`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum SuspendReason {
    /// The lane went idle; it wakes on open.
    Idle = 0,
    /// The snapshot ships to another host and resumes there.
    Move = 1,
    /// The host drains.
    Drain = 2,
}

impl SuspendReason {
    pub fn from_u8(value: u8) -> Option<Self> {
        Some(match value {
            0 => Self::Idle,
            1 => Self::Move,
            2 => Self::Drain,
            _ => return None,
        })
    }
}

/// d->h [`Kind::SuspendNotice`]: the guest is snapshotted within `deadline_ms`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SuspendNotice {
    /// The holder's answer carries it back, so a late answer to an earlier
    /// notice never releases a later one.
    pub nonce: u64,
    pub reason: SuspendReason,
    /// How long the daemon waits for the answer before it lets the
    /// snapshot go anyway.
    pub deadline_ms: u32,
}

impl SuspendNotice {
    pub fn encode(&self) -> Vec<u8> {
        Out::with_capacity(13).u64(self.nonce).u8(self.reason as u8).u32(self.deadline_ms).0
    }

    /// An unknown reason reads as [`SuspendReason::Idle`]: a newer daemon's
    /// reason still asks for the same quiesce.
    pub fn decode(payload: &[u8]) -> io::Result<Self> {
        let mut input = In(payload);
        let nonce = input.u64()?;
        let reason = SuspendReason::from_u8(input.u8()?).unwrap_or(SuspendReason::Idle);
        let deadline_ms = input.u32()?;
        Ok(Self { nonce, reason, deadline_ms })
    }
}

/// h->d [`Kind::SuspendNotice`]: the nonce of the notice the holder took.
pub fn encode_quiesced(nonce: u64) -> Vec<u8> {
    Out::with_capacity(8).u64(nonce).0
}

pub fn decode_quiesced(payload: &[u8]) -> io::Result<u64> {
    In(payload).u64()
}

/// d->h [`Kind::Resumed`]: the guest runs again.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Resumed {
    /// How long the guest was paused, by the provider's clock.
    pub paused_ms: u64,
    /// How far the guest's wall clock moved past its monotonic clock
    /// (negative: it went back, a restore on a host whose clock is behind).
    pub wall_jump_ms: i64,
    /// The `state_digest` the provider restored: names the snapshot exactly.
    pub state_digest: Vec<u8>,
}

impl Resumed {
    pub fn encode(&self) -> Vec<u8> {
        Out::with_capacity(20usize.saturating_add(self.state_digest.len()))
            .u64(self.paused_ms)
            .u64(self.wall_jump_ms as u64)
            .string(&self.state_digest)
            .0
    }

    pub fn decode(payload: &[u8]) -> io::Result<Self> {
        let mut input = In(payload);
        let paused_ms = input.u64()?;
        let wall_jump_ms = input.u64()? as i64;
        let state_digest = input.string()?.to_vec();
        Ok(Self { paused_ms, wall_jump_ms, state_digest })
    }
}

/// Whether a link of `version` carries these frames.
pub fn carries(version: u16) -> bool {
    version >= wire::SUSPEND_VERSION
}

/// The frame kinds of this module, for a test or a table.
pub const KINDS: [Kind; 2] = [Kind::SuspendNotice, Kind::Resumed];

#[cfg(test)]
#[path = "suspend_tests.rs"]
mod tests;
