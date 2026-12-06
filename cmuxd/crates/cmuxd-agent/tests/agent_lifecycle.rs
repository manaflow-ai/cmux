use cmuxd_agent::{AgentEngine, AgentEvent, AgentStartSpec, SessionPhase};
use cmuxd_proto::{AgentKind, AgentSessionId, PermissionDecision};
use std::time::{Duration, Instant};

fn mock_spec(id: &str) -> AgentStartSpec {
    AgentStartSpec::minimal(AgentSessionId::new(id), AgentKind::Mock, "mock", "/tmp")
}

async fn wait_until<F: Fn() -> bool>(timeout: Duration, check: F) -> bool {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        if check() {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    false
}

#[tokio::test]
async fn turn_queue_streaming_and_after_seq_replay() {
    let engine = AgentEngine::new();
    let sid = AgentSessionId::new("agt-q1");
    engine.start_session(mock_spec("agt-q1")).unwrap();

    let _t1 = engine.send_prompt(&sid, "first".into()).unwrap();
    let _t2 = engine.send_prompt(&sid, "second".into()).unwrap();
    let _t3 = engine.send_prompt(&sid, "third".into()).unwrap();

    assert!(
        wait_until(Duration::from_secs(3), || {
            let entries = engine.transcript_after(&sid, 0).unwrap();
            entries
                .iter()
                .filter(|e| matches!(e.event, AgentEvent::TurnCompleted { .. }))
                .count()
                == 3
        })
        .await
    );

    let full = engine.transcript_after(&sid, 0).unwrap();
    let completed: Vec<String> = full
        .iter()
        .filter_map(|e| match &e.event {
            AgentEvent::TurnCompleted { summary, .. } => Some(summary.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(
        completed,
        vec!["completed: first", "completed: second", "completed: third"]
    );

    // Cursor replay returns only entries strictly after `mid_seq`
    let mid_seq = full[3].seq;
    let tail = engine.transcript_after(&sid, mid_seq).unwrap();
    assert_eq!(tail.len(), full.len() - 4);
    assert_eq!(tail[0].seq, mid_seq + 1);
}

#[tokio::test]
async fn permission_approval_and_denial_state_machine() {
    let engine = AgentEngine::new();
    let sid = AgentSessionId::new("agt-perm");
    engine.start_session(mock_spec("agt-perm")).unwrap();

    let _t1 = engine
        .send_prompt(&sid, "[require-permission:bash] run ls".into())
        .unwrap();

    assert!(
        wait_until(Duration::from_secs(3), || {
            engine.status(&sid).unwrap().phase == SessionPhase::AwaitingPermission
        })
        .await
    );

    let perm_id = engine
        .status(&sid)
        .unwrap()
        .pending_permission_id
        .expect("pending permission id");
    engine
        .resolve_permission(&sid, perm_id, PermissionDecision::Allow)
        .unwrap();

    assert!(
        wait_until(Duration::from_secs(3), || {
            engine.status(&sid).unwrap().phase == SessionPhase::Idle
        })
        .await
    );

    let entries = engine.transcript_after(&sid, 0).unwrap();
    assert!(
        entries
            .iter()
            .any(|e| matches!(e.event, AgentEvent::ToolCallFinished { ok: true, .. }))
    );
}

#[tokio::test]
async fn graceful_mid_turn_cancellation() {
    let engine = AgentEngine::new();
    let sid = AgentSessionId::new("agt-cancel");
    engine.start_session(mock_spec("agt-cancel")).unwrap();

    let _t = engine
        .send_prompt(&sid, "[slow:4000] long task".into())
        .unwrap();

    assert!(
        wait_until(Duration::from_secs(2), || {
            engine.status(&sid).unwrap().phase == SessionPhase::Running
        })
        .await
    );

    let start = Instant::now();
    assert!(engine.cancel_turn(&sid).unwrap());

    assert!(
        wait_until(Duration::from_secs(2), || {
            engine
                .transcript_after(&sid, 0)
                .unwrap()
                .iter()
                .any(|e| matches!(e.event, AgentEvent::TurnCancelled { .. }))
        })
        .await
    );
    assert!(
        start.elapsed() < Duration::from_secs(1),
        "cancellation should be immediate"
    );
}

#[cfg(unix)]
#[tokio::test]
async fn real_acp_stdio_subprocess_jsonrpc_roundtrip() {
    let engine = AgentEngine::new();
    let sid = AgentSessionId::new("agt-acp-real");

    // Tiny POSIX shell ACP JSON-RPC 2.0 responder verifying sequential handshake & returned sessionId
    let script = r#"
while IFS= read -r line; do
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}\n'
      ;;
    *'"method":"session/new"'*)
      printf '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"acp-real-sid-42"}}\n'
      ;;
    *'"method":"session/prompt"'*)
      case "$line" in
        *'"sessionId":"acp-real-sid-42"'*)
          printf '{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hello-from-acp-stdio"}}}}\n'
          printf '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}\n'
          ;;
      esac
      ;;
  esac
done
"#;

    let mut acp_spec =
        AgentStartSpec::minimal(sid.clone(), AgentKind::AcpStdio, "real-acp", "/tmp");
    acp_spec.command = Some("/bin/sh".into());
    acp_spec.args = vec!["-c".into(), script.into()];
    engine.start_session(acp_spec).unwrap();

    let _ = engine.send_prompt(&sid, "ping acp".into()).unwrap();

    assert!(
        wait_until(Duration::from_secs(4), || {
            engine
                .transcript_after(&sid, 0)
                .unwrap()
                .iter()
                .any(|e| matches!(e.event, AgentEvent::TurnCompleted { .. }))
        })
        .await
    );

    let entries = engine.transcript_after(&sid, 0).unwrap();
    assert!(entries.iter().any(|e| match &e.event {
        AgentEvent::TextDelta { text, .. } => text == "hello-from-acp-stdio",
        _ => false,
    }));
}

#[tokio::test]
async fn durable_agent_store_preserves_chats_transcripts_titles_and_search_across_restart() {
    let dir = std::env::temp_dir().join(format!(
        "cmuxd_agent_durable_{}_{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let _ = std::fs::remove_dir_all(&dir);

    let sid = AgentSessionId::new("agt-persist-1");
    {
        let engine = AgentEngine::open(Some(&dir)).unwrap();
        let mut spec =
            AgentStartSpec::minimal(sid.clone(), AgentKind::Mock, "initial-title", "/repo/app");
        spec.model = Some("claude-opus-4-6".into());
        spec.external_session_id = Some("ext-uuid-1234".into());
        engine.start_session(spec).unwrap();

        engine
            .send_prompt(&sid, "refactor quantum hyperdrive serializer".into())
            .unwrap();
        assert!(
            wait_until(Duration::from_secs(3), || {
                engine
                    .transcript_after(&sid, 0)
                    .unwrap()
                    .iter()
                    .any(|e| matches!(e.event, AgentEvent::TurnCompleted { .. }))
            })
            .await
        );
        engine
            .rename_session(&sid, "Hyperdrive Refactor".into())
            .unwrap();
        engine
            .update_config(
                &sid,
                Some("claude-sonnet-4-6".into()),
                Some("high".into()),
                Some("acceptEdits".into()),
            )
            .unwrap();
    }

    // Corrupt trailing partial line in transcript to simulate abrupt SIGKILL mid-write
    {
        use std::io::Write;
        let tpath = dir.join("agents/transcripts/agt-persist-1.ndjson");
        let mut f = std::fs::OpenOptions::new()
            .append(true)
            .open(&tpath)
            .unwrap();
        f.write_all(b"{\"seq\":999,\"ts_ms\":1,\"session_id\":\"agt-persist-1\"")
            .unwrap();
    }

    // Reopen fresh engine from disk -> 100% of state, title, config, transcript & search survives
    let reopened = AgentEngine::open(Some(&dir)).unwrap();
    let status = reopened.status(&sid).unwrap();
    assert_eq!(status.title, "Hyperdrive Refactor");
    assert_eq!(status.model.as_deref(), Some("claude-sonnet-4-6"));
    assert_eq!(status.effort.as_deref(), Some("high"));
    assert_eq!(status.permission_mode.as_deref(), Some("acceptEdits"));
    assert_eq!(status.external_session_id.as_deref(), Some("ext-uuid-1234"));

    let entries = reopened.transcript_after(&sid, 0).unwrap();
    assert!(
        entries.len() >= 3,
        "expected full persisted transcript, got {}",
        entries.len()
    );

    let hits = reopened.search_sessions("hyperdrive serializer", 10);
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].session_id, sid);
    assert_eq!(hits[0].title, "Hyperdrive Refactor");

    // Continuation turn picks up monotonically after persisted seq
    let prev_head = status.transcript_head_seq;
    reopened
        .send_prompt(&sid, "second turn after restart".into())
        .unwrap();
    assert!(
        wait_until(Duration::from_secs(3), || {
            reopened
                .transcript_after(&sid, prev_head)
                .unwrap()
                .iter()
                .any(|e| matches!(e.event, AgentEvent::TurnCompleted { .. }))
        })
        .await
    );
    let new_entries = reopened.transcript_after(&sid, prev_head).unwrap();
    assert_eq!(new_entries[0].seq, prev_head + 1);

    let _ = std::fs::remove_dir_all(&dir);
}
