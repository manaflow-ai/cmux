//! The daemon's lines on their way to a phone's link: read off the daemon's socket as they
//! come and held here, up to a byte budget, while the link takes them at its own speed.
//!
//! The daemon ends a connection it cannot write to for 2 s (`STREAM_WRITE_TIMEOUT`). The lane
//! used to read the daemon's socket only as fast as the link took the lines: 256 lines of
//! queue, then the reader stopped, the socket filled, and a phone on a slow relay (a streaming
//! chat on the same link, 20 to 150 KB/s left for the list) had its `daemon` channel closed
//! under its Workspaces list on a link that was up, two or three times a minute, each one a
//! new bind and a list read again (cellular, 2026-12-09). The link's speed is not the
//! daemon's business: the lines wait here instead.
//!
//! Past the budget the reader waits as before, so a link that takes nothing at all still ends
//! with the daemon closing the connection instead of this process growing without bound.

use std::sync::Arc;

use tokio::sync::{OwnedSemaphorePermit, Semaphore, mpsc};

/// Bytes of daemon lines one lane holds for a slow link. The 256-line queue it adds to held
/// about this much of a terminal's output (lines of 8 to 16 KiB) and almost nothing of a
/// list's events (a few hundred bytes each): a burst of 256 events was enough to stop the
/// reader. Kept small on purpose: what waits here reaches the phone late, and the daemon's own
/// backpressure (it coalesces a terminal's output for a slow reader) starts only past it.
pub(crate) const LANE_BUFFER_BYTES: usize = 2 * 1024 * 1024;

const UNIT: usize = 1024;

/// A line and the room it holds in its lane's budget (freed when dropped).
pub(crate) struct Held {
    pub(crate) line: Vec<u8>,
    _room: OwnedSemaphorePermit,
}

pub(crate) struct Sender {
    tx: mpsc::UnboundedSender<Held>,
    room: Arc<Semaphore>,
    units: u32,
}

pub(crate) struct Receiver {
    rx: mpsc::UnboundedReceiver<Held>,
}

/// A queue of lines that takes `budget` bytes before its sender waits.
pub(crate) fn buffer(budget: usize) -> (Sender, Receiver) {
    let units = u32::try_from((budget / UNIT).max(1)).unwrap_or(u32::MAX);
    let (tx, rx) = mpsc::unbounded_channel();
    (Sender { tx, room: Arc::new(Semaphore::new(units as usize)), units }, Receiver { rx })
}

impl Sender {
    /// Queues `line`, waiting only while the budget is spent. `Err` once the receiver is gone.
    pub(crate) async fn send(&self, line: Vec<u8>) -> Result<(), ()> {
        // A line larger than the whole budget takes all of it, alone.
        let units = u32::try_from(line.len().div_ceil(UNIT).max(1)).unwrap_or(u32::MAX).min(self.units);
        let room = Arc::clone(&self.room).acquire_many_owned(units).await.map_err(|_| ())?;
        self.tx.send(Held { line, _room: room }).map_err(|_| ())
    }
}

impl Receiver {
    /// The next line; `None` once the sender is gone and every line was taken.
    pub(crate) async fn recv(&mut self) -> Option<Held> {
        self.rx.recv().await
    }
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::*;

    /// Far more lines than the old 256-line queue held are taken with nobody reading the other
    /// end: the daemon's socket is read while the link is slow.
    #[tokio::test]
    async fn lines_are_taken_while_the_link_takes_none() {
        let (tx, mut rx) = buffer(4 * 1024 * 1024);
        for index in 0..2000u32 {
            let sent =
                tokio::time::timeout(Duration::from_secs(5), tx.send(vec![b'x'; 1000 + index as usize % 7]));
            assert!(sent.await.expect("the sender waited under its budget").is_ok());
        }
        // In order, when the link takes them.
        for index in 0..2000u32 {
            assert_eq!(rx.recv().await.unwrap().line.len(), 1000 + index as usize % 7);
        }
    }

    /// Past the budget the sender waits, and goes on when a line is taken and let go.
    #[tokio::test]
    async fn the_sender_waits_past_its_budget_and_goes_on_when_a_line_leaves() {
        let (tx, mut rx) = buffer(8 * 1024);
        for _ in 0..8 {
            tx.send(vec![0; 1024]).await.unwrap();
        }
        let waiting = tokio::time::timeout(Duration::from_millis(100), tx.send(vec![0; 1024])).await;
        assert!(waiting.is_err(), "a ninth KiB went into an 8 KiB budget");
        drop(rx.recv().await.unwrap());
        tokio::time::timeout(Duration::from_secs(5), tx.send(vec![0; 1024])).await.unwrap().unwrap();
    }

    /// A line larger than the budget still goes through, alone.
    #[tokio::test]
    async fn a_line_past_the_budget_goes_through_alone() {
        let (tx, mut rx) = buffer(4 * 1024);
        tokio::time::timeout(Duration::from_secs(5), tx.send(vec![0; 64 * 1024])).await.unwrap().unwrap();
        assert_eq!(rx.recv().await.unwrap().line.len(), 64 * 1024);
    }

    /// The sender learns the receiver left; the receiver ends when the sender does.
    #[tokio::test]
    async fn each_end_learns_the_other_left() {
        let (tx, rx) = buffer(1024);
        drop(rx);
        assert!(tx.send(vec![1]).await.is_err());
        let (tx, mut rx) = buffer(1024);
        tx.send(vec![1]).await.unwrap();
        drop(tx);
        assert!(rx.recv().await.is_some());
        assert!(rx.recv().await.is_none());
    }

    /// A 50 MB burst into a 64 KiB budget, taken slowly: the lane never holds more than its
    /// budget, and the sender is the one that waits.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_huge_burst_never_holds_more_than_the_budget() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        const BUDGET: usize = 64 * 1024;
        const LINE: usize = 1024;
        const LINES: usize = 50 * 1024;
        let (tx, mut rx) = buffer(BUDGET);
        let held = Arc::new(AtomicUsize::new(0));
        let most = Arc::new(AtomicUsize::new(0));
        let (sent_held, sent_most) = (Arc::clone(&held), Arc::clone(&most));
        let producer = tokio::spawn(async move {
            for _ in 0..LINES {
                // Counted before it is sent, so the count is never under what the lane holds.
                let now = sent_held.fetch_add(LINE, Ordering::SeqCst) + LINE;
                sent_most.fetch_max(now, Ordering::SeqCst);
                tx.send(vec![0; LINE]).await.unwrap();
            }
        });
        let mut taken = 0usize;
        while let Some(line) = rx.recv().await {
            taken += line.line.len();
            if taken.is_multiple_of(256 * LINE) {
                tokio::task::yield_now().await;
            }
            // Its room is freed before it is counted as gone: the count can only read high.
            drop(line);
            held.fetch_sub(LINE, Ordering::SeqCst);
        }
        producer.await.unwrap();
        assert_eq!(taken, LINES * LINE);
        // The count covers the queue (at most the budget), the one line whose send is waiting
        // and the one line taken but not yet counted as gone.
        let most = most.load(Ordering::SeqCst);
        assert!(most <= BUDGET + 2 * LINE, "held {most} bytes of a {BUDGET} byte budget");
    }

    /// Lines of every size, some past the whole budget, through a budget that makes the sender
    /// wait again and again: each arrives once, in the order it was sent.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn lines_keep_their_order_while_the_sender_waits() {
        const LINES: u32 = 20_000;
        let size = |index: u32| -> usize {
            match index % 97 {
                0 => 40 * 1024,
                1..=9 => 3000 + index as usize % 2000,
                _ => 1 + index as usize % 700,
            }
        };
        let (tx, mut rx) = buffer(16 * 1024);
        let producer = tokio::spawn(async move {
            for index in 0..LINES {
                let mut line = vec![0u8; size(index).max(4)];
                if let Some(head) = line.get_mut(..4) {
                    head.copy_from_slice(&index.to_be_bytes());
                }
                tx.send(line).await.unwrap();
            }
        });
        let mut next = 0u32;
        while let Some(held) = rx.recv().await {
            let head: [u8; 4] = held.line.get(..4).and_then(|head| head.try_into().ok()).unwrap();
            assert_eq!(u32::from_be_bytes(head), next, "a line out of order, lost or repeated");
            assert_eq!(held.line.len(), size(next).max(4));
            next += 1;
        }
        producer.await.unwrap();
        assert_eq!(next, LINES);
    }

    /// A sender waiting for room ends when the receiver leaves (a phone that went away while
    /// its lane was full), and the lines it held are freed with it.
    #[tokio::test]
    async fn a_waiting_sender_ends_when_the_receiver_leaves() {
        let (tx, rx) = buffer(8 * 1024);
        for _ in 0..8 {
            tx.send(vec![0; 1024]).await.unwrap();
        }
        let room = Arc::clone(&tx.room);
        assert_eq!(room.available_permits(), 0);
        let waiting = tokio::spawn(async move { tx.send(vec![0; 1024]).await });
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(!waiting.is_finished(), "the ninth KiB did not wait");
        drop(rx);
        let sent =
            tokio::time::timeout(Duration::from_secs(5), waiting).await.expect("the sender kept waiting");
        assert!(sent.unwrap().is_err());
        // The queued lines went with the receiver: all the room is back, and only this test
        // still holds the budget.
        assert_eq!(room.available_permits(), 8);
        assert_eq!(Arc::strong_count(&room), 1);
    }

    /// 1,000 lanes filled and left, from either end: nothing of one outlives it.
    #[tokio::test]
    async fn a_thousand_lanes_leave_nothing_behind() {
        for round in 0..1000u32 {
            let (tx, mut rx) = buffer(16 * 1024);
            let room = Arc::downgrade(&tx.room);
            for _ in 0..16 {
                tx.send(vec![0; 1024]).await.unwrap();
            }
            if round % 2 == 0 {
                // The phone left first, with lines still held.
                drop(rx);
                assert!(tx.send(vec![0; 16]).await.is_err());
                drop(tx);
            } else {
                // The daemon closed first; the link takes a few lines, then the lane ends.
                drop(tx);
                for _ in 0..4 {
                    assert!(rx.recv().await.is_some());
                }
                drop(rx);
            }
            assert!(room.upgrade().is_none(), "round {round}: a lane's budget outlived it");
        }
    }

    /// A line is charged whole KiB, at least one: a lane of small events holds at most
    /// `budget / 1 KiB` of them, never more bytes than its budget.
    #[tokio::test]
    async fn small_lines_are_charged_a_kib_each() {
        let (tx, _rx) = buffer(4 * 1024);
        for _ in 0..4 {
            tx.send(vec![0; 10]).await.unwrap();
        }
        let fifth = tokio::time::timeout(Duration::from_millis(100), tx.send(vec![0; 10])).await;
        assert!(fifth.is_err(), "a fifth small line went into a 4 KiB budget");
    }
}
