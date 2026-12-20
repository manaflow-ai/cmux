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
    assert_eq!(running[0]["name"], "audit_prs");
    assert_eq!(running[0]["task"], "Audit open PRs across packages");
    assert_eq!(running[0]["scriptPath"], "/tmp/workflows/audit_prs.py");
    assert_eq!(running[0]["toolCallId"], CALL);
    assert_eq!(running[0]["state"], "running");
    assert!(running[0].get("background").is_none(), "its turn ends it: {running:?}");
    let digest = running[0]["argsDigest"].as_str().expect("argsDigest must be set");
    assert_eq!(digest.len(), 32);
    assert!(!running[0].to_string().contains("secret-value"), "raw Args must never leak");
    assert_eq!(tree.running_now(true), vec![(CALL, Some("audit_prs"))]);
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
    assert!(events[0].get("background").is_none());
    assert_eq!(tree.running_now(true), vec![(CALL, Some("Fan out code review"))]);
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
    assert_eq!(events[0]["name"], "Workflow");
    assert_eq!(events[0]["task"], "phase(\"Discover\")");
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
    assert_eq!(running[0]["name"], "audit_prs");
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
    assert_eq!(done[0]["name"], "audit_prs");
    assert_eq!(done[0]["startedAt"], 1_700_000_000_000u64);
    assert_eq!(done[0]["state"], "completed");
    assert_eq!(done[0]["lastMessage"], "All clear");
    assert!(tree.running_now(true).is_empty());
}
