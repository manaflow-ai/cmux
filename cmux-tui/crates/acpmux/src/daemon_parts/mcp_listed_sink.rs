//! Where the MCP gateway's `mcp_listed` records go: the daemon's hub, once its start attached it
//! (`daemon/term_backstop.rs` `attach`), else nowhere (a plain CLI run). In base so the gateway
//! records them without the hub (RFD 0280).

use std::sync::{Mutex, PoisonError};

use serde_json::Value;

type Sink = Box<dyn Fn(&str, Value) + Send + Sync>;

// test-hook-allow: not a test hook; only the daemon's start sets it, to its one hub
static SINK: Mutex<Option<Sink>> = Mutex::new(None);

/// Send `mcp_listed` records to `sink` from now on.
pub(crate) fn attach(sink: Sink) {
    *SINK.lock().unwrap_or_else(PoisonError::into_inner) = Some(sink);
}

/// Whether a hub takes the records (so a caller skips building one for nobody).
pub(crate) fn attached() -> bool {
    SINK.lock().unwrap_or_else(PoisonError::into_inner).is_some()
}

/// One `mcp_listed` record on chat `chat`; nothing when no hub is attached.
pub(crate) fn note(chat: &str, msg: Value) {
    if let Some(sink) = SINK.lock().unwrap_or_else(PoisonError::into_inner).as_ref() {
        sink(chat, msg);
    }
}
