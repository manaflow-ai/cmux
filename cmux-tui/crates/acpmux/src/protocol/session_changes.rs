//! Retry, sessions list, usage, and session-change wire shapes (re-exported from `protocol::session`).

#[cfg(any(test, feature = "protocol-ir"))]
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::Value;

#[cfg(any(test, feature = "protocol-ir"))]
use super::require_all;
use super::session::{SessionSummary, UsageStats};

/// An automatic retry of a failed turn that waits (`hub/auto_resume.rs`): attempt `attempt`
/// of `of`, at `nextAt` (epoch ms). It sends the prompt `promptId~resume-<attempt>` in the same
/// session, for the cut turn `turnId`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "camelCase")]
#[cfg_attr(any(test, feature = "protocol-ir"), schemars(transform = require_all))]
pub struct RetrySummary {
    pub attempt: u64,
    pub of: u64,
    pub reason: RetryReason,
    pub next_at: u64,
    pub prompt_id: String,
    pub turn_id: String,
}

/// Why a turn is retried (`hub::turn_errors::resume_cause`): the provider or the gateway had no
/// capacity (HTTP 503 or 529, overloaded, no account free), the account hit its usage or rate
/// limit (`rate_limit`, HTTP 429: the chat holds every turn until the reset, `hub/rate_hold.rs`),
/// the connection dropped, the agent process died mid-turn, the chat outgrew its model's
/// context window (`context`: it is compacted, then continued at once), or the machine's disk
/// was full (`disk`: it goes on once space is free again).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "snake_case")]
pub enum RetryReason {
    Capacity,
    RateLimit,
    Transport,
    AgentExited,
    Context,
    Disk,
}

impl RetryReason {
    /// The reason `resume_cause` names, if it is one.
    pub fn from_cause(cause: &str) -> Option<Self> {
        match cause {
            "capacity" => Some(Self::Capacity),
            "rate_limit" => Some(Self::RateLimit),
            "transport" => Some(Self::Transport),
            "agent_exited" => Some(Self::AgentExited),
            "context" => Some(Self::Context),
            "disk" => Some(Self::Disk),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Capacity => "capacity",
            Self::RateLimit => "rate_limit",
            Self::Transport => "transport",
            Self::AgentExited => "agent_exited",
            Self::Context => "context",
            Self::Disk => "disk",
        }
    }
}

/// `_acpmux/retry` (the Retry button, `acpmux retry`): retry the chat's failed last turn now,
/// in the same session (`hub/auto_resume/retry_turn.rs`).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "camelCase")]
// skew: strict schema only: keeps the web param type closed; serde ignores new fields
#[cfg_attr(any(test, feature = "protocol-ir"), schemars(deny_unknown_fields))]
pub struct RetryParams {
    /// The chat's id, name or unique prefix.
    pub session_id: String,
    /// One of the chat's failed subagents to resume instead, by its id or agent id
    /// (`hub/subagent_retry_manual.rs`), never taken as the chat's own turn.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subagent_id: Option<String>,
}

/// What `_acpmux/retry` sent: the prompt `promptId` (for the chat's turn `P~resume-n`, the next
/// attempt of the failed prompt; for a subagent `subagent-retry-<tool>-<attempt>-<ms>`) and the turn
/// it started.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "camelCase")]
pub struct RetryResult {
    pub prompt_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    pub kind: RetryKind,
}

/// What `_acpmux/retry` retried: the chat's own turn, or one of its subagents.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "snake_case")]
pub enum RetryKind {
    Turn,
    Subagent,
}

/// Also the page fields of `_acpmux/watch` (`hub::session_pages`).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "camelCase")]
// skew: strict schema only: keeps the web param type closed; serde ignores new fields
#[cfg_attr(any(test, feature = "protocol-ir"), schemars(deny_unknown_fields))]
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
    #[cfg_attr(any(test, feature = "protocol-ir"), schemars(range(min = 1)))]
    pub limit: Option<u64>,
    /// A previous reply's `nextCursor`: the page starts after that session.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cursor: Option<String>,
    /// `_acpmux/sessions` only (a watch refuses it): only the sessions this acpmux peer owns
    /// (its name, e.g. `workstation`). Empty is no filter.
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
}

/// `_acpmux/usage` (capability `session-usage-v1`): what Session Info's Usage reads.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "camelCase")]
// skew: strict schema only: keeps the web param type closed; serde ignores new fields
#[cfg_attr(any(test, feature = "protocol-ir"), schemars(deny_unknown_fields))]
pub struct UsageParams {
    /// The `digest` of the last reply the client holds: while the stats read the same, the reply
    /// is `{digest, unchanged: true}` and carries none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub known: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "camelCase")]
pub struct UsageResult {
    /// Names what `usage` holds: equal digests, equal stats (within one daemon run).
    pub digest: String,
    /// Every listed chat that reports usage, its `usageStats` by the `sessionId` its row lists it
    /// under (this daemon's chats and the peers' rows). Absent with `unchanged`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage: Option<std::collections::BTreeMap<String, UsageStats>>,
    /// `known` is `digest`: the client's stats stand.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub unchanged: Option<bool>,
}

#[derive(Debug, Clone, Serialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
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
    /// With `follow`: the rows that went since `afterSeq`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gone: Option<Vec<GoneRow>>,
    /// A watch whose `afterSeq` the log could not follow (another daemon run, or older than its
    /// oldest removal): this is the list's first page, and the client drops the rows it held.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reset: Option<bool>,
}

/// A row that left the list since a follow's cursor.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "camelCase")]
pub struct GoneRow {
    pub session_id: String,
    /// The peer a remote session ran on.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer: Option<String>,
}

/// A purged session: only its id is left.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "camelCase")]
pub struct PurgedSession {
    pub session_id: String,
}

#[derive(Debug, Clone, Serialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(untagged)]
pub enum ChangedSession {
    Summary(Box<SessionSummary>),
    Purged(PurgedSession),
}

/// To watchers when a session changed: its new summary (only its id when
/// purged), the coarse `kind` and the log record behind it.
#[derive(Debug, Clone, Serialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "camelCase")]
pub struct SessionChanged {
    pub session_id: String,
    pub session: ChangedSession,
    /// The record kind, or `queue`, `permission_resolved` or `purged`.
    pub kind: String,
    pub record_kind: String,
    pub seq: u64,
    /// The peer a remote session runs on.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub peer: Option<String>,
    /// The list position this change took (`hub/row_log.rs`): the client's cursor for
    /// `_acpmux/watch {afterSeq}` is the highest it applied.
    pub list_seq: u64,
    /// To a connection that asked for patches (`initialize` `_meta.acpmux.sessionChangedDelta`):
    /// this row's number among the chat's rows it heard; the next `_acpmux/session_patch` of the
    /// chat applies to it (`server/session_patch.rs`). Absent for every other connection.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub row_seq: Option<u64>,
}

/// To a connection that asked for patches (`initialize` `_meta.acpmux.sessionChangedDelta`), in
/// place of a `_acpmux/session_changed` once it holds the chat's row: only what changed
/// (`server/session_patch.rs`). `patch` is a JSON merge patch (RFC 7386; `null` removes a key)
/// of the row it holds at `baseRowSeq`, in which `{"$splice": [from, keep, items]}` stands for
/// an array that is `held[from..from + keep]` then `items`; the result is the row at `rowSeq`.
#[derive(Debug, Clone, Serialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "camelCase")]
pub struct SessionPatch {
    pub session_id: String,
    /// A peer's chat: the id its row has here.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub qualified_session_id: Option<String>,
    pub patch: Value,
    pub row_seq: u64,
    pub base_row_seq: u64,
    /// As `session_changed`'s.
    pub kind: String,
    pub record_kind: String,
    pub seq: u64,
    /// The peer a remote session runs on.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub peer: Option<String>,
    pub list_seq: u64,
}

/// To a watcher that asked for batches (`initialize` `_meta.acpmux.peerRowBatches`), in place of
/// one `_acpmux/session_changed` per row: `count` rows of `peer` changed or left at once (a peer's
/// list). Their list positions are consecutive, after `afterSeq` and up to `listSeq`; a client
/// reads them with `_acpmux/watch {afterSeq, listEpoch}` from a cursor no higher than `afterSeq`,
/// and keeps its cursor at most `afterSeq` until a list or follow current to `listSeq` is in.
#[derive(Debug, Clone, Serialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "camelCase")]
pub struct PeerRowsChanged {
    pub peer: String,
    pub count: u64,
    pub after_seq: u64,
    pub list_seq: u64,
}

/// Who put a queued prompt in the queue ([`of`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "snake_case")]
pub enum QueueOrigin {
    /// The person typed it: the composer's steer rows.
    Person,
    /// Another agent's message, or acpmux's notice or digest of such messages.
    Agent,
    /// acpmux's own prompt to the chat's agent: no steer row and none of the person's actions.
    Acpmux,
}
