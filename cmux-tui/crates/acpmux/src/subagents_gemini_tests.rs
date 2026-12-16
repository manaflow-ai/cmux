use super::*;

const CHAT: &str = "gemini-chat-1";

fn annotate(tree: &mut SubagentTree, update: Value) -> Vec<Value> {
    let mut params = json!({"sessionId": CHAT, "update": update});
    tree.annotate(&mut params);
    params.pointer("/_meta/acpmux/subagents").and_then(Value::as_array).cloned().unwrap_or_default()
}

#[test]
fn gemini_delegate_to_agent_tracks_spawn_and_followup_completion_without_name() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));

    let call_id = "delegate_to_agent-1734200000001";
    let start = annotate(
        &mut tree,
        json!({
            "sessionUpdate": "tool_call",
            "toolCallId": call_id,
            "name": "delegate_to_agent",
            "title": "Delegate to codebase_investigator",
            "kind": "other",
            "status": "in_progress",
            "rawInput": {
                "agent_name": "codebase_investigator",
                "query": "Trace how subagent events are annotated\nInclude file paths."
            }
        }),
    );
    assert_eq!(start.len(), 1, "{start:?}");
    assert_eq!(start[0]["id"], call_id);
    assert_eq!(start[0]["kind"], "codebase_investigator");
    assert_eq!(start[0]["task"], "Trace how subagent events are annotated");
    assert_eq!(start[0]["state"], "running");
    assert_eq!(start[0]["toolCallId"], call_id);
    assert_eq!(
        tree.running_now(true),
        vec![(call_id, Some("Trace how subagent events are annotated"))]
    );

    // Follow-up ACP tool_call_update omits `name` and `rawInput`.
    let done = annotate(
        &mut tree,
        json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": call_id,
            "status": "completed",
            "content": [{"type": "content", "content": {"type": "text", "text": "Annotated in subagents.rs."}}]
        }),
    );
    assert_eq!(done.len(), 1, "{done:?}");
    assert_eq!(done[0]["state"], "completed");
    assert_eq!(done[0]["task"], "Trace how subagent events are annotated");
    assert_eq!(done[0]["lastMessage"], "Annotated in subagents.rs.");
    assert!(tree.running_now(true).is_empty());
}

#[test]
fn gemini_codebase_investigator_by_tool_call_id_prefix_and_failure() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));

    let call_id = "codebase_investigator-1734200000002";
    let start = annotate(
        &mut tree,
        json!({
            "sessionUpdate": "tool_call",
            "toolCallId": call_id,
            "title": "Investigate auth flow",
            "kind": "search",
            "status": "in_progress",
            "rawInput": {"objective": "Find OAuth token paths"}
        }),
    );
    assert_eq!(start.len(), 1, "{start:?}");
    assert_eq!(start[0]["kind"], "codebase_investigator");
    assert_eq!(start[0]["task"], "Find OAuth token paths");
    assert_eq!(start[0]["state"], "running");

    let failed = annotate(
        &mut tree,
        json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": call_id,
            "status": "failed",
            "rawOutput": {"error": "context limit exceeded"}
        }),
    );
    assert_eq!(failed.len(), 1, "{failed:?}");
    assert_eq!(failed[0]["state"], "failed");
    assert_eq!(failed[0]["error"], "context limit exceeded");
    assert!(tree.running_now(true).is_empty());
}

#[test]
fn unrelated_gemini_tools_are_not_subagents() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    let events = annotate(
        &mut tree,
        json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "run_shell_command-1",
            "name": "run_shell_command",
            "title": "cargo test",
            "status": "completed",
            "rawInput": {"command": "cargo test"}
        }),
    );
    assert!(events.is_empty(), "{events:?}");
}
