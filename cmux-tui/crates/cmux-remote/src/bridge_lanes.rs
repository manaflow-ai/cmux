//! The client bridge's uploads: one sender per lane, so a line never waits behind another lane.
//!
//! The bridge reads one local socket in order. It used to send each line before it read the next,
//! so a control request (`create-terminal`) waited for a bulk or interactive send to finish, and a
//! bulk send waits for its lane's delivery window. Now the reader gives each line a message id and
//! queues its packets on the line's lane; one task per lane sends them in order. Lines of one lane
//! keep their order. Across lanes the session never promised one (each lane has its own window
//! and replay, and a reconnect replays lanes in priority order), and a client waits for the reply
//! a later request needs (the handshake before an attach, each paste-image chunk before its
//! commit). The daemon's side sends the same way (`services.rs`, `pump_mux_server_with_budget`).
//!
//! [`LineSender`] queues; [`LaneSends`] is the half that must run for the queued lines to leave.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use bytes::Bytes;
use cmux_remote_protocol::Lane;
use tokio::sync::{OwnedSemaphorePermit, Semaphore, mpsc, oneshot};

use super::BridgeError;
use crate::service::ServiceStream;

/// Messages the reader queues on one lane ahead of its sends (the daemon's bound,
/// `MAX_BUFFERED_MUX_MESSAGES_PER_LANE`). Only a full queue makes the reader wait.
const QUEUED_PER_LANE: usize = 4096;
/// Encoded bytes one lane holds ahead of its sends: two of the largest lines. A line larger than
/// that takes the whole budget, so it still goes alone. Only a lane past it makes the reader wait.
const BYTES_PER_LANE: usize = 2 * crate::mux_codec::MAX_MUX_UPLOAD_LINE_BYTES;
/// What a short line costs, so many tiny lines still count (the daemon's
/// `MIN_BUFFERED_MUX_MESSAGE_BYTES`).
const MIN_CHARGE: usize = 1024;
const _: () = assert!(BYTES_PER_LANE <= u32::MAX as usize);
/// A send that waits longer than this is logged with its lane, once when it passes the mark and
/// once when it ends, so a stall says which lane held it.
const SLOW_SEND: Duration = Duration::from_secs(2);

enum Queued {
    /// The packets of one line, or one interactive input packet, and their share of the lane's
    /// byte budget (given back once they are sent).
    Packets(Vec<Bytes>, OwnedSemaphorePermit),
    /// Every packet queued before this one has been sent.
    Flushed(oneshot::Sender<()>),
}

/// Queues the client's lines on their lanes, one message id each, from the bridge's reader and
/// from a forward that falls back to the daemon.
pub(super) struct LineSender {
    next: AtomicU64,
    interactive: LaneQueue,
    control: LaneQueue,
    bulk: LaneQueue,
}

struct LaneQueue {
    queue: mpsc::Sender<Queued>,
    bytes: Arc<Semaphore>,
}

impl LaneQueue {
    fn new() -> (Self, mpsc::Receiver<Queued>) {
        let (queue, receiver) = mpsc::channel(QUEUED_PER_LANE);
        (Self { queue, bytes: Arc::new(Semaphore::new(BYTES_PER_LANE)) }, receiver)
    }
}

/// The sending half of a [`LineSender`]: nothing queued leaves until [`LaneSends::run`] runs.
#[must_use = "queued lines leave only while the lane sends run"]
pub(super) struct LaneSends {
    remote: Arc<ServiceStream>,
    interactive: mpsc::Receiver<Queued>,
    control: mpsc::Receiver<Queued>,
    bulk: mpsc::Receiver<Queued>,
}

impl LineSender {
    pub(super) fn new(remote: Arc<ServiceStream>) -> (Arc<Self>, LaneSends) {
        let (interactive, interactive_queue) = LaneQueue::new();
        let (control, control_queue) = LaneQueue::new();
        let (bulk, bulk_queue) = LaneQueue::new();
        let sender = Arc::new(Self { next: AtomicU64::new(1), interactive, control, bulk });
        let sends = LaneSends {
            remote,
            interactive: interactive_queue,
            control: control_queue,
            bulk: bulk_queue,
        };
        (sender, sends)
    }

    /// Queues one `cmux.protocol/2` line on its lane.
    pub(super) async fn send(&self, line: &[u8]) -> Result<(), BridgeError> {
        let (sanitized, lane) = crate::mux_lanes::prepare_client_line(line);
        let message = self
            .next
            .fetch_update(Ordering::Relaxed, Ordering::Relaxed, |next| next.checked_add(1))
            .map_err(|_| BridgeError::MuxMessageIdsExhausted)?;
        let packets = crate::mux_codec::encode_line(message, &sanitized)?;
        self.queue_packets(lane, packets).await
    }

    /// Queues one `mux-input-v1` packet on the interactive lane, in order with its lines.
    pub(super) async fn send_input(&self, input: Bytes) -> Result<(), BridgeError> {
        self.queue_packets(Lane::Interactive, vec![input]).await
    }

    /// Returns once every line queued before the call has been sent.
    pub(super) async fn flush(&self) -> Result<(), BridgeError> {
        let mut flushed = Vec::with_capacity(3);
        for lane in [Lane::Interactive, Lane::Control, Lane::Bulk] {
            let (sender, receiver) = oneshot::channel();
            self.queue(lane, Queued::Flushed(sender)).await?;
            flushed.push((lane, receiver));
        }
        for (lane, receiver) in flushed {
            receiver.await.map_err(|_| BridgeError::LaneStopped(lane))?;
        }
        Ok(())
    }

    async fn queue_packets(&self, lane: Lane, packets: Vec<Bytes>) -> Result<(), BridgeError> {
        let encoded =
            packets.iter().fold(0_usize, |total, packet| total.saturating_add(packet.len()));
        let charge = encoded.clamp(MIN_CHARGE, BYTES_PER_LANE);
        let charge = u32::try_from(charge).map_err(|_| BridgeError::MuxLineTooLarge(encoded))?;
        let held = self
            .lane(lane)?
            .bytes
            .clone()
            .acquire_many_owned(charge)
            .await
            .map_err(|_| BridgeError::LaneStopped(lane))?;
        self.queue(lane, Queued::Packets(packets, held)).await
    }

    async fn queue(&self, lane: Lane, queued: Queued) -> Result<(), BridgeError> {
        self.lane(lane)?.queue.send(queued).await.map_err(|_| BridgeError::LaneStopped(lane))
    }

    fn lane(&self, lane: Lane) -> Result<&LaneQueue, BridgeError> {
        match lane {
            Lane::Interactive => Ok(&self.interactive),
            Lane::Control => Ok(&self.control),
            Lane::Bulk => Ok(&self.bulk),
            // `prepare_client_line` never picks it; the daemon refuses a mux line on it.
            Lane::Tunnel => Err(BridgeError::LaneStopped(lane)),
        }
    }
}

impl LaneSends {
    /// Sends each lane's queue in order until a send fails or every [`LineSender`] is gone.
    pub(super) async fn run(self) -> Result<(), BridgeError> {
        let Self { remote, interactive, control, bulk } = self;
        tokio::try_join!(
            send_lane(&remote, Lane::Interactive, interactive),
            send_lane(&remote, Lane::Control, control),
            send_lane(&remote, Lane::Bulk, bulk),
        )?;
        Ok(())
    }
}

async fn send_lane(
    remote: &ServiceStream,
    lane: Lane,
    mut queue: mpsc::Receiver<Queued>,
) -> Result<(), BridgeError> {
    while let Some(queued) = queue.recv().await {
        match queued {
            Queued::Packets(packets, held) => {
                for packet in packets {
                    // What waits behind the send, read only when it is slow.
                    let backlog = || Backlog {
                        lines: queue.len(),
                        bytes: BYTES_PER_LANE.saturating_sub(held.semaphore().available_permits()),
                    };
                    send_logging_slow(remote, lane, packet, backlog).await?;
                }
                drop(held);
            }
            Queued::Flushed(done) => {
                let _ = done.send(());
            }
        }
    }
    Ok(())
}

/// What a lane holds behind its current send: the queued entries (lines, input packets and
/// flushes) and the encoded bytes of the lines not sent yet, the current one with them.
struct Backlog {
    lines: usize,
    bytes: usize,
}

async fn send_logging_slow(
    remote: &ServiceStream,
    lane: Lane,
    packet: Bytes,
    backlog: impl Fn() -> Backlog,
) -> Result<(), BridgeError> {
    let bytes = packet.len();
    let started = tokio::time::Instant::now();
    let send = remote.send_on(lane, packet);
    tokio::pin!(send);
    let result = match tokio::time::timeout(SLOW_SEND, &mut send).await {
        Ok(result) => result,
        Err(_) => {
            let queued = backlog();
            tracing::warn!(
                ?lane,
                bytes,
                queued_lines = queued.lines,
                queued_bytes = queued.bytes,
                "a mux lane send has waited {} ms",
                SLOW_SEND.as_millis()
            );
            let result = send.await;
            let queued = backlog();
            tracing::warn!(
                ?lane,
                bytes,
                waited_ms = started.elapsed().as_millis(),
                ok = result.is_ok(),
                queued_lines = queued.lines,
                queued_bytes = queued.bytes,
                "a slow mux lane send ended"
            );
            result
        }
    };
    Ok(result?)
}
