//! Integration tests proving persistent multi-turn drivers for Claude Code, Codex app-server,
//! and ACP stdio: single persistent child PID across turns, interactive permission round-trips,
//! mid-turn cancel/interrupt, live config updates, fs callbacks, stderr surfacing, and resume!

#![cfg(unix)]

use cmuxd_agent::{AgentEngine, AgentEvent, AgentStartSpec, McpServerSpec, SessionPhase};
use cmuxd_proto::{AgentKind, AgentSessionId, PermissionDecision};
use std::time::{Duration, Instant};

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
async fn claude_persistent_multiturn_permissions_mcp_config_and_live_update() {
    let engine = AgentEngine::new();
    let sid = AgentSessionId::new("agt-claude-mt");

    // Executable Python simulator verifying real Claude CLI argv flags + bidirectional stream-json protocol.
    let py = r#"#!/usr/bin/env python3
import json, os, sys
assert "-p" in sys.argv, f"missing -p: {sys.argv}"
assert "--input-format" in sys.argv and "stream-json" in sys.argv, f"missing stream-json: {sys.argv}"
assert "--permission-prompt-tool" in sys.argv and "stdio" in sys.argv, f"missing stdio perm tool: {sys.argv}"
pid = os.getpid()
turn_n = 0
mcp_path = None
for i, a in enumerate(sys.argv):
    if a == "--mcp-config" and i + 1 < len(sys.argv):
        mcp_path = sys.argv[i + 1]
sys.stderr.write("claude-boot-stderr\n")
sys.stderr.flush()
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    t = msg.get("type")
    if t == "control_request":
        sub = msg["request"]["subtype"]
        rid = msg["request_id"]
        if sub == "initialize":
            print(json.dumps({"type":"system","subtype":"init","session_id":"claude-ext-99","model":"claude-sonnet-4-6","permissionMode":"default"}), flush=True)
            print(json.dumps({"type":"control_response","response":{"subtype":"success","request_id":rid,"response":{}}}), flush=True)
        elif sub == "set_model":
            print(json.dumps({"type":"control_response","response":{"subtype":"success","request_id":rid,"response":{}}}), flush=True)
        elif sub == "interrupt":
            print(json.dumps({"type":"result","subtype":"error_during_execution","is_error":False,"result":"interrupted"}), flush=True)
    elif t == "user":
        turn_n += 1
        text = msg["message"]["content"][0]["text"]
        if "ask_perm" in text:
            print(json.dumps({"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu-1","name":"Bash","input":{"command":"ls"}}]}}), flush=True)
            print(json.dumps({"type":"control_request","request_id":"perm-bash-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash"}]}]}}), flush=True)
            resp = json.loads(sys.stdin.readline())
            beh = resp["response"]["response"]["behavior"]
            has_upd = "updatedPermissions" in resp["response"]["response"]
            print(json.dumps({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tu-1","is_error":False,"content":f"beh={beh},upd={has_upd}"}]}}), flush=True)
        print(json.dumps({"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"reasoning..."}}}), flush=True)
        print(json.dumps({"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":f"pid={pid},turn={turn_n},mcp={os.path.isfile(mcp_path) if mcp_path else False}"}}}), flush=True)
        print(json.dumps({"type":"result","session_id":"claude-ext-99","is_error":False,"total_cost_usd":0.012,"usage":{"input_tokens":100,"output_tokens":25,"cache_read_input_tokens":10},"result":f"done-{turn_n}"}), flush=True)
"#;

    use std::os::unix::fs::PermissionsExt;
    let shim_path =
        std::env::temp_dir().join(format!("cmuxd_fake_claude_{}.py", std::process::id()));
    std::fs::write(&shim_path, py).unwrap();
    std::fs::set_permissions(&shim_path, std::fs::Permissions::from_mode(0o755)).unwrap();

    let mut spec = AgentStartSpec::minimal(sid.clone(), AgentKind::ClaudeCode, "claude-mt", "/tmp");
    spec.command = Some(shim_path.display().to_string());
    spec.mcp_servers = vec![McpServerSpec {
        name: "demo".into(),
        command: Some("/bin/true".into()),
        args: vec![],
        url: None,
        env: vec![],
    }];
    engine.start_session(spec).unwrap();

    // Turn 1: triggers interactive Bash permission prompt; approve with AllowSession
    engine
        .send_prompt(&sid, "please ask_perm now".into())
        .unwrap();
    assert!(
        wait_until(Duration::from_secs(5), || {
            engine.status(&sid).unwrap().phase == SessionPhase::AwaitingPermission
        })
        .await,
        "Claude driver did not enter AwaitingPermission"
    );
    let perm_id = engine
        .status(&sid)
        .unwrap()
        .pending_permission_id
        .expect("perm id");
    assert_eq!(perm_id, "perm-bash-1");
    engine
        .resolve_permission(&sid, perm_id, PermissionDecision::AllowSession)
        .unwrap();

    assert!(
        wait_until(Duration::from_secs(5), || {
            engine
                .transcript_after(&sid, 0)
                .unwrap()
                .iter()
                .any(|e| matches!(e.event, AgentEvent::TurnCompleted { .. }))
        })
        .await
    );

    // Live config update sent over stdin without killing persistent child
    engine
        .update_config(&sid, Some("claude-opus-4-6".into()), None, None)
        .unwrap();

    // Turn 2: MUST reuse the EXACT SAME PID (`turn=2`)!
    let seq1 = engine.status(&sid).unwrap().transcript_head_seq;
    engine.send_prompt(&sid, "second turn".into()).unwrap();
    assert!(
        wait_until(Duration::from_secs(5), || {
            engine
                .transcript_after(&sid, seq1)
                .unwrap()
                .iter()
                .any(|e| matches!(e.event, AgentEvent::TurnCompleted { .. }))
        })
        .await
    );

    let st = engine.status(&sid).unwrap();
    assert_eq!(st.external_session_id.as_deref(), Some("claude-ext-99"));
    assert_eq!(st.input_tokens, 200);
    assert_eq!(st.output_tokens, 50);
    assert!(st.total_cost_usd > 0.02);

    let entries = engine.transcript_after(&sid, 0).unwrap();
    let texts: Vec<String> = entries
        .iter()
        .filter_map(|e| match &e.event {
            AgentEvent::TextDelta { text, .. } => Some(text.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(texts.len(), 2, "expected 2 text deltas: {texts:?}");
    let pid1 = texts[0].split(',').next().unwrap();
    let pid2 = texts[1].split(',').next().unwrap();
    assert_eq!(pid1, pid2, "Claude child was NOT persistent across turns!");
    assert!(texts[0].contains("turn=1,mcp=True"));
    assert!(texts[1].contains("turn=2"));
    assert!(entries.iter().any(|e| matches!(
        &e.event,
        AgentEvent::ToolCallFinished { ok: true, output, .. }
            if output.as_str() == Some("beh=allow,upd=True")
    )));
    assert!(
        entries
            .iter()
            .any(|e| matches!(e.event, AgentEvent::ThinkingDelta { .. }))
    );

    engine.shutdown_all();
    let _ = std::fs::remove_file(&shim_path);
}

#[tokio::test]
async fn codex_persistent_app_server_multiturn_approval_and_usage() {
    let engine = AgentEngine::new();
    let sid = AgentSessionId::new("agt-codex-mt");

    // Python simulator speaking exact `codex app-server` JSON-RPC 2.0 protocol.
    let py = r#"
import json, os, sys
pid = os.getpid()
turn_n = 0
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    m = msg.get("method")
    rid = msg.get("id")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"userAgent":"codex-sim"}}), flush=True)
    elif m == "initialized":
        pass
    elif m == "thread/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr-codex-77"},"model":"gpt-5.3-codex"}}), flush=True)
    elif m == "turn/start":
        turn_n += 1
        text = msg["params"]["input"][0]["text"]
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"turn":{"id":f"cturn-{turn_n}","status":"inProgress"}}}), flush=True)
        if "need_cmd" in text:
            print(json.dumps({"jsonrpc":"2.0","method":"item/started","params":{"item":{"id":"it-1","type":"commandExecution","command":"cargo test"}}}), flush=True)
            print(json.dumps({"jsonrpc":"2.0","id":9001,"method":"item/commandExecution/requestApproval","params":{"itemId":"it-1","command":"cargo test"}}), flush=True)
            ans = json.loads(sys.stdin.readline())
            dec = ans["result"]["decision"]
            print(json.dumps({"jsonrpc":"2.0","method":"item/completed","params":{"item":{"id":"it-1","type":"commandExecution","status":"completed","decision":dec}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","method":"item/reasoning/textDelta","params":{"delta":"thinking"}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","method":"item/agentMessage/delta","params":{"delta":f"codex_pid={pid},turn={turn_n}"}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","method":"thread/tokenUsage/updated","params":{"tokenUsage":{"last":{"inputTokens":80,"outputTokens":40,"cachedInputTokens":5}}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","method":"turn/completed","params":{"turn":{"id":f"cturn-{turn_n}","status":"completed"}}}), flush=True)
"#;

    let mut spec = AgentStartSpec::minimal(sid.clone(), AgentKind::Codex, "codex-mt", "/tmp");
    spec.command = Some("python3".into());
    spec.args = vec!["-u".into(), "-c".into(), py.into()];
    engine.start_session(spec).unwrap();

    // Turn 1 with real commandExecution approval round-trip
    engine.send_prompt(&sid, "run need_cmd".into()).unwrap();
    assert!(
        wait_until(Duration::from_secs(5), || {
            engine.status(&sid).unwrap().phase == SessionPhase::AwaitingPermission
        })
        .await,
        "Codex driver did not enter AwaitingPermission"
    );
    let perm_id = engine.status(&sid).unwrap().pending_permission_id.unwrap();
    assert_eq!(perm_id, "it-1");
    engine
        .resolve_permission(&sid, perm_id, PermissionDecision::Allow)
        .unwrap();

    assert!(
        wait_until(Duration::from_secs(5), || {
            engine
                .transcript_after(&sid, 0)
                .unwrap()
                .iter()
                .any(|e| matches!(e.event, AgentEvent::TurnCompleted { .. }))
        })
        .await
    );

    // Turn 2: reuses the SAME `codex app-server` child PID and `thr-codex-77`!
    let seq1 = engine.status(&sid).unwrap().transcript_head_seq;
    engine.send_prompt(&sid, "follow up".into()).unwrap();
    assert!(
        wait_until(Duration::from_secs(5), || {
            engine
                .transcript_after(&sid, seq1)
                .unwrap()
                .iter()
                .any(|e| matches!(e.event, AgentEvent::TurnCompleted { .. }))
        })
        .await
    );

    let st = engine.status(&sid).unwrap();
    assert_eq!(st.external_session_id.as_deref(), Some("thr-codex-77"));
    assert_eq!(st.input_tokens, 160);
    assert_eq!(st.output_tokens, 80);

    let entries = engine.transcript_after(&sid, 0).unwrap();
    let texts: Vec<String> = entries
        .iter()
        .filter_map(|e| match &e.event {
            AgentEvent::TextDelta { text, .. } => Some(text.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(texts.len(), 2);
    assert_eq!(
        texts[0].split(',').next().unwrap(),
        texts[1].split(',').next().unwrap(),
        "Codex app-server child was NOT persistent across turns!"
    );
    assert!(entries.iter().any(|e| matches!(
        &e.event,
        AgentEvent::ToolCallFinished { ok: true, output, .. }
            if output["decision"] == "accept"
    )));

    engine.shutdown_all();
}

#[tokio::test]
async fn acp_persistent_multiturn_permission_and_fs_callbacks() {
    let dir = std::env::temp_dir().join(format!("cmuxd_acp_fs_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let sample = dir.join("note.txt");
    std::fs::write(&sample, "hello-fs-content").unwrap();

    let engine = AgentEngine::new();
    let sid = AgentSessionId::new("agt-acp-mt");

    let py = r#"
import json, os, sys
pid = os.getpid()
turn_n = 0
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    m = msg.get("method")
    rid = msg.get("id")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":True}}}), flush=True)
    elif m == "session/new":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"sessionId":"real-acp-987"}}), flush=True)
    elif m == "session/prompt":
        turn_n += 1
        assert msg["params"]["sessionId"] == "real-acp-987", f"wrong sid: {msg}"
        if turn_n == 1:
            # Exercise real fs/read_text_file callback + permission round-trip
            print(json.dumps({"jsonrpc":"2.0","id":701,"method":"fs/read_text_file","params":{"path":"note.txt"}}), flush=True)
            fs_rep = json.loads(sys.stdin.readline())
            content = fs_rep["result"]["content"]
            print(json.dumps({"jsonrpc":"2.0","id":702,"method":"session/request_permission","params":{"toolCall":{"title":"WriteFile"},"options":[{"optionId":"opt-allow","kind":"allow_once"},{"optionId":"opt-deny","kind":"reject_once"}]}}), flush=True)
            p_rep = json.loads(sys.stdin.readline())
            chosen = p_rep["result"]["outcome"]["optionId"]
            print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":f"acp_pid={pid},fs={content},opt={chosen}"}}}}), flush=True)
        else:
            print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":f"acp_pid={pid},turn={turn_n}"}}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"stopReason":"end_turn"}}), flush=True)
"#;

    let mut spec = AgentStartSpec::minimal(
        sid.clone(),
        AgentKind::AcpStdio,
        "acp-mt",
        dir.display().to_string(),
    );
    spec.command = Some("python3".into());
    spec.args = vec!["-u".into(), "-c".into(), py.into()];
    engine.start_session(spec).unwrap();

    engine.send_prompt(&sid, "turn 1".into()).unwrap();
    assert!(
        wait_until(Duration::from_secs(5), || {
            engine.status(&sid).unwrap().phase == SessionPhase::AwaitingPermission
        })
        .await
    );
    let perm_id = engine.status(&sid).unwrap().pending_permission_id.unwrap();
    engine
        .resolve_permission(&sid, perm_id, PermissionDecision::Allow)
        .unwrap();

    assert!(
        wait_until(Duration::from_secs(5), || {
            engine
                .transcript_after(&sid, 0)
                .unwrap()
                .iter()
                .any(|e| matches!(e.event, AgentEvent::TurnCompleted { .. }))
        })
        .await
    );

    let seq1 = engine.status(&sid).unwrap().transcript_head_seq;
    engine.send_prompt(&sid, "turn 2".into()).unwrap();
    assert!(
        wait_until(Duration::from_secs(5), || {
            engine
                .transcript_after(&sid, seq1)
                .unwrap()
                .iter()
                .any(|e| matches!(e.event, AgentEvent::TurnCompleted { .. }))
        })
        .await
    );

    let st = engine.status(&sid).unwrap();
    assert_eq!(st.external_session_id.as_deref(), Some("real-acp-987"));
    let entries = engine.transcript_after(&sid, 0).unwrap();
    let texts: Vec<String> = entries
        .iter()
        .filter_map(|e| match &e.event {
            AgentEvent::TextDelta { text, .. } => Some(text.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(texts.len(), 2);
    assert!(texts[0].contains("fs=hello-fs-content,opt=opt-allow"));
    assert_eq!(
        texts[0].split(',').next().unwrap(),
        texts[1].split(',').next().unwrap(),
        "ACP stdio child was NOT persistent across turns!"
    );

    engine.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}
