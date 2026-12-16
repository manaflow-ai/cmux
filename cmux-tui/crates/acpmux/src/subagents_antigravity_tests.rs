use super::*;

const CALL: &str = "call_7172933609937302731";
const CHAT: &str = "6a5e1856-9698-45c6-9817-db6a54c37218";
const PROMPT: &str = "List the top-level directories in the workspace and check the current git branch and \
                      recent 3 commit subjects, then report back concisely.";

fn annotate(tree: &mut SubagentTree, update: Value) -> Vec<Value> {
    let mut params = json!({"sessionId": CHAT, "update": update});
    tree.annotate(&mut params);
    params.pointer("/_meta/acpmux/subagents").and_then(Value::as_array).cloned().unwrap_or_default()
}

fn input() -> Value {
    json!({"Prompt": PROMPT, "Role": "Workspace Explorer", "TypeName": "research"})
}

fn call(status: &str) -> Value {
    json!({"sessionUpdate": if status == "in_progress" { "tool_call" } else { "tool_call_update" },
           "toolCallId": CALL, "name": "invoke_subagent", "title": "Run invoke_subagent", "kind": "other",
           "status": status, "args": input(), "rawInput": input()})
}

/// agy 1.x's own updates of an `invoke_subagent` call (a Gemini 4 Neon chat asked to "start a
/// subagent that does anything", 2026-11-30): the subagent runs under the chat with its role and
/// type. The call completes a second in, once agy started the child, and the subagent still runs:
/// its turn ends it.
#[test]
fn an_antigravity_invoke_subagent_call_is_a_subagent_that_outlives_its_call() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    let running = annotate(&mut tree, call("in_progress"));
    assert_eq!(running.len(), 1, "{running:?}");
    assert_eq!(running[0]["id"], CALL);
    assert_eq!(running[0]["parent"], Value::Null);
    assert_eq!(running[0]["state"], "running");
    assert_eq!(running[0]["kind"], "research");
    assert_eq!(running[0]["task"], "Workspace Explorer");
    assert_eq!(running[0]["prompt"], PROMPT);
    assert_eq!(running[0]["toolCallId"], CALL);
    assert!(running[0].get("background").is_none(), "its turn ends it: {running:?}");
    assert_eq!(tree.running_now(true), vec![(CALL, Some("Workspace Explorer"))]);

    let started = annotate(&mut tree, call("completed"));
    assert_eq!(started.len(), 1, "{started:?}");
    assert_eq!(started[0]["state"], "running", "the call's end is the child's start");
    assert_eq!(started[0]["task"], "Workspace Explorer");
    assert_eq!(tree.running_now(true), vec![(CALL, Some("Workspace Explorer"))]);
}

/// A call that failed started no child: the subagent ends failed, with what agy said.
#[test]
fn a_failed_invoke_subagent_call_ends_failed() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    annotate(&mut tree, call("in_progress"));
    let mut failed = call("failed");
    failed["content"] =
        json!([{"type": "content", "content": {"type": "text", "text": "subagent limit reached"}}]);
    let ended = annotate(&mut tree, failed);
    assert_eq!(ended.len(), 1, "{ended:?}");
    assert_eq!(ended[0]["state"], "failed");
    assert_eq!(ended[0]["error"], "subagent limit reached");
    assert!(tree.running_now(true).is_empty());
}

/// Without a role, its prompt's first line names it.
#[test]
fn an_invoke_subagent_call_without_a_role_is_named_by_its_prompt() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    let mut update = call("in_progress");
    update["rawInput"] = json!({"Prompt": "\nCount the files\nthen report", "TypeName": "general"});
    let running = annotate(&mut tree, update);
    assert_eq!(running[0]["task"], "Count the files");
}

/// agy's other tool calls are not subagents.
#[test]
fn other_antigravity_tool_calls_are_not_subagents() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    let command = annotate(
        &mut tree,
        json!({"sessionUpdate": "tool_call", "toolCallId": "call_1", "name": "run_command", "kind": "execute",
               "status": "completed", "args": {"CommandLine": "ls"}, "title": "ls"}),
    );
    assert!(command.is_empty(), "{command:?}");
}

/// When `invoke_subagent` returns a child `conversationId`, the subagent is marked `background: true`
/// with `agentId` so it survives parent turn end while its real lifecycle is reconciled from its
/// conversation transcript.
#[test]
fn invoke_subagent_with_conversation_id_survives_parent_turn_end() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    annotate(&mut tree, call("in_progress"));
    let started = annotate(
        &mut tree,
        json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": CALL,
            "status": "completed",
            "rawOutput": {"conversationId": "child-conv-live-1"}
        }),
    );
    assert_eq!(started.len(), 1, "{started:?}");
    assert_eq!(started[0]["state"], "running");
    assert_eq!(started[0]["agentId"], "child-conv-live-1");
    assert_eq!(started[0]["background"], true);
    assert_eq!(tree.running_now(false), vec![(CALL, Some("Workspace Explorer"))]);
    assert_eq!(tree.running_antigravity_children().len(), 1);
    assert_eq!(tree.running_antigravity_children()[0].1, "child-conv-live-1");

    // Parent turn ends (`end_foreground`): background Antigravity child stays live!
    tree.end_foreground();
    assert_eq!(tree.running_now(false), vec![(CALL, Some("Workspace Explorer"))]);
}
