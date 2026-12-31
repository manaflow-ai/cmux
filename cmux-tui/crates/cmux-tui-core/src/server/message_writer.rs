//! The connection message writer: `MessageSink`, the `MessageWriter` handle
//! every handler sends responses and events through, and `OutboundStream`,
//! a writer bound to one backpressured stream.

use super::AttachWireShape;
use super::BudgetedFrame;
use super::BudgetedText;
use super::RenderService;
use super::VtStateMessage;
use super::api_revision_wire;
use super::conversation_tabs_wire;
use super::tree_reply_text::TreeReply;
use crate::AttachFrame;
use crate::SurfaceId;
use crate::event_bus::EventFence;
use crate::mux::ResourceWaitWake;
use crate::panic_free::RecoverPoison;
use crate::stream_interrupt::InterruptSet;
use crate::stream_interrupt::StreamInterrupt;
use serde::Serialize;
use serde_json::Value;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::Weak;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;
use std::time::Duration;
use std::time::Instant;

pub(super) mod long_connection;

/// The longest a reply waits for its connection's event streams to take the events emitted
/// before it ([`MessageWriter::send_reply`]). Past it the reply goes as before, ahead of them.
pub(super) const REPLY_EVENT_FENCE_WAIT: Duration = Duration::from_millis(250);

#[cfg(test)]
mod overflow_tests {
    use super::super::bounded_outbound::{BoundedOutbound, QueuedSink};
    use super::*;
    use serde_json::json;

    #[test]
    fn serialization_overflow_closes_the_stream_with_one_replay_notice() {
        let service = Arc::new(RenderService::new_with_outbound_budget(256));
        let outbound = Arc::new(BoundedOutbound::default());
        let writer = MessageWriter::new_with_render_service(
            QueuedSink { outbound: outbound.clone(), control: None },
            service.clone(),
        );
        let overflow = json!({"event": "agent-session-closed", "surface": 7, "reason": "overflow"});
        let stream = writer.start_stream(&overflow).unwrap();
        let first = json!({"event": "agent-session-record", "surface": 7, "record": {"seq": 1}});
        writer.send_stream(&first, &stream).unwrap();
        let too_large = json!({"event": "agent-session-record", "surface": 7,
            "record": {"seq": 2, "data": "x".repeat(1024)}});

        assert_eq!(
            writer.send_stream(&too_large, &stream).unwrap_err().kind(),
            std::io::ErrorKind::WouldBlock
        );
        assert!(!stream.is_open(), "a record was lost: the client must replay");
        let notice = outbound.try_pop().expect("the live connection must report the closed stream");
        assert_eq!(serde_json::from_str::<Value>(&notice).unwrap(), overflow);
        assert!(outbound.try_pop().is_none(), "queued records must not follow the replay notice");
        assert!(writer.send_stream(&too_large, &stream).is_err());
        assert!(outbound.try_pop().is_none(), "one notice per stream");
        assert_eq!(service.outbound_budget.retained_bytes.load(Ordering::Acquire), 0);

        writer.send_control(&json!({"id": 7, "ok": true})).unwrap();
        assert_eq!(serde_json::from_str::<Value>(&outbound.try_pop().unwrap()).unwrap()["id"], 7);
        assert!(writer.is_open(), "only the overflowed stream needs replay");
    }
}

#[derive(Clone)]
pub(super) struct OutboundStream {
    pub(super) id: u64,
    pub(super) open: Arc<AtomicBool>,
    pub(super) terminal_enqueued: Arc<AtomicBool>,
    pub(super) overflow_text: Arc<Mutex<Arc<BudgetedText>>>,
    /// Fired by `close`, so stream loops block instead of polling `is_open`.
    pub(super) closed: InterruptSet,
}

impl OutboundStream {
    pub(super) fn new(id: u64, overflow_text: Arc<BudgetedText>) -> Self {
        Self {
            id,
            open: Arc::new(AtomicBool::new(true)),
            terminal_enqueued: Arc::new(AtomicBool::new(false)),
            overflow_text: Arc::new(Mutex::new(overflow_text)),
            closed: InterruptSet::default(),
        }
    }

    pub(super) fn register_interrupt(&self, interrupt: &Arc<StreamInterrupt>) {
        self.closed.register(interrupt);
    }

    pub(super) fn is_open(&self) -> bool {
        self.open.load(Ordering::Acquire)
    }

    pub(super) fn close(&self) {
        self.open.store(false, Ordering::Release);
        self.closed.fire();
    }

    pub(super) fn update_overflow(&self, text: Arc<BudgetedText>) {
        *self.overflow_text.lock().recover_poison() = text;
    }
}

pub(super) trait MessageSink: Send + Sync {
    fn send_initial(&self, text: Arc<BudgetedText>, stream: &OutboundStream)
    -> std::io::Result<()>;
    fn send_stream(&self, text: Arc<BudgetedText>, stream: &OutboundStream) -> std::io::Result<()>;
    fn send_stream_backpressured(
        &self,
        text: Arc<BudgetedText>,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        self.send_stream(text, stream)
    }
    /// An `attach-frames-v1` frame in the stream's FIFO, waiting for room like
    /// [`Self::send_stream_backpressured`]. A sink that writes only text has none.
    fn send_frame_backpressured(
        &self,
        _frame: Arc<BudgetedFrame>,
        _stream: &OutboundStream,
    ) -> std::io::Result<()> {
        Err(std::io::Error::new(
            std::io::ErrorKind::Unsupported,
            "this connection carries no binary frames",
        ))
    }
    fn send_control(&self, text: Arc<BudgetedText>) -> std::io::Result<()>;
    /// [`Self::send_control`] of a reply that must reach the socket after every item already
    /// queued on `streams`. A sink with no stream queues sends it as control.
    fn send_control_after(
        &self,
        text: Arc<BudgetedText>,
        _streams: &[OutboundStream],
    ) -> std::io::Result<()> {
        self.send_control(text)
    }
    /// [`Self::send_control`] for a sender that may wait until `deadline`
    /// for room in a control queue that is full. A sink with no such queue
    /// sends at once.
    fn send_control_backpressured(
        &self,
        text: Arc<BudgetedText>,
        _deadline: Instant,
    ) -> std::io::Result<()> {
        self.send_control(text)
    }
    fn send_terminal(
        &self,
        text: Arc<BudgetedText>,
        stream: &OutboundStream,
    ) -> std::io::Result<()>;
    fn send_ordered_terminal(
        &self,
        text: Arc<BudgetedText>,
        stream: &OutboundStream,
    ) -> std::io::Result<()>;
    fn set_write_timeout(&self, _timeout: Option<Duration>) -> std::io::Result<()> {
        Ok(())
    }
    fn flush_control(&self, _timeout: Duration) -> std::io::Result<()> {
        Ok(())
    }
    fn is_open(&self) -> bool;
    fn close(&self);
    fn abort(&self) {
        self.close();
    }
    fn close_after_control(&self) {
        self.close();
    }
    /// How many lines this connection wrote so far, in socket order, when the sink counts them.
    fn lines_written(&self) -> Option<u64> {
        None
    }
}

/// Transport-independent writer shared by command responses and event streams.
#[derive(Clone)]
pub(super) struct MessageWriter {
    pub(super) sink: Arc<dyn MessageSink>,
    pub(super) open: Arc<AtomicBool>,
    pub(super) next_stream_id: Arc<AtomicU64>,
    pub(super) render_service: Arc<RenderService>,
    pub(super) wait_wakeups: Arc<Mutex<Vec<Weak<ResourceWaitWake>>>>,
    /// Fired when the writer closes, so stream loops block instead of polling `is_open`.
    pub(super) closed: InterruptSet,
    /// Negotiated conversation tab capabilities (server/conversation_tabs_wire.rs).
    pub(super) conversation_tabs: Arc<conversation_tabs_wire::NegotiatedTabs>,
    /// Negotiated API revision (server/api_revision_wire.rs).
    pub(super) api_revision: Arc<api_revision_wire::NegotiatedRevision>,
    /// Whether this connection carries the person's keys: its threads then run at user-interactive QoS
    /// (server/input_qos.rs).
    pub(super) input_lane: Arc<super::input_qos::InputLane>,
    /// What the daemon knows about the client at the other end, for the request counters
    /// (diagnostics/command_stats.rs): a request reads it here, never in the client registry.
    pub(super) kind: Arc<crate::diagnostics::ConnectionKind>,
    /// The connection's way out of the terminals' short lane when it starts a stream, a wait or
    /// a follow (server/message_writer/long_connection.rs).
    pub(super) long: Arc<long_connection::LongGate>,
    /// The `list-workspaces` row shape this connection declared (server/list_workspaces_page.rs):
    /// 0 whole, 1 without empty fields, 2 slim, 3 the second slim row.
    pub(super) row_shape: Arc<std::sync::atomic::AtomicU8>,
    /// The `list-workspaces` snapshot this connection took last (`list-workspaces-snapshot-v1`,
    /// server/list_workspaces_snapshot.rs): its next one replaces it. It outlives the
    /// connection until its age, for the reader's next connection to go on from.
    pub(super) list_snapshots:
        Arc<super::list_workspaces_page::list_workspaces_snapshot::ListSnapshots>,
    /// The connection declared `list-workspaces-snapshot-v1`: it reads a long list as snapshot
    /// pages, so a whole-tree `list-workspaces` reply past the frame cap is answered `too_large`
    /// instead (cmd_workspaces::cap_whole_list_reply).
    pub(super) whole_list_capped: Arc<AtomicBool>,
    /// The connection's event streams (`subscribe`, server/cmd_subscribe.rs) with the fence over
    /// their events: a reply goes after the events emitted before it ([`Self::send_reply`]).
    pub(super) event_fences: Arc<Mutex<Vec<(EventFence, OutboundStream)>>>,
}

impl MessageWriter {
    /// The shape of this connection's `list-workspaces` rows (server/list_workspaces_page.rs).
    pub(super) fn row_shape(&self) -> super::tree_json::RowShape {
        match self.row_shape.load(Ordering::Acquire) {
            4 => super::tree_json::RowShape::Slim2Stamped,
            3 => super::tree_json::RowShape::Slim2,
            2 => super::tree_json::RowShape::Slim,
            1 => super::tree_json::RowShape::OmitEmpty,
            _ => super::tree_json::RowShape::Full,
        }
    }

    /// Whether a whole-tree `list-workspaces` reply to this connection is capped
    /// (`list-workspaces-snapshot-v1` declared).
    pub(super) fn whole_list_capped(&self) -> bool {
        self.whole_list_capped.load(Ordering::Acquire)
    }

    pub(super) fn set_whole_list_capped(&self, capped: bool) {
        self.whole_list_capped.store(capped, Ordering::Release);
    }

    pub(super) fn set_row_shape(&self, shape: super::tree_json::RowShape) {
        let value = match shape {
            super::tree_json::RowShape::Full => 0,
            super::tree_json::RowShape::OmitEmpty => 1,
            super::tree_json::RowShape::Slim => 2,
            super::tree_json::RowShape::Slim2 => 3,
            super::tree_json::RowShape::Slim2Stamped => 4,
        };
        self.row_shape.store(value, Ordering::Release);
    }

    #[cfg(test)]
    pub(super) fn new(sink: impl MessageSink + 'static) -> Self {
        Self::new_with_render_service(sink, Arc::new(RenderService::new()))
    }

    pub(super) fn new_with_render_service(
        sink: impl MessageSink + 'static,
        render_service: Arc<RenderService>,
    ) -> Self {
        Self {
            sink: Arc::new(sink),
            open: Arc::new(AtomicBool::new(true)),
            next_stream_id: Arc::new(AtomicU64::new(1)),
            render_service,
            wait_wakeups: Arc::new(Mutex::new(Vec::new())),
            closed: InterruptSet::default(),
            conversation_tabs: Arc::default(),
            api_revision: Arc::default(),
            input_lane: Arc::default(),
            kind: Arc::default(),
            long: Arc::default(),
            row_shape: Arc::default(),
            list_snapshots: Arc::default(),
            whole_list_capped: Arc::default(),
            event_fences: Arc::default(),
        }
    }

    /// Orders this connection's replies after the events `stream` carries from the subscription
    /// that `fence` watches, while the stream is open.
    pub(super) fn order_replies_after(&self, fence: EventFence, stream: &OutboundStream) {
        let mut fences = self.event_fences.lock().recover_poison();
        fences.retain(|(_, stream)| stream.is_open());
        fences.push((fence, stream.clone()));
    }

    /// Waits (at most [`REPLY_EVENT_FENCE_WAIT`]) until each open event stream of this connection
    /// has queued every event emitted before now, and names those streams: a reply queued behind
    /// their items reaches the client after the events of its own command (Cmd-W option 4). A
    /// client that counts the events before a reply as applied with it (the Mac app's event
    /// barrier) then never reads a reply before its command's events.
    fn fenced_streams(&self) -> Vec<OutboundStream> {
        let fences: Vec<_> = {
            let mut fences = self.event_fences.lock().recover_poison();
            fences.retain(|(_, stream)| stream.is_open());
            fences.clone()
        };
        if fences.is_empty() {
            return Vec::new();
        }
        let deadline = Instant::now() + REPLY_EVENT_FENCE_WAIT;
        fences
            .into_iter()
            .map(|(fence, stream)| {
                fence.wait_for_emitted(deadline);
                stream
            })
            .collect()
    }

    /// A stream outlives its request, so a terminal's connection becomes a long one first
    /// (server/message_writer/long_connection.rs). At the bound of the long connections no stream starts: the
    /// error holds a `LongConnectionsFull`.
    pub(super) fn start_stream(&self, overflow: &Value) -> std::io::Result<OutboundStream> {
        self.long.hold().map_err(std::io::Error::other)?;
        Ok(OutboundStream::new(
            self.next_stream_id.fetch_add(1, Ordering::Relaxed),
            self.render_service.serialize_control(overflow)?,
        ))
    }

    pub(super) fn update_stream_overflow(
        &self,
        stream: &OutboundStream,
        overflow: &Value,
    ) -> std::io::Result<()> {
        stream.update_overflow(self.render_service.serialize_control(overflow)?);
        Ok(())
    }

    pub(super) fn send_stream<T: Serialize + ?Sized>(
        &self,
        value: &T,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        if !self.is_open() {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "connection closed"));
        }
        let result = match self.render_service.serialize(value) {
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                // Serialization is charged against the normal outbound budget before the
                // sink sees the item.  Report that overflow through the preallocated control
                // budget so the client can replay from its last held sequence.
                let overflow = stream.overflow_text.lock().recover_poison().clone();
                if let Err(terminal_error) = self.sink.send_terminal(overflow, stream) {
                    self.close();
                    return Err(terminal_error);
                }
                Err(error)
            }
            Ok(text) => self.sink.send_stream(text, stream),
            Err(error) => Err(error),
        };
        if result.as_ref().is_err_and(|error| error.kind() != std::io::ErrorKind::WouldBlock) {
            stream.close();
        }
        result
    }

    /// Send an ordered state stream without mistaking a healthy slow client
    /// for a disconnected one. Its source must retain or coalesce updates
    /// while this call waits for the socket writer to accept the prior item.
    pub(super) fn send_stream_backpressured<T: Serialize + ?Sized>(
        &self,
        value: &T,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        if !self.is_open() {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "connection closed"));
        }
        let result = self
            .render_service
            .serialize(value)
            .and_then(|text| self.sink.send_stream_backpressured(text, stream));
        if result.as_ref().is_err_and(|error| error.kind() != std::io::ErrorKind::WouldBlock) {
            stream.close();
        }
        result
    }

    pub(super) fn send_initial<T: Serialize + ?Sized>(
        &self,
        value: &T,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        if !self.is_open() {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "connection closed"));
        }
        let result = self
            .render_service
            .serialize(value)
            .and_then(|text| self.sink.send_initial(text, stream));
        if result.as_ref().is_err_and(|error| error.kind() != std::io::ErrorKind::WouldBlock) {
            stream.close();
        }
        result
    }

    pub(super) fn send_initial_vt_state(
        &self,
        value: &VtStateMessage,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        if !self.is_open() {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "connection closed"));
        }
        let result = self
            .render_service
            .serialize_vt_state(value)
            .and_then(|text| self.sink.send_initial(text, stream));
        if result.as_ref().is_err_and(|error| error.kind() != std::io::ErrorKind::WouldBlock) {
            stream.close();
        }
        result
    }

    pub(super) fn send_attach_frame_backpressured(
        &self,
        surface: SurfaceId,
        frame: &AttachFrame,
        shape: AttachWireShape,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        if !self.is_open() {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "connection closed"));
        }
        let result = self
            .render_service
            .serialize_attach_frame(surface, frame, shape)
            .and_then(|text| self.sink.send_stream_backpressured(text, stream));
        if result.as_ref().is_err_and(|error| error.kind() != std::io::ErrorKind::WouldBlock) {
            stream.close();
        }
        result
    }

    /// [`MessageWriter::send_stream_backpressured`] of a snapshot viewer's
    /// `output` event ([`RenderService::serialize_snapshot_output`]).
    pub(super) fn send_snapshot_output_backpressured(
        &self,
        surface: SurfaceId,
        output: &[u8],
        (generation, offset): (u64, u64),
        colors: Option<&Value>,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        if !self.is_open() {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "connection closed"));
        }
        let result = self
            .render_service
            .serialize_snapshot_output(surface, output, generation, offset, colors)
            .and_then(|text| self.sink.send_stream_backpressured(text, stream));
        if result.as_ref().is_err_and(|error| error.kind() != std::io::ErrorKind::WouldBlock) {
            stream.close();
        }
        result
    }

    /// `output` of an `attach-frames-v1` viewer: OUTPUT frames of the raw bytes, the first at
    /// stream `offset` (the offset of `output`'s first byte), each at most
    /// `ATTACH_FRAME_PAYLOAD_MAX` bytes. Stream id 0: the connection's only attach, until
    /// `attach-streams-v1` names streams (app-daemon-connection-DESIGN.md 3.2).
    pub(super) fn send_output_frames_backpressured(
        &self,
        output: &[u8],
        offset: u64,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        if !self.is_open() {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "connection closed"));
        }
        let mut result = Ok(());
        let mut at = offset;
        for chunk in output.chunks(super::render_service::ATTACH_FRAME_PAYLOAD_MAX) {
            result = self
                .render_service
                .output_frame(0, at, chunk)
                .and_then(|frame| self.sink.send_frame_backpressured(frame, stream));
            if result.is_err() {
                break;
            }
            at += chunk.len() as u64;
        }
        if result.as_ref().is_err_and(|error| error.kind() != std::io::ErrorKind::WouldBlock) {
            stream.close();
        }
        result
    }

    pub(super) fn send_terminal<T: Serialize + ?Sized>(
        &self,
        value: &T,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        if !self.is_open() {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "connection closed"));
        }
        let result = self
            .render_service
            .serialize_control(value)
            .and_then(|text| self.sink.send_terminal(text, stream));
        if result.is_err() {
            self.close();
        }
        result
    }

    pub(super) fn send_ordered_terminal<T: Serialize + ?Sized>(
        &self,
        value: &T,
        stream: &OutboundStream,
    ) -> std::io::Result<()> {
        if !self.is_open() {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "connection closed"));
        }
        let result = self
            .render_service
            .serialize_control(value)
            .and_then(|text| self.sink.send_ordered_terminal(text, stream));
        if result.is_err() {
            self.close();
        }
        result
    }

    pub(super) fn send_control<T: Serialize + ?Sized>(&self, value: &T) -> std::io::Result<()> {
        self.send_control_with_room_by(value, None)
    }

    /// [`Self::send_control`] for a thread that may wait: a control queue
    /// with no room for the message has until `deadline` to get it, where
    /// `send_control` closes the connection at once. For more than one large
    /// message to one connection at one time, off its reader thread.
    pub(super) fn send_control_backpressured<T: Serialize + ?Sized>(
        &self,
        value: &T,
        deadline: Instant,
    ) -> std::io::Result<()> {
        self.send_control_with_room_by(value, Some(deadline))
    }

    fn send_control_with_room_by<T: Serialize + ?Sized>(
        &self,
        value: &T,
        deadline: Option<Instant>,
    ) -> std::io::Result<()> {
        self.send_rendered_control(deadline, false, |render| render.serialize_control(value))
    }

    /// [`Self::send_control`] of a message that this call owns (a v2 response). A connection
    /// that did not negotiate each tab capability gets its projection on the value, before the
    /// message's one text. The text path (`project_conversation_tabs`) parses the whole message
    /// and writes it a second time, which for a `session.snapshot` is the whole session.
    pub(super) fn send_control_value(&self, mut value: Value) -> std::io::Result<()> {
        let projection = self.tab_projection();
        if !projection.is_canonical() {
            projection.project(&mut value);
        }
        self.send_rendered_control(None, true, |render| render.serialize_control(&value))
    }

    /// [`Self::send_control`] of a command's reply: after the events its connection's streams
    /// carry that were emitted before it ([`Self::fenced_streams`]).
    pub(super) fn send_reply<T: Serialize + ?Sized>(&self, value: &T) -> std::io::Result<()> {
        let streams = self.fenced_streams();
        self.send_ordered_rendered_control(&streams, false, |render| {
            render.serialize_control(value)
        })
    }

    /// [`Self::send_control_value`] of a v2 reply, ordered as [`Self::send_reply`].
    pub(super) fn send_reply_value(&self, mut value: Value) -> std::io::Result<()> {
        let streams = self.fenced_streams();
        if streams.is_empty() {
            return self.send_control_value(value);
        }
        let projection = self.tab_projection();
        if !projection.is_canonical() {
            projection.project(&mut value);
        }
        self.send_ordered_rendered_control(&streams, true, |render| {
            render.serialize_control(&value)
        })
    }

    /// A `list-workspaces` reply written from its build's shared tree text:
    /// the bytes [`Self::send_control`] sends of its `Response`, through the
    /// same projections for this connection's capabilities.
    pub(super) fn send_tree_reply(
        &self,
        tree: &TreeReply,
        id: Option<&Value>,
    ) -> std::io::Result<()> {
        // The tree's text has this connection's tab projection (`TreeReply`). An `id` that is
        // an array or an object is the one part of the reply that the tree's text does not
        // hold and that the projection reads: such a reply takes the text path, which changes
        // nothing more in a tree that is projected.
        let tabs_projected = !id.is_some_and(|id| id.is_array() || id.is_object());
        let streams = self.fenced_streams();
        self.send_ordered_rendered_control(&streams, tabs_projected, |render| {
            render.write_control(tree.text.reply_bytes(), |out| {
                tree.text.write_reply(out, id, tree.lines_written_before_read)
            })
        })
    }

    /// Sends the control message that `render` makes, as [`Self::send_control`] does.
    /// `tabs_projected`: the message already is what this connection reads of the tab kinds, so
    /// its text is not parsed for them.
    fn send_rendered_control(
        &self,
        deadline: Option<Instant>,
        tabs_projected: bool,
        render: impl FnOnce(&RenderService) -> std::io::Result<Arc<BudgetedText>>,
    ) -> std::io::Result<()> {
        self.send_projected_control(tabs_projected, render, |sink, text| match deadline {
            Some(deadline) => sink.send_control_backpressured(text, deadline),
            None => sink.send_control(text),
        })
    }

    /// [`Self::send_rendered_control`] of a reply queued after the items of `streams`.
    fn send_ordered_rendered_control(
        &self,
        streams: &[OutboundStream],
        tabs_projected: bool,
        render: impl FnOnce(&RenderService) -> std::io::Result<Arc<BudgetedText>>,
    ) -> std::io::Result<()> {
        self.send_projected_control(tabs_projected, render, |sink, text| {
            if streams.is_empty() {
                sink.send_control(text)
            } else {
                sink.send_control_after(text, streams)
            }
        })
    }

    fn send_projected_control(
        &self,
        tabs_projected: bool,
        render: impl FnOnce(&RenderService) -> std::io::Result<Arc<BudgetedText>>,
        send: impl FnOnce(&dyn MessageSink, Arc<BudgetedText>) -> std::io::Result<()>,
    ) -> std::io::Result<()> {
        if !self.is_open() {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "connection closed"));
        }
        let result = render(&self.render_service).and_then(|text| {
            let text = if tabs_projected { text } else { self.project_conversation_tabs(text)? };
            let text = self.project_api_revision(text)?;
            let text = self.mark_reply(text);
            send(self.sink.as_ref(), text)
        });
        if result.is_err() {
            self.close();
        }
        result
    }

    /// Marks `text` as the reply of the request this thread handles for this connection, if it
    /// handles one and no other connection shares the text (diagnostics/request_log.rs).
    fn mark_reply(&self, mut text: Arc<BudgetedText>) -> Arc<BudgetedText> {
        if let Some(unique) = Arc::get_mut(&mut text)
            && unique.reply.is_none()
        {
            unique.reply =
                crate::diagnostics::request_log::reply_mark(&self.open, unique.text.len());
        }
        text
    }

    pub(super) fn send_serialized_control(&self, text: Arc<BudgetedText>) -> std::io::Result<()> {
        if !self.is_open() {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "connection closed"));
        }
        let result = self
            .project_conversation_tabs(text)
            .and_then(|text| self.project_api_revision(text))
            .and_then(|text| self.sink.send_control(self.mark_reply(text)));
        if result.is_err() {
            self.close();
        }
        result
    }

    pub(super) fn is_open(&self) -> bool {
        self.open.load(Ordering::Acquire) && self.sink.is_open()
    }

    /// The lines this connection wrote so far, in socket order (``MessageSink::lines_written``).
    /// Read before a command reads state, it is the read barrier the reply names (#32408).
    pub(super) fn lines_written(&self) -> Option<u64> {
        self.sink.lines_written()
    }

    pub(super) fn set_write_timeout(&self, timeout: Option<Duration>) -> std::io::Result<()> {
        self.sink.set_write_timeout(timeout)
    }

    pub(super) fn flush_control(&self, timeout: Duration) -> std::io::Result<()> {
        if !self.is_open() {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "connection closed"));
        }
        let result = self.sink.flush_control(timeout);
        if result.is_err() {
            self.abort();
        }
        result
    }

    /// Fires `interrupt` when this writer closes (at once if it is closed).
    pub(super) fn register_interrupt(&self, interrupt: &Arc<StreamInterrupt>) {
        self.closed.register(interrupt);
        if !self.is_open() {
            interrupt.fire();
        }
    }

    pub(super) fn register_wait_wakeup(&self, wake: &Arc<ResourceWaitWake>) {
        let mut wakeups = self.wait_wakeups.lock().recover_poison();
        wakeups.retain(|registered| registered.strong_count() > 0);
        if self.is_open() {
            wakeups.push(Arc::downgrade(wake));
        } else {
            drop(wakeups);
            wake.notify();
        }
    }

    pub(super) fn close_with(&self, preserve_control: bool) {
        if self.open.swap(false, Ordering::AcqRel) {
            let wakeups = std::mem::take(&mut *self.wait_wakeups.lock().recover_poison());
            for wake in wakeups.into_iter().filter_map(|wake| wake.upgrade()) {
                wake.notify();
            }
            self.closed.fire();
            if preserve_control {
                self.sink.close_after_control();
            } else {
                self.sink.close();
            }
        }
    }

    pub(super) fn abort(&self) {
        if self.open.swap(false, Ordering::AcqRel) {
            let wakeups = std::mem::take(&mut *self.wait_wakeups.lock().recover_poison());
            for wake in wakeups.into_iter().filter_map(|wake| wake.upgrade()) {
                wake.notify();
            }
            self.closed.fire();
        }
        self.sink.abort();
    }

    pub(super) fn close_after_control(&self) {
        self.close_with(true);
    }

    pub(super) fn close(&self) {
        self.close_with(false);
    }
}
