//! Desktop delivery and the durable feed for terminal agent hooks.

use super::*;

#[test]
fn failed_tools_stay_in_the_feed_while_turn_outcomes_still_request_banners() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal = surface.terminal_public_id().unwrap().to_string();
    let events = mux.subscribe();
    for (seq, (event, payload)) in [
        ("UserPromptSubmit", serde_json::json!({})),
        ("PermissionRequest", serde_json::json!({"tool_name":"Bash"})),
        // Resume from a blocked approval, then fail again while working.
        ("PostToolUseFailure", serde_json::json!({"tool_name":"Bash"})),
        ("PostToolUseFailure", serde_json::json!({"tool_name":"Read"})),
        ("PostToolUse", serde_json::json!({"tool_name":"Read"})),
        ("Stop", serde_json::json!({})),
        ("UserPromptSubmit", serde_json::json!({})),
        ("StopFailure", serde_json::json!({})),
    ]
    .into_iter()
    .enumerate()
    {
        let ingress = crate::agent_hooks::agent_hook_journal_ingress(
            "claude",
            event,
            Some(&terminal),
            payload,
        )
        .unwrap();
        mux.apply_agent_hook_record(&ingress, seq as u64 + 1).unwrap();
    }
    let posted: Vec<_> = events
        .try_iter()
        .filter_map(|event| match event {
            MuxEvent::Notification(note) => Some((note.title, note.desktop)),
            _ => None,
        })
        .collect();
    assert_eq!(
        posted,
        vec![
            ("Claude needs approval".to_owned(), true),
            ("Claude reported an error".to_owned(), false),
            ("Claude reported an error".to_owned(), false),
            ("Claude finished".to_owned(), true),
            ("Claude reported an error".to_owned(), true),
        ]
    );
    let feed = mux.resource_notifications(16);
    assert_eq!(feed.len(), 5);
    assert_eq!(feed[2].body, "Read");
    assert_eq!(feed[3].body, "Bash");
}
