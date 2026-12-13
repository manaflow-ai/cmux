//! Which segments sent again are loss, for ultra mode's Auto.
//!
//! TCP sends a segment again when its timer fires, and that is the one sign of loss the pacer
//! sees. A path that passes nothing for seconds (a tunnel, a lift, a relay restart) fires the
//! same timers and lost nothing a repair packet would have saved: counted as loss, each
//! outage held repair on for [`crate::ultra_auto`]'s whole hold, at a quarter more bytes on a
//! link that was only slow. Two rules tell them apart:
//!
//! - A resend waits for the peer's next data, however lately the peer was heard. Heard within
//!   [`OUTAGE`] of its last data, the link was up and the segment was lost; later, it was an
//!   outage. On a link that delivers the next data is milliseconds away. An outage's first
//!   timers fire a fraction of a second after the peer's last data (194, 366 and 370 ms in
//!   the bench), before any silence is long enough to notice: counted at once, they turned
//!   repair on at the start of every outage.
//! - When a silence that long ends, everything in flight is sent again over seconds (the
//!   stack's own recovery). Each connection's highest sequence emitted is marked then, and
//!   until the peer has acknowledged up to the mark the connection recovers: none of its
//!   resends is counted, data first sent meanwhile included. What the outage held is still
//!   in the carrier's queue then, so the timer of that data fires too (all 15 resends
//!   counted after an outage's end in the bench, on a carrier that drops nothing). Once the
//!   mark is acknowledged, resends are judged as ever.

use std::time::Duration;

use tokio::time::Instant;

use super::{Connection, after};

/// A silence this long was an outage (the driver's `RESUME_GAP`).
const OUTAGE: Duration = Duration::from_secs(2);

/// One timeout of the stack at least: how long after the last mark is acknowledged a resend
/// is still the recovery's (red: nothing reads it yet).
pub(super) const RECOVERY_TAIL: Duration = Duration::from_secs(1);
/// A mark this old no longer counts (red: nothing reads it yet).
pub(super) const MARK_LIFE: Duration = Duration::from_secs(10);
/// The whole excused window after the path came back (red: nothing reads it yet).
pub(super) const RECOVERY_CAP: Duration = Duration::from_secs(15);

/// Resends not yet handed to Auto.
#[derive(Debug, Default)]
pub(super) struct Resends {
    /// Resends since the last verdict, and when the first was made.
    pending: u64,
    since: Option<Instant>,
    /// When the peer was last heard, as of the last [`Resends::take`].
    heard: Option<Instant>,
}

impl Resends {
    pub(super) fn count(&mut self, now: Instant) {
        self.pending += 1;
        self.since.get_or_insert(now);
    }

    /// A silence of [`OUTAGE`] ended: what was sent again during it was not loss.
    pub(super) fn outage_ended(&mut self) {
        self.pending = 0;
        self.since = None;
    }

    /// The resends that were loss, given when the peer's last data arrived.
    pub(super) fn take(&mut self, heard: Option<Instant>) -> u64 {
        let before = std::mem::replace(&mut self.heard, heard);
        let Some(since) = self.since else { return 0 };
        if let Some(heard) = heard {
            if heard < since {
                return 0; // Not heard since the resend: wait for the peer.
            } else if before.is_some_and(|before| {
                before < since && heard.saturating_duration_since(before) >= OUTAGE
            }) {
                self.outage_ended();
                return 0;
            }
        }
        self.since = None;
        std::mem::take(&mut self.pending)
    }
}

impl Connection {
    /// A silence of [`OUTAGE`] ended: what is in flight is sent again, lost or not.
    pub(super) fn mark_recovery(&mut self) {
        self.recover_to = self.snd_emitted;
    }

    /// Whether the connection still recovers from an outage: the peer has not acknowledged
    /// everything that was in flight when the silence ended.
    pub(super) fn recovers(&mut self) -> bool {
        let Some(mark) = self.recover_to else { return false };
        if self.snd_una.is_some_and(|una| !after(mark, una)) {
            self.recover_to = None;
            return false;
        }
        true
    }
}
