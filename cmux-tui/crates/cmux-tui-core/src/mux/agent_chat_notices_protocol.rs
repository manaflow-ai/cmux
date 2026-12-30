//! Wire helpers for the agent chat notices acpmux watch: cursor follow, server-side
//! session-list filters/field projection, peer-batch debt tracking, and stale-push gating.

use std::io::Write;
use std::os::unix::net::UnixStream;

use serde_json::{Value, json};

use super::{Chat, PAGE_SESSIONS};

/// The `initialize` capability of an acpmux that stamps each list change with a position
/// (`listSeq`) and answers `_acpmux/watch {afterSeq}` with what changed since (acpmux
/// `hub/row_log.rs`). acpmux's capability, read from its reply: cmux-tui's `identify` does not
/// advertise it, so it is not named as one of cmux-tui's `*_CAPABILITY` constants.
pub(super) const ACPMUX_LIST_FOLLOW: &str = "session-list-follow-v1";
pub(super) const ACPMUX_LIST_FILTERS: &str = "session-list-filters-v1";

/// Every top-level session summary field read by `agent_chat_notices` and `chat_index`.
/// Passing this to `_acpmux/watch` and `_acpmux/sessions` drops multi-megabyte unused fields
/// (`coldArchive`, `enforcement`, `sessionReceipt`, `lastPrompt`, `mcpServers`, `close`, etc.).
pub(super) const NOTICE_SESSION_FIELDS: [&str; 27] = [
    "sessionId",
    "peer",
    "status",
    "displayName",
    "title",
    "name",
    "harness",
    "family",
    "cwd",
    "parent",
    "lane",
    "tags",
    "waitingOn",
    "indicator",
    "unread",
    "unreadTurns",
    "lastTurn",
    "subagentsWorkingSince",
    "lastMessage",
    "lastSeq",
    "pullRequests",
    "createdAt",
    "updatedAt",
    "usageStats",
    "usageLimits",
    "gitBranch",
    "preview",
];

/// The highest list position the watch applied, and the acpmux run it counts in. Kept across
/// reconnects: a reconnect, or a watch acpmux says lagged, reads the rows changed since it
/// instead of the whole list. Leo, 2026-11-12: "it's unacceptable to be having so many of these
/// connectivity issues".
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct ListCursor {
    pub(super) epoch: String,
    pub(super) seq: u64,
}

/// The watch request with `id`: the list's first page, or the rows changed after `cursor`.
pub(super) fn watch_request(id: u64, cursor: Option<&ListCursor>) -> Value {
    let params = match cursor {
        Some(cursor) => json!({"enabled": true, "limit": PAGE_SESSIONS,
            "afterSeq": cursor.seq, "listEpoch": cursor.epoch}),
        None => json!({"enabled": true, "limit": PAGE_SESSIONS, "fields": NOTICE_SESSION_FIELDS}),
    };
    json!({"jsonrpc": "2.0", "id": id, "method": "_acpmux/watch", "params": params})
}

/// Parameters for a follow-up `_acpmux/sessions` page after `_acpmux/watch`: when the daemon
/// advertises [`ACPMUX_LIST_FILTERS`], exclude closed sessions (neither `chat_index` nor notices
/// keep them; unlisted closed shares are still swept on list end) and project only
/// [`NOTICE_SESSION_FIELDS`].
pub(super) fn sessions_page_params(list_cursor: &str, can_filter: bool) -> Value {
    if can_filter {
        json!({
            "limit": PAGE_SESSIONS,
            "cursor": list_cursor,
            "excludeStatus": ["closed"],
            "fields": NOTICE_SESSION_FIELDS,
        })
    } else {
        json!({"limit": PAGE_SESSIONS, "cursor": list_cursor})
    }
}

/// Asks for the rows changed after `at` with the next request id; answers that id.
pub(super) fn ask_follow(
    writer: &mut UnixStream,
    last_id: &mut u64,
    at: &ListCursor,
) -> std::io::Result<u64> {
    *last_id += 1;
    writer.write_all(format!("{}\n", watch_request(*last_id, Some(at))).as_bytes())?;
    Ok(*last_id)
}

/// Whether acpmux's `initialize` reply names `capability`.
pub(super) fn has_capability(initialized: &Value, capability: &str) -> bool {
    initialized
        .pointer("/result/_meta/acpmux/capabilities")
        .and_then(Value::as_array)
        .is_some_and(|ids| ids.iter().any(|id| id == capability))
}

/// Whether acpmux's `initialize` reply names [`ACPMUX_LIST_FOLLOW`].
pub(super) fn follows(initialized: &Value) -> bool {
    has_capability(initialized, ACPMUX_LIST_FOLLOW)
}

/// The rows of the peer batches (`_acpmux/peer_rows_changed`, acpmux `hub/list_guard.rs`
/// `send_remote_batch`) no list or follow read on this connection holds yet: the position before
/// the first of them (`after`) and the last (`through`). acpmux sends a batch only to a client
/// that asked in its `initialize` (`peerRowBatches`), in place of a `session_changed` per row: a
/// peer's list of 400 rows was 400 notices ahead of every reply on the connection.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct OwedRows {
    after: u64,
    through: u64,
}

impl OwedRows {
    /// The rows owed once the batch `params` came too.
    pub(super) fn with(owed: Option<Self>, params: &Value) -> Option<Self> {
        let (Some(after), Some(through)) = (
            params.get("afterSeq").and_then(Value::as_u64),
            params.get("listSeq").and_then(Value::as_u64),
        ) else {
            return owed;
        };
        Some(match owed {
            Some(o) => Self { after: o.after.min(after), through: o.through.max(through) },
            None => Self { after, through },
        })
    }

    /// The rows owed after a reply current to `seq` came in, for a read of the rows changed after
    /// `from` (0 for a whole list): it holds the owed rows up to `seq` as they are now when it
    /// started at or below them, and none are owed once that reaches the last.
    pub(super) fn after_read(owed: Option<Self>, from: u64, seq: u64) -> Option<Self> {
        match owed {
            Some(o) if from <= o.after => {
                let after = o.after.max(seq);
                (after < o.through).then_some(Self { after, through: o.through })
            }
            other => other,
        }
    }

    /// A cursor position kept below the rows owed, so a follow from it reads them.
    pub(super) fn cap(owed: Option<Self>, seq: u64) -> u64 {
        owed.map_or(seq, |o| seq.min(o.after))
    }
}

/// Whether a `session_changed` is older than what the watch holds: its list position is lower
/// than the one the row came with, or than `floor`, the position of the list or follow last read
/// on this connection. That reply holds every change up to it, a chat's removal too, so a late
/// push from before it brings back no chat the reply left out.
pub(super) fn older_than_held(held: Option<&Chat>, floor: u64, params: &Value) -> bool {
    params
        .get("listSeq")
        .and_then(Value::as_u64)
        .is_some_and(|seq| held.map_or(floor, |chat| chat.list_seq.max(floor)) > seq)
}
