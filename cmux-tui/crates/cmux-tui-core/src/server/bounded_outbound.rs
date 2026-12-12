//! Per-connection bounded outbound queues: the regular, control and stream
//! queues with their item and byte budgets, connection permits, the writer
//! thread loop that frames JSON lines or WebSocket text frames, and the
//! queued message sink over a synchronized TCP stream.

use super::BACKPRESSURE_RECHECK;
use super::BudgetedFrame;
use super::BudgetedText;
use super::MAX_SERVER_CONNECTIONS;
use super::MessageSink;
use super::OUTBOUND_BACKPRESSURED_STREAM_CAPACITY;
use super::OUTBOUND_BYTE_CAPACITY;
use super::OUTBOUND_CAPACITY;
use super::OUTBOUND_CONNECTION_BYTE_CAPACITY;
use super::OUTBOUND_CONNECTION_CAPACITY;
use super::OUTBOUND_CONTROL_BYTE_RESERVE;
use super::OUTBOUND_CONTROL_RESERVE;
use super::OutboundStream;
use super::RENDER_ATTACH_MAX_BYTES;
use crate::panic_free::RecoverPoison;
use crate::platform::transport;
use std::collections::HashMap;
use std::collections::VecDeque;
use std::io::IoSlice;
use std::io::Read;
use std::io::Write;
use std::net::Shutdown;
use std::net::TcpStream;
use std::sync::Arc;
use std::sync::Condvar;
use std::sync::Mutex;
use std::sync::atomic::Ordering;
use std::time::Duration;
use std::time::Instant;

mod ordered_reply;

#[derive(Default)]
pub(super) struct BoundedOutbound {
    pub(super) state: Mutex<BoundedOutboundState>,
    pub(super) changed: Condvar,
}

#[derive(Default)]
pub(super) struct BoundedOutboundState {
    pub(super) initial: VecDeque<RegularOutbound>,
    pub(super) control: VecDeque<ControlOutbound>,
    pub(super) regular: VecDeque<RegularOutbound>,
    pub(super) stream_usage: HashMap<u64, StreamOutboundUsage>,
    pub(super) control_messages: usize,
    pub(super) control_bytes: usize,
    pub(super) regular_bytes: usize,
    pub(super) closed: bool,
    /// Lines taken for the socket, in the order the writer writes them (every queue): a command
    /// that reads it before it reads state names the lines its client got before that read (#32408).
    pub(super) lines_taken: u64,
}

pub(super) struct StreamOutboundUsage {
    messages: usize,
    bytes: usize,
    stream: OutboundStream,
}

pub(super) struct RegularOutbound {
    message: QueuedMessage,
    stream: OutboundStream,
    /// A reply queued after `stream`'s items (`push_control_after`): it counts against the
    /// control reserve, not the stream's budget, and no stream purge or close drops it.
    control: bool,
}

/// What a stream queues: a JSON line, or an `attach-frames-v1` frame. Both
/// share the stream's FIFO and byte budget, so a frame keeps its place among
/// the stream's JSON events.
pub(super) enum QueuedMessage {
    Line(Arc<BudgetedText>),
    Frame(Arc<BudgetedFrame>),
}

impl QueuedMessage {
    fn len(&self) -> usize {
        match self {
            Self::Line(text) => text.len(),
            Self::Frame(frame) => frame.len(),
        }
    }

    fn into_item(self) -> OutboundItem {
        match self {
            Self::Line(text) => OutboundItem::Text(text),
            Self::Frame(frame) => OutboundItem::Frame(frame),
        }
    }
}

pub(super) enum ControlOutbound {
    Text(Arc<BudgetedText>),
    Flush(std::sync::mpsc::SyncSender<()>),
}

pub(super) enum OutboundItem {
    Text(Arc<BudgetedText>),
    /// An `attach-frames-v1` frame: header and payload, no newline. Only a
    /// Unix connection that negotiated the capability gets one.
    Frame(Arc<BudgetedFrame>),
    Flush(std::sync::mpsc::SyncSender<()>),
}

/// The most of the session's connections that processes inside its terminals
/// may hold. The rest stay for the app and its other local clients, so a burst
/// of agents cannot lock the app out of its own daemon (#27698).
pub(super) const MAX_TERMINAL_CONNECTIONS: usize = MAX_SERVER_CONNECTIONS * 3 / 4;

#[derive(Clone)]
pub(super) struct ConnectionPermit {
    pub(super) _lease: Arc<crate::diagnostics::ConnectionLease>,
}

pub(super) fn claim_connection(
    connections: &Arc<crate::diagnostics::ConnectionStats>,
) -> Option<ConnectionPermit> {
    claim_connection_watching(connections, None, None)
}

/// A slot for a local client, taken back if the client hangs up while its
/// thread is still parked (`diagnostics::ConnectionLease`, #27669).
pub(super) fn claim_watched_connection(
    connections: &Arc<crate::diagnostics::ConnectionStats>,
    stream: &dyn transport::Stream,
) -> Option<ConnectionPermit> {
    claim_connection_watching(connections, watch_peer(stream), None)
}

/// A slot for a process inside one of the session's terminals: it also takes
/// a terminal slot, and is refused (its slot given back) when terminals
/// already hold `MAX_TERMINAL_CONNECTIONS` (#27698). Watched like
/// `claim_watched_connection`; a hang-up gives back both slots.
/// `client`: the terminal the peer runs in (its process session), nil when
/// unknown.
pub(super) fn claim_watched_terminal_connection(
    connections: &Arc<crate::diagnostics::ConnectionStats>,
    stream: &dyn transport::Stream,
    client: Option<u32>,
) -> Option<ConnectionPermit> {
    claim_connection_watching(connections, watch_peer(stream), Some(client))
}

#[cfg(test)]
pub(super) fn claim_terminal_connection(
    connections: &Arc<crate::diagnostics::ConnectionStats>,
) -> Option<ConnectionPermit> {
    claim_connection_watching(connections, None, Some(None))
}

/// A terminal slot for a connection from terminal `client` (its process session).
#[cfg(test)]
pub(super) fn claim_terminal_connection_from(
    connections: &Arc<crate::diagnostics::ConnectionStats>,
    client: u32,
) -> Option<ConnectionPermit> {
    claim_connection_watching(connections, None, Some(Some(client)))
}

fn watch_peer(stream: &dyn transport::Stream) -> Option<crate::diagnostics::PeerClosed> {
    match stream.try_clone_box() {
        Ok(peer) => Some(Box::new(move || peer.peer_closed())),
        Err(_) => None,
    }
}

/// `terminal`: nil for a connection from outside the session's terminals,
/// else the terminal it comes from (nil inside when unknown).
fn claim_connection_watching(
    connections: &Arc<crate::diagnostics::ConnectionStats>,
    peer_closed: Option<crate::diagnostics::PeerClosed>,
    terminal: Option<Option<u32>>,
) -> Option<ConnectionPermit> {
    if !connections.try_claim(MAX_SERVER_CONNECTIONS as u64) {
        return None;
    }
    if let Some(client) = terminal
        && !connections.try_claim_terminal(
            MAX_TERMINAL_CONNECTIONS as u64,
            MAX_SERVER_CONNECTIONS as u64,
            client,
        )
    {
        connections.release();
        return None;
    }
    Some(ConnectionPermit {
        _lease: crate::diagnostics::ConnectionLease::new(
            connections.clone(),
            peer_closed,
            terminal,
        ),
    })
}

impl BoundedOutbound {
    pub(super) fn push_regular(
        &self,
        text: Arc<BudgetedText>,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        self.push_regular_with_priority(text, stream, false)
    }

    pub(super) fn push_initial(
        &self,
        text: Arc<BudgetedText>,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        self.push_regular_with_priority(text, stream, true)
    }

    pub(super) fn push_regular_with_priority(
        &self,
        text: Arc<BudgetedText>,
        stream: &OutboundStream,
        initial: bool,
    ) -> std::io::Result<()> {
        let mut state = self.state.lock().recover_poison();
        let result =
            Self::push_regular_locked(&mut state, QueuedMessage::Line(text), stream, initial);
        drop(state);
        self.changed.notify_all();
        result
    }

    pub(super) fn push_regular_backpressured(
        &self,
        text: Arc<BudgetedText>,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        self.push_backpressured(QueuedMessage::Line(text), stream)
    }

    /// [`Self::push_regular_backpressured`] of an `attach-frames-v1` frame: same queue, same
    /// budget, same wait.
    pub(super) fn push_frame_backpressured(
        &self,
        frame: Arc<BudgetedFrame>,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        self.push_backpressured(QueuedMessage::Frame(frame), stream)
    }

    fn push_backpressured(
        &self,
        message: QueuedMessage,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        let mut state = self.state.lock().recover_poison();
        loop {
            if state.closed {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::BrokenPipe,
                    "connection closed",
                ));
            }
            if !stream.is_open() {
                return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "stream closed"));
            }
            let pending =
                state.stream_usage.get(&stream.id).map(|usage| usage.messages).unwrap_or_default();
            if pending < OUTBOUND_BACKPRESSURED_STREAM_CAPACITY {
                let result = Self::push_regular_locked(&mut state, message, stream, false);
                drop(state);
                self.changed.notify_all();
                return result;
            }
            let (next, _) = self.changed.wait_timeout(state, BACKPRESSURE_RECHECK).recover_poison();
            state = next;
        }
    }

    pub(super) fn push_regular_locked(
        state: &mut BoundedOutboundState,
        message: QueuedMessage,
        stream: &OutboundStream,
        initial: bool,
    ) -> std::io::Result<()> {
        if state.closed {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "connection closed"));
        }
        if !stream.is_open() {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "stream closed"));
        }
        let bytes = message.len();
        if bytes > OUTBOUND_BYTE_CAPACITY {
            Self::terminate_stream_locked(state, stream)?;
            return Err(std::io::Error::new(
                std::io::ErrorKind::WouldBlock,
                "outbound queue overflowed",
            ));
        }
        let (stream_messages, stream_bytes) = state
            .stream_usage
            .get(&stream.id)
            .map(|usage| (usage.messages, usage.bytes))
            .unwrap_or_default();
        if stream_messages >= OUTBOUND_CAPACITY
            || bytes > OUTBOUND_BYTE_CAPACITY.saturating_sub(stream_bytes)
        {
            Self::terminate_stream_locked(state, stream)?;
            return Err(std::io::Error::new(
                std::io::ErrorKind::WouldBlock,
                "outbound stream queue overflowed",
            ));
        }
        loop {
            let byte_full =
                bytes > OUTBOUND_CONNECTION_BYTE_CAPACITY.saturating_sub(state.regular_bytes);
            let count_full =
                state.initial.len() + state.regular.len() >= OUTBOUND_CONNECTION_CAPACITY;
            if !byte_full && !count_full {
                break;
            }
            let Some(victim) = Self::largest_stream(state, byte_full) else {
                Self::terminate_stream_locked(state, stream)?;
                return Err(std::io::Error::new(
                    std::io::ErrorKind::WouldBlock,
                    "outbound queue overflowed",
                ));
            };
            let incoming_terminated = victim.id == stream.id;
            Self::terminate_stream_locked(state, &victim)?;
            if incoming_terminated {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::WouldBlock,
                    "outbound queue overflowed",
                ));
            }
        }
        state.regular_bytes += bytes;
        let usage = state.stream_usage.entry(stream.id).or_insert_with(|| StreamOutboundUsage {
            messages: 0,
            bytes: 0,
            stream: stream.clone(),
        });
        usage.messages += 1;
        usage.bytes += bytes;
        let message = RegularOutbound { message, stream: stream.clone(), control: false };
        if initial {
            state.initial.push_back(message);
        } else {
            state.regular.push_back(message);
        }
        Ok(())
    }

    pub(super) fn push_control(&self, text: Arc<BudgetedText>) -> std::io::Result<()> {
        let mut state = self.state.lock().recover_poison();
        Self::push_control_locked(&mut state, text)?;
        self.changed.notify_one();
        Ok(())
    }

    /// [`Self::push_control`] for a sender that may wait: when the control
    /// queue has no room for `text` now, it waits until `deadline` for the
    /// writer to take what is queued. Only then is the queue "overflowed".
    /// For a thread that has more than one large message for a connection at
    /// one time (`git_lane.rs`: the copies of a shared reply), never for a
    /// reader thread.
    pub(super) fn push_control_backpressured(
        &self,
        text: Arc<BudgetedText>,
        deadline: Instant,
    ) -> std::io::Result<()> {
        let mut state = self.state.lock().recover_poison();
        loop {
            let result = Self::push_control_locked(&mut state, text.clone());
            let full =
                matches!(&result, Err(error) if error.kind() == std::io::ErrorKind::WouldBlock);
            let left = deadline.saturating_duration_since(Instant::now());
            // A message above the whole reserve never fits: no wait helps it.
            if !full || left.is_zero() || text.len() > OUTBOUND_CONTROL_BYTE_RESERVE {
                drop(state);
                // All: the writer thread and other senders wait on this one condition.
                self.changed.notify_all();
                return result;
            }
            let wait = left.min(BACKPRESSURE_RECHECK);
            let (next, _) = self.changed.wait_timeout(state, wait).recover_poison();
            state = next;
        }
    }

    pub(super) fn flush_control(&self, timeout: Duration) -> std::io::Result<()> {
        let (flushed_tx, flushed_rx) = std::sync::mpsc::sync_channel(1);
        let mut state = self.state.lock().recover_poison();
        if state.closed {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "connection closed"));
        }
        state.control.push_back(ControlOutbound::Flush(flushed_tx));
        drop(state);
        self.changed.notify_one();
        match flushed_rx.recv_timeout(timeout) {
            Ok(()) => Ok(()),
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => Err(std::io::Error::new(
                std::io::ErrorKind::TimedOut,
                "timed out while flushing the shutdown response",
            )),
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => Err(std::io::Error::new(
                std::io::ErrorKind::BrokenPipe,
                "connection closed while flushing the shutdown response",
            )),
        }
    }

    pub(super) fn push_terminal(
        &self,
        text: Arc<BudgetedText>,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        let mut state = self.state.lock().recover_poison();
        stream.close();
        Self::purge_stream_locked(&mut state, stream.id);
        if stream.terminal_enqueued.swap(true, Ordering::AcqRel) {
            return Ok(());
        }
        Self::push_control_locked(&mut state, text)?;
        self.changed.notify_one();
        Ok(())
    }

    /// Gracefully closes a stream after every item already admitted for it.
    ///
    /// Overflow and cancellation use `push_terminal`, which intentionally
    /// purges stale items. Successful bounded replay must preserve FIFO order.
    pub(super) fn push_ordered_terminal(
        &self,
        text: Arc<BudgetedText>,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        let bytes = text.len();
        if bytes > OUTBOUND_BYTE_CAPACITY {
            return Err(std::io::Error::new(
                std::io::ErrorKind::WouldBlock,
                "outbound stream terminal exceeds its byte capacity",
            ));
        }
        let mut state = self.state.lock().recover_poison();
        loop {
            if state.closed {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::BrokenPipe,
                    "connection closed",
                ));
            }
            if stream.terminal_enqueued.load(Ordering::Acquire) {
                return Ok(());
            }
            if !stream.is_open() {
                return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "stream closed"));
            }
            let (stream_messages, stream_bytes) = state
                .stream_usage
                .get(&stream.id)
                .map(|usage| (usage.messages, usage.bytes))
                .unwrap_or_default();
            let stream_full = stream_messages >= OUTBOUND_CAPACITY
                || bytes > OUTBOUND_BYTE_CAPACITY.saturating_sub(stream_bytes);
            let connection_full = state.initial.len() + state.regular.len()
                >= OUTBOUND_CONNECTION_CAPACITY
                || bytes > OUTBOUND_CONNECTION_BYTE_CAPACITY.saturating_sub(state.regular_bytes);
            if !stream_full && !connection_full {
                state.regular_bytes += bytes;
                let usage = state.stream_usage.entry(stream.id).or_insert_with(|| {
                    StreamOutboundUsage { messages: 0, bytes: 0, stream: stream.clone() }
                });
                usage.messages += 1;
                usage.bytes += bytes;
                state.regular.push_back(RegularOutbound {
                    message: QueuedMessage::Line(text),
                    stream: stream.clone(),
                    control: false,
                });
                stream.terminal_enqueued.store(true, Ordering::Release);
                stream.close();
                drop(state);
                self.changed.notify_all();
                return Ok(());
            }
            let (next, _) = self.changed.wait_timeout(state, BACKPRESSURE_RECHECK).recover_poison();
            state = next;
        }
    }

    pub(super) fn terminate_stream_locked(
        state: &mut BoundedOutboundState,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        stream.close();
        Self::purge_stream_locked(state, stream.id);
        if stream.terminal_enqueued.swap(true, Ordering::AcqRel) {
            return Ok(());
        }
        let overflow_text = stream.overflow_text.lock().recover_poison().clone();
        if let Err(error) = Self::push_control_locked(state, overflow_text) {
            state.closed = true;
            return Err(std::io::Error::new(
                std::io::ErrorKind::BrokenPipe,
                format!("could not report stream overflow: {error}"),
            ));
        }
        Ok(())
    }

    pub(super) fn purge_stream_locked(state: &mut BoundedOutboundState, stream_id: u64) {
        state.initial.retain(|message| message.stream.id != stream_id);
        state.regular.retain(|message| message.control || message.stream.id != stream_id);
        if let Some(usage) = state.stream_usage.remove(&stream_id) {
            state.regular_bytes = state.regular_bytes.saturating_sub(usage.bytes);
        }
    }

    pub(super) fn largest_stream(
        state: &BoundedOutboundState,
        by_bytes: bool,
    ) -> Option<OutboundStream> {
        state
            .stream_usage
            .values()
            .filter(|usage| !usage.stream.terminal_enqueued.load(Ordering::Acquire))
            .max_by_key(|usage| if by_bytes { usage.bytes } else { usage.messages })
            .map(|usage| usage.stream.clone())
    }

    pub(super) fn push_control_locked(
        state: &mut BoundedOutboundState,
        text: Arc<BudgetedText>,
    ) -> std::io::Result<()> {
        Self::reserve_control_locked(state, text.len())?;
        state.control.push_back(ControlOutbound::Text(text));
        Ok(())
    }

    #[cfg(test)]
    pub(super) fn try_pop(&self) -> Option<String> {
        let mut state = self.state.lock().recover_poison();
        loop {
            match Self::pop_locked(&mut state) {
                Some(OutboundItem::Text(text)) => {
                    drop(state);
                    self.changed.notify_all();
                    return Some(text.to_string());
                }
                Some(OutboundItem::Frame(frame)) => {
                    drop(state);
                    self.changed.notify_all();
                    let bytes = [&frame.header[..], &frame.payload].concat();
                    return Some(String::from_utf8_lossy(&bytes).into_owned());
                }
                Some(OutboundItem::Flush(flushed)) => {
                    drop(state);
                    self.changed.notify_all();
                    let _ = flushed.send(());
                    state = self.state.lock().recover_poison();
                }
                None => return None,
            }
        }
    }

    pub(super) fn recv(&self) -> Option<OutboundItem> {
        let mut state = self.state.lock().recover_poison();
        loop {
            if let Some(item) = Self::pop_locked(&mut state) {
                drop(state);
                self.changed.notify_all();
                return Some(item);
            }
            if state.closed {
                return None;
            }
            state = self.changed.wait(state).recover_poison();
        }
    }

    /// The lines taken for the socket so far (``BoundedOutboundState::lines_taken``).
    pub(super) fn lines_taken(&self) -> u64 {
        self.state.lock().recover_poison().lines_taken
    }

    pub(super) fn pop_locked(state: &mut BoundedOutboundState) -> Option<OutboundItem> {
        let item = Self::pop_item_locked(state);
        if matches!(item, Some(OutboundItem::Text(_) | OutboundItem::Frame(_))) {
            state.lines_taken += 1;
        }
        item
    }

    fn pop_item_locked(state: &mut BoundedOutboundState) -> Option<OutboundItem> {
        if let Some(message) = state.initial.pop_front() {
            Self::record_stream_pop(state, &message);
            return Some(message.message.into_item());
        }
        if let Some(control) = state.control.pop_front() {
            return Some(match control {
                ControlOutbound::Text(text) => {
                    state.control_messages = state.control_messages.saturating_sub(1);
                    state.control_bytes = state.control_bytes.saturating_sub(text.len());
                    OutboundItem::Text(text)
                }
                ControlOutbound::Flush(flushed) => OutboundItem::Flush(flushed),
            });
        }
        let message = state.regular.pop_front()?;
        Self::record_stream_pop(state, &message);
        Some(message.message.into_item())
    }

    pub(super) fn record_stream_pop(state: &mut BoundedOutboundState, message: &RegularOutbound) {
        let bytes = message.message.len();
        if message.control {
            state.control_messages = state.control_messages.saturating_sub(1);
            state.control_bytes = state.control_bytes.saturating_sub(bytes);
            return;
        }
        state.regular_bytes = state.regular_bytes.saturating_sub(bytes);
        let remove = state.stream_usage.get_mut(&message.stream.id).is_some_and(|usage| {
            usage.messages = usage.messages.saturating_sub(1);
            usage.bytes = usage.bytes.saturating_sub(bytes);
            usage.messages == 0
        });
        if remove {
            state.stream_usage.remove(&message.stream.id);
        }
    }

    pub(super) fn is_open(&self) -> bool {
        !self.state.lock().recover_poison().closed
    }

    pub(super) fn close(&self) {
        let mut state = self.state.lock().recover_poison();
        state.closed = true;
        state.control.retain(|item| matches!(item, ControlOutbound::Text(_)));
        drop(state);
        self.changed.notify_all();
    }

    pub(super) fn abort(&self) {
        let mut state = self.state.lock().recover_poison();
        state.closed = true;
        for usage in state.stream_usage.values() {
            usage.stream.close();
        }
        state.initial.clear();
        state.control.clear();
        state.regular.clear();
        state.stream_usage.clear();
        state.control_messages = 0;
        state.control_bytes = 0;
        state.regular_bytes = 0;
        drop(state);
        self.changed.notify_all();
    }

    pub(super) fn close_after_control(&self) {
        let mut state = self.state.lock().recover_poison();
        for usage in state.stream_usage.values() {
            usage.stream.close();
        }
        state.initial.clear();
        state.regular.retain(|message| message.control);
        state.stream_usage.clear();
        state.regular_bytes = 0;
        state.closed = true;
        drop(state);
        self.changed.notify_all();
    }
}

pub(super) fn write_line_outbound_item<W: Write + ?Sized>(
    writer: &mut W,
    item: OutboundItem,
) -> std::io::Result<()> {
    match item {
        OutboundItem::Text(text) => {
            let result =
                write_parts(writer, &mut [IoSlice::new(text.as_bytes()), IoSlice::new(b"\n")]);
            text.note_written(result.is_ok());
            result
        }
        OutboundItem::Frame(frame) => {
            write_parts(writer, &mut [IoSlice::new(&frame.header), IoSlice::new(&frame.payload)])
        }
        OutboundItem::Flush(flushed) => {
            writer.flush()?;
            let _ = flushed.send(());
            Ok(())
        }
    }
}

/// A line and its `\n`, or a frame's header and payload, in one vectored
/// write: one syscall per message, and the client never wakes on a line body
/// with no end. A short write finishes with the rest, as `write_all` would.
fn write_parts<W: Write + ?Sized>(
    writer: &mut W,
    parts: &mut [IoSlice<'_>],
) -> std::io::Result<()> {
    let mut rest = parts;
    while !rest.is_empty() {
        match writer.write_vectored(rest) {
            Ok(0) => return Err(std::io::ErrorKind::WriteZero.into()),
            Ok(written) => IoSlice::advance_slices(&mut rest, written),
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

pub(super) struct QueuedSink {
    pub(super) outbound: Arc<BoundedOutbound>,
    /// The connection's own descriptor of its socket, shared with the
    /// connection loop, which closes it when the connection ends.
    pub(super) control: Option<Arc<SinkControl>>,
}

/// A connection's handle on its own socket, for a kick or a write timeout
/// from any thread. `close` shuts the socket down and closes this descriptor
/// in the same call, so a `MessageWriter` clone that outlives the connection
/// (a subscriber, a request thread) holds no descriptor of the socket. On
/// macOS a client blocked in a read can miss the wake from a shutdown while
/// the daemon keeps any descriptor of its end open; the last close wakes it.
pub(super) struct SinkControl {
    socket: Mutex<Option<SinkSocket>>,
}

enum SinkSocket {
    Unix(Box<dyn transport::Stream>),
    WebSocket(TcpStream),
}

/// Cloned TCP streams share one write boundary so independent Tungstenite
/// reader and writer contexts cannot interleave frame bytes. Reads remain
/// fully blocking and are interrupted by shutting down a clone.
pub(super) struct SynchronizedTcpStream {
    pub(super) stream: TcpStream,
    pub(super) write_lock: Arc<Mutex<()>>,
    /// Bytes already read from `stream` (the request head the listener read
    /// to tell a page request from a WebSocket handshake), read first.
    replay: VecDeque<u8>,
    /// Bytes this handle has read from `stream`: inbound liveness even while
    /// a large frame is still arriving.
    bytes_read: u64,
}

impl SynchronizedTcpStream {
    #[cfg(test)]
    pub(super) fn new(stream: TcpStream) -> Self {
        Self::with_replay(stream, Vec::new())
    }

    /// A stream whose reads return `replay` before reading `stream` again.
    pub(super) fn with_replay(stream: TcpStream, replay: Vec<u8>) -> Self {
        Self { stream, write_lock: Arc::new(Mutex::new(())), replay: replay.into(), bytes_read: 0 }
    }

    pub(super) fn try_clone(&self) -> std::io::Result<Self> {
        Ok(Self {
            stream: self.stream.try_clone()?,
            write_lock: self.write_lock.clone(),
            replay: VecDeque::new(),
            bytes_read: 0,
        })
    }

    /// Bytes read from the socket through this handle (replayed bytes excluded).
    pub(super) fn bytes_read(&self) -> u64 {
        self.bytes_read
    }

    pub(super) fn try_clone_raw(&self) -> std::io::Result<TcpStream> {
        self.stream.try_clone()
    }

    pub(super) fn set_read_timeout(&self, timeout: Option<Duration>) -> std::io::Result<()> {
        self.stream.set_read_timeout(timeout)
    }

    pub(super) fn set_write_timeout(&self, timeout: Option<Duration>) -> std::io::Result<()> {
        self.stream.set_write_timeout(timeout)
    }

    pub(super) fn write_websocket_text(&mut self, text: &str) -> std::io::Result<()> {
        if text.len() > RENDER_ATTACH_MAX_BYTES {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "WebSocket outbound message exceeds the protocol limit",
            ));
        }
        self.write_websocket_frame(0x1, text.as_bytes())
    }

    pub(super) fn write_websocket_close(&mut self) -> std::io::Result<()> {
        self.write_websocket_frame(0x8, &[])
    }

    /// An empty Ping, written whole under the shared write lock so it never
    /// lands inside another frame.
    pub(super) fn write_websocket_ping(&mut self) -> std::io::Result<()> {
        self.write_websocket_frame(0x9, &[])
    }

    pub(super) fn write_websocket_frame(
        &mut self,
        opcode: u8,
        payload: &[u8],
    ) -> std::io::Result<()> {
        let (header, header_len) = websocket_server_frame_header(opcode, payload.len());
        let _guard = self.write_lock.lock().recover_poison();
        let header = header.get(..header_len).ok_or(std::io::ErrorKind::InvalidData)?;
        self.stream.write_all(header)?;
        self.stream.write_all(payload)?;
        self.stream.flush()
    }
}

pub(super) fn websocket_server_frame_header(opcode: u8, payload_len: usize) -> ([u8; 10], usize) {
    let mut header = [0_u8; 10];
    header[0] = 0x80 | (opcode & 0x0f);
    match payload_len {
        0..=125 => {
            header[1] = payload_len as u8;
            (header, 2)
        }
        126..=65_535 => {
            header[1] = 126;
            header[2..4].copy_from_slice(&(payload_len as u16).to_be_bytes());
            (header, 4)
        }
        _ => {
            header[1] = 127;
            header[2..10].copy_from_slice(&(payload_len as u64).to_be_bytes());
            (header, 10)
        }
    }
}

impl Read for SynchronizedTcpStream {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if !self.replay.is_empty() {
            return self.replay.read(buf);
        }
        let read = self.stream.read(buf)?;
        self.bytes_read += read as u64;
        Ok(read)
    }
}

impl Write for SynchronizedTcpStream {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        let _guard = self.write_lock.lock().recover_poison();
        self.stream.write_all(buf)?;
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        let _guard = self.write_lock.lock().recover_poison();
        self.stream.flush()
    }
}

impl SinkControl {
    pub(super) fn unix(stream: Box<dyn transport::Stream>) -> Arc<Self> {
        Arc::new(Self { socket: Mutex::new(Some(SinkSocket::Unix(stream))) })
    }

    pub(super) fn websocket(stream: TcpStream) -> Arc<Self> {
        Arc::new(Self { socket: Mutex::new(Some(SinkSocket::WebSocket(stream))) })
    }

    /// Ok and nothing to do once the descriptor is closed.
    pub(super) fn set_write_timeout(&self, timeout: Option<Duration>) -> std::io::Result<()> {
        match &*self.socket.lock().recover_poison() {
            Some(SinkSocket::Unix(stream)) => stream.set_write_timeout(timeout),
            Some(SinkSocket::WebSocket(stream)) => stream.set_write_timeout(timeout),
            None => Ok(()),
        }
    }

    /// Closes this descriptor without shutting the socket down: the
    /// connection went to another process (server/takeover.rs), which serves
    /// it on. Later calls (and [`Self::close`]) do nothing.
    #[cfg(unix)]
    pub(super) fn release(&self) {
        drop(self.socket.lock().recover_poison().take());
    }

    /// Shuts the socket down both ways (the connection's own reader wakes)
    /// and closes this descriptor. Later calls do nothing.
    pub(super) fn close(&self) {
        let socket = self.socket.lock().recover_poison().take();
        match socket {
            Some(SinkSocket::Unix(stream)) => {
                let _ = stream.shutdown(Shutdown::Both);
            }
            Some(SinkSocket::WebSocket(stream)) => {
                let _ = stream.shutdown(Shutdown::Both);
            }
            None => {}
        }
    }
}

impl MessageSink for QueuedSink {
    fn send_initial(
        &self,
        text: Arc<BudgetedText>,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        self.outbound.push_initial(text, stream)
    }

    fn send_stream(&self, text: Arc<BudgetedText>, stream: &OutboundStream) -> std::io::Result<()> {
        self.outbound.push_regular(text, stream)
    }

    fn send_stream_backpressured(
        &self,
        text: Arc<BudgetedText>,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        self.outbound.push_regular_backpressured(text, stream)
    }

    fn send_frame_backpressured(
        &self,
        frame: Arc<BudgetedFrame>,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        self.outbound.push_frame_backpressured(frame, stream)
    }

    fn send_control(&self, text: Arc<BudgetedText>) -> std::io::Result<()> {
        self.outbound.push_control(text)
    }

    fn send_control_after(
        &self,
        text: Arc<BudgetedText>,
        streams: &[OutboundStream],
    ) -> std::io::Result<()> {
        self.outbound.push_control_after(text, streams)
    }

    fn send_control_backpressured(
        &self,
        text: Arc<BudgetedText>,
        deadline: Instant,
    ) -> std::io::Result<()> {
        self.outbound.push_control_backpressured(text, deadline)
    }

    fn send_terminal(
        &self,
        text: Arc<BudgetedText>,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        self.outbound.push_terminal(text, stream)
    }

    fn send_ordered_terminal(
        &self,
        text: Arc<BudgetedText>,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        self.outbound.push_ordered_terminal(text, stream)
    }

    fn is_open(&self) -> bool {
        self.outbound.is_open()
    }

    fn set_write_timeout(&self, timeout: Option<Duration>) -> std::io::Result<()> {
        self.control.as_ref().map_or(Ok(()), |control| control.set_write_timeout(timeout))
    }

    fn flush_control(&self, timeout: Duration) -> std::io::Result<()> {
        self.control.as_ref().map_or(Ok(()), |_| self.outbound.flush_control(timeout))
    }

    fn close(&self) {
        self.outbound.close();
    }

    fn abort(&self) {
        self.outbound.abort();
        if let Some(control) = &self.control {
            control.close();
        }
    }

    fn close_after_control(&self) {
        self.outbound.close_after_control();
    }

    fn lines_written(&self) -> Option<u64> {
        Some(self.outbound.lines_taken())
    }
}
