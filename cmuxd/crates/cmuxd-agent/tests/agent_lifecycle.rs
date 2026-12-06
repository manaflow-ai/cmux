use cmuxd_agent::{AgentEngine, AgentEvent, AgentStartSpec, SessionPhase};
use cmuxd_proto::{AgentKind, AgentSessionId, PermissionDecision};
use std::time::{Duration, Instant};

fn mock_spec(id: &str) -> AgentStartSpec {
    AgentStartSpec {
        session_id: AgentSessionId::new(id),
        kind: AgentKind::Mock,
        title: "mock".into(),
        cwd: "/tmp".into(),
        command: None,
        args: vec![],
        env: vec![],
        model: None,
    }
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

    // Tiny POSIX shell ACP JSON-RPC 2.0 responder verifying real stdio framing
    let script = r#"
while IFS= read -r line; do
  case "$line" in
    *'"method":"session/prompt"'*)
      printf '{"jsonrpc":"2.0","method":"session/update","params":{"text":"hello-from-acp-stdio"}}\n'
      printf '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}\n'
      exit 0
      ;;
  esac
done
"#;

    engine
        .start_session(AgentStartSpec {
            session_id: sid.clone(),
            kind: AgentKind::AcpStdio,
            title: "real-acp".into(),
            cwd: "/tmp".into(),
            command: Some("/bin/sh".into()),
            args: vec!["-c".into(), script.into()],
            env: vec![],
            model: None,
        })
        .unwrap();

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
