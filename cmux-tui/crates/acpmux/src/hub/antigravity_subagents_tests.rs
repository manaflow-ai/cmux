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

/// Reproduces real `agy acp` sessions where `invoke_subagent` `completed` omits `rawOutput` and
/// `content`, multiple subagents launch in parallel, child tool calls stream under the parent
/// `sessionId` with `<child_uuid>:call_*`, and `manage_subagents` (`kill`) targets one child by
/// `conversationId`.
#[tokio::test]
async fn resolves_omitted_conversation_ids_routes_child_calls_emits_brief_and_handles_kill()
-> Result<(), Box<dyn std::error::Error>> {
    let home = tempfile::tempdir()?;
    let brain = home.path().join("brain");
    let child_a = "0212018e-7492-4995-b3ac-af130de144c4";
    let child_b = "6264fa6d-fc46-4112-a782-75ea382e5fe5";
    let prompt_a = "Audit why Claude sessions stay on Mac minis.";
    let prompt_b = "Read latency.jsonl and rank Claude hooks by cost.";

    let parent_lines = [
        json!({
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "tool_calls": [
                {"name": "invoke_subagent", "args": {"Role": "\"Fleet Placement Auditor\""}},
                {"name": "invoke_subagent", "args": {"Role": "\"Hooks Auditor\""}}
            ]
        }),
        json!({
            "step_index": 2,
            "type": "GENERIC",
            "status": "DONE",
            "content": format!("Created the following subagent:\n{{\"conversationId\":\"{child_a}\"}}")
        }),
        json!({
            "step_index": 3,
            "type": "GENERIC",
            "status": "DONE",
            "content": format!("Created the following subagent:\n{{\"conversationId\":\"{child_b}\"}}")
        }),
    ]
    .iter()
    .map(ToString::to_string)
    .collect::<Vec<_>>()
    .join("\n")
        + "\n";

    let child_line = |prompt: &str| {
        format!(
            "{}\n",
            json!({
                "step_index": 0,
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "created_at": "2026-12-18T02:15:29Z",
                "content": format!(
                    "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-18T02:15:28Z sender={PARENT_CID} priority=MESSAGE_PRIORITY_HIGH content={prompt}\n</SYSTEM_MESSAGE>"
                )
            })
        )
    };

    for (cid, body) in [
        (PARENT_CID, parent_lines),
        (child_a, child_line(prompt_a)),
        (child_b, child_line(prompt_b)),
    ] {
        let dir = brain.join(cid).join(".system_generated/logs");
        std::fs::create_dir_all(&dir)?;
        std::fs::write(dir.join("transcript.jsonl"), body)?;
    }

    let hub = agy_hub(home.path())?;
    let session = hub.resolve("chat-agy")?;

    // Spawn both subagents via `invoke_subagent` with NO `rawOutput`/`content` on completion.
    for (call_id, role, prompt) in
        [("call_a", "Fleet Placement Auditor", prompt_a), ("call_b", "Hooks Auditor", prompt_b)]
    {
        let mut start = json!({
            "sessionId": PARENT_CID,
            "update": {
                "sessionUpdate": "tool_call",
                "toolCallId": call_id,
                "name": "invoke_subagent",
                "status": "in_progress",
                "rawInput": {"Role": role, "TypeName": "research", "Prompt": prompt}
            }
        });
        let brief = {
            let mut tree = session.subagents.lock().unwrap();
            tree.set_own(Some(PARENT_CID));
            let brief = tree.take_antigravity_brief(&start["update"]);
            tree.annotate_live(&mut start, true);
            brief
        };
        let (brief_call, brief_text) = brief.ok_or("expected initial subagent brief")?;
        assert_eq!(brief_call, call_id);
        assert_eq!(brief_text, prompt);
        hub.emit_antigravity_brief(&session, &brief_call, &brief_text);

        let mut done = json!({
            "sessionId": PARENT_CID,
            "update": {
                "sessionUpdate": "tool_call_update",
                "toolCallId": call_id,
                "name": "invoke_subagent",
                "status": "completed",
                "rawInput": {"Role": role, "TypeName": "research", "Prompt": prompt}
            }
        });
        {
            let mut tree = session.subagents.lock().unwrap();
            hub.resolve_antigravity_before_annotate(&mut tree, Some(PARENT_CID), &done["update"]);
            tree.annotate_live(&mut done, true);
        }
        assert_eq!(
            done.pointer("/_meta/acpmux/subagents/0/background"),
            Some(&json!(true)),
            "resolved invoke_subagent must be marked background: {done}"
        );
    }

    // Both children are bound to their exact respective conversationIds, never swapped.
    {
        let tree = session.subagents.lock().unwrap();
        assert_eq!(
            tree.antigravity_conversation_for(None, Some("call_a")),
            Some(child_a.to_owned())
        );
        assert_eq!(
            tree.antigravity_conversation_for(None, Some("call_b")),
            Some(child_b.to_owned())
        );
    }

    // Child B's streamed tool call routes directly to `call_b` (not parent).
    let mut child_tool = json!({
        "sessionId": PARENT_CID,
        "update": {
            "sessionUpdate": "tool_call",
            "toolCallId": format!("{child_b}:call_read_latency"),
            "name": "read_file",
            "kind": "read",
            "status": "pending",
            "title": "Read latency.jsonl"
        }
    });
    let owner = {
        let mut tree = session.subagents.lock().unwrap();
        tree.annotate_live(&mut child_tool, true)
    };
    assert_eq!(owner.as_deref(), Some("call_b"));
    assert_eq!(child_tool.pointer("/_meta/acpmux/subagent"), Some(&json!("call_b")));

    // `manage_subagents(kill)` for Child A immediately transitions `call_a` to `cancelled`.
    let mut kill = json!({
        "sessionId": PARENT_CID,
        "update": {
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_kill_a",
            "name": "manage_subagents",
            "status": "completed",
            "args": {"Action": "kill", "ConversationIds": [child_a]}
        }
    });
    {
        let mut tree = session.subagents.lock().unwrap();
        hub.resolve_antigravity_before_annotate(&mut tree, Some(PARENT_CID), &kill["update"]);
        tree.annotate_live(&mut kill, true);
    }
    assert_eq!(kill.pointer("/_meta/acpmux/subagents/0/id"), Some(&json!("call_a")));
    assert_eq!(kill.pointer("/_meta/acpmux/subagents/0/state"), Some(&json!("cancelled")));

    // Brief `user_message_chunk` records are stored with `_meta.acpmux.subagent` set.
    let mut events = Vec::new();
    hub.store.scan("chat-agy", 0, &mut |e| {
        events.push(e);
        true
    })?;
    assert!(
        events.iter().any(|e| e.kind == "user_message_chunk"
            && e.msg.pointer("/params/_meta/acpmux/subagent") == Some(&json!("call_a"))
            && e.msg.pointer("/params/update/content/text") == Some(&json!(prompt_a))),
        "expected subagent-scoped brief for call_a: {events:?}"
    );
    Ok(())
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

#[tokio::test]
async fn poll_forwards_ended_at_and_parent_messages_to_subagent_meta()
-> Result<(), Box<dyn std::error::Error>> {
    let home = std::env::temp_dir().join(format!("acpmux-agy-parent-msgs-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    let logs = home.join("brain").join(CHILD_CID).join(".system_generated/logs");
    std::fs::create_dir_all(&logs)?;
    let transcript = logs.join("transcript.jsonl");

    let hub = agy_hub(&home)?;
    let session = hub.resolve("chat-agy")?;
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
                "rawInput": {"Role": "Storage Host Audit", "TypeName": "self", "Prompt": "Audit"},
                "rawOutput": {"conversationId": CHILD_CID}
            }
        });
        tree.annotate_live(&mut params, true);
    }

    {
        let mut f = std::fs::File::create(&transcript)?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-18T10:00:10Z",
                "tool_calls": [
                    {"name": "send_message", "args": {"Recipient": format!("\"{PARENT_CID}\""), "Message": "\"Storage audit complete.\""}}
                ]
            })
        )?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 2,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-18T10:00:12Z",
                "content": "Sent report."
            })
        )?;
        f.flush()?;
    }

    let mut tails = HashMap::new();
    let keep = hub.poll_antigravity_subagents(&session, &mut tails).await;
    assert!(!keep, "completed child stops polling");

    let mut events = Vec::new();
    hub.store.scan("chat-agy", 0, &mut |e| {
        events.push(e);
        true
    })?;
    let done = events
        .iter()
        .find(|e| e.kind == "subagent_state_update")
        .ok_or("expected subagent_state_update record")?;
    let sub = done
        .msg
        .pointer("/params/_meta/acpmux/subagents/0")
        .ok_or("expected annotated subagent")?;
    assert_eq!(sub["state"], "completed");
    assert!(sub["endedAt"].as_u64().is_some(), "expected endedAt on completion: {sub}");
    assert_eq!(sub["parentMessages"][0]["text"], "Storage audit complete.");
    assert_eq!(sub["parentMessages"][0]["id"], format!("{CALL_ID}:1"));
    let _ = std::fs::remove_dir_all(&home);
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn poll_emits_delta_only_parent_messages_once_and_skips_activity_only_churn()
-> Result<(), Box<dyn std::error::Error>> {
    let home =
        std::env::temp_dir().join(format!("acpmux-agy-delta-throttle-{}", uuid::Uuid::now_v7()));
    let _ = std::fs::remove_dir_all(&home);
    let logs = home.join("brain").join(CHILD_CID).join(".system_generated/logs");
    std::fs::create_dir_all(&logs)?;
    let transcript = logs.join("transcript.jsonl");

    let hub = agy_hub(&home)?;
    let session = hub.resolve("chat-agy")?;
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
                "rawInput": {"Role": "Audit", "TypeName": "self", "Prompt": "Run audit"},
                "rawOutput": {"conversationId": CHILD_CID}
            }
        });
        tree.annotate_live(&mut params, true);
    }

    let append_line = |v: Value| -> std::io::Result<()> {
        let mut f = std::fs::OpenOptions::new().create(true).append(true).open(&transcript)?;
        writeln!(f, "{v}")?;
        f.flush()
    };

    let mut tails = HashMap::new();
    let read_progress = |hub: &Hub| -> Vec<crate::store::EventRecord> {
        let mut events = Vec::new();
        hub.store
            .scan("chat-agy", 0, &mut |e| {
                if e.kind == "subagent_progress" || e.kind == "subagent_state_update" {
                    events.push(e);
                }
                true
            })
            .unwrap();
        events
    };

    // Tick 1: initial tool call + first parent message (emits immediately).
    append_line(json!({
        "step_index": 1,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "created_at": "2026-12-18T10:00:01Z",
        "model": "gemini-3",
        "input_tokens": 100,
        "output_tokens": 20,
        "tool_calls": [
            {"name": "send_message", "args": {"Recipient": format!("\"{PARENT_CID}\""), "Message": "\"First report\""}},
            {"name": "invoke_subagent", "args": {"Role": "Helper", "TypeName": "self", "Prompt": "Keep running"}}
        ]
    }))?;
    assert!(hub.poll_antigravity_subagents(&session, &mut tails).await);
    let ev1 = read_progress(&hub);
    assert_eq!(ev1.len(), 1, "first progress should emit immediately");
    assert!(
        ev1[0].msg.pointer("/params/update/parentMessages").is_none(),
        "parentMessages must not be duplicated in params.update: {}",
        ev1[0].msg
    );
    let msgs1 = ev1[0]
        .msg
        .pointer("/params/_meta/acpmux/subagents/0/parentMessages")
        .and_then(Value::as_array)
        .ok_or("expected parentMessages in _meta.acpmux.subagents[0]")?;
    assert_eq!(msgs1.len(), 1);
    assert_eq!(msgs1[0]["id"], format!("{CALL_ID}:1"));
    assert_eq!(msgs1[0]["text"], "First report");

    // Tick 2 (+5s): line that ONLY bumps last_activity_ms (no semantic change) -> NO emission.
    tokio::time::advance(Duration::from_secs(5)).await;
    append_line(json!({
        "step_index": 2,
        "type": "GENERIC",
        "status": "RUNNING",
        "created_at": "2026-12-18T10:00:06Z"
    }))?;
    assert!(hub.poll_antigravity_subagents(&session, &mut tails).await);
    assert_eq!(
        read_progress(&hub).len(),
        1,
        "last_activity_ms-only line must not emit duplicate subagent_progress"
    );

    // Tick 3 (after throttle window): pure telemetry change emits WITHOUT re-sending parentMessages.
    append_line(json!({
        "step_index": 3,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "created_at": "2026-12-18T10:00:07Z",
        "input_tokens": 200,
        "output_tokens": 30,
        "tool_calls": [
            {"name": "read_file", "args": {"Path": "\"/repo/a.rs\""}}
        ]
    }))?;
    assert!(hub.poll_antigravity_subagents(&session, &mut tails).await);
    let ev3 = read_progress(&hub);
    assert_eq!(ev3.len(), 2, "telemetry change after throttle window should emit");
    assert!(
        ev3[1].msg.pointer("/params/_meta/acpmux/subagents/0/parentMessages").is_none(),
        "already-emitted parentMessages must not be re-sent: {}",
        ev3[1].msg
    );
    assert!(ev3[1].msg.pointer("/params/update/parentMessages").is_none());

    // Tick 4 (+1s, inside 3s telemetry throttle window): pure telemetry change is throttled.
    tokio::time::advance(Duration::from_secs(1)).await;
    append_line(json!({
        "step_index": 4,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "created_at": "2026-12-18T10:00:08Z",
        "input_tokens": 300,
        "output_tokens": 40,
        "tool_calls": [
            {"name": "read_file", "args": {"Path": "\"/repo/b.rs\""}}
        ]
    }))?;
    assert!(hub.poll_antigravity_subagents(&session, &mut tails).await);
    assert_eq!(
        read_progress(&hub).len(),
        2,
        "pure telemetry tick within throttle window must be suppressed"
    );

    // Tick 5 (+1s, still inside 3s throttle window): NEW parentMessage emits IMMEDIATELY with delta ONLY.
    tokio::time::advance(Duration::from_secs(1)).await;
    append_line(json!({
        "step_index": 5,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "created_at": "2026-12-18T10:00:09Z",
        "input_tokens": 400,
        "output_tokens": 50,
        "tool_calls": [
            {"name": "send_message", "args": {"Recipient": format!("\"{PARENT_CID}\""), "Message": "\"Second report\""}},
            {"name": "invoke_subagent", "args": {"Role": "Helper2", "TypeName": "self", "Prompt": "Still running"}}
        ]
    }))?;
    assert!(hub.poll_antigravity_subagents(&session, &mut tails).await);
    let ev5 = read_progress(&hub);
    assert_eq!(
        ev5.len(),
        3,
        "new parentMessage must emit immediately without waiting for throttle"
    );
    let msgs5 = ev5[2]
        .msg
        .pointer("/params/_meta/acpmux/subagents/0/parentMessages")
        .and_then(Value::as_array)
        .ok_or("expected delta parentMessages in tick 5")?;
    assert_eq!(msgs5.len(), 1, "only newly discovered parentMessage must be emitted: {msgs5:?}");
    assert_eq!(msgs5[0]["id"], format!("{CALL_ID}:5"));
    assert_eq!(msgs5[0]["text"], "Second report");
    assert!(ev5[2].msg.pointer("/params/update/parentMessages").is_none());

    // Tick 6 (+0s, inside throttle window): terminal completion emits IMMEDIATELY with unemitted msg 3 ONLY.
    append_line(json!({
        "step_index": 6,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "created_at": "2026-12-18T10:00:10Z",
        "tool_calls": [
            {"name": "send_message", "args": {"Recipient": format!("\"{PARENT_CID}\""), "Message": "\"Final report\""}}
        ]
    }))?;
    append_line(json!({
        "step_index": 7,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "created_at": "2026-12-18T10:00:11Z",
        "content": "All done."
    }))?;
    assert!(!hub.poll_antigravity_subagents(&session, &mut tails).await);
    let ev6 = read_progress(&hub);
    assert_eq!(ev6.len(), 4, "terminal completion must emit immediately");
    assert_eq!(ev6[3].kind, "subagent_state_update");
    assert!(ev6[3].msg.pointer("/params/update/parentMessages").is_none());
    let msgs6 = ev6[3]
        .msg
        .pointer("/params/_meta/acpmux/subagents/0/parentMessages")
        .and_then(Value::as_array)
        .ok_or("expected unemitted final parentMessage on terminal update")?;
    assert_eq!(
        msgs6.len(),
        1,
        "terminal update must deliver only unemitted parentMessages: {msgs6:?}"
    );
    assert_eq!(msgs6[0]["id"], format!("{CALL_ID}:6"));
    assert_eq!(msgs6[0]["text"], "Final report");

    let _ = std::fs::remove_dir_all(&home);
    Ok(())
}

#[tokio::test]
async fn reconcile_expires_silent_running_antigravity_transcript_past_age_out()
-> Result<(), Box<dyn std::error::Error>> {
    let home = std::env::temp_dir().join(format!(
        "acpmux-agy-aged-reconcile-{}-{}",
        std::process::id(),
        uuid::Uuid::new_v4()
    ));
    let conv_id = "27da1636-52a4-420e-b8da-617f18f3e06b";
    let tdir = home.join("brain").join(conv_id).join(".system_generated/logs");
    std::fs::create_dir_all(&tdir)?;
    // Transcript ended days ago on a SYSTEM_MESSAGE (e.g. parent hit usage.limit): state is Running
    // forever unless reconcile enforces AGE_OUT_MS against last_activity_ms.
    let stale_ts = "2020-01-01T00:00:00Z";
    std::fs::write(
        tdir.join("transcript.jsonl"),
        format!(
            "{}\n",
            json!({
                "step_index": 1,
                "source": "SYSTEM",
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "created_at": stale_ts,
                "content": "Background notification after usage limit"
            })
        ),
    )?;

    let mut cfg = Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent"))?;
    let hub = Hub::new(cfg, store);
    let session = hub.new_session(NewRequest::default()).await?;
    {
        let mut meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
        meta.harness = "antigravity".into();
        meta.family = Some("antigravity".into());
    }
    let call_id = "call_stale_agy_1";
    let mut spawn_params = json!({
        "sessionId": session.id,
        "update": {
            "sessionUpdate": "tool_call_update",
            "toolCallId": call_id,
            "name": "invoke_subagent",
            "status": "completed",
            "rawOutput": {"conversationId": conv_id}
        }
    });
    {
        let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
        tree.set_clock(crate::store::now_ms());
        tree.annotate_live(&mut spawn_params, true);
    }
    hub.refresh_work_below(&session);
    assert_eq!(session.subagents.lock().unwrap_or_else(|e| e.into_inner()).background_running(), 1);
    assert!(!hub.idle_eligible(&session), "running background subagent holds harness awake");

    // Reconcile against the stale transcript: must expire as aged_out and unblock hibernation.
    let still_running =
        hub.reconcile_antigravity_subagents_in(&session, std::slice::from_ref(&home));
    assert!(!still_running, "stale silent transcript must not remain running");
    assert_eq!(session.subagents.lock().unwrap_or_else(|e| e.into_inner()).background_running(), 0);
    assert!(hub.idle_eligible(&session), "expired subagent must unblock idle hibernation");

    let _ = std::fs::remove_dir_all(&home);
    Ok(())
}

#[tokio::test]
async fn reconcile_refreshes_expiry_activity_for_active_child_with_stale_last_event()
-> Result<(), Box<dyn std::error::Error>> {
    let home = std::env::temp_dir().join(format!(
        "acpmux-agy-active-refresh-{}-{}",
        std::process::id(),
        uuid::Uuid::new_v4()
    ));
    let conv_id = "8e60fa41-52a4-420e-b8da-617f18f3e06b";
    let tdir = home.join("brain").join(conv_id).join(".system_generated/logs");
    std::fs::create_dir_all(&tdir)?;
    let now_ms = crate::store::now_ms();
    let recent_ts = chrono::DateTime::from_timestamp_millis(now_ms as i64)
        .ok_or("valid current timestamp")?
        .to_rfc3339();
    // Timestamp-only SYSTEM_MESSAGE emits no progress record, so expiry.last_event can stay
    // older than AGE_OUT_MS even though the child transcript just saw activity.
    std::fs::write(
        tdir.join("transcript.jsonl"),
        format!(
            "{}\n",
            json!({
                "step_index": 1,
                "source": "SYSTEM",
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "created_at": recent_ts,
                "content": "Recent timestamp-only activity"
            })
        ),
    )?;

    let mut cfg = Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent"))?;
    let hub = Hub::new(cfg, store);
    let session = hub.new_session(NewRequest::default()).await?;
    {
        let mut meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
        meta.harness = "antigravity".into();
        meta.family = Some("antigravity".into());
    }
    let call_id = "call_active_agy_1";
    let mut spawn_params = json!({
        "sessionId": session.id,
        "update": {
            "sessionUpdate": "tool_call_update",
            "toolCallId": call_id,
            "name": "invoke_subagent",
            "status": "completed",
            "rawOutput": {"conversationId": conv_id}
        }
    });
    let stale_clock = now_ms.saturating_sub(crate::subagents::expiry::AGE_OUT_MS + 60_000);
    {
        let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
        tree.set_clock(stale_clock);
        tree.annotate_live(&mut spawn_params, true);
    }
    hub.refresh_work_below(&session);

    // Reconcile followed immediately by aged-out sweep must keep the active child running.
    let still_running =
        hub.reconcile_antigravity_subagents_in(&session, std::slice::from_ref(&home));
    assert!(still_running, "child with recent transcript activity must remain running");
    hub.finish_sweep_aged_subagents(&session, true);
    assert_eq!(
        session.subagents.lock().unwrap_or_else(|e| e.into_inner()).background_running(),
        1,
        "aged-out sweep must not expire child whose transcript activity was refreshed"
    );
    assert!(
        !hub.idle_eligible(&session),
        "active background subagent must still hold harness awake"
    );

    let _ = std::fs::remove_dir_all(&home);
    Ok(())
}

#[tokio::test]
async fn reconcile_reads_past_unparsed_chunk_and_defers_expiry_on_unread_tail()
-> Result<(), Box<dyn std::error::Error>> {
    let home = std::env::temp_dir().join(format!(
        "acpmux-agy-caught-up-{}-{}",
        std::process::id(),
        uuid::Uuid::new_v4()
    ));
    let conv_chunk = "11111111-52a4-420e-b8da-617f18f3e06b";
    let conv_tail = "22222222-52a4-420e-b8da-617f18f3e06b";
    let now_ms = crate::store::now_ms();
    let recent_ts = chrono::DateTime::from_timestamp_millis(now_ms as i64)
        .ok_or("valid current timestamp")?
        .to_rfc3339();

    // Case 1: stale step, then a >4 MiB unparsed chunk (returns Ok(false) while advancing offset),
    // then a recent step. Reconcile must keep draining and keep the child running.
    let dir1 = home.join("brain").join(conv_chunk).join(".system_generated/logs");
    std::fs::create_dir_all(&dir1)?;
    let stale_line = format!(
        "{}\n",
        json!({
            "step_index": 1,
            "source": "SYSTEM",
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "created_at": "2020-01-01T00:00:00Z",
            "content": "Old step"
        })
    );
    let recent_line = format!(
        "{}\n",
        json!({
            "step_index": 2,
            "source": "SYSTEM",
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "created_at": recent_ts,
            "content": "Recent step after huge unparsed chunk"
        })
    );
    let mut big_content = String::with_capacity(stale_line.len() + (5 << 20) + recent_line.len());
    big_content.push_str(&stale_line);
    // An oversized >2 MiB line (> MAX_LINE_BYTES) spanning past the 4 MiB chunk boundary so chunk 2
    // contains no parsed lines yet advances offset.
    for _ in 0..(5 << 20) {
        big_content.push('x');
    }
    big_content.push('\n');
    big_content.push_str(&recent_line);
    std::fs::write(dir1.join("transcript.jsonl"), big_content)?;

    // Case 2: stale step followed by an incomplete trailing line (no newline -> unread tail).
    let dir2 = home.join("brain").join(conv_tail).join(".system_generated/logs");
    std::fs::create_dir_all(&dir2)?;
    std::fs::write(
        dir2.join("transcript.jsonl"),
        format!(r#"{stale_line}{{"step_index":2,"partial":true"#),
    )?;

    let mut cfg = Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent"))?;
    let hub = Hub::new(cfg, store);
    let session = hub.new_session(NewRequest::default()).await?;
    {
        let mut meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
        meta.harness = "antigravity".into();
        meta.family = Some("antigravity".into());
    }
    let stale_clock = now_ms.saturating_sub(crate::subagents::expiry::AGE_OUT_MS + 60_000);
    for (call_id, conv_id) in [("call_chunk", conv_chunk), ("call_tail", conv_tail)] {
        let mut spawn_params = json!({
            "sessionId": session.id,
            "update": {
                "sessionUpdate": "tool_call_update",
                "toolCallId": call_id,
                "name": "invoke_subagent",
                "status": "completed",
                "rawOutput": {"conversationId": conv_id}
            }
        });
        let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
        tree.set_clock(stale_clock);
        tree.annotate_live(&mut spawn_params, true);
    }
    hub.refresh_work_below(&session);

    let still_running =
        hub.reconcile_antigravity_subagents_in(&session, std::slice::from_ref(&home));
    assert!(still_running, "both active/unread children must remain running");
    hub.finish_sweep_aged_subagents(&session, true);
    assert_eq!(
        session.subagents.lock().unwrap_or_else(|e| e.into_inner()).background_running(),
        2,
        "neither child may expire when unparsed chunk precedes recent activity or unread tail remains"
    );

    // If the partial-line file stopped updating past AGE_OUT_MS (old mtime), it must expire.
    let stale_mtime =
        std::time::SystemTime::UNIX_EPOCH + std::time::Duration::from_millis(stale_clock);
    std::fs::File::options()
        .write(true)
        .open(dir2.join("transcript.jsonl"))?
        .set_modified(stale_mtime)?;
    let still_running_after =
        hub.reconcile_antigravity_subagents_in(&session, std::slice::from_ref(&home));
    assert!(still_running_after, "chunk child with recent activity must remain running");
    assert_eq!(
        session.subagents.lock().unwrap_or_else(|e| e.into_inner()).background_running(),
        1,
        "stale partial trailing line with old mtime must age out instead of deferring forever"
    );

    let _ = std::fs::remove_dir_all(&home);
    Ok(())
}
