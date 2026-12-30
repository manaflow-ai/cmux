//! The Cloud chat's low-level wire code: the machine daemon's own protocol (its tab handles and records), not the
//! public CLI's resource words (cmux-tui/scripts/check-resource-api-boundary.py reads `internal/` as wire code).

pub mod bounded;
pub(crate) fn keep_chat_tab(answer: &mut serde_json::Value, started: &serde_json::Value) {
    if let (Some(tab), Some(fields)) = (chat_tab(started), answer.as_object_mut()) {
        fields.insert(crate::host::DAEMON_TAB_KEY.into(), serde_json::json!(tab));
    }
}
pub mod link_wait;

pub use link_wait::chat_tab;
