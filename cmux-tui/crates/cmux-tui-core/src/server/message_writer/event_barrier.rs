//! Causal daemon -> client write barrier helpers:
//! - [`SubscribeEventBarrier`]: tracks how far a connection's `mux-events-out` worker has drained
//!   its [`MuxEventReceiver`] mailbox and the highest outbound regular-queue sequence it pushed.
//! - [`resource_operation_needs_event_barrier`]: selects mutating v2 operations whose replies must
//!   wait behind their emitted mux events.
//! - Causal outbound queue, [`QueuedSink`], and [`MessageWriter`] helpers so control replies drain
//!   strictly behind regular-stream events pushed before them.

use super::super::BudgetedFrame;
use super::super::BudgetedText;
use super::super::MessageSink;
use super::super::MessageWriter;
use super::super::OUTBOUND_CONTROL_BYTE_RESERVE;
use super::super::OUTBOUND_CONTROL_RESERVE;
use super::super::OutboundStream;
use super::super::bounded_outbound::{
    BoundedOutbound, BoundedOutboundState, ControlOutbound, QueuedMessage, QueuedSink,
};
use crate::event_bus::MuxEventReceiver;
use crate::panic_free::RecoverPoison;
use crate::resource::ResourceOperation;
use serde::Serialize;
use serde_json::Value;
use std::sync::Arc;
use std::sync::Condvar;
use std::sync::Mutex;
use std::time::Duration;
use std::time::Instant;

/// Causal write barrier between a connection's control reply path and its
/// `mux-events-out` worker. Tracks how far the worker has drained its mailbox
/// and the highest regular-queue sequence it pushed so a command reply waits
/// for every event emitted before the reply and drains strictly behind them.
pub(in crate::server) struct SubscribeEventBarrier {
    receiver: MuxEventReceiver,
    stream_id: u64,
    state: Mutex<SubscribeEventBarrierState>,
    changed: Condvar,
}

#[derive(Default)]
struct SubscribeEventBarrierState {
    processed_through: u128,
    last_pushed_seq: u64,
    closed: bool,
}

impl SubscribeEventBarrier {
    pub(in crate::server) fn new(receiver: MuxEventReceiver, stream_id: u64) -> Arc<Self> {
        Arc::new(Self {
            receiver,
            stream_id,
            state: Mutex::new(SubscribeEventBarrierState {
                processed_through: 0,
                last_pushed_seq: 0,
                closed: false,
            }),
            changed: Condvar::new(),
        })
    }

    pub(in crate::server) fn note_processed(&self, drained_through: u128, pushed_seq: Option<u64>) {
        let mut state = self.state.lock().recover_poison();
        if drained_through > state.processed_through {
            state.processed_through = drained_through;
        }
        if let Some(seq) = pushed_seq
            && seq > state.last_pushed_seq
        {
            state.last_pushed_seq = seq;
        }
        drop(state);
        self.changed.notify_all();
    }

    pub(in crate::server) fn close(&self) {
        let mut state = self.state.lock().recover_poison();
        state.closed = true;
        drop(state);
        self.changed.notify_all();
    }

    /// Waits up to `timeout` for `mux-events-out` to finish processing every event
    /// pushed to its mailbox before this call, returning the `(stream_id, regular_seq)`
    /// fence for `send_control_after`, or `None` if no events were pushed or the
    /// stream closed/timed out.
    pub(in crate::server) fn wait(&self, timeout: Duration) -> Option<(u64, u64)> {
        let target = self.receiver.current_sequence();
        let deadline = Instant::now() + timeout;
        let mut state = self.state.lock().recover_poison();
        loop {
            if state.processed_through >= target {
                return (state.last_pushed_seq > 0)
                    .then_some((self.stream_id, state.last_pushed_seq));
            }
            if state.closed {
                return None;
            }
            let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                return (state.last_pushed_seq > 0)
                    .then_some((self.stream_id, state.last_pushed_seq));
            };
            let (next, _) = self.changed.wait_timeout(state, remaining).recover_poison();
            state = next;
        }
    }
}

pub(in crate::server) const fn resource_operation_needs_event_barrier(
    operation: ResourceOperation,
) -> bool {
    operation.is_mutation()
        && !matches!(
            operation,
            ResourceOperation::SessionShutdown
                | ResourceOperation::SessionEvents
                | ResourceOperation::SessionJournalSubscribe
                | ResourceOperation::TerminalAttach
                | ResourceOperation::BrowserAttach
                | ResourceOperation::SidebarViewAttach
                | ResourceOperation::CloudVmTunnelAttach
                | ResourceOperation::RequestCancel
                | ResourceOperation::StreamCancel
                | ResourceOperation::TerminalInputWrite
                | ResourceOperation::TerminalInputKeys
                | ResourceOperation::TerminalInputMouse
                | ResourceOperation::TerminalInputFocus
                | ResourceOperation::TerminalViewerResize
                | ResourceOperation::TerminalViewerRelease
                | ResourceOperation::TerminalViewportScroll
                | ResourceOperation::BrowserInputKey
                | ResourceOperation::BrowserInputText
                | ResourceOperation::BrowserInputMouse
                | ResourceOperation::BrowserInputWheel
                | ResourceOperation::BrowserViewerResize
                | ResourceOperation::BrowserViewerRelease
        )
}

impl BoundedOutbound {
    pub(in crate::server) fn push_regular_backpressured_seq(
        &self,
        text: Arc<BudgetedText>,
        stream: &OutboundStream,
    ) -> std::io::Result<u64> {
        self.push_backpressured(QueuedMessage::Line(text), stream)
    }

    pub(in crate::server) fn push_control_after(
        &self,
        text: Arc<BudgetedText>,
        after_regular: Option<(u64, u64)>,
    ) -> std::io::Result<()> {
        let mut state = self.state.lock().recover_poison();
        Self::push_control_locked_after(&mut state, text, after_regular)?;
        self.changed.notify_one();
        Ok(())
    }

    pub(in crate::server) fn push_control_locked_after(
        state: &mut BoundedOutboundState,
        text: Arc<BudgetedText>,
        after_regular: Option<(u64, u64)>,
    ) -> std::io::Result<()> {
        if state.closed {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "connection closed"));
        }
        let bytes = text.len();
        if state.control_messages >= OUTBOUND_CONTROL_RESERVE
            || bytes > OUTBOUND_CONTROL_BYTE_RESERVE.saturating_sub(state.control_bytes)
        {
            return Err(std::io::Error::new(
                std::io::ErrorKind::WouldBlock,
                "outbound control reserve overflowed",
            ));
        }
        state.control_messages += 1;
        state.control_bytes += bytes;
        state.control.push_back(ControlOutbound::Text { text, after_regular });
        Ok(())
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

    fn send_stream_backpressured_seq(
        &self,
        text: Arc<BudgetedText>,
        stream: &OutboundStream,
    ) -> std::io::Result<u64> {
        self.outbound.push_regular_backpressured_seq(text, stream)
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
        after_regular: Option<(u64, u64)>,
    ) -> std::io::Result<()> {
        self.outbound.push_control_after(text, after_regular)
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

impl MessageWriter {
    pub(in crate::server) fn set_event_barrier(&self, barrier: Arc<SubscribeEventBarrier>) {
        let mut slot = self.event_barrier.lock().recover_poison();
        if let Some(previous) = slot.replace(barrier) {
            previous.close();
        }
    }

    pub(in crate::server) fn clear_event_barrier(&self, barrier: &Arc<SubscribeEventBarrier>) {
        barrier.close();
        let mut slot = self.event_barrier.lock().recover_poison();
        if slot.as_ref().is_some_and(|current| Arc::ptr_eq(current, barrier)) {
            *slot = None;
        }
    }

    pub(in crate::server) fn wait_event_barrier(&self, timeout: Duration) -> Option<(u64, u64)> {
        if !self.is_open() {
            return None;
        }
        let barrier = self.event_barrier.lock().recover_poison().clone()?;
        barrier.wait(timeout)
    }

    pub(in crate::server) fn send_stream_backpressured_seq<T: Serialize + ?Sized>(
        &self,
        value: &T,
        stream: &OutboundStream,
    ) -> std::io::Result<u64> {
        if !self.is_open() {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "connection closed"));
        }
        let result = self
            .render_service
            .serialize(value)
            .and_then(|text| self.sink.send_stream_backpressured_seq(text, stream));
        if result.as_ref().is_err_and(|error| error.kind() != std::io::ErrorKind::WouldBlock) {
            stream.close();
        }
        result
    }

    pub(in crate::server) fn send_control_after<T: Serialize + ?Sized>(
        &self,
        value: &T,
        after_regular: Option<(u64, u64)>,
    ) -> std::io::Result<()> {
        self.send_control_with_room_by(value, None, after_regular)
    }

    #[cfg(test)]
    pub(in crate::server) fn send_control_value(&self, value: Value) -> std::io::Result<()> {
        self.send_control_value_after(value, None)
    }

    /// [`Self::send_control`] of a message that this call owns (a v2 response), fenced after
    /// `after_regular`. A connection that did not negotiate each tab capability gets its projection
    /// on the value, before the message's one text.
    pub(in crate::server) fn send_control_value_after(
        &self,
        mut value: Value,
        after_regular: Option<(u64, u64)>,
    ) -> std::io::Result<()> {
        let projection = self.tab_projection();
        if !projection.is_canonical() {
            projection.project(&mut value);
        }
        self.send_rendered_control(None, after_regular, true, |render| {
            render.serialize_control(&value)
        })
    }
}
