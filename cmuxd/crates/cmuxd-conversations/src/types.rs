//! Wire types, errors, persisted state structures, and broadcast events for `cmuxd-conversations`.

use cmux_conversation::{
    ConversationHead, Message, Origin, Reject, SearchReject, Summary, ThreadStatus,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashMap};

/// Default local human participant ID on this Mac/host.
pub const LOCAL_USER: &str = "user_local";
/// Maximum messages returned in a single snapshot/history/thread page.
pub const MAX_PAGE_MESSAGES: u32 = 500;
/// Default page size for `conversation-thread`.
pub const DEFAULT_THREAD_PAGE: u32 = 50;
/// Maximum rows returned by a single `home-inbox` range window.
pub const HOME_INBOX_WINDOW_MAX: u64 = 500;
/// Maximum ids accepted by a single `home-inbox` ids window.
pub const HOME_INBOX_IDS_MAX: usize = 64;
/// Maximum byte length of `conversation-inbox-op`'s optional `op_id`.
pub const INBOX_OP_ID_MAX: usize = 128;
/// Persisted snapshot filename inside the session state directory.
pub const CONVERSATIONS_SNAPSHOT_FILE: &str = "conversations.snapshot.json";

/// Capabilities genuinely implemented and verified by `cmuxd-conversations`.
pub const CONVERSATION_CAPABILITIES: &[&str] = &[
    "local-conversations-v1",
    "home-inbox-v1",
    "home-inbox-since-v1",
    "home-inbox-window-v1",
    "conversation-threads-v1",
    "conversation-thread-v1",
    "conversation-tree-v1",
    "conversation-thread-objects-v1",
    "conversation-search-v1",
    "conversation-draft-v1",
    "conversation-draft-events-v1",
    "conversation-inbox-state-v1",
    "conversation-inbox-op-once-v1",
    "conversation-person-credentials-v1",
];

/// Whether `participant` may hold a minted credential (`conversation-bind`):
/// an agent (`agent_*`), or another person (`user_*`, never `user_local`).
pub fn credentialed(participant: &str) -> bool {
    participant.starts_with("agent_")
        || (participant.starts_with("user_") && participant != LOCAL_USER)
}

/// Device participant IDs (`remote_*`) are reserved for pairing and refused on local writes.
pub fn is_device_id(participant: &str) -> bool {
    participant.starts_with("remote_")
}

/// Errors produced by `cmuxd-conversations`, carrying exact v12 wire codes & details.
#[derive(Debug, Clone)]
pub enum ConversationError {
    Rejected(Reject),
    IdempotencyConflict { conversation: Option<String> },
    SearchRejected(SearchReject),
    BadRequest(String),
    Forbidden(String),
    Internal(String),
}

impl ConversationError {
    pub fn error_code(&self) -> Option<&'static str> {
        match self {
            Self::Rejected(_) | Self::IdempotencyConflict { .. } | Self::SearchRejected(_) => {
                Some("conversation_rejected")
            }
            Self::Forbidden(_) => Some("forbidden"),
            Self::BadRequest(_) | Self::Internal(_) => None,
        }
    }

    pub fn reason(&self) -> Option<&'static str> {
        match self {
            Self::Rejected(r) => Some(r.code()),
            Self::IdempotencyConflict { .. } => Some(Reject::IdempotencyConflict.code()),
            Self::SearchRejected(r) => Some(r.code()),
            Self::BadRequest(_) | Self::Forbidden(_) | Self::Internal(_) => None,
        }
    }

    pub fn error_details(&self) -> Option<Value> {
        match self {
            Self::IdempotencyConflict {
                conversation: Some(id),
            } => Some(json!({ "conversation": id })),
            _ => None,
        }
    }

    pub fn message(&self) -> String {
        match self {
            Self::Rejected(r) => r.code().to_string(),
            Self::IdempotencyConflict { .. } => Reject::IdempotencyConflict.code().to_string(),
            Self::SearchRejected(r) => r.code().to_string(),
            Self::BadRequest(msg) | Self::Forbidden(msg) | Self::Internal(msg) => msg.clone(),
        }
    }

    /// Render a v12 error response object (`{"ok": false, ...}`).
    pub fn to_v12_error_reply(&self) -> Value {
        let mut obj = json!({
            "ok": false,
            "error": self.message(),
        });
        if let Some(map) = obj.as_object_mut() {
            if let Some(code) = self.error_code() {
                map.insert("error_code".into(), json!(code));
            }
            if let Some(reason) = self.reason() {
                map.insert("reason".into(), json!(reason));
            }
            if let Some(details) = self.error_details() {
                map.insert("error_details".into(), details);
            }
        }
        obj
    }

    /// Render a `cmux.protocol/2` error envelope (`{"id": id, "ok": false, "error": {...}}`).
    pub fn to_v2_error_reply(&self, id: Value) -> Value {
        let code = self.error_code().unwrap_or("validation.invalid");
        let mut details = self.error_details().unwrap_or_else(|| json!({}));
        if let Some(reason) = self.reason()
            && let Some(map) = details.as_object_mut()
        {
            map.insert("reason".into(), json!(reason));
        }
        json!({
            "id": id,
            "ok": false,
            "error": {
                "code": code,
                "message": self.message(),
                "details": details,
                "retryable": false,
            }
        })
    }
}

/// Caller's own inbox metadata for one conversation (`conversation-inbox-state-v1`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct InboxState {
    #[serde(default)]
    pub pinned: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pin_position: Option<u64>,
    #[serde(default)]
    pub marked_unread: bool,
}

/// Mutation to a caller's own inbox state (`conversation-inbox-op`).
#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "kind")]
pub enum InboxOp {
    #[serde(rename = "inbox.pin")]
    Pin {
        pinned: bool,
        #[serde(default)]
        position: Option<u64>,
    },
    #[serde(rename = "inbox.mark_unread")]
    MarkUnread { unread: bool },
}

/// One imported message for `conversation-import`.
#[derive(Debug, Clone, Deserialize)]
pub struct ImportedMessage {
    #[serde(default)]
    pub id: Option<String>,
    pub client_msg_id: String,
    pub author: String,
    pub parts: Vec<cmux_conversation::Part>,
    pub created_at: String,
}

/// Stored result of a committed op for `op_ledger_v2` replay.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct OpResult {
    pub rev: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seq: Option<u64>,
    pub change: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origin: Option<Origin>,
}

/// Committed or replayed `conversation-op`.
#[derive(Debug, Clone)]
pub struct OpOutcome {
    pub result: OpResult,
    pub replayed: bool,
    pub author_posted_message: bool,
}

/// Committed or replayed `conversation-create`.
#[derive(Debug, Clone)]
pub struct CreateOutcome {
    pub summary: Summary,
    pub replayed: bool,
}

/// Result of `conversation-import`.
#[derive(Debug, Clone)]
pub struct ImportOutcome {
    pub summary: Summary,
    pub imported: Vec<u64>,
    pub skipped: usize,
}

/// Thread root statistics included in `conversation-snapshot`, `conversation-history`, and `conversation-thread`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ThreadSummary {
    pub root: String,
    pub reply_count: u64,
    pub last_reply_seq: Option<u64>,
    pub last_reply_at: Option<String>,
    pub authors: Vec<String>,
    pub status: ThreadStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resolved_by: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resolved_at: Option<String>,
}

/// Wire reply of `conversation-thread`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ThreadPage {
    pub root: Message,
    pub replies: Vec<Message>,
    pub has_more: bool,
    pub thread: ThreadSummary,
}

/// Wire reply of `conversation-link-resolve`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ResolvedLink {
    pub url: String,
    pub conversation: Summary,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<Message>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thread_root: Option<String>,
    pub path: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub truncated: Option<bool>,
}

/// Ephemeral streaming draft payload (`conversation-draft`).
#[derive(Debug, Clone, Deserialize)]
pub struct DraftParams {
    pub conversation: String,
    pub turn: String,
    pub segment: u64,
    pub seq: u64,
    pub kind: String,
    pub text: String,
    pub fresh: bool,
    pub done: bool,
    #[serde(default)]
    pub truncated: Option<bool>,
    #[serde(default)]
    pub harness: Option<String>,
}

/// Query parameters for `home-inbox`.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct HomeInboxParams {
    #[serde(default)]
    pub owners: Option<Vec<String>>,
    #[serde(default)]
    pub since: Option<u64>,
    #[serde(default)]
    pub offset: Option<u64>,
    #[serde(default)]
    pub limit: Option<u64>,
    #[serde(default)]
    pub ids: Option<Vec<String>>,
    #[serde(default)]
    pub scope: Option<String>,
}

/// Broadcast events emitted by `ConversationManager` to subscribed socket connections.
#[derive(Debug, Clone)]
pub enum ConversationWireEvent {
    Changed {
        conversation: String,
        rev: u64,
        transaction: Option<String>,
        change: Value,
    },
    Typing {
        conversation: String,
        participant: String,
        on: bool,
    },
    Inbox {
        conversation: String,
        participant: String,
        state: InboxState,
    },
    Draft {
        conversation: String,
        participant: String,
        item: Value,
    },
    /// Emitted when a participant's token is rotated so connections bound to the old token unbind.
    UnbindParticipant { participant: String },
}

/// Durable representation of one conversation on disk.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StoredConversation {
    pub head: ConversationHead,
    /// Messages in ascending `seq` order.
    pub messages: Vec<Message>,
    /// `op_ledger_v2`: key is `"{actor}\0{idempotency_key}"`.
    #[serde(default)]
    pub op_ledger: HashMap<String, LedgerEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LedgerEntry {
    pub fingerprint: String,
    pub result: OpResult,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CreateLedgerEntry {
    pub fingerprint: String,
    pub conversation: String,
}

/// Full persisted snapshot of the local conversation owner.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct PersistedConversations {
    pub schema_version: u32,
    #[serde(default)]
    pub conversations: BTreeMap<String, StoredConversation>,
    #[serde(default)]
    pub create_ledger: HashMap<String, CreateLedgerEntry>,
    /// `participant -> sha256_hex(token)`.
    #[serde(default)]
    pub agent_tokens: HashMap<String, String>,
    /// `participant -> (conversation_id -> InboxState)`.
    #[serde(default)]
    pub inbox_states: HashMap<String, HashMap<String, InboxState>>,
}
