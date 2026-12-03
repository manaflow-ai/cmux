//! `_acpmux/sessions`'s params and result (also `_acpmux/watch`'s page fields and reply), apart
//! from `session.rs`'s other session shapes; `session.rs` re-exports them.

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use super::session::SessionSummary;

/// Also the page fields of `_acpmux/watch` (`hub::session_pages`).
#[derive(Debug, Clone, Default, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(deny_unknown_fields)]
pub struct SessionsParams {
    /// Include tool inventories explicitly; default census rows omit them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub with_tools: Option<bool>,
    /// `_acpmux/sessions` only: read each chat's usage from its harness's records first
    /// (`usageStats`; at most one read every 5 s, waited for at most 750 ms). Without it the
    /// rows carry what the last read found.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage: Option<bool>,
    /// Page size, at least 1. Without it the reply is the whole list.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 1))]
    pub limit: Option<u64>,
    /// A previous reply's `nextCursor`: the page starts after that session.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cursor: Option<String>,
    /// `_acpmux/sessions` only (a watch refuses it): only the sessions this acpmux peer owns
    /// (its name, e.g. `huge-blue`). Empty is no filter.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer: Option<String>,
    /// `_acpmux/sessions` only (a watch refuses it): only the sessions in this status
    /// (`running`, `ready`, `idle`, `waiting`, `closed`). Empty is no filter.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<String>,
    /// `_acpmux/sessions` only: exclude peer sessions before pagination.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_only: Option<bool>,
    /// `_acpmux/sessions` only (a watch refuses it): exclude side chats (a `side` tag) and
    /// sessions another chat's agent started (`spawnedBy`, `startedBy`) before pagination: the
    /// chats a list shows on their own (capability `session-list-top-level-v1`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub top_level_only: Option<bool>,
    /// `_acpmux/sessions` only: `sessionId` orders by immutable ID for complete scans.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub order_by: Option<String>,
    /// `_acpmux/sessions` only: exclude these statuses before pagination.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exclude_status: Option<Vec<String>>,
    /// `_acpmux/sessions` only (a watch refuses it): only the sessions with a pending permission
    /// or question, local and peer, summarized alone and answered without the list's pace.
    /// Takes no other filter; the reply is never paged (capability `session-list-pending-v1`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_only: Option<bool>,
    /// `_acpmux/sessions` only (a watch refuses it): only the chats with every word of it (any
    /// case and order) in their title, last prompt, folder or harness, before pagination, in the
    /// list's order (capability `session-list-query-v1`). Empty is no filter.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub query: Option<String>,
    /// `_acpmux/sessions` only (a watch refuses it): `true` only the chats archived on this
    /// machine (an `archived` tag), `false` only the others, before pagination (capability
    /// `session-list-query-v1`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub archived: Option<bool>,
    /// `_acpmux/sessions` only (a watch refuses it), with `limit` (at most 4096): the page's ids
    /// alone, in its order, as `sessionIds` with `more` and `nextCursor`, no row built or sent
    /// (capability `session-list-query-v1`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ids_only: Option<bool>,
    /// `_acpmux/sessions` only (a watch refuses it): the rows of these chats alone (1 to 64 ids),
    /// newest first, with the ids it has no row for as `missing`; takes `localOnly` and no other
    /// filter, page or `withTools`, and has no cursor (capability `session-list-ids-v1`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ids: Option<Vec<String>>,
}

#[derive(Debug, Clone, Serialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct SessionsResult {
    /// Local and peer sessions, newest first, then by `sessionId`.
    pub sessions: Vec<SessionSummary>,
    /// With `limit`: the cursor for the next page, null when the list is
    /// done. Absent without `limit`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<Option<String>>,
    /// A watch's reply: the list position it is current to (`hub/row_log.rs`). Every change after
    /// it reaches the watcher as a `session_changed` with a higher `listSeq`; a row replaces the
    /// one held only when its position is not lower.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub list_seq: Option<u64>,
    /// With `listSeq`: this daemon run's id for list positions.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub list_epoch: Option<String>,
    /// A watch that sent `afterSeq`: `sessions` holds only the rows changed since, and `gone` the
    /// rows that went; the client's other rows stand.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub follow: Option<bool>,
    /// With `follow`: cut at the page's size; `listSeq` is the last position it holds, and the
    /// client follows again from there.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub more: Option<bool>,
    /// With `idsOnly`: the page's ids, in its order (`sessions` is then empty); `more` says
    /// whether its `nextCursor` reads more.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_ids: Option<Vec<String>>,
    /// With `ids`: the ids asked that this daemon has no row for (a chat purged, or never
    /// listed here), in the order asked.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub missing: Option<Vec<String>>,
    /// With `follow`: the rows that went since `afterSeq`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gone: Option<Vec<GoneRow>>,
    /// A watch whose `afterSeq` the log could not follow (another daemon run, or older than its
    /// oldest removal): this is the list's first page, and the client drops the rows it held.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reset: Option<bool>,
}

/// A row that left the list since a follow's cursor.
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct GoneRow {
    pub session_id: String,
    /// The peer a remote session ran on.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer: Option<String>,
}
