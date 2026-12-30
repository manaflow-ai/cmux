//! Which segments sent again are loss, for ultra mode's Auto.
//!
//! TCP sends a segment again when its timer fires, and that is the one sign of loss the pacer
//! sees. A path that passes nothing for seconds (a tunnel, a lift, a relay restart) fires the
//! same timers and lost nothing a repair packet would have saved: counted as loss, each
//! outage held repair on for [`crate::ultra_auto`]'s whole hold, at a quarter more bytes on a
//! link that was only slow. Three rules tell them apart:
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
//!   counted after an outage's end in the bench, on a carrier that drops nothing).
//! - The recovery is the tunnel's, not each connection's: they share the carrier's queue.
//!   While any connection recovers, and for one timeout after the last one has
//!   ([`RECOVERY_TAIL`] at least), no connection's resend is counted. Traced with the two
//!   rules above alone: a 17-byte segment of the input lane, whose connection had nothing in
//!   flight when the path came back, was sent again 0.7 s after two bulk connections' last
//!   recovery resends and turned repair on for 30 s; a bulk connection whose own mark was
//!   acknowledged sent 41 segments again in the same 100 ms as 33 recovery resends of another.
//!
//! One more rule, for a link that never went silent: a resend the peer acknowledges sooner
//! than one round trip of the path after it was not loss either ([`Connection::spurious_resends`]).
//! The timer fired while the first copy, or its acknowledgement, waited in a queue: the start
//! of an upload on a slow path, where one such resend held repair on for 30 s (2026-12-13).
//! It is counted when it is made, so a key lost for real is covered at once, and taken back
//! when the acknowledgement shows it was not ([`Resends::spurious`]).
//!
//! The window has three bounds, so real loss is seen again soon after an outage: a mark
//! older than [`MARK_LIFE`] no longer counts (a connection that died in the outage never
//! acknowledges it), the tail after the last acknowledged mark is one timeout, and the whole
//! window ends [`RECOVERY_CAP`] after the path came back whatever the marks say.

use std::time::Duration;

use tokio::time::Instant;

use super::{Connection, after};

/// A silence this long was an outage (the driver's `RESUME_GAP`).
const OUTAGE: Duration = Duration::from_secs(2);

/// The least the recovery lasts past the last acknowledged mark: about the stack's shortest
/// timeout after a backoff. Data sent up to one timeout before the last mark was acknowledged
/// waited behind the recovery in the carrier's queue, and its timer may still fire. A
/// connection with a round trip measured takes twice that when it is longer
/// ([`Connection::timeout`]).
pub(super) const RECOVERY_TAIL: Duration = Duration::from_secs(1);
/// A mark this old no longer counts: the recovery of a 3 s outage took 2.6 s in the bench,
/// and a connection that died in the outage never acknowledges its mark.
pub(super) const MARK_LIFE: Duration = Duration::from_secs(10);
/// The whole excused window, from the path coming back: past it resends count whatever the
/// marks and the round trip say.
pub(super) const RECOVERY_CAP: Duration = Duration::from_secs(15);

/// The tunnel's recovery from an outage ([`Resends::path_back`]).
#[derive(Debug, Clone, Copy)]
struct Recovery {
    /// When the path came back.
    back: Instant,
    /// Connections whose mark the peer has not acknowledged.
    open: u32,
    /// When the last mark was acknowledged (or the path came back with nothing in flight).
    done: Option<Instant>,
}

/// Resends not yet handed to Auto.
#[derive(Debug, Default)]
pub(super) struct Resends {
    /// Resends since the last verdict, and when the first was made.
    pending: u64,
    since: Option<Instant>,
    /// When the peer was last heard, as of the last [`Resends::take`].
    heard: Option<Instant>,
    recovery: Option<Recovery>,
    /// Resends already handed to Auto that turned out not to be loss ([`Resends::spurious`]).
    disproved: u64,
}

impl Resends {
    pub(super) fn count(&mut self, now: Instant) {
        self.pending = self.pending.saturating_add(1);
        self.since.get_or_insert(now);
    }

    /// `count` counted resends were not loss: the peer had the first copy
    /// ([`Connection::spurious_resends`]). Those Auto has not been told of yet are never told;
    /// the rest are taken back ([`Resends::take_spurious`]).
    pub(super) fn spurious(&mut self, count: u64) {
        let waiting = self.pending.min(count);
        self.pending = self.pending.saturating_sub(waiting);
        if self.pending == 0 {
            self.since = None;
        }
        self.disproved = self.disproved.saturating_add(count.saturating_sub(waiting));
    }

    /// Resends handed to Auto as loss that were not, since the last call.
    pub(super) fn take_spurious(&mut self) -> u64 {
        std::mem::take(&mut self.disproved)
    }

    /// A silence of [`OUTAGE`] ended: what was sent again during it was not loss.
    pub(super) fn outage_ended(&mut self) {
        self.pending = 0;
        self.since = None;
    }

    /// The path is back at `now` with `open` connections marked: the tunnel recovers.
    pub(super) fn path_back(&mut self, now: Instant, open: u32) {
        self.outage_ended();
        self.recovery = Some(Recovery { back: now, open, done: (open == 0).then_some(now) });
    }

    /// The peer acknowledged one connection's mark.
    pub(super) fn recovered(&mut self, now: Instant) {
        if let Some(recovery) = &mut self.recovery {
            recovery.open = recovery.open.saturating_sub(1);
            if recovery.open == 0 {
                recovery.done = Some(now);
            }
        }
    }

    /// Whether a segment sent again at `now` is the tunnel's recovery, for a connection
    /// whose timeout is `timeout`.
    pub(super) fn recovering(&mut self, now: Instant, timeout: Duration) -> bool {
        let Some(recovery) = self.recovery else { return false };
        let age = now.saturating_duration_since(recovery.back);
        let live = match recovery.done {
            Some(done) => now.saturating_duration_since(done) < timeout,
            None => age < MARK_LIFE,
        };
        if live && age < RECOVERY_CAP {
            return true;
        }
        self.recovery = None;
        false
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
    /// The path is back: what is in flight is sent again, lost or not. True when there is
    /// something in flight to mark.
    pub(super) fn mark_recovery(&mut self) -> bool {
        let una = self.snd_una;
        self.recover_to = self.snd_emitted.filter(|mark| una.is_none_or(|una| after(*mark, una)));
        self.recover_to.is_some()
    }

    /// Whether the peer has just acknowledged everything that was in flight when the path
    /// came back (true once per mark).
    pub(super) fn recovered(&mut self) -> bool {
        let acknowledged =
            self.recover_to.is_some_and(|mark| self.snd_una.is_some_and(|una| !after(mark, una)));
        if acknowledged {
            self.recover_to = None;
        }
        acknowledged
    }

    /// A segment ending at `end` was sent again at `now` and counted as loss.
    pub(super) fn note_resent(&mut self, end: u32, now: Instant) {
        self.resent_mark = Some(match self.resent_mark {
            Some((mark, since, count)) => {
                (if after(end, mark) { end } else { mark }, since, count.saturating_add(1))
            }
            None => (end, now, 1),
        });
    }

    /// The counted resends the peer's acknowledgement just showed were not loss, if any.
    ///
    /// The peer has acknowledged everything sent again since the first such resend, sooner
    /// than one round trip of the path after that first resend: no copy sent again can have
    /// got there and back, so the acknowledgement is for the first copies and nothing was
    /// lost. The path's round trip is the delay window's base, the shortest one measured; with
    /// none measured nothing is taken back.
    pub(super) fn spurious_resends(&mut self, now: Instant) -> Option<u64> {
        let (mark, since, count) = self.resent_mark?;
        if self.snd_una.is_none_or(|una| after(mark, una)) {
            return None;
        }
        self.resent_mark = None;
        let path = self.delay.base()?;
        (now.saturating_duration_since(since) < path).then_some(count)
    }

    /// About one timeout of the stack's: its timer runs on the smoothed round trip, of which
    /// the pacer has its own sample.
    pub(super) fn timeout(&self) -> Duration {
        self.srtt.map_or(RECOVERY_TAIL, |srtt| srtt.saturating_mul(2).max(RECOVERY_TAIL))
    }
}
