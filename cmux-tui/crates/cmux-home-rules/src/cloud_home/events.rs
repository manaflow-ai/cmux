//! A cloud conversation event's effect on a head (`CloudHomeSource.apply(_ changed:)`) and a socket
//! state report's effect on the subscriptions (`apply(_ report:)`).

use crate::ops::{self, OpError};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// The head's fields an event reads (`ConversationSummary`).
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Head {
    #[serde(default)]
    pub last_seq: u64,
    #[serde(default)]
    pub rev: u64,
    /// Seconds since 1970.
    #[serde(default)]
    pub updated_at: f64,
    /// The account's own read cursor, when the head has one for the reader.
    #[serde(default)]
    pub read_cursor: Option<u64>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MessageFacts {
    pub seq: u64,
    /// Seconds since 1970.
    pub created_at: f64,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChangedRequest {
    /// message, messageUpdated, readCursor, conversation or unknown.
    pub change: String,
    /// The conversation belongs to this account's generation (`known`).
    pub known: bool,
    /// And UserDO has not taken it out of the inbox (`mayShow`).
    pub may_show: bool,
    pub rev: u64,
    /// The kept head; absent when none is kept.
    #[serde(default)]
    pub head: Option<Head>,
    #[serde(default)]
    pub message: Option<MessageFacts>,
    /// A read cursor change's seq.
    #[serde(default)]
    pub seq: Option<u64>,
}

/// The fields to set on the kept head.
#[derive(Debug, Default, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Patch {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_seq: Option<u64>,
    /// The head's last message becomes the event's message.
    pub last_message: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<f64>,
    pub rev: u64,
    /// The reader's cursor after the event.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub read_cursor: Option<u64>,
}

#[derive(Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ChangedReply {
    /// `drop` (nothing changes), `message` (publish the message) or `changed` (publish the joined head).
    pub action: &'static str,
    /// Lay this over the kept head.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub patch: Option<Patch>,
    /// The kept head becomes the event's own summary (a `conversation` change).
    pub replace_head: bool,
}

const fn drop_reply() -> ChangedReply {
    ChangedReply { action: "drop", patch: None, replace_head: false }
}

/// What the event does to the head and what it publishes.
pub fn changed(req: ChangedRequest) -> ChangedReply {
    if !req.known {
        return drop_reply();
    }
    match req.change.as_str() {
        "message" | "messageUpdated" => {
            let Some(head) = req.head else {
                return ChangedReply { action: "message", patch: None, replace_head: false };
            };
            let mut patch = Patch { rev: head.rev.max(req.rev), ..Patch::default() };
            if let Some(message) = req.message
                && message.seq >= head.last_seq
            {
                patch.last_seq = Some(message.seq);
                patch.last_message = true;
                patch.updated_at = Some(head.updated_at.max(message.created_at));
            }
            ChangedReply { action: "message", patch: Some(patch), replace_head: false }
        }
        "readCursor" => {
            let (true, Some(head)) = (req.may_show, req.head) else {
                return drop_reply();
            };
            let cursor = head.read_cursor.unwrap_or(0).max(req.seq.unwrap_or(0));
            let patch =
                Patch { rev: head.rev.max(req.rev), read_cursor: Some(cursor), ..Patch::default() };
            ChangedReply { action: "changed", patch: Some(patch), replace_head: false }
        }
        "conversation" if req.may_show => {
            ChangedReply { action: "changed", patch: None, replace_head: true }
        }
        "unknown" => {
            let (true, Some(head)) = (req.may_show, req.head) else {
                return drop_reply();
            };
            let patch = Patch { rev: head.rev.max(req.rev), ..Patch::default() };
            ChangedReply { action: "changed", patch: Some(patch), replace_head: false }
        }
        _ => drop_reply(),
    }
}

/// `cloud_home.changed {change, known, mayShow, rev, head?, message?, seq?}` →
/// `{action, patch?, replaceHead}`.
pub fn changed_op(request: &Value) -> Result<Value, OpError> {
    ops::reply(&changed(ops::parse(request)?))
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReportRequest {
    /// live, disconnected, closed, ...
    pub state: String,
    pub scope: String,
    #[serde(default)]
    pub conversation: Option<String>,
    /// The conversation has a subscription here.
    #[serde(default)]
    pub subscribed: bool,
}

#[derive(Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ReportReply {
    /// Intents wait for the cloud to be reachable again.
    pub degraded: bool,
    /// A socket is live: the cloud is reachable.
    pub reached: bool,
    /// `none`, `close` (the owner refused the socket: forget the target, mark it closed) or
    /// `set` (the target's state is the report's, set by an event).
    pub target: &'static str,
}

/// A socket state report.
pub fn report(req: &ReportRequest) -> ReportReply {
    let target = if req.scope == "conversation" && req.conversation.is_some() && req.subscribed {
        if req.state == "closed" { "close" } else { "set" }
    } else {
        "none"
    };
    ReportReply { degraded: req.state == "disconnected", reached: req.state == "live", target }
}

/// `cloud_home.report {state, scope, conversation?, subscribed}` → `{degraded, reached, target}`.
pub fn report_op(request: &Value) -> Result<Value, OpError> {
    ops::reply(&report(&ops::parse(request)?))
}
