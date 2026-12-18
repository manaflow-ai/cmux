use super::*;
use std::io::Write;

const PARENT_CID: &str = "f7e3c3e6-c5ce-40f0-99b6-916dd8839f1d";
const CHILD_CID: &str = "7d937ffe-46a3-4a30-a067-e04b3951b29d";
const CALL_ID: &str = "call_agy_tail_1";

fn agy_hub(home: &std::path::Path) -> Result<Arc<Hub>, Box<dyn std::error::Error>> {
    let cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"antigravity": {"kind": "acp", "argv": ["agy", "acp"]}},
        "defaultHarness": "antigravity",
        "store": {"mode": "memory"}
    }))?;
    let store = crate::store::open(&cfg.store, home)?;
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": "chat-agy",
        "name": "chat-agy",
        "harness": "antigravity",
        "family": "antigravity",
        "cwd": home,
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1,
        "agentSessionId": PARENT_CID
    }))?;
    store.save(&meta)?;
    let hub = Hub::new(cfg, store);
    let mut homes = hub.harness_homes();
    homes.antigravity = home.to_path_buf();
    hub.set_harness_homes(homes);
    Ok(hub)
}

#[tokio::test]
async fn poll_emits_live_progress_and_completion_from_child_transcript()
-> Result<(), Box<dyn std::error::Error>> {
    let home =
        std::env::temp_dir().join(format!("acpmux-agy-subagent-tailer-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    let logs = home.join("brain").join(CHILD_CID).join(".system_generated/logs");
    std::fs::create_dir_all(&logs)?;
    let transcript = logs.join("transcript.jsonl");

    let hub = agy_hub(&home)?;
    let session = hub.resolve("chat-agy")?;

    // Seed an Antigravity `invoke_subagent` completion with `conversationId`.
    {
        let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
        tree.set_own(Some(PARENT_CID));
        let mut params = json!({
            "sessionId": "chat-agy",
            "update": {
                "sessionUpdate": "tool_call_update",
                "toolCallId": CALL_ID,
                "name": "invoke_subagent",
                "status": "completed",
                "rawInput": {"Role": "Transcript Scout", "TypeName": "research", "Prompt": "Inspect logs"},
                "content": [{
                    "type": "content",
                    "content": {
                        "type": "text",
                        "text": format!("Created the following subagent:\n{{\"conversationId\": \"{CHILD_CID}\"}}")
                    }
                }]
            }
        });
        tree.annotate_live(&mut params, true);
    }

    // Write live running steps to the child transcript.
    {
        let mut f = std::fs::File::create(&transcript)?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 0,
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "created_at": "2026-12-16T07:28:21Z",
                "content": "Inspect logs"
            })
        )?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-16T07:28:22Z",
                "model": "gemini-4-neon-high",
                "input_tokens": 500,
                "cache_read_tokens": 0,
                "output_tokens": 120,
                "tool_calls": [
                    {"name": "read_file", "args": {"Path": "\"/repo/src/subagents.rs\""}}
                ]
            })
        )?;
        f.flush()?;
    }

    let mut tails = HashMap::new();
    let keep = hub.poll_antigravity_subagents(&session, &mut tails).await;
    assert!(keep, "child is still running");

    let mut events = Vec::new();
    hub.store.scan("chat-agy", 0, &mut |e| {
        events.push(e);
        true
    })?;
    let progress = events
        .iter()
        .find(|e| e.kind == "subagent_progress")
        .ok_or("expected subagent_progress record")?;
    let sub = progress
        .msg
        .pointer("/params/_meta/acpmux/subagents/0")
        .ok_or("expected annotated subagent progress")?;
    assert_eq!(sub["id"], CALL_ID);
    assert_eq!(sub["agentId"], CHILD_CID);
    assert_eq!(sub["state"], "running");
    assert_eq!(sub["tokens"], 620);
    assert_eq!(sub["toolUses"], 1);
    assert_eq!(sub["action"], "Read subagents.rs");
    assert_eq!(sub["model"], "gemini-4-neon-high");

    // Append completion (`send_message` to parent + final `PLANNER_RESPONSE`).
    {
        let mut f = std::fs::OpenOptions::new().append(true).open(&transcript)?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 2,
                "type": "GENERIC",
                "status": "DONE",
                "created_at": "2026-12-16T07:28:23Z",
                "content": "ok"
            })
        )?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 3,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-16T07:28:24Z",
                "model": "gemini-4-neon-high",
                "input_tokens": 300,
                "cache_read_tokens": 400,
                "output_tokens": 50,
                "tool_calls": [
                    {"name": "send_message", "args": {"Recipient": format!("\"{PARENT_CID}\""), "Message": "\"Found 2 gaps.\""}}
                ]
            })
        )?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 4,
                "type": "GENERIC",
                "status": "DONE",
                "created_at": "2026-12-16T07:28:25Z",
                "content": format!("Message sent to \"{PARENT_CID}\".")
            })
        )?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 5,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-16T07:28:26Z",
                "model": "gemini-4-neon-high",
                "input_tokens": 50,
                "cache_read_tokens": 500,
                "output_tokens": 10,
                "content": "Reported."
            })
        )?;
        f.flush()?;
    }

    let keep = hub.poll_antigravity_subagents(&session, &mut tails).await;
    assert!(!keep, "tailer stops once no Antigravity subagents remain running");

    let mut events = Vec::new();
    hub.store.scan("chat-agy", 0, &mut |e| {
        events.push(e);
        true
    })?;
    let ended = events
        .iter()
        .find(|e| e.kind == "subagent_state_update")
        .ok_or("expected subagent_state_update record")?;
    let sub = ended
        .msg
        .pointer("/params/_meta/acpmux/subagents/0")
        .ok_or("expected annotated subagent completion")?;
    assert_eq!(sub["id"], CALL_ID);
    assert_eq!(sub["state"], "completed");
    assert_eq!(sub["agentId"], CHILD_CID);
    assert_eq!(sub["result"], "Found 2 gaps.");
    assert_eq!(sub["lastMessage"], "Found 2 gaps.");
    assert_eq!(sub["tokens"], 1930);

    let _ = std::fs::remove_dir_all(&home);
    Ok(())
}

#[test]
fn transcript_tail_classifies_running_completed_failed_and_cancelled_subagents() {
    let classify = |jsonl: &str| {
        let mut tail = TranscriptTail::default();
        tail.ingest_jsonl(jsonl, None);
        tail.snapshot().clone()
    };

    let running_with_tools = concat!(
        r#"{"step_index":1,"type":"USER_INPUT","status":"DONE"}"#,
        "\n",
        r#"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","input_tokens":400,"cache_read_tokens":300,"output_tokens":120,"tool_calls":[{"name":"grep_search"}]}"#,
        "\n",
        r#"{"step_index":3,"type":"GENERIC","status":"RUNNING"}"#,
        "\n"
    );
    let snap = classify(running_with_tools);
    assert_eq!(snap.state, ChildState::Running);
    assert_eq!(snap.tool_uses, 1);
    assert_eq!(snap.tokens, 820);
    assert_eq!(snap.action.as_deref(), Some("grep_search"));

    let completed = concat!(
        r#"{"step_index":1,"type":"USER_INPUT","status":"DONE"}"#,
        "\n",
        r#"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","input_tokens":500,"output_tokens":100,"tool_calls":[{"name":"read_file"}]}"#,
        "\n",
        r#"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","input_tokens":600,"cache_read_tokens":200,"output_tokens":150,"created_at":"2026-12-16T06:00:00Z"}"#,
        "\n"
    );
    let snap = classify(completed);
    assert_eq!(snap.state, ChildState::Completed);
    assert_eq!(snap.tool_uses, 1);
    assert_eq!(snap.tokens, 1550);
    assert_eq!(snap.last_activity_ms, Some(1797400800000));

    let error_msg = concat!(
        r#"{"step_index":1,"type":"USER_INPUT","status":"DONE"}"#,
        "\n",
        r#"{"step_index":2,"type":"ERROR_MESSAGE","status":"ERROR","error":"quota exceeded","created_at":"2026-12-16T06:01:00Z"}"#,
        "\n"
    );
    let snap = classify(error_msg);
    assert_eq!(snap.state, ChildState::Failed(Some("quota exceeded".into())));
    assert_eq!(snap.last_activity_ms, Some(1797400860000));

    let planner_failed = concat!(
        r#"{"step_index":1,"type":"USER_INPUT","status":"DONE"}"#,
        "\n",
        r#"{"step_index":2,"type":"PLANNER_RESPONSE","status":"FAILED","content":"model timeout","created_at":"2026-12-16T06:02:00Z"}"#,
        "\n"
    );
    let snap = classify(planner_failed);
    assert_eq!(snap.state, ChildState::Failed(Some("model timeout".into())));
    assert_eq!(snap.last_activity_ms, Some(1797400920000));

    for status in ["CANCELLED", "CANCELED"] {
        let cancelled = format!(
            "{}\n{}\n",
            r#"{"step_index":1,"type":"USER_INPUT","status":"DONE"}"#,
            json!({
                "step_index": 2,
                "type": "PLANNER_RESPONSE",
                "status": status,
                "created_at": "2026-12-16T06:03:00Z"
            })
        );
        let snap = classify(&cancelled);
        assert_eq!(snap.state, ChildState::Cancelled, "status={status}");
        assert_eq!(snap.last_activity_ms, Some(1797400980000), "status={status}");
    }
}

#[tokio::test]
async fn reconcile_antigravity_subagents_keeps_child_live_across_parent_turn_end_and_settles_on_done()
{
    let store_dir = tempfile::tempdir().unwrap();
    let conv_id = "child-conv-reconcile-1";
    let log_dir = store_dir.path().join("brain").join(conv_id).join(".system_generated/logs");
    std::fs::create_dir_all(&log_dir).unwrap();
    let transcript = log_dir.join("transcript.jsonl");
    std::fs::write(
        &transcript,
        concat!(
            r#"{"step_index":1,"type":"USER_INPUT","status":"DONE"}"#,
            "\n",
            r#"{"step_index":2,"type":"PLANNER_RESPONSE","status":"RUNNING","tool_calls":[{"name":"read_file"}]}"#,
            "\n"
        ),
    )
    .unwrap();

    let cfg = crate::config::Config::default();
    let store = Box::new(crate::store::MemoryStore::default());
    let hub = Hub::new(cfg, store);
    let mut homes = hub.harness_homes();
    homes.antigravity = store_dir.path().to_path_buf();
    hub.set_harness_homes(homes);

    let mut meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": "agy-parent-lifecycle",
        "name": "agy-parent-lifecycle",
        "harness": "antigravity",
        "cwd": "/tmp",
        "status": "ready",
        "createdAt": 1,
        "updatedAt": 1,
    }))
    .unwrap();
    meta.family = Some("antigravity".to_owned());
    let session = hub.make_session(meta);
    hub.save_meta(&session);

    // Spawn child via `invoke_subagent` with `conversationId`.
    let mut spawn_start = json!({
        "sessionId": "agy-parent-conv",
        "update": {
            "sessionUpdate": "tool_call",
            "toolCallId": "call_bg_1",
            "name": "invoke_subagent",
            "status": "in_progress",
            "rawInput": {"Role": "Audit Worker", "TypeName": "research", "Prompt": "Audit"}
        }
    });
    let mut spawn_done = json!({
        "sessionId": "agy-parent-conv",
        "update": {
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_bg_1",
            "status": "completed",
            "rawOutput": {"conversationId": conv_id}
        }
    });
    {
        let mut tree = session.subagents.lock().unwrap();
        tree.annotate_live(&mut spawn_start, true);
        tree.annotate_live(&mut spawn_done, true);
    }

    // Parent turn ends (`end_foreground_subagents`): child MUST remain live!
    hub.end_foreground_subagents(&session);
    assert!(hub.reconcile_antigravity_subagents(&session).await, "child is still running");
    assert_eq!(session.subagents.lock().unwrap().running_now(false).len(), 1);

    // Now the child completes its final planner step with no further tool calls.
    std::fs::write(
        &transcript,
        concat!(
            r#"{"step_index":1,"type":"USER_INPUT","status":"DONE"}"#,
            "\n",
            r#"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-16T06:05:00Z"}"#,
            "\n"
        ),
    )
    .unwrap();

    assert!(!hub.reconcile_antigravity_subagents(&session).await, "child settled");
    assert!(session.subagents.lock().unwrap().running_now(false).is_empty());
    let records = hub.events(&session.id, 0, 100).unwrap();
    assert!(
        records.iter().any(|r| r.kind == "subagent_state_update"
            && r.msg.pointer("/params/update/subagentSessionId") == Some(&json!("call_bg_1"))
            && r.msg.pointer("/params/update/state") == Some(&json!("completed"))
            && r.msg.pointer("/params/update/reason") == Some(&json!("antigravity_transcript"))),
        "expected settled subagent_state_update: {records:?}"
    );
}

#[tokio::test]
async fn reconcile_antigravity_subagents_finds_isolated_home_brain_and_settles_failed_and_cancelled()
{
    let isolated_home = tempfile::tempdir().unwrap();
    let empty_default_store = tempfile::tempdir().unwrap();
    let isolated_brain = isolated_home.path().join(".gemini/antigravity-cli/brain");

    let cases = [
        ("call_failed_1", "child-iso-failed", "FAILED", "failed"),
        ("call_cancelled_1", "child-iso-cancelled", "CANCELLED", "cancelled"),
        ("call_canceled_1", "child-iso-canceled", "CANCELED", "cancelled"),
    ];
    for (_, conv_id, status, _) in cases {
        let log_dir = isolated_brain.join(conv_id).join(".system_generated/logs");
        std::fs::create_dir_all(&log_dir).unwrap();
        let body = format!(
            "{}\n{}\n",
            r#"{"step_index":1,"type":"USER_INPUT","status":"DONE"}"#,
            json!({
                "step_index": 2,
                "type": "PLANNER_RESPONSE",
                "status": status,
                "content": format!("ended with {status}"),
                "created_at": "2026-12-18T04:00:00Z"
            })
        );
        std::fs::write(log_dir.join("transcript.jsonl"), body).unwrap();
    }

    let cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {
            "antigravity": {
                "kind": "acp",
                "argv": ["agy", "acp"],
                "env": {"HOME": isolated_home.path()}
            }
        },
        "defaultHarness": "antigravity",
        "store": {"mode": "memory"}
    }))
    .unwrap();
    let store = Box::new(crate::store::MemoryStore::default());
    let hub = Hub::new(cfg, store);
    let mut homes = hub.harness_homes();
    homes.antigravity = empty_default_store.path().to_path_buf();
    hub.set_harness_homes(homes);

    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": "agy-isolated-reconcile",
        "name": "agy-isolated-reconcile",
        "harness": "antigravity",
        "family": "antigravity",
        "cwd": isolated_home.path(),
        "status": "ready",
        "createdAt": 1,
        "updatedAt": 1,
    }))
    .unwrap();
    let session = hub.make_session(meta);
    hub.save_meta(&session);

    {
        let mut tree = session.subagents.lock().unwrap();
        for (call_id, conv_id, _, _) in cases {
            let mut start = json!({
                "sessionId": "agy-parent-iso",
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": call_id,
                    "name": "invoke_subagent",
                    "status": "in_progress",
                    "rawInput": {"Role": "Worker", "TypeName": "research", "Prompt": "Work"}
                }
            });
            let mut done = json!({
                "sessionId": "agy-parent-iso",
                "update": {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": call_id,
                    "status": "completed",
                    "rawOutput": {"conversationId": conv_id}
                }
            });
            tree.annotate_live(&mut start, true);
            tree.annotate_live(&mut done, true);
        }
        assert_eq!(tree.background_running(), 3);
    }

    assert!(
        !hub.reconcile_antigravity_subagents(&session).await,
        "all failed/cancelled isolated-HOME subagents must settle"
    );
    assert_eq!(
        session.subagents.lock().unwrap().background_running(),
        0,
        "settled failed/cancelled children must unblock idle/hibernation"
    );

    let records = hub.events(&session.id, 0, 100).unwrap();
    for (call_id, _, _, expected_state) in cases {
        assert!(
            records.iter().any(|r| r.kind == "subagent_state_update"
                && r.msg.pointer("/params/update/subagentSessionId") == Some(&json!(call_id))
                && r.msg.pointer("/params/update/state") == Some(&json!(expected_state))
                && r.msg.pointer("/params/update/reason")
                    == Some(&json!("antigravity_transcript"))),
            "expected {call_id} settled as {expected_state}: {records:?}"
        );
    }
}
