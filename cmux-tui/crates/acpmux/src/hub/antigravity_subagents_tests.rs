use super::*;

#[test]
fn classify_jsonl_distinguishes_running_completed_and_failed_subagents() {
    let running_with_tools = concat!(
        r#"{"step_index":1,"type":"USER_INPUT","status":"DONE"}"#,
        "
",
        r#"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","input_tokens":400,"output_tokens":120,"tool_calls":[{"name":"grep_search"}]}"#,
        "
",
        r#"{"step_index":3,"type":"GENERIC","status":"RUNNING"}"#,
        "
"
    );
    assert_eq!(
        classify_jsonl(running_with_tools),
        ChildLifecycle::Running { tool_uses: 1, tokens: 520, action: Some("grep_search".into()) }
    );

    let completed = concat!(
        r#"{"step_index":1,"type":"USER_INPUT","status":"DONE"}"#,
        "
",
        r#"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","input_tokens":500,"output_tokens":100,"tool_calls":[{"name":"read_file"}]}"#,
        "
",
        r#"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","input_tokens":600,"output_tokens":150,"created_at":"2026-12-16T06:00:00Z"}"#,
        "
"
    );
    assert_eq!(
        classify_jsonl(completed),
        ChildLifecycle::Completed { tool_uses: 1, tokens: 1350, ended_at: Some(1797400800000) }
    );

    let failed = concat!(
        r#"{"step_index":1,"type":"USER_INPUT","status":"DONE"}"#,
        "
",
        r#"{"step_index":2,"type":"ERROR_MESSAGE","status":"ERROR","error":"quota exceeded","created_at":"2026-12-16T06:01:00Z"}"#,
        "
"
    );
    assert_eq!(
        classify_jsonl(failed),
        ChildLifecycle::Failed {
            error: Some("quota exceeded".into()),
            ended_at: Some(1797400860000),
        }
    );
}

#[test]
fn reconcile_antigravity_subagents_keeps_child_live_across_parent_turn_end_and_settles_on_done() {
    let brain = tempfile::tempdir().unwrap();
    let conv_id = "child-conv-reconcile-1";
    let log_dir = brain.path().join(conv_id).join(".system_generated/logs");
    std::fs::create_dir_all(&log_dir).unwrap();
    let transcript = log_dir.join("transcript.jsonl");
    std::fs::write(
        &transcript,
        concat!(
            r#"{"step_index":1,"type":"USER_INPUT","status":"DONE"}"#, "
",
            r#"{"step_index":2,"type":"PLANNER_RESPONSE","status":"RUNNING","tool_calls":[{"name":"read_file"}]}"#, "
"
        ),
    )
    .unwrap();

    // Point the test seam at our tempdir brain folder.
    struct RestoreBrain(Option<PathBuf>);
    impl Drop for RestoreBrain {
        fn drop(&mut self) {
            *AGY_BRAIN_FOR_TEST.lock().unwrap_or_else(|e| e.into_inner()) = self.0.take();
        }
    }
    let _restore =
        RestoreBrain(AGY_BRAIN_FOR_TEST.lock().unwrap().replace(brain.path().to_path_buf()));

    let cfg = crate::config::Config::default();
    let store = Box::new(crate::store::MemoryStore::default());
    let hub = Hub::new(cfg, store);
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
    assert!(hub.reconcile_antigravity_subagents(&session), "child is still running");
    assert_eq!(session.subagents.lock().unwrap().running_now(false).len(), 1);

    // Now the child completes its final planner step with no further tool calls.
    std::fs::write(
        &transcript,
        concat!(
            r#"{"step_index":1,"type":"USER_INPUT","status":"DONE"}"#, "
",
            r#"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-16T06:05:00Z"}"#, "
"
        ),
    )
    .unwrap();

    assert!(!hub.reconcile_antigravity_subagents(&session), "child settled");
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
