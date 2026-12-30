//! Workflow subagent tree annotation test.

use super::*;
use crate::subagents::SubagentTree;
use acpmux_rpc::rpc::{Message, method};
use serde_json::Value;
use serde_json::json;

fn updates(msgs: &[Message]) -> Vec<(String, Value)> {
    msgs.iter()
        .filter_map(|m| match m {
            Message::Notification { method: m, params: Some(p) } if m == method::SESSION_UPDATE => {
                Some((p["sessionId"].as_str().unwrap_or("").to_owned(), p["update"].clone()))
            }
            _ => None,
        })
        .collect()
}

fn of_kind<'a>(out: &'a [(String, Value)], kind: &str) -> Vec<&'a Value> {
    out.iter().filter(|(_, u)| u["sessionUpdate"] == kind).map(|(_, u)| u).collect()
}

fn workflow_call(id: &str) -> Value {
    json!({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": id, "name": "Workflow",
        "input": {"scriptPath": "/tmp/wf.js", "args": {"pr": 24789}}}]}})
}

fn snapshot(items: Value) -> Value {
    json!({"type": "system", "subtype": "task_progress", "task_id": "wx2",
        "usage": {"total_tokens": 1000, "tool_uses": 1, "duration_ms": 500},
        "workflow_progress": items})
}

fn phase(index: u64, title: &str) -> Value {
    json!({"type": "workflow_phase", "index": index, "title": title})
}

fn launched(id: &str, transcript_dir: &str) -> Value {
    json!({"type": "user",
        "message": {"content": [{"type": "tool_result", "tool_use_id": id, "content": "Workflow launched in background. Task ID: wx2"}]},
        "tool_use_result": {"status": "async_launched", "taskId": "wx2", "taskType": "local_workflow",
            "outputFile": format!("{transcript_dir}/wx2.output")}})
}

/// The hub's subagent model carries the run's id, phases and agent changes.
#[test]
fn workflow_agents_reach_clients_in_the_subagent_model() {
    let mut tree = SubagentTree::default();
    tree.set_clock(5_000);
    let mut spawn = json!({"sessionId": "acp-1", "update": {"sessionUpdate": "subagent_spawned",
        "subagentSessionId": "acp-1/toolu_w", "name": "Workflow", "task": "Workflow"}});
    tree.annotate(&mut spawn);
    let mut progress = json!({"sessionId": "acp-1", "update": {"sessionUpdate": "subagent_progress",
        "subagentSessionId": "acp-1/toolu_w", "runId": "wf_4fe", "phases": [{"index": 1, "title": "Review"}],
        "workflowAgents": [{"index": 1, "state": "running", "label": "review:#1"}]}});
    tree.annotate(&mut progress);
    assert_eq!(
        progress["_meta"]["acpmux"]["subagents"],
        json!([{"id": "acp-1/toolu_w", "parent": null, "state": "running", "name": "Workflow", "task": "Workflow", "runId": "wf_4fe",
            "startedAt": 5_000,
            "phases": [{"index": 1, "title": "Review"}],
            "workflowAgents": [{"index": 1, "state": "running", "label": "review:#1"}]}])
    );
}

/// Claude Code sends no notification after it pauses a workflow (its agents
/// stop; a resume is a new task with the same run id): the pause ends the
/// subagent, saying so, and nothing of the run is kept.
#[tokio::test]
async fn a_paused_workflow_ends_as_paused() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    t.inbound(&workflow_call("toolu_w")).await;
    t.inbound(&launched("toolu_w", "/nonexistent")).await;
    let paused = json!({"type": "system", "subtype": "task_updated", "task_id": "wx2",
        "patch": {"status": "paused"}});
    let out = updates(&t.inbound(&paused).await);
    let ended = of_kind(&out, "subagent_state_update");
    assert_eq!(ended.len(), 1, "{out:?}");
    assert_eq!(
        (ended[0]["state"].clone(), ended[0]["reason"].clone()),
        (json!("cancelled"), json!("paused"))
    );
    // The run is gone: a late progress line and a late notification send nothing.
    assert!(updates(&t.inbound(&snapshot(json!([phase(1, "Review")]))).await).is_empty());
    let late = json!({"type": "system", "subtype": "task_notification", "task_id": "wx2", "status": "stopped"});
    assert!(updates(&t.inbound(&late).await).is_empty());

    // A notification that names no status still ends its task, as completed.
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    t.inbound(&workflow_call("toolu_w")).await;
    let bare = json!({"type": "system", "subtype": "task_notification", "tool_use_id": "toolu_w"});
    let out = updates(&t.inbound(&bare).await);
    assert_eq!(of_kind(&out, "subagent_state_update")[0]["state"], "completed", "{out:?}");

    let mut tree = SubagentTree::default();
    let mut spawn = json!({"sessionId": "acp-1", "update": {"sessionUpdate": "subagent_spawned",
        "subagentSessionId": "acp-1/toolu_w", "name": "Workflow"}});
    tree.annotate(&mut spawn);
    let mut end = json!({"sessionId": "acp-1", "update": ended[0].clone()});
    tree.annotate(&mut end);
    assert_eq!(end["_meta"]["acpmux"]["subagents"][0]["reason"], json!("paused"));
}

#[test]
fn progress_reaches_clients_in_the_subagent_model() {
    let mut tree = SubagentTree::default();
    tree.set_clock(5_000);
    let mut spawn = json!({"sessionId": "acp-1", "update": {"sessionUpdate": "subagent_spawned",
        "subagentSessionId": "acp-1/toolu_w", "name": "Workflow", "task": "Workflow",
        "_meta": {"claude": {"subagentType": "workflow", "toolUseId": "toolu_w"}}}});
    tree.annotate(&mut spawn);
    let mut progress = json!({"sessionId": "acp-1", "update": {"sessionUpdate": "subagent_progress",
        "subagentSessionId": "acp-1/toolu_w", "name": "probe", "tokens": 19738, "toolUses": 4, "elapsedMs": 3212,
        "action": "Count: n2", "agents": {"done": 1, "started": 3}}});
    tree.annotate(&mut progress);
    assert_eq!(
        progress["_meta"]["acpmux"]["subagents"],
        json!([{"id": "acp-1/toolu_w", "parent": null, "state": "running", "name": "probe", "task": "Workflow", "tokens": 19738,
            "toolUses": 4, "elapsedMs": 3212, "action": "Count: n2", "agents": {"done": 1, "started": 3},
            "startedAt": 5_000}])
    );
}

#[test]
fn a_background_subagent_reaches_clients_marked_background() {
    let mut tree = SubagentTree::default();
    tree.set_clock(5_000);
    let mut spawn = json!({"sessionId": "acp-1", "update": {"sessionUpdate": "subagent_spawned",
        "subagentSessionId": "acp-1/toolu_b", "name": "Watch", "task": "Watch", "background": true}});
    tree.annotate(&mut spawn);
    assert_eq!(
        spawn["_meta"]["acpmux"]["subagents"],
        json!([{"id": "acp-1/toolu_b", "parent": null, "name": "Watch", "task": "Watch", "state": "running", "background": true,
            "startedAt": 5_000}])
    );
    let mut moved = json!({"sessionId": "acp-1", "update": {"sessionUpdate": "subagent_progress",
        "subagentSessionId": "acp-1/toolu_f", "background": true}});
    tree.annotate(&mut moved);
    assert_eq!(
        moved["_meta"]["acpmux"]["subagents"],
        json!([{"id": "acp-1/toolu_f", "parent": null, "state": "running", "background": true}])
    );
}
