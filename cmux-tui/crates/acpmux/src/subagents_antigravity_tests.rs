use super::*;

const CALL: &str = "call_7172933609937302731";
const CALL_TWO: &str = "call_7172933609937302732";
const CHILD_CID: &str = "7d937ffe-46a3-4a30-a067-e04b3951b29d";
const CHILD_CID_TWO: &str = "235de8d4-e99f-432c-bd00-b727d6e9a828";
const CHAT: &str = "6a5e1856-9698-45c6-9817-db6a54c37218";
const PROMPT: &str = "List the top-level directories in the workspace and check the current git branch and \
                      recent 3 commit subjects, then report back concisely.";

fn annotate_params(tree: &mut SubagentTree, update: Value) -> Value {
    let mut params = json!({"sessionId": CHAT, "update": update});
    tree.annotate(&mut params);
    params
}

fn annotate(tree: &mut SubagentTree, update: Value) -> Vec<Value> {
    annotate_params(tree, update)
        .pointer("/_meta/acpmux/subagents")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default()
}

fn input() -> Value {
    json!({"Prompt": PROMPT, "Role": "Workspace Explorer", "TypeName": "research"})
}

fn call_with(tool_call_id: &str, status: &str, raw_input: Value) -> Value {
    json!({
        "sessionUpdate": if status == "in_progress" { "tool_call" } else { "tool_call_update" },
        "toolCallId": tool_call_id,
        "name": "invoke_subagent",
        "title": "Run invoke_subagent",
        "kind": "other",
        "status": status,
        "args": raw_input,
        "rawInput": raw_input
    })
}

fn call(status: &str) -> Value {
    call_with(CALL, status, input())
}

fn invoke_result_text(cid: &str) -> String {
    format!(
        "Created the following subagent:\n{{\n  \"conversationId\": \"{cid}\",\n  \
         \"logAbsoluteUri\": \"file:///tmp/agy-home/.gemini/antigravity-cli/brain/{cid}/.system_generated/logs/transcript.jsonl\",\n  \
         \"workspaceUris\": [\n    \"file:///tmp/workspace\"\n  ]\n}}\n\
         The subagent will send you a message when it has completed its task or requires guidance."
    )
}

/// agy 1.x's own updates of an `invoke_subagent` call (a Gemini 4 Neon chat asked to "start a
/// subagent that does anything", 2026-11-30): the subagent runs under the chat with its role and
/// type. The call completes a second in, once agy started the child, and the subagent still runs:
/// its turn ends it unless its transcript or manage_subagents ends it first.
#[test]
fn an_antigravity_invoke_subagent_call_is_a_subagent_that_outlives_its_call() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    let running = annotate(&mut tree, call("in_progress"));
    assert_eq!(running.len(), 1, "{running:?}");
    let Some(first) = running.first() else {
        assert!(!running.is_empty());
        return;
    };
    assert_eq!(first["id"], CALL);
    assert_eq!(first["parent"], Value::Null);
    assert_eq!(first["state"], "running");
    assert_eq!(first["kind"], "research");
    assert_eq!(first["task"], "Workspace Explorer");
    assert_eq!(first["prompt"], PROMPT);
    assert_eq!(first["toolCallId"], CALL);
    assert_eq!(
        first["background"],
        json!(true),
        "invoke_subagent always runs in the background: {running:?}"
    );
    assert_eq!(tree.running_now(true), vec![(CALL, Some("Workspace Explorer"))]);

    let mut completed = call("completed");
    completed["content"] = json!([{"type": "content", "content": {"type": "text", "text": invoke_result_text(CHILD_CID)}}]);
    let started = annotate(&mut tree, completed);
    assert_eq!(started.len(), 1, "{started:?}");
    let Some(second) = started.first() else {
        assert!(!started.is_empty());
        return;
    };
    assert_eq!(second["state"], "running", "the call's end is the child's start");
    assert_eq!(second["task"], "Workspace Explorer");
    assert_eq!(second["agentId"], CHILD_CID);
    assert_eq!(tree.running_now(true), vec![(CALL, Some("Workspace Explorer"))]);
    assert_eq!(tree.antigravity_running(), vec![(CALL.to_owned(), CHILD_CID.to_owned())]);
    assert_eq!(
        tree.antigravity_conversation_for(Some(CHILD_CID), None),
        Some(CHILD_CID.to_owned())
    );
    assert_eq!(tree.antigravity_conversation_for(None, Some(CALL)), Some(CHILD_CID.to_owned()));
    assert_eq!(tree.recipient(CHILD_CID), Some("Workspace Explorer".to_owned()));
}

/// `conversationId` can also arrive directly inside a structured `rawOutput` object or via
/// `logAbsoluteUri` alone.
#[test]
fn invoke_subagent_extracts_conversation_id_from_raw_output_and_log_uri() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    let mut structured = call("completed");
    structured["rawOutput"] = json!({"conversationId": CHILD_CID});
    let events = annotate(&mut tree, structured);
    assert_eq!(events.first().map(|e| &e["agentId"]), Some(&json!(CHILD_CID)));

    let mut uri_only = call_with(
        CALL_TWO,
        "completed",
        json!({"Prompt": "Check logs", "Role": "Log Reader", "TypeName": "research"}),
    );
    uri_only["rawOutput"] = json!({
        "logAbsoluteUri": format!("file:///tmp/agy-home/.gemini/antigravity-cli/brain/{CHILD_CID_TWO}/.system_generated/logs/transcript.jsonl")
    });
    let events = annotate(&mut tree, uri_only);
    assert_eq!(events.first().map(|e| &e["agentId"]), Some(&json!(CHILD_CID_TWO)));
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
    let Some(first) = ended.first() else {
        assert!(!ended.is_empty());
        return;
    };
    assert_eq!(first["state"], "failed");
    assert_eq!(first["error"], "subagent limit reached");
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
    assert_eq!(running.first().map(|e| &e["task"]), Some(&json!("Count the files")));
}

/// `send_message` to a known Antigravity subagent wakes it back to `running`, updates its `action`
/// preview, preserves its spawning `toolCallId`, and sets `_meta.acpmux.recipient`.
#[test]
fn send_message_wakes_known_antigravity_subagent_and_sets_recipient() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    let mut spawned = call("completed");
    spawned["content"] = json!([{"type": "content", "content": {"type": "text", "text": invoke_result_text(CHILD_CID)}}]);
    annotate(&mut tree, spawned);

    // Mark it completed as the transcript tailer would when the child finishes its first task.
    annotate(
        &mut tree,
        json!({"sessionUpdate": "subagent_state_update", "subagentSessionId": CALL, "state": "completed"}),
    );
    assert!(tree.running_now(true).is_empty());

    // Parent sends a follow-up via `send_message`: subagent runs again with action + recipient.
    let params = annotate_params(
        &mut tree,
        json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_send_1",
            "name": "send_message",
            "status": "completed",
            "rawInput": {
                "Recipient": CHILD_CID,
                "Message": "Also check the build script\nand report back."
            }
        }),
    );
    assert_eq!(params.pointer("/_meta/acpmux/recipient"), Some(&json!("Workspace Explorer")));
    let events = params
        .pointer("/_meta/acpmux/subagents")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    assert_eq!(events.len(), 1, "{events:?}");
    let Some(ev) = events.first() else {
        assert!(!events.is_empty());
        return;
    };
    assert_eq!(ev["id"], CALL);
    assert_eq!(ev["state"], "running");
    assert_eq!(ev["agentId"], CHILD_CID);
    assert_eq!(ev["task"], "Workspace Explorer");
    assert_eq!(ev["action"], "Also check the build script");
    assert!(ev.get("toolCallId").is_none(), "send_message must not overwrite spawn toolCallId");
    assert_eq!(tree.running_now(true), vec![(CALL, Some("Workspace Explorer"))]);

    // Unknown recipient (e.g., messaging a parent) emits no subagent event.
    let unknown = annotate(
        &mut tree,
        json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_send_2",
            "name": "send_message",
            "status": "completed",
            "rawInput": {"Recipient": "unknown-peer", "Message": "hello"}
        }),
    );
    assert!(unknown.is_empty(), "{unknown:?}");
}

/// `manage_subagents` (`kill` / `kill_all`) transitions targeted Antigravity subagents to
/// `cancelled` once the call completes, while `list`, `in_progress`, and `failed` calls do not.
#[test]
fn manage_subagents_kill_and_kill_all_cancel_antigravity_subagents() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));

    let mut first = call("completed");
    first["content"] = json!([{"type": "content", "content": {"type": "text", "text": invoke_result_text(CHILD_CID)}}]);
    annotate(&mut tree, first);

    let mut second = call_with(
        CALL_TWO,
        "completed",
        json!({"Prompt": "Audit tests", "Role": "Test Auditor", "TypeName": "research"}),
    );
    second["content"] = json!([{"type": "content", "content": {"type": "text", "text": invoke_result_text(CHILD_CID_TWO)}}]);
    annotate(&mut tree, second);
    assert_eq!(tree.running_now(true).len(), 2);

    // `list` is read-only.
    let listed = annotate(
        &mut tree,
        json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_manage_list",
            "name": "manage_subagents",
            "status": "completed",
            "rawInput": {"Action": "list"}
        }),
    );
    assert!(listed.is_empty());

    // `in_progress` remembers input without cancelling yet; `completed` without `rawInput` uses it.
    let pending = annotate(
        &mut tree,
        json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_manage_kill",
            "name": "manage_subagents",
            "status": "in_progress",
            "rawInput": {"Action": "kill", "ConversationIds": [CHILD_CID]}
        }),
    );
    assert!(pending.is_empty());
    assert_eq!(tree.running_now(true).len(), 2);

    let killed = annotate(
        &mut tree,
        json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_manage_kill",
            "name": "manage_subagents",
            "status": "completed"
        }),
    );
    assert_eq!(killed.len(), 1, "{killed:?}");
    assert_eq!(killed.first().map(|e| &e["id"]), Some(&json!(CALL)));
    assert_eq!(killed.first().map(|e| &e["state"]), Some(&json!("cancelled")));
    assert_eq!(killed.first().map(|e| &e["agentId"]), Some(&json!(CHILD_CID)));
    assert_eq!(tree.running_now(true), vec![(CALL_TWO, Some("Test Auditor"))]);

    // `kill_all` cancels the remaining running Antigravity subagent only.
    let killed_all = annotate(
        &mut tree,
        json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_manage_kill_all",
            "name": "manage_subagents",
            "status": "completed",
            "rawInput": {"Action": "kill_all"}
        }),
    );
    assert_eq!(killed_all.len(), 1, "{killed_all:?}");
    assert_eq!(killed_all.first().map(|e| &e["id"]), Some(&json!(CALL_TWO)));
    assert_eq!(killed_all.first().map(|e| &e["state"]), Some(&json!("cancelled")));
    assert!(tree.running_now(true).is_empty());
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

/// Newer `agy acp` builds stream child tool calls (`tool_call`, `tool_call_update`,
/// `background_task_update`) under the parent chat's `sessionId` with `toolCallId` prefixed by the
/// child conversation UUID (`"<child_uuid>:<call_id>"`). Bound children route to their spawning
/// `invoke_subagent` call id; unbound/grandchild UUID prefixes still tag `_meta.acpmux.subagent`
/// so they never leak into the parent transcript or split a streaming parent reply.
#[test]
fn antigravity_child_prefixed_tool_calls_route_to_subagent_and_never_parent() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    annotate(&mut tree, call("in_progress"));
    let mut completed = call("completed");
    completed["rawOutput"] = json!({"conversationId": CHILD_CID});
    annotate(&mut tree, completed);

    for update in [
        json!({
            "sessionUpdate": "tool_call",
            "toolCallId": format!("{CHILD_CID}:call_3581754690321301512"),
            "name": "read_file",
            "kind": "read",
            "status": "pending",
            "title": "Read latency.jsonl"
        }),
        json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": format!("{CHILD_CID}:call_3581754690321301512"),
            "name": "read_file",
            "kind": "read",
            "status": "completed",
            "title": "Read latency.jsonl"
        }),
        json!({
            "sessionUpdate": "background_task_update",
            "toolCallId": format!("{CHILD_CID}:call_3136690065999102530"),
            "state": "completed",
            "exitCode": 0
        }),
    ] {
        let params = annotate_params(&mut tree, update);
        assert_eq!(
            params.pointer("/_meta/acpmux/subagent"),
            Some(&json!(CALL)),
            "bound child update must route to its spawning invoke_subagent id: {params}"
        );
    }

    // An unbound/grandchild UUID-prefixed tool call still gets attributed as a subagent.
    let grandchild = annotate_params(
        &mut tree,
        json!({
            "sessionUpdate": "tool_call",
            "toolCallId": format!("{CHILD_CID_TWO}:call_999"),
            "name": "run_command",
            "status": "pending"
        }),
    );
    assert_eq!(
        grandchild.pointer("/_meta/acpmux/subagent"),
        Some(&json!(CHILD_CID_TWO)),
        "unbound UUID-prefixed child tool call must still be scoped as a subagent: {grandchild}"
    );

    // Parent's own tool calls (no prefix, or prefixed with parent's own UUID) stay parent-owned.
    for parent_tcid in ["call_parent_own_1".to_owned(), format!("{CHAT}:call_parent_own_2")] {
        let parent = annotate_params(
            &mut tree,
            json!({
                "sessionUpdate": "tool_call",
                "toolCallId": parent_tcid,
                "name": "read_file",
                "status": "pending"
            }),
        );
        assert!(
            parent.pointer("/_meta/acpmux/subagent").is_none(),
            "parent tool call must not be tagged as a subagent: {parent}"
        );
    }
}

/// When `agy acp` omits `rawOutput`/`content` on `invoke_subagent` completion, binding the
/// discovered child `conversationId` promotes it to background work, routes `<child_uuid>:call_*`
/// updates to the spawning call id, and allows `manage_subagents` (`kill`) to cancel it.
#[test]
fn binding_omitted_conversation_id_routes_child_calls_and_enables_kill() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    annotate(&mut tree, call("in_progress"));
    // `completed` without `rawOutput`/`content` (real `agy acp` wire shape).
    let started = annotate(&mut tree, call("completed"));
    assert_eq!(started[0]["state"], "running");
    assert!(started[0].get("agentId").is_none());
    assert_eq!(tree.antigravity_unlinked_running().len(), 1);

    assert!(tree.bind_antigravity_conversation(CALL, CHILD_CID));
    assert!(!tree.bind_antigravity_conversation(CALL, CHILD_CID), "idempotent rebind");
    assert!(tree.antigravity_unlinked_running().is_empty());
    assert_eq!(tree.antigravity_running(), vec![(CALL.to_owned(), CHILD_CID.to_owned())]);
    assert_eq!(tree.running_antigravity_children().len(), 1);

    let child = annotate_params(
        &mut tree,
        json!({
            "sessionUpdate": "tool_call",
            "toolCallId": format!("{CHILD_CID}:call_12345"),
            "name": "run_command",
            "status": "pending"
        }),
    );
    assert_eq!(child.pointer("/_meta/acpmux/subagent"), Some(&json!(CALL)));

    let killed = annotate(
        &mut tree,
        json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_kill_1",
            "name": "manage_subagents",
            "status": "completed",
            "args": {"Action": "kill", "ConversationIds": [CHILD_CID]}
        }),
    );
    assert_eq!(killed.len(), 1, "{killed:?}");
    assert_eq!(killed[0]["id"], CALL);
    assert_eq!(killed[0]["state"], "cancelled");
    assert!(tree.running_now(true).is_empty());
}

/// On replay (`live == false`), `self.running` is not populated; a follow-up nameless
/// `tool_call_update` carrying `conversationId` must still record `agentId` and `background`.
#[test]
fn replayed_nameless_invoke_update_preserves_conversation_id() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    let mut start = json!({"sessionId": CHAT, "update": call("in_progress")});
    tree.annotate_live(&mut start, false);
    let mut launch = json!({
        "sessionId": CHAT,
        "update": {
            "sessionUpdate": "tool_call_update",
            "toolCallId": CALL,
            "status": "completed",
            "rawOutput": {"conversationId": "child-conv-replayed-1"}
        }
    });
    tree.annotate_live(&mut launch, false);
    let events = launch
        .pointer("/_meta/acpmux/subagents")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    assert_eq!(events.len(), 1, "{events:?}");
    assert_eq!(events[0]["agentId"], "child-conv-replayed-1");
    assert_eq!(events[0]["background"], true);
    assert_eq!(
        tree.antigravity_conversation_for(None, Some(CALL)).as_deref(),
        Some("child-conv-replayed-1")
    );
}

/// Even when `agy acp` omits `rawOutput`/`content` on `invoke_subagent` completion (so no child
/// `conversationId` is bound yet), the subagent is still `background: true` and survives parent
/// turn end (`end_foreground`) and daemon restart adoption (`adopt`) with its pending prompt/role.
#[test]
fn unlinked_invoke_subagent_is_background_and_survives_turn_end_and_adopt() {
    let mut log_tree = SubagentTree::default();
    log_tree.set_own(Some(CHAT));
    let started = annotate(&mut log_tree, call("in_progress"));
    assert_eq!(started[0]["background"], json!(true));
    let completed = annotate(&mut log_tree, call("completed"));
    assert_eq!(completed[0]["state"], "running");
    assert_eq!(completed[0]["background"], json!(true));
    assert_eq!(log_tree.background_running(), 1);

    // Parent turn ends / next turn starts: unlinked Antigravity child MUST stay running.
    log_tree.end_foreground();
    assert_eq!(log_tree.running_now(false), vec![(CALL, Some("Workspace Explorer"))]);
    assert_eq!(log_tree.antigravity_unlinked_running().len(), 1);

    // Adoption into a fresh daemon tree preserves both `antigravity.agents` and `pending_spawns`.
    let mut live = SubagentTree::default();
    live.set_own(Some(CHAT));
    live.adopt(log_tree);
    assert_eq!(live.background_running(), 1);
    assert_eq!(live.running_now(false), vec![(CALL, Some("Workspace Explorer"))]);
    let unlinked = live.antigravity_unlinked_running();
    assert_eq!(unlinked.len(), 1);
    assert_eq!(unlinked[0].0, CALL);
    assert_eq!(unlinked[0].1.as_deref(), Some(PROMPT));
    assert_eq!(unlinked[0].2.as_deref(), Some("Workspace Explorer"));
}
