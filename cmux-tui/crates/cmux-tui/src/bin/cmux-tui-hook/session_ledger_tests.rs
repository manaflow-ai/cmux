use serde_json::json;

use super::*;

#[test]
fn payload_extractors_read_nested_plugin_context_and_root_session() {
    let opencode_root = json!({
        "event": {"type": "session.created"},
        "context": {
            "directory": "/tmp/morph-local",
            "session_id": "ses_root_123",
            "root_session_id": "ses_root_123",
        }
    });
    assert_eq!(payload_session(&opencode_root), Some("ses_root_123"));
    assert_eq!(payload_cwd(&opencode_root), Some("/tmp/morph-local"));

    let opencode_subagent = json!({
        "event": {"type": "session.created"},
        "context": {
            "worktree": "/tmp/morph-local",
            "session_id": "ses_child_456",
            "parent_session_id": "ses_root_123",
            "root_session_id": "ses_root_123",
        }
    });
    assert_eq!(payload_session(&opencode_subagent), Some("ses_root_123"));
    assert_eq!(payload_cwd(&opencode_subagent), Some("/tmp/morph-local"));
}

#[test]
fn classify_plugin_event_records_resumed_opencode_once_and_ignores_subagent_end() {
    let cli = agent_cli("opencode").unwrap();
    let mut started = None;

    // Resumed session never fires session.created; first status/updated event starts tracking once.
    let status = json!({
        "event": {"type": "session.status"},
        "context": {"session_id": "ses_resumed_1", "root_session_id": "ses_resumed_1"}
    });
    assert_eq!(
        classify_plugin_event(cli, "session.status", &status, &mut started),
        Some((LedgerEvent::Start, "ses_resumed_1"))
    );
    assert_eq!(started.as_deref(), Some("ses_resumed_1"));

    // Subsequent events for the same session do not spam duplicate Start lines.
    assert_eq!(classify_plugin_event(cli, "message.updated", &status, &mut started), None);

    // Subagent child session creation and deletion do not clobber or end the root session.
    let subagent = json!({
        "event": {"type": "session.deleted"},
        "context": {
            "session_id": "ses_child_2",
            "parent_session_id": "ses_resumed_1",
            "root_session_id": "ses_resumed_1",
        }
    });
    assert_eq!(classify_plugin_event(cli, "session.created", &subagent, &mut started), None);
    assert_eq!(classify_plugin_event(cli, "session.deleted", &subagent, &mut started), None);
    assert_eq!(started.as_deref(), Some("ses_resumed_1"));

    // Deleting the root session records End and clears started.
    assert_eq!(
        classify_plugin_event(cli, "session.deleted", &status, &mut started),
        Some((LedgerEvent::End, "ses_resumed_1"))
    );
    assert_eq!(started, None);
}
