//! The receive window of one resumable tunnel stream (`crate::tunnel_resume`).
//!
//! Both ends count each data frame's cost ([`frame_cost`]: its bytes, at least
//! [`FRAME_COST_FLOOR`](crate::tunnel_resume::FRAME_COST_FLOOR)), so a window bounds what a
//! reader holds as the receive budget counts it. A sender may have at most [`STREAM_WINDOW`]
//! beyond what the receiver last said it consumed; the receiver says so in a
//! [`FrameFlags::WINDOW`] frame once it consumed [`GRANT_STEP`] more. The counts are cumulative, so a grant that a carrier change
//! replays twice changes nothing. A peer that sends past its window broke the contract: its
//! stream is reset.
//!
//! [`FrameFlags::WINDOW`]: cmux_remote_protocol::FrameFlags::WINDOW

use std::sync::{Mutex, MutexGuard, PoisonError};

use tokio::sync::Notify;
use tokio::sync::futures::Notified;

use crate::tunnel_resume::{GRANT_STEP, STREAM_WINDOW, frame_cost};

#[derive(Default)]
struct Counts {
    /// Bytes this end sent on the stream.
    sent: u64,
    /// The peer's last consumed count.
    peer_consumed: u64,
    /// Bytes this end received on the stream.
    received: u64,
    /// Bytes the stream's reader took.
    consumed: u64,
    /// The consumed count this end last sent the peer.
    granted: u64,
}

#[derive(Default)]
pub(crate) struct StreamWindow {
    counts: Mutex<Counts>,
    credit: Notify,
}

impl StreamWindow {
    fn counts(&self) -> MutexGuard<'_, Counts> {
        self.counts.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// A future that completes on the next grant; create it before [`Self::try_send`] so a
    /// grant between the two is not missed.
    pub(crate) fn credit_changed(&self) -> Notified<'_> {
        self.credit.notified()
    }

    /// Takes the window for a frame of `bytes` this end sends; `false` while it does not fit.
    pub(crate) fn try_send(&self, bytes: u64) -> bool {
        let bytes = frame_cost(bytes);
        let mut counts = self.counts();
        let in_flight = counts.sent.saturating_sub(counts.peer_consumed);
        if in_flight.saturating_add(bytes) > STREAM_WINDOW {
            return false;
        }
        counts.sent = counts.sent.saturating_add(bytes);
        true
    }

    /// The peer's grant: it consumed `consumed` bytes. `false` when it claims more than this end
    /// sent, which only a broken peer does.
    pub(crate) fn peer_consumed(&self, consumed: u64) -> bool {
        let mut counts = self.counts();
        if consumed > counts.sent {
            return false;
        }
        if consumed > counts.peer_consumed {
            counts.peer_consumed = consumed;
            drop(counts);
            self.credit.notify_waiters();
        }
        true
    }

    /// A data frame of `bytes` arrived; `false` when it overran the window this end granted.
    pub(crate) fn admit(&self, bytes: u64) -> bool {
        let bytes = frame_cost(bytes);
        let mut counts = self.counts();
        counts.received = counts.received.saturating_add(bytes);
        counts.received <= counts.granted.saturating_add(STREAM_WINDOW)
    }

    /// The stream's reader took a frame of `bytes`; the count to grant when a grant is due.
    pub(crate) fn consume(&self, bytes: u64) -> Option<u64> {
        let bytes = frame_cost(bytes);
        let mut counts = self.counts();
        counts.consumed = counts.consumed.saturating_add(bytes);
        if counts.consumed.saturating_sub(counts.granted) < GRANT_STEP {
            return None;
        }
        counts.granted = counts.consumed;
        Some(counts.consumed)
    }

    /// Wakes a sender waiting for credit, so it sees the stream's failure.
    pub(crate) fn wake(&self) {
        self.credit.notify_waiters();
    }
}
