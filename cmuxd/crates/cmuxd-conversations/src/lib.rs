//! Local conversation owner (`local-conversations-v1`, `home-inbox-v1`, threads, search, drafts,
//! inbox state, and agent credentials) for `cmuxd v2`.
//!
//! Built directly on the pure zero-I/O `cmux-conversation` reducer crate with atomic durable
//! persistence and zero legacy monolith dependencies.

pub mod dispatch;
pub mod dispatch_ext;
pub mod frontend_auth;
#[cfg(unix)]
pub(crate) mod fs_unix;
pub mod manager;
pub mod queries;
pub mod store;
pub mod types;

pub use frontend_auth::{
    ClientHelloAuth, ClientHelloState, ClientRegistry, FrontendKey, hmac_sha256, verify_hello_proof,
};

pub use manager::{ConversationCommandContext, ConversationManager, ConversationV12Outcome};
pub use types::{
    CONVERSATION_CAPABILITIES, CONVERSATIONS_SNAPSHOT_FILE, ConversationError,
    ConversationWireEvent, CreateOutcome, DraftParams, HOME_INBOX_IDS_MAX, HOME_INBOX_WINDOW_MAX,
    HomeInboxParams, INBOX_OP_ID_MAX, ImportOutcome, ImportedMessage, InboxOp, InboxState,
    LOCAL_USER, MAX_PAGE_MESSAGES, OpOutcome, OpResult, ResolvedLink, ThreadPage, ThreadSummary,
    credentialed, is_device_id,
};

/// Current UTC epoch milliseconds.
pub fn now_unix_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
}

/// Current UTC timestamp formatted as RFC 3339 with milliseconds (`YYYY-MM-DDTHH:MM:SS.mmmZ`).
pub fn now_rfc3339_millis() -> String {
    cmux_conversation::format_rfc3339_millis(now_unix_ms())
}
