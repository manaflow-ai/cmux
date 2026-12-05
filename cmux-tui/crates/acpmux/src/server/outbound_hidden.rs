//! Hidden-page list-notice pausing on `Outbound`: suppresses other chats' list notices while a
//! page is hidden so they never accumulate in the outbound queue or trigger `shed_list_notices`.

use super::{
    LIST_NOTICE_PREFIX, LIST_SHEDS, Lane, Line, Needs, Outbound, Row, Shared, State, lag_marker,
};
use std::collections::VecDeque;
use std::sync::atomic::Ordering;

/// The start of a delta list notice's line (`session_patch.rs`).
pub(super) const LIST_PATCH_PREFIX: &str =
    r#"{"jsonrpc":"2.0","method":"_acpmux/session_patch","params":"#;
/// The start of a batched peer-row list notice's line (`delivery.rs`).
pub(super) const PEER_ROWS_CHANGED_PREFIX: &str =
    r#"{"jsonrpc":"2.0","method":"_acpmux/peer_rows_changed","params":"#;

/// Whether `line` is another chat's list notice that may be suppressed while a page is hidden or
/// shed when a list reader falls behind. An attached chat's own row (`Row::Attached`) is never one.
pub(super) fn is_other_list_notice(line: &Line) -> bool {
    if matches!(line.row, Row::Attached) {
        return false;
    }
    line.lag_marker > 0
        || matches!(line.row, Row::Latest(_))
        || line.text.starts_with(LIST_NOTICE_PREFIX)
        || line.text.starts_with(LIST_PATCH_PREFIX)
        || line.text.starts_with(PEER_ROWS_CHANGED_PREFIX)
}

impl Outbound {
    /// Pauses or resumes pushing other chats' list updates on this queue (a hidden page).
    ///
    /// When `paused` turns `true`, any other-chat list notices already queued in the bulk lane are
    /// evicted immediately (freeing their bytes without tripping `shed_list_notices`), and future
    /// ones are suppressed and counted until `paused` turns `false`. Returning to `false` returns
    /// the count of suppressed list notices so the caller can send one catch-up `_acpmux/lagged`.
    pub(in crate::server) fn set_list_paused(&self, paused: bool) -> u64 {
        let mut state = self.shared.lock();
        if paused {
            state.list_paused = true;
            let (mut freed, mut dropped) = (0usize, 0u64);
            let mut kept = VecDeque::with_capacity(state.queue.len());
            for line in std::mem::take(&mut state.queue) {
                if is_other_list_notice(&line) {
                    freed += line.text.len();
                    dropped += line.lag_marker.max(1);
                    state.unrow(&line);
                } else {
                    kept.push_back(line);
                }
            }
            state.queue = kept;
            if freed > 0 {
                let held = state.held.saturating_sub(freed);
                state.set_held(held);
            }
            state.list_paused_dropped += dropped;
            0
        } else {
            state.list_paused = false;
            std::mem::take(&mut state.list_paused_dropped)
        }
    }

    /// Whether other chats' list notices are currently suppressed on this queue.
    #[cfg(test)]
    pub(in crate::server) fn is_list_paused(&self) -> bool {
        self.shared.lock().list_paused
    }
}

impl Shared {
    /// Leaves the bulk lane's list notices out, and a lag marker from an earlier pass the reader
    /// has not taken yet, and queues one marker for all of them: true when that frees a quarter
    /// of `limit` (the queue's own bound, or the rows') and the marker and a line of `size` then
    /// fit both. Else changes nothing.
    pub(super) fn shed_list_notices(&self, state: &mut State, size: usize, limit: usize) -> bool {
        let shed = |line: &Line| is_other_list_notice(line);
        let (mut freed, mut dropped) = (0usize, 0u64);
        for line in state.queue.iter().filter(|l| shed(l)) {
            freed += line.text.len();
            // A marker from an earlier pass stands for the notices it counted.
            dropped += line.lag_marker.max(1);
        }
        let marker = lag_marker(dropped);
        if freed < limit / 4 || state.held - freed + marker.len() + size > self.bound {
            return false;
        }
        // A shed row is no longer queued ([`State::unrow`]); the rest keep their order.
        for line in std::mem::take(&mut state.queue) {
            if shed(&line) {
                state.unrow(&line);
            } else {
                state.queue.push_back(line);
            }
        }
        LIST_SHEDS.fetch_add(1, Ordering::Relaxed);
        tracing::warn!(
            who = %state.who,
            held = state.held,
            freed,
            dropped,
            bound = limit,
            "a connection's reader fell past its byte bound: its list notices are left out and it reads the list again"
        );
        let held = state.held - freed + marker.len();
        state.set_held(held);
        let needs = Needs {
            durable: self.raised.durable.load(Ordering::SeqCst),
            written: self.raised.written.load(Ordering::SeqCst),
        };
        let marker = Line { text: marker, needs, lag_marker: dropped, ..Line::default() };
        Self::queue_line(state, marker, Lane::Bulk);
        true
    }
}
