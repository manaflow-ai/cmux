//! The receive window of one resumable tunnel stream (`crate::tunnel_resume`).
//!
//! Both ends count bytes. A sender may have at most [`STREAM_WINDOW`] bytes beyond what the
//! receiver last said it consumed; the receiver says so in a [`FrameFlags::WINDOW`] frame once
//! it consumed [`GRANT_STEP`] more. The counts are cumulative, so a grant that a carrier change
//! replays twice changes nothing. A peer that sends past its window broke the contract: its
//! stream is reset.
//!
//! The window is the only bound on what a resumable tunnel stream holds on the receiving side:
//! its bytes never take the session's shared receive budget, so a reader that stops (a browser
//! tab that stops reading a forwarded event stream) stalls only its own stream and never resets
//! or holds a terminal, a control stream or a chat. The bytes the window admitted wait in one
//! buffer per stream ([`StreamWindow::arrive`]), not as one queued chunk per frame, so a peer
//! that sends many small frames holds no more than the window's bytes either.
//!
//! [`FrameFlags::WINDOW`]: cmux_remote_protocol::FrameFlags::WINDOW

use std::sync::{Mutex, MutexGuard, PoisonError};

use bytes::{Bytes, BytesMut};
use tokio::sync::Notify;
use tokio::sync::futures::Notified;

use crate::tunnel_resume::{GRANT_STEP, STREAM_WINDOW};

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

/// Bytes the window admitted that the stream's reader has not taken yet.
#[derive(Default)]
struct Arrived {
    bytes: BytesMut,
    /// A notice for these bytes waits in the reader's queue (or is being read).
    noticed: bool,
}

#[derive(Default)]
pub(crate) struct StreamWindow {
    counts: Mutex<Counts>,
    credit: Notify,
    arrived: Mutex<Arrived>,
}

impl StreamWindow {
    fn counts(&self) -> MutexGuard<'_, Counts> {
        self.counts.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn arrived(&self) -> MutexGuard<'_, Arrived> {
        self.arrived.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Keeps the bytes of a data frame that [`Self::admit`] took. `true` when the reader needs a
    /// notice for them: none waits for it yet. At most the window's bytes wait here.
    pub(crate) fn arrive(&self, payload: &[u8]) -> bool {
        let mut arrived = self.arrived();
        arrived.bytes.extend_from_slice(payload);
        !std::mem::replace(&mut arrived.noticed, true)
    }

    /// Every byte that arrived since the last take, in order; the reader took its notice.
    pub(crate) fn take_arrived(&self) -> Bytes {
        let mut arrived = self.arrived();
        arrived.noticed = false;
        std::mem::take(&mut arrived.bytes).freeze()
    }

    /// The stream failed: what it held is dropped with it.
    pub(crate) fn discard_arrived(&self) {
        let mut arrived = self.arrived();
        arrived.bytes = BytesMut::new();
    }

    /// A future that completes on the next grant; create it before [`Self::try_send`] so a
    /// grant between the two is not missed.
    pub(crate) fn credit_changed(&self) -> Notified<'_> {
        self.credit.notified()
    }

    /// Takes `bytes` of the window for a frame this end sends; `false` while they do not fit.
    pub(crate) fn try_send(&self, bytes: u64) -> bool {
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
        let mut counts = self.counts();
        counts.received = counts.received.saturating_add(bytes);
        counts.received <= counts.granted.saturating_add(STREAM_WINDOW)
    }

    /// The stream's reader took `bytes`; the count to grant when a grant is due.
    pub(crate) fn consume(&self, bytes: u64) -> Option<u64> {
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
