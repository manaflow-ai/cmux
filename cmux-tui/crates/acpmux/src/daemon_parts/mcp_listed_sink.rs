//! Where the MCP gateway's `mcp_listed` records go: the daemon's hub, once its start attached it
//! (`daemon/term_backstop.rs` `attach`), else nowhere (a plain CLI run). In base so the gateway
//! records them without the hub (RFD 0280).

use std::sync::{Arc, Mutex, PoisonError};

use serde_json::Value;

type Sink = Arc<dyn Fn(&str, Value) + Send + Sync>;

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
    note_in(&SINK, chat, msg);
}

fn note_in(slot: &Mutex<Option<Sink>>, chat: &str, msg: Value) {
    // As with the old attached_hub() lookup, release the registry lock before
    // calling into the hub: recording a message may acquire its own locks.
    let sink = slot.lock().unwrap_or_else(PoisonError::into_inner).clone();
    if let Some(sink) = sink {
        sink(chat, msg);
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    #[test]
    fn cmux_next_mcp_listed_sink_releases_registry_before_delivery() {
        let slot = Arc::new(Mutex::new(None::<Sink>));
        let weak = Arc::downgrade(&slot);
        let calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let seen = Arc::clone(&calls);
        *slot.lock().unwrap() = Some(Arc::new(move |chat, msg| {
            let slot = weak.upgrade().unwrap();
            assert!(slot.try_lock().is_ok());
            assert_eq!(chat, "chat");
            assert_eq!(msg, Value::Null);
            seen.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        }));
        note_in(&slot, "chat", Value::Null);
        assert_eq!(calls.load(std::sync::atomic::Ordering::Relaxed), 1);
    }
}
