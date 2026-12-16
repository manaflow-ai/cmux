//! The chat render seed: each visible chat's last rendered transcript window (its rows as data, their
//! kept heights, the scroll anchor and the composer draft), saved at quit by the chat page and served
//! back to it at launch, so the real page draws live from the first frame instead of a picture that
//! is unloaded and reloaded (Leo, 2026-12-09: "is there a way to carry that over + have it be mildly
//! interactable even as stuff comes in?"). The page and the Swift store move the bytes; whether a
//! seed may draw at this launch is decided here, from its header alone, before the page loads.
use serde::{Deserialize, Serialize};

/// The seed's format. Any other value is refused, never migrated: the page then falls back to its
/// saved picture copy, which is what a launch drew before seeds existed.
pub const SEED_FORMAT: u32 = 1;
/// The largest seed served: the page's own cap (SAVED_BYTES, snapshotCache.ts) with room for the
/// header. A larger one is a writer bug, and serving it would slow the very first frame it serves.
pub const MAX_SEED_BYTES: u64 = 1_100_000;

/// What the store keeps beside each seed's bytes, written by the page at save.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct SeedHeader {
    pub format: u32,
    /// The chat the rows belong to.
    pub session_id: String,
    /// The pane protocol the rows were shaped by (`AcpmuxSnapshot.protocolVersion`): a build that
    /// draws rows of another shape must not be handed these. A build change alone is fine, and is
    /// the very case seeds exist for (the launch after an update).
    pub protocol_version: u32,
    pub rows: u32,
    pub bytes: u64,
    /// The row the view was anchored to, which must be among the rows.
    pub anchor_row_id: String,
    pub anchor_in_rows: bool,
    pub saved_at_ms: u64,
}

/// Why a seed does not draw.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SeedRefusal {
    Format,
    OtherSession,
    Protocol,
    Empty,
    TooLarge,
    /// An anchor named but not among the rows: drawing would open the chat at a recomputed place,
    /// a scroll jump on the first frame.
    AnchorMissing,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "use", content = "why", rename_all = "snake_case")]
pub enum SeedUse {
    Draw,
    Refuse(SeedRefusal),
}

/// Whether `header`'s seed draws in a page showing `session_id` under `protocol_version`.
pub fn seed_use(header: &SeedHeader, session_id: &str, protocol_version: u32) -> SeedUse {
    use SeedRefusal::*;
    let refuse = |why| SeedUse::Refuse(why);
    if header.format != SEED_FORMAT {
        return refuse(Format);
    }
    if header.session_id.is_empty() || header.session_id != session_id {
        return refuse(OtherSession);
    }
    if header.protocol_version != protocol_version {
        return refuse(Protocol);
    }
    if header.rows == 0 {
        return refuse(Empty);
    }
    if header.bytes > MAX_SEED_BYTES {
        return refuse(TooLarge);
    }
    if !header.anchor_row_id.is_empty() && !header.anchor_in_rows {
        return refuse(AnchorMissing);
    }
    SeedUse::Draw
}

#[cfg(test)]
#[path = "seed_tests.rs"]
mod tests;
