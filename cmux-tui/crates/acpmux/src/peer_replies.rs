//! Part of `Peer` (`peer.rs`): what the link reads out of a peer's watch and attach replies.

use super::{is_mirrored_session, row_text};
use crate::rpc::RpcError;
use acpmux_list_types::resume::ResumeErrorClass;
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

/// The chats a reconnect replays from their cursor. A cursor still at 0 has no baseline yet
/// unless a page settled it (`baselined`: the chat held nothing then); one with none (its first
/// attach did not answer, or an older peer gave no `pageThrough`) would send its whole history
/// again as live events if replayed, so it is attached without history after connect.
pub(crate) fn replayable(
    cursors: &HashMap<String, u64>,
    baselined: &HashSet<String>,
) -> Vec<(String, u64)> {
    cursors
        .iter()
        .filter(|(sid, c)| **c > 0 || baselined.contains(*sid))
        .map(|(sid, c)| (sid.clone(), *c))
        .collect()
}

/// The greatest event sequence an `_acpmux/attach` page holds, if it holds any.
pub(crate) fn page_max_seq(page: &Value) -> Option<u64> {
    page.get("events")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|e| e.get("seq").and_then(Value::as_u64))
        .max()
}

/// Whether the peer itself refused an attach (`Peer::attach_hidden`): the chat is not there, or
/// the peer takes no such request. The link's own failures (dropped, timed out, too large, a
/// full queue) are internal errors or carry `peer_unreachable` / `peer_disconnected`, never
/// these codes.
pub(crate) fn refuses_attach(e: &RpcError) -> bool {
    matches!(e.code, -32002 | -32601 | -32602)
}

/// What a failed attach of a peer's chat means to its resume (`acpmux_list_types::resume`), by
/// code and `data.reason`, never by message text. A refusal ([`refuses_attach`]) is never tried
/// again: `-32002` is `not_found` (no session matches on the peer: the chat is gone there, so
/// its cursor names nothing), and `-32601` / `-32602` say the peer takes no such attach. A wait
/// past its deadline is `deadline_exceeded`; a link that dropped or took no new request is
/// `peer_unreachable` / `peer_disconnected`. Both of those are tried again on the same link
/// ([`ATTACH_RETRY_AFTER`]), as is anything else the link failed with.
pub(crate) fn attach_failure_class(e: &RpcError) -> ResumeErrorClass {
    match e.code {
        -32002 => ResumeErrorClass::GapTooOld,
        -32601 | -32602 => ResumeErrorClass::Unknown,
        _ => match e.data.as_ref().and_then(|d| d.get("reason")).and_then(Value::as_str) {
            Some("deadline_exceeded") => ResumeErrorClass::DeadlineExceeded,
            Some("peer_unreachable" | "peer_disconnected") => ResumeErrorClass::Transient,
            _ => ResumeErrorClass::Unknown,
        },
    }
}

/// The list position an `_acpmux/watch` reply is current to (`hub/row_log.rs`): its
/// `listEpoch` and `listSeq`; None from a peer that keeps no row log.
pub(crate) fn list_position(reply: &Value) -> Option<(String, u64)> {
    let epoch = reply.get("listEpoch").and_then(Value::as_str)?;
    Some((epoch.to_owned(), reply.get("listSeq").and_then(Value::as_u64)?))
}

/// The peer's own ids of the rows a follow says went, without the rows it mirrors.
pub(crate) fn gone_ids(reply: &Value) -> Vec<String> {
    let gone = reply.get("gone").and_then(Value::as_array).into_iter().flatten();
    gone.filter(|row| row.get("peer").is_none_or(Value::is_null))
        .filter_map(|row| row.get("sessionId").and_then(Value::as_str).map(str::to_owned))
        .collect()
}

/// The sessions an `_acpmux/watch` reply lists, without the rows the peer itself mirrors, each
/// as its text: no row is copied as a `Value`.
pub(crate) fn watch_sessions(reply: &Value) -> Vec<Arc<str>> {
    reply
        .get("sessions")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|session| session.is_object() && !is_mirrored_session(session))
        .map(row_text)
        .collect()
}

/// Only the first snapshot on a link supplies an attach baseline. Later live frames win,
/// including a withdrawal read before an older attach reply reaches its waiting task.
pub(crate) fn attach_presence_baseline(page: &Value) -> Option<Value> {
    let note = page.get("presence")?;
    note.get("sessionId")?.as_str()?;
    note.get("participants")?.as_array()?;
    Some(note.clone())
}
