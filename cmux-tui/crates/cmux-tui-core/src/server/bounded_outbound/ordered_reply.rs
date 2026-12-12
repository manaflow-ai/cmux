//! A reply queued after its own command's events (Cmd-W option 4, server/message_writer.rs
//! `send_reply`): it goes into the stream queue right after the last item of its connection's
//! event streams, and counts against the control reserve.

use super::super::BudgetedText;
use super::super::OutboundStream;
#[cfg(test)]
use super::ControlOutbound;
use super::{BoundedOutbound, BoundedOutboundState, QueuedMessage, RegularOutbound};
use super::{OUTBOUND_CONTROL_BYTE_RESERVE, OUTBOUND_CONTROL_RESERVE};
use crate::panic_free::RecoverPoison;
use std::sync::Arc;

impl BoundedOutbound {
    /// [`Self::push_control`] of a reply that the writer takes right after the last item queued
    /// on any of `streams` (the events of its own command, server/message_writer.rs `send_reply`),
    /// still ahead of the items queued after those. With none queued it is plain control.
    pub(in crate::server) fn push_control_after(
        &self,
        text: Arc<BudgetedText>,
        streams: &[OutboundStream],
    ) -> std::io::Result<()> {
        let mut state = self.state.lock().recover_poison();
        let last = state.regular.iter().rposition(|queued| {
            !queued.control && streams.iter().any(|stream| stream.id == queued.stream.id)
        });
        let Some(last) = last else {
            Self::push_control_locked(&mut state, text)?;
            self.changed.notify_one();
            return Ok(());
        };
        Self::reserve_control_locked(&mut state, text.len())?;
        let stream = state.regular[last].stream.clone();
        state.regular.insert(
            last + 1,
            RegularOutbound { message: QueuedMessage::Line(text), stream, control: true },
        );
        self.changed.notify_one();
        Ok(())
    }

    /// Counts a control message of `bytes` against the control reserve, or refuses it.
    pub(super) fn reserve_control_locked(
        state: &mut BoundedOutboundState,
        bytes: usize,
    ) -> std::io::Result<()> {
        if state.closed {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "connection closed"));
        }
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
        Ok(())
    }

    /// The lines queued now, in the order the writer takes them, none taken.
    #[cfg(test)]
    pub(in crate::server) fn queued_lines(&self) -> Vec<String> {
        let state = self.state.lock().recover_poison();
        let line = |queued: &RegularOutbound| match &queued.message {
            QueuedMessage::Line(text) => Some(text.to_string()),
            QueuedMessage::Frame(_) => None,
        };
        let control = state.control.iter().filter_map(|item| match item {
            ControlOutbound::Text(text) => Some(text.to_string()),
            ControlOutbound::Flush(_) => None,
        });
        state
            .initial
            .iter()
            .filter_map(line)
            .chain(control)
            .chain(state.regular.iter().filter_map(line))
            .collect()
    }
}
