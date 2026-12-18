use super::*;

const CALL: &str = "call_workflow_987654321";
const CHAT: &str = "6a5e1856-9698-45c6-9817-db6a54c37218";

fn annotate(tree: &mut SubagentTree, update: Value) -> Vec<Value> {
    let mut params = json!({"sessionId": CHAT, "update": update});
    tree.annotate(&mut params);
    params.pointer("/_meta/acpmux/subagents").and_then(Value::as_array).cloned().unwrap_or_default()
}

fn workflow_call(status: &str, input: Value) -> Value {
    json!({
        "sessionUpdate": if status == "in_progress" { "tool_call" } else { "tool_call_update" },
        "toolCallId": CALL,
        "name": "run_workflow",
        "title": "Run run_workflow",
        "kind": "other",
        "status": status,
        "args": input,
        "rawInput": input,
    })
}

#[test]
fn script_path_run_workflow_maps_to_workflow_subagent_with_masked_args_digest() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    let input = json!({
        "Description": "Audit open PRs across packages",
        "ScriptPath": "/tmp/workflows/audit_prs.py",
        "Args": {"repo": "manaflow-ai/cmux", "token": "secret-value"},
    });

    let running = annotate(&mut tree, workflow_call("in_progress", input));
    assert_eq!(running.len(), 1, "{running:?}");
    assert_eq!(running[0]["id"], CALL);
    assert_eq!(running[0]["parent"], Value::Null);
    assert_eq!(running[0]["kind"], "workflow");
    assert_eq!(running[0]["name"], "Audit open PRs across packages");
    assert!(running[0].get("task").is_none(), "nothing repeats the title: {running:?}");
    assert_eq!(running[0]["scriptPath"], "/tmp/workflows/audit_prs.py");
    assert_eq!(running[0]["toolCallId"], CALL);
    assert_eq!(running[0]["state"], "running");
    assert!(running[0].get("background").is_none(), "its turn ends it: {running:?}");
    let digest = running[0]["argsDigest"].as_str().expect("argsDigest must be set");
    assert_eq!(digest.len(), 32);
    assert!(!running[0].to_string().contains("secret-value"), "raw Args must never leak");
    assert_eq!(tree.running_now(true), vec![(CALL, Some("Audit open PRs across packages"))]);
}

#[test]
fn background_launched_run_workflow_stays_running_on_completed_tool_call() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    let input = json!({
        "Description": "Fan out code review",
        "Script": "phase(\"Review\")\nlog(\"go\")",
    });

    annotate(&mut tree, workflow_call("in_progress", input.clone()));
    let mut launched = workflow_call("completed", input);
    launched["content"] = json!([{
        "type": "content",
        "content": {
            "type": "text",
            "text": "Tool is running as a background task with task id: 6a5e1856/task-4"
        }
    }]);

    let events = annotate(&mut tree, launched);
    assert_eq!(events.len(), 1, "{events:?}");
    assert_eq!(events[0]["kind"], "workflow");
    assert_eq!(events[0]["state"], "running");
    assert_eq!(events[0]["name"], "Fan out code review");
    assert_eq!(events[0]["background"], true, "its task outlives the turn: {events:?}");
    assert_eq!(events[0]["runId"], "wf_task-4");
    assert_eq!(tree.running_now(false), vec![(CALL, Some("Fan out code review"))]);
    assert_eq!(
        tree.antigravity_workflow_tasks(),
        vec![(CALL.to_owned(), "6a5e1856".to_owned(), "task-4".to_owned())]
    );

    // Its agents' conversations open from its rows; others do not.
    let agent = "a7b0b963-b8ce-44ab-8d68-bebd3578aab7";
    tree.note_antigravity_workflow_agents(CALL, vec![agent.to_owned(), "../escape".to_owned()]);
    assert_eq!(tree.antigravity_conversation_for(Some(agent), None).as_deref(), Some(agent));
    assert_eq!(tree.antigravity_conversation_for(Some("../escape"), None), None);
    assert_eq!(tree.antigravity_conversation_for(Some("42d6d751"), None), None);

    tree.end_antigravity_workflow_task(CALL);
    assert!(tree.antigravity_workflow_tasks().is_empty());
}

#[test]
fn launch_receipt_with_an_unsafe_task_is_not_read() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    let input = json!({"Description": "Escape", "Script": "log(1)"});
    annotate(&mut tree, workflow_call("in_progress", input.clone()));
    let mut launched = workflow_call("completed", input);
    launched["content"] = json!([{"type": "content", "content": {"type": "text",
        "text": "Tool is running as a background task with task id: ../../etc/task-4"}}]);
    let events = annotate(&mut tree, launched);
    assert_eq!(events[0]["state"], "running");
    assert!(events[0].get("runId").is_none());
    assert!(tree.antigravity_workflow_tasks().is_empty());
}

#[test]
fn synchronous_run_workflow_completes_with_output_preview() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    let input = json!({
        "Description": "Quick lint fan-out",
        "Script": "log(\"checked 4 files\")",
        "WaitMsBeforeAsync": 5000,
    });

    annotate(&mut tree, workflow_call("in_progress", input.clone()));
    let mut done = workflow_call("completed", input);
    done["content"] = json!([{
        "type": "content",
        "content": {
            "type": "text",
            "text": "Logs:\nchecked 4 files\nOutput:\nOK"
        }
    }]);

    let events = annotate(&mut tree, done);
    assert_eq!(events.len(), 1, "{events:?}");
    assert_eq!(events[0]["kind"], "workflow");
    assert_eq!(events[0]["state"], "completed");
    assert_eq!(events[0]["lastMessage"], "Logs:\nchecked 4 files\nOutput:\nOK");
    assert!(tree.running_now(true).is_empty());
}

#[test]
fn failed_and_cancelled_run_workflow_end_with_reason() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    let input = json!({"Description": "Broken workflow", "Script": "1 / 0"});

    annotate(&mut tree, workflow_call("in_progress", input.clone()));
    let mut failed = workflow_call("failed", input);
    failed["content"] = json!([{
        "type": "content",
        "content": {"type": "text", "text": "ZeroDivisionError: division by zero"}
    }]);
    let ended = annotate(&mut tree, failed);
    assert_eq!(ended[0]["state"], "failed");
    assert_eq!(ended[0]["error"], "ZeroDivisionError: division by zero");
    assert!(tree.running_now(true).is_empty());

    let mut cancelled = workflow_call("cancelled", json!({"Description": "Stopped"}));
    cancelled["toolCallId"] = json!("call_workflow_cancel");
    let ended = annotate(&mut tree, cancelled);
    assert_eq!(ended[0]["state"], "cancelled");
    assert!(tree.running_now(true).is_empty());
}

#[test]
fn inline_script_without_description_falls_back_to_workflow_and_first_code_line() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    let input = json!({
        "Script": "# comment\n\nphase(\"Discover\")\nlog(\"hi\")",
        "Args": Value::Null,
    });

    let events = annotate(&mut tree, workflow_call("in_progress", input));
    assert_eq!(events[0]["name"], "phase(\"Discover\")");
    assert!(events[0].get("task").is_none());
    assert!(events[0].get("argsDigest").is_none());
}

#[test]
fn nameless_run_workflow_update_preserves_name_and_stamps_started_at() {
    let mut tree = SubagentTree::default();
    tree.set_own(Some(CHAT));
    tree.set_clock(1_700_000_000_000);
    let input = json!({
        "Description": "Audit open PRs across packages",
        "ScriptPath": "/tmp/workflows/audit_prs.py",
    });

    let running = annotate(&mut tree, workflow_call("in_progress", input));
    assert_eq!(running[0]["name"], "Audit open PRs across packages");
    assert_eq!(running[0]["startedAt"], 1_700_000_000_000u64);

    tree.set_clock(1_700_000_004_000);
    let done = annotate(
        &mut tree,
        json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": CALL,
            "status": "completed",
            "content": [{"type": "content", "content": {"type": "text", "text": "All clear"}}]
        }),
    );
    assert_eq!(done.len(), 1, "{done:?}");
    assert_eq!(done[0]["kind"], "workflow");
    assert_eq!(done[0]["name"], "Audit open PRs across packages");
    assert_eq!(done[0]["startedAt"], 1_700_000_000_000u64);
    assert_eq!(done[0]["state"], "completed");
    assert_eq!(done[0]["lastMessage"], "All clear");
    assert!(tree.running_now(true).is_empty());
}
