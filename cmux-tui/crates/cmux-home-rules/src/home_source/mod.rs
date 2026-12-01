//! The `home_source` area's ops: the decisions of the Home sources around their reads.
//!
//! - [`daemon`]: `DaemonHomeSource`'s replay kept for new subscribers, the coalesced reads it,
//!   `HomeInboxSource` and `HomeSidebarLaunchCache` share, which intents the local owner takes, when a
//!   send moves the sender's own read cursor, the inbox revision and a message's link.
//! - [`sidebar`]: `HomeSidebarSource`'s deleted conversations (which rows stay hidden, Undo, Show
//!   Hidden Conversations) and the inbox read's timeout (`HomeInboxSource`).
//!
//! The streams, sockets, locks, files and defaults stay in Swift: it reads, asks the op, and does
//! what the reply says.

pub mod daemon;
pub mod sidebar;

use crate::ops::OpError;
use serde_json::Value;

/// This area's op names (without the `home_source.` prefix).
pub const OPS: &[&str] = &[
    // daemon
    "replayKeep",
    "replayFirst",
    "readQueue",
    "submitRoute",
    "readThrough",
    "inboxRev",
    "linkUrl",
    // sidebar
    "hiddenRows",
    "unhide",
    "inboxReadTimeout",
];

/// Runs `home_source.NAME`.
pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "replayKeep" | "replayFirst" | "readQueue" | "submitRoute" | "readThrough" | "inboxRev"
        | "linkUrl" => daemon::call(name, request),
        "hiddenRows" | "unhide" | "inboxReadTimeout" => sidebar::call(name, request),
        _ => Err(OpError::Unknown),
    }
}
