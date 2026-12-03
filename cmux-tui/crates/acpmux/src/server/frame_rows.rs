//! Part of the server; see `server/mod.rs`. A watcher's sidebar rows, at most one per chat per
//! frame, and a new chat's first row in the place it stays.
//!
//! Leo: "the sidebar keeps redrawing adjusting things keep moving and getting added" and "if it
//! was going to go get sent down anyways why bother flickering the top".
//!
//! Before this, every logged record of a chat sent the watcher its whole row at once
//! (`_acpmux/session_changed`): a prompt is `user_message`, `turn_started` and `status` in the
//! same millisecond, three rows the app laid the sidebar out for. The queue only folds a chat's
//! older row into its newer one once the reader is 256 KiB behind (`outbound::COALESCE_FROM`),
//! never on a reader that keeps up; `held_rows.rs` holds only an attached chat's turn-opening
//! rows. And a new chat's first row was `created`, idle since its creation: the top of the idle
//! tier, then, a few milliseconds later, its prompt made it `working` and it moved to another
//! tier. Drawn, then moved.
//!
//! Now a row a watcher hears of a chat it has not attached waits for the end of its frame
//! ([`FRAME`], from the first row held): a newer row of the same chat takes its place (the row is
//! the chat as it is now, which the older would show anyway once applied), in the place the
//! first took. A new chat's `created` row that shows no turn waits up to [`FIRST_TURN`] for one,
//! so it is first drawn where it stays; a new chat no prompt follows is sent idle at that bound.
//!
//! A row never waits behind a later line of the same chat: an attached row, a purge (which drops
//! a held row never sent: a chat that came and went is not drawn), a cold-archive change and a
//! permission notice first send the chat's held row, and a turn's answer (`fanout::Flush`) sends
//! every row held. A peer daemon's link and a peer's rows go as before.

use super::{Conn, Hub, Message, method, outbound, session_patch};
use crate::no_panic::LockExt as _;
use serde_json::Value;
use std::sync::Arc;
use std::sync::Mutex as StdMutex;
use tokio::time::{Duration, Instant};

/// One frame: the rows of a chat that change within it go as one.
pub(super) const FRAME: Duration = Duration::from_millis(16);

/// How long a new chat's first row waits for its first turn to start.
pub(super) const FIRST_TURN: Duration = Duration::from_millis(150);

struct Pending {
    session_id: String,
    summary: Arc<Value>,
    full: bool,
    kind: String,
    record_kind: String,
    seq: u64,
    list_seq: u64,
    due: Instant,
}

#[derive(Default)]
pub(super) struct FrameRows(StdMutex<Vec<Pending>>);

/// Whether `conn` hears its unattached local rows a frame at a time: every watcher but another
/// daemon's link, whose rows feed its own watchers' frames.
pub(super) fn batches(conn: &Conn) -> bool {
    conn.origin != super::Origin::Peer && !super::view::a_link(conn)
}

/// A chat no turn has started in yet: its row shows no turn and no turn before.
fn before_first_turn(summary: &Value) -> bool {
    summary["turn"].is_null() && summary["turnCount"].as_u64().unwrap_or(0) == 0
}

impl FrameRows {
    /// Holds `summary` as the chat's row until its frame ends, in place of one held before.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn hold(
        &self,
        session_id: &str,
        summary: Arc<Value>,
        full: bool,
        kind: &str,
        record_kind: &str,
        seq: u64,
        list_seq: u64,
    ) {
        let now = Instant::now();
        let mut rows = self.0.lock_or_recover();
        let frame_end = rows.iter().map(|r| r.due).filter(|d| *d > now).min();
        let unstarted = before_first_turn(&summary);
        let wait = if record_kind == "created" && unstarted { FIRST_TURN } else { FRAME };
        match rows.iter_mut().find(|r| r.session_id == session_id) {
            Some(row) => {
                // A new chat's row goes with this frame once its first turn started, however
                // long it would have waited; a rename or a config change before it waits on.
                if !(row.kind == "created" && unstarted) {
                    row.due = row.due.min(now + FRAME);
                }
                row.summary = summary;
                row.full = full;
                // It is still the chat's first row to this watcher: `created`, as it was.
                if row.kind != "created" {
                    row.kind = kind.to_owned();
                }
                row.record_kind = record_kind.to_owned();
                row.seq = seq;
                row.list_seq = list_seq;
            }
            None => rows.push(Pending {
                session_id: session_id.to_owned(),
                summary,
                full,
                kind: kind.to_owned(),
                record_kind: record_kind.to_owned(),
                seq,
                list_seq,
                // Joins the frame already open, so a burst over many chats is one frame.
                due: match (wait == FRAME, frame_end) {
                    (true, Some(end)) => end,
                    _ => now + wait,
                },
            }),
        }
    }

    /// When the next held row is due, None with none held.
    pub(super) fn due(&self) -> Option<Instant> {
        self.0.lock_or_recover().iter().map(|r| r.due).min()
    }

    /// Drops the chat's held row, never sent.
    pub(super) fn drop_row(&self, session_id: &str) {
        self.0.lock_or_recover().retain(|r| r.session_id != session_id);
    }

    fn take(&self, which: impl Fn(&Pending) -> bool) -> Vec<Pending> {
        let mut rows = self.0.lock_or_recover();
        let (taken, kept) = std::mem::take(&mut *rows).into_iter().partition(|r| which(r));
        *rows = kept;
        taken
    }
}

/// Sends the rows whose frame ended, in the order they were first held.
pub(super) fn flush_due(conn: &Conn) {
    let now = Instant::now();
    send(conn, conn.frame_rows.take(|r| r.due <= now));
}

/// Sends every row held (a turn's answer goes after them).
pub(super) fn flush(_hub: &Hub, conn: &Conn) {
    send(conn, conn.frame_rows.take(|_| true));
}

/// Sends the chat's held row, ahead of a later line of the same chat.
pub(super) fn flush_session(conn: &Conn, session_id: &str) {
    send(conn, conn.frame_rows.take(|r| r.session_id == session_id));
}

fn send(conn: &Conn, rows: Vec<Pending>) {
    for row in rows {
        let notice = serde_json::json!({"sessionId": row.session_id, "kind": row.kind, "recordKind": row.record_kind, "seq": row.seq, "listSeq": row.list_seq});
        if session_patch::send_row(conn, &row.session_id, row.full, &row.summary, notice) {
            continue;
        }
        conn.send_row(
            &Message::notification(
                method::MUX_SESSION_CHANGED,
                super::held_rows::row_notice(
                    &row.session_id,
                    &row.summary,
                    &row.kind,
                    &row.record_kind,
                    row.seq,
                    row.list_seq,
                ),
            ),
            outbound::Row::Latest(Arc::from(row.session_id.as_str())),
        );
    }
}
