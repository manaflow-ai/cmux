//! Closing the translator's open text streams (its reply and its thought) and rows.
use super::{OwnedRow, State, Stream, input};
use crate::row::RowKind;

impl State {
    pub(super) fn close_stream(stream: &mut Option<Stream>, out: &mut input::Output<'_>) {
        if let Some(mut stream) = stream.take()
            && stream.row.open
        {
            stream.row.open = false;
            out.row(&stream.row);
        }
    }
    pub(super) fn close_row(row: &mut Option<OwnedRow>, out: &mut input::Output<'_>) {
        if let Some(mut row) = row.take() {
            row.open = false;
            out.row(&row);
        }
    }
    pub(super) fn close_text(&mut self, out: &mut input::Output<'_>) {
        if let Some(reply) = &self.reply {
            self.fold.reply(&reply.facts);
        }
        Self::close_stream(&mut self.reply, out);
        Self::close_stream(&mut self.thought, out);
    }
    pub(super) fn close_reply_for_work(&mut self, out: &mut input::Output<'_>) {
        if let Some(facts) = self.reply.as_ref().map(|reply| reply.facts.clone()) {
            self.fold.reply(&facts);
        }
        if let Some(reply) = &mut self.reply {
            if reply.row.open {
                reply.row.open = false;
                out.row(&reply.row);
            }
            reply.plain_next = true;
        }
    }
    /// A stretch of thought ends where a row of another kind starts (a call, a prompt, a notice),
    /// and where words go on, in a new row or one still open. Summarized thoughts carry no message
    /// id or segment, so their key never changes and nothing else closed the slot: one open row at
    /// the turn's top took every thought of the turn (cmux#86064). A thought's own continuation
    /// rows are made while its stream is out of the slot (`text`), so they never close it.
    pub(super) fn end_thought_before(&mut self, kind: RowKind, out: &mut input::Output<'_>) {
        if kind != RowKind::Thinking {
            Self::close_stream(&mut self.thought, out);
        }
    }
}
