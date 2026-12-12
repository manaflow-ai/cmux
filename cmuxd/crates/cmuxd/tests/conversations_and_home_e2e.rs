//! End-to-end integration tests for:
//! 1. `local-conversations-v1`, `home-inbox-v1` / `since` / `window`, threads, search, drafts,
//!    inbox ops, agent tokens/bind/unbind, typing cleanup, `cmux.protocol/2` `conversation.*`,
//!    and durable persistence across daemon restart.
//! 2. `client-hello` HMAC-SHA256 install-key verification, `client.list`, `client.metadata.update`,
//!    and `client-detached` broadcast.
//! 3. `workspace.ensure_home`, `kind: "home"`, `home_not_closable`, `new-conversation-tab`
//!    idempotency, Home lone pinned left dock (`move-tab-to-column`, `set-column-dock`,
//!    `screen.get`, `column.update`, `dock-column-pinned`, `dock-column-permanent`), and restart.
//! 4. `project.actions.list` local `.cmux/actions.json` discovery + `DaemonBuildCommit` format.

use cmuxd::compat_v12::tree::{CMUXD_ACPMUX_BUILD, CMUXD_BUILD_COMMIT};
use cmuxd::{DaemonConfig, DaemonServer};
use cmuxd_conversations::{CONVERSATION_CAPABILITIES, FrontendKey};
use cmuxd_net::connect_local_raw;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::path::PathBuf;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::watch;

fn temp_dir(tag: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!("cmuxd_ch_{tag}_{}_{nanos}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

async fn rpc(
    w: &mut (impl AsyncWriteExt + Unpin),
    br: &mut BufReader<impl tokio::io::AsyncRead + Unpin>,
    msg: Value,
) -> (Value, Vec<Value>) {
    let mut line = serde_json::to_string(&msg).unwrap();
    line.push('\n');
    w.write_all(line.as_bytes()).await.unwrap();
    w.flush().await.unwrap();
    let mut buf = String::new();
    let mut events = Vec::new();
    loop {
        buf.clear();
        let n = tokio::time::timeout(Duration::from_secs(5), br.read_line(&mut buf))
            .await
            .expect("daemon reply timeout")
            .unwrap();
        assert!(n > 0, "unexpected EOF waiting for reply");
        let v: Value = serde_json::from_str(&buf).unwrap();
        if v.get("event").is_some() && v.get("id").is_none() {
            events.push(v);
            continue;
        }
        return (v, events);
    }
}

async fn next_event(
    br: &mut BufReader<impl tokio::io::AsyncRead + Unpin>,
    predicate: impl Fn(&Value) -> bool,
) -> Value {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    let mut buf = String::new();
    loop {
        buf.clear();
        let rem = deadline.saturating_duration_since(tokio::time::Instant::now());
        assert!(!rem.is_zero(), "timed out waiting for expected event");
        let n = tokio::time::timeout(rem, br.read_line(&mut buf))
            .await
            .expect("event read timeout")
            .unwrap();
        assert!(n > 0, "unexpected EOF waiting for event");
        let v: Value = serde_json::from_str(&buf).unwrap();
        if predicate(&v) {
            return v;
        }
    }
}

fn hmac_hello_proof(key_bytes: &[u8; 32], install_id: &str, nonce_hex: &str) -> String {
    let mut nonce = [0u8; 32];
    for (i, slot) in nonce.iter_mut().enumerate() {
        *slot = u8::from_str_radix(&nonce_hex[i * 2..i * 2 + 2], 16).unwrap();
    }
    let mut ipad = [0x36u8; 64];
    let mut opad = [0x5cu8; 64];
    for (i, &b) in key_bytes.iter().enumerate() {
        ipad[i] ^= b;
        opad[i] ^= b;
    }
    let mut inner = Sha256::new();
    inner.update(ipad);
    inner.update(b"cmux-frontend-hello-v1\0");
    inner.update(install_id.as_bytes());
    inner.update([0u8]);
    inner.update(nonce);
    let inner_digest = inner.finalize();

    let mut outer = Sha256::new();
    outer.update(opad);
    outer.update(inner_digest);
    let mac = outer.finalize();
    mac.iter().map(|b| format!("{b:02x}")).collect()
}

fn spawn_daemon(
    sock: PathBuf,
    state_dir: PathBuf,
    install_key: Option<FrontendKey>,
) -> (watch::Sender<bool>, tokio::task::JoinHandle<()>) {
    let (tx, rx) = watch::channel(false);
    let cfg = DaemonConfig {
        socket_path: sock,
        state_dir: Some(state_dir),
        session_name: "test-home-conv".to_string(),
        install_key,
        ..DaemonConfig::default()
    };
    let srv = DaemonServer::bind(cfg).expect("bind daemon");
    let handle = tokio::spawn(async move {
        let _ = srv.run_until_shutdown(rx).await;
    });
    (tx, handle)
}

async fn connect_ready(
    sock: &PathBuf,
) -> (
    BufReader<tokio::io::ReadHalf<cmuxd_net::LocalStream>>,
    tokio::io::WriteHalf<cmuxd_net::LocalStream>,
) {
    for _ in 0..40 {
        if let Ok(stream) = connect_local_raw(sock).await {
            let (r, w) = tokio::io::split(stream);
            return (BufReader::new(r), w);
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    panic!("daemon socket {} never became ready", sock.display());
}

#[tokio::test]
async fn conversations_home_inbox_drafts_tokens_and_restart_e2e() {
    let dir = temp_dir("conv");
    let sock = dir.join("daemon.sock");
    let state = dir.join("state");

    let (tx, handle) = spawn_daemon(sock.clone(), state.clone(), None);
    let (mut br, mut w) = connect_ready(&sock).await;

    // 1. Identify advertises all real conversation + workspace-kind + dock capabilities.
    let (ident, _) = rpc(&mut w, &mut br, json!({"id": 1, "cmd": "identify"})).await;
    assert_eq!(ident["ok"], true);
    let caps: Vec<&str> = ident["data"]["capabilities"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(Value::as_str)
        .collect();
    for cap in CONVERSATION_CAPABILITIES {
        assert!(caps.contains(cap), "missing conversation capability {cap}");
    }
    for cap in [
        "workspace-kind-v1",
        "tab-drag-v1",
        "dock-columns-v1",
        "pinned-dock-v1",
        "pinned-dock-alone-v1",
        "page-tabs-v1",
        "page-tab-route-v1",
    ] {
        assert!(caps.contains(&cap), "missing Home/dock capability {cap}");
    }

    // Subscribe + opt into conversation-draft-events-v1.
    let (si, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "id": 2,
            "cmd": "set-client-info",
            "name": "e2e-app",
            "capabilities": ["conversation-draft-events-v1"]
        }),
    )
    .await;
    assert_eq!(si["ok"], true);
    let (sub, _) = rpc(&mut w, &mut br, json!({"id": 3, "cmd": "subscribe"})).await;
    assert_eq!(sub["ok"], true);

    // 2. conversation-create + idempotency replay + conflict error_details.conversation.
    let (c1, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "id": 4,
            "cmd": "conversation-create",
            "title": "Chief",
            "participants": [
                {"id": "user_local", "kind": "human", "display_name": "Lawrence"},
                {"id": "agent_chief", "kind": "agent", "display_name": "Chief"}
            ],
            "idempotency_key": "create-chief-1"
        }),
    )
    .await;
    assert_eq!(c1["ok"], true, "create failed: {c1}");
    assert_eq!(c1["data"]["replayed"], false);
    let conv_id = c1["data"]["conversation"]["id"]
        .as_str()
        .unwrap()
        .to_string();
    assert!(conv_id.starts_with("conv_"), "unexpected conv id {conv_id}");

    // Replay same key + same payload -> replayed: true, same id.
    let (c1_rep, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "id": 5,
            "cmd": "conversation-create",
            "title": "Chief",
            "participants": [
                {"id": "user_local", "kind": "human", "display_name": "Lawrence"},
                {"id": "agent_chief", "kind": "agent", "display_name": "Chief"}
            ],
            "idempotency_key": "create-chief-1"
        }),
    )
    .await;
    assert_eq!(c1_rep["ok"], true);
    assert_eq!(c1_rep["data"]["replayed"], true);
    assert_eq!(c1_rep["data"]["conversation"]["id"], conv_id);

    // Same key + different title -> typed conversation_rejected + error_details.conversation!
    let (c1_bad, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "id": 6,
            "cmd": "conversation-create",
            "title": "Different",
            "participants": [{"id": "user_local", "kind": "human", "display_name": "Lawrence"}],
            "idempotency_key": "create-chief-1"
        }),
    )
    .await;
    assert_eq!(c1_bad["ok"], false);
    assert_eq!(c1_bad["error_code"], "conversation_rejected");
    assert_eq!(c1_bad["reason"], "idempotency_conflict");
    assert_eq!(c1_bad["error_details"]["conversation"], conv_id);

    // 3. Send root message + thread reply + search + link resolve + thread read.
    let (m1, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "id": 7,
            "cmd": "conversation-op",
            "conversation": conv_id,
            "idempotency_key": "msg-root-1",
            "op": {
                "kind": "message.send",
                "client_msg_id": "msg-root-1",
                "parts": [{"type": "text", "text": "Deploy cmuxd microkernel now"}]
            }
        }),
    )
    .await;
    assert_eq!(m1["ok"], true, "message.send failed: {m1}");
    let root_msg_id = m1["data"]["change"]["message"]["id"]
        .as_str()
        .unwrap()
        .to_string();

    let (m2, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "id": 8,
            "cmd": "conversation-op",
            "conversation": conv_id,
            "idempotency_key": "msg-reply-1",
            "op": {
                "kind": "message.send",
                "client_msg_id": "msg-reply-1",
                "thread_root": root_msg_id,
                "parts": [{"type": "text", "text": "Green on Cobalt 200"}]
            }
        }),
    )
    .await;
    assert_eq!(m2["ok"], true, "thread reply failed: {m2}");

    let (thr, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "id": 9,
            "cmd": "conversation-thread",
            "conversation": conv_id,
            "root": root_msg_id
        }),
    )
    .await;
    assert_eq!(thr["ok"], true, "thread failed: {thr}");
    assert_eq!(thr["data"]["replies"].as_array().unwrap().len(), 1);

    let (srch, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 10, "cmd": "conversation-search", "query": "Cobalt 200", "limit": 20}),
    )
    .await;
    assert_eq!(srch["ok"], true, "search failed: {srch}");
    assert!(!srch["data"]["hits"].as_array().unwrap().is_empty());

    let (lnk, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "id": 11,
            "cmd": "conversation-link-resolve",
            "url": format!("cmux://conversation/{conv_id}/message/{root_msg_id}")
        }),
    )
    .await;
    assert_eq!(lnk["ok"], true, "link resolve failed: {lnk}");
    assert_eq!(lnk["data"]["conversation"]["id"], conv_id);

    // 4. home-inbox full + inbox-op (with op_id dedup) + home-inbox since delta + window!
    let (hi1, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 12, "cmd": "home-inbox", "owners": ["local"], "since": 0}),
    )
    .await;
    assert_eq!(hi1["ok"], true, "home-inbox failed: {hi1}");
    assert_eq!(hi1["data"]["full"], true);
    assert_eq!(hi1["data"]["rows"].as_array().unwrap().len(), 1);
    let rev1 = hi1["data"]["revision"].as_u64().unwrap();

    let (iop, evs) = rpc(
        &mut w,
        &mut br,
        json!({
            "id": 13,
            "cmd": "conversation-inbox-op",
            "conversation": conv_id,
            "op": {"kind": "inbox.pin", "pinned": true},
            "op_id": "pin-chief-1"
        }),
    )
    .await;
    assert_eq!(iop["ok"], true, "inbox-op failed: {iop}");
    assert_eq!(iop["data"]["pinned"], true);
    let got_inbox_ev = evs
        .iter()
        .any(|e| e["event"] == "conversation-inbox-changed");
    if !got_inbox_ev {
        let ev = next_event(&mut br, |e| e["event"] == "conversation-inbox-changed").await;
        assert_eq!(ev["conversation"], conv_id);
    }

    // Duplicate op_id is accepted idempotently.
    let (iop2, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "id": 14,
            "cmd": "conversation-inbox-op",
            "conversation": conv_id,
            "op": {"kind": "inbox.pin", "pinned": true},
            "op_id": "pin-chief-1"
        }),
    )
    .await;
    assert_eq!(iop2["ok"], true);

    let (hi_delta, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 15, "cmd": "home-inbox", "owners": ["local"], "since": rev1}),
    )
    .await;
    assert_eq!(hi_delta["ok"], true, "home-inbox since failed: {hi_delta}");
    assert_eq!(hi_delta["data"]["full"], false);

    // 5. cmux.protocol/2 conversation.list MUST return a JSON array (OwnerIdleProbe contract!).
    let (v2_list, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "protocol": "cmux.protocol/2",
            "id": "v2-list",
            "operation": "conversation.list",
            "params": {}
        }),
    )
    .await;
    assert_eq!(
        v2_list["ok"], true,
        "v2 conversation.list failed: {v2_list}"
    );
    let arr = v2_list["result"]
        .as_array()
        .expect("v2 conversation.list result MUST be a JSON array");
    assert_eq!(arr.len(), 1);
    assert_eq!(arr[0]["id"], conv_id);

    // 6. Agent token mint -> second connection binds -> emits draft -> typing cleared on disconnect!
    let (tok_resp, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "id": 16,
            "cmd": "conversation-agent-token",
            "participant": "agent_chief"
        }),
    )
    .await;
    assert_eq!(tok_resp["ok"], true, "token mint failed: {tok_resp}");
    let token = tok_resp["data"]["token"].as_str().unwrap().to_string();

    let (mut br_agent, mut w_agent) = connect_ready(&sock).await;
    let (bind_r, _) = rpc(
        &mut w_agent,
        &mut br_agent,
        json!({"id": 1, "cmd": "conversation-bind", "participant": "agent_chief", "token": token}),
    )
    .await;
    assert_eq!(bind_r["ok"], true, "agent bind failed: {bind_r}");
    assert_eq!(bind_r["data"]["participant"], "agent_chief");

    let (draft_r, _) = rpc(
        &mut w_agent,
        &mut br_agent,
        json!({
            "id": 2,
            "cmd": "conversation-draft",
            "conversation": conv_id,
            "turn": "t-1",
            "segment": 0,
            "seq": 1,
            "kind": "talk",
            "text": "Thinking about builds...",
            "fresh": true,
            "done": false
        }),
    )
    .await;
    assert_eq!(draft_r["ok"], true, "draft failed: {draft_r}");

    let draft_ev = next_event(&mut br, |e| e["event"] == "conversation-draft").await;
    assert_eq!(draft_ev["conversation"], conv_id);
    assert_eq!(draft_ev["item"]["text"], "Thinking about builds...");

    // Typing from agent, then disconnect agent -> typing cleared!
    let (typ_r, _) = rpc(
        &mut w_agent,
        &mut br_agent,
        json!({"id": 3, "cmd": "conversation-typing", "conversation": conv_id, "on": true}),
    )
    .await;
    assert_eq!(typ_r["ok"], true);
    drop(w_agent);
    drop(br_agent);
    tokio::time::sleep(Duration::from_millis(80)).await;
    let (v2_get, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "protocol": "cmux.protocol/2",
            "id": "v2-get",
            "operation": "conversation.get",
            "params": {"conversation": conv_id}
        }),
    )
    .await;
    assert_eq!(v2_get["ok"], true);
    assert_eq!(
        v2_get["result"]["typing"].as_array().unwrap().len(),
        0,
        "typing must clear on agent disconnect"
    );

    // 7. Shutdown and restart daemon -> conversations + messages + inbox state MUST survive!
    drop(w);
    drop(br);
    let _ = tx.send(true);
    let _ = tokio::time::timeout(Duration::from_secs(5), handle).await;
    let _ = std::fs::remove_file(&sock);

    let (tx2, handle2) = spawn_daemon(sock.clone(), state.clone(), None);
    let (mut br2, mut w2) = connect_ready(&sock).await;
    let (hi_after, _) = rpc(&mut w2, &mut br2, json!({"id": 1, "cmd": "home-inbox"})).await;
    assert_eq!(hi_after["ok"], true);
    let rows = hi_after["data"]["rows"].as_array().unwrap();
    assert_eq!(rows.len(), 1, "conversation must survive daemon restart");
    assert_eq!(rows[0]["id"], conv_id);
    assert_eq!(rows[0]["pinned"], true);

    let (hist, _) = rpc(
        &mut w2,
        &mut br2,
        json!({"id": 2, "cmd": "conversation-history", "conversation": conv_id, "before_seq": 99, "limit": 20}),
    )
    .await;
    assert_eq!(hist["ok"], true, "history failed: {hist}");
    assert!(hist["data"]["messages"].as_array().unwrap().len() >= 2);

    let _ = tx2.send(true);
    let _ = tokio::time::timeout(Duration::from_secs(5), handle2).await;
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn client_hello_hmac_and_client_registry_e2e() {
    let dir = temp_dir("hello");
    let sock = dir.join("daemon.sock");
    let state = dir.join("state");

    let key_bytes = [0x42u8; 32];
    let key_hex: String = key_bytes.iter().map(|b| format!("{b:02x}")).collect();
    let fk = FrontendKey::parse(&format!("cmuxik1 install-test-1 {key_hex}\n"))
        .expect("parse valid FrontendKey");

    let (tx, handle) = spawn_daemon(sock.clone(), state.clone(), Some(fk));
    let (mut br1, mut w1) = connect_ready(&sock).await;
    let (sub, _) = rpc(&mut w1, &mut br1, json!({"id": 1, "cmd": "subscribe"})).await;
    assert_eq!(sub["ok"], true);

    // Step 1: request nonce challenge.
    let (h1, _) = rpc(
        &mut w1,
        &mut br1,
        json!({"id": 2, "cmd": "client-hello", "install_id": "install-test-1"}),
    )
    .await;
    assert_eq!(h1["ok"], true);
    let nonce = h1["data"]["nonce"].as_str().expect("nonce hex");
    assert_eq!(h1["data"]["user_origin_allowed"], false);

    // Step 2: submit valid HMAC-SHA256 proof.
    let proof = hmac_hello_proof(&key_bytes, "install-test-1", nonce);
    let (h2, _) = rpc(
        &mut w1,
        &mut br1,
        json!({"id": 3, "cmd": "client-hello", "install_id": "install-test-1", "proof": proof}),
    )
    .await;
    assert_eq!(h2["ok"], true);
    assert_eq!(h2["data"]["verified"], true);
    assert_eq!(h2["data"]["user_origin_allowed"], true);

    // Second client submits WRONG proof -> verified: false!
    let (mut br2, mut w2) = connect_ready(&sock).await;
    let (b1, _) = rpc(
        &mut w2,
        &mut br2,
        json!({"id": 1, "cmd": "client-hello", "install_id": "install-test-1"}),
    )
    .await;
    assert!(b1["data"]["nonce"].as_str().is_some());
    let (b2, _) = rpc(
        &mut w2,
        &mut br2,
        json!({
            "id": 2,
            "cmd": "client-hello",
            "install_id": "install-test-1",
            "proof": "00".repeat(32)
        }),
    )
    .await;
    assert_eq!(b2["ok"], true);
    assert_eq!(b2["data"]["verified"], false);
    assert_eq!(b2["data"]["user_origin_allowed"], false);

    // client.metadata.update + client.list!
    let (upd, _) = rpc(
        &mut w2,
        &mut br2,
        json!({
            "protocol": "cmux.protocol/2",
            "id": "upd-1",
            "operation": "client.metadata.update",
            "params": {"client": "current", "name": "agent-2", "kind": "agent"}
        }),
    )
    .await;
    assert_eq!(upd["ok"], true);
    assert_eq!(upd["result"]["client_kind"], "agent");

    let (list, _) = rpc(
        &mut w1,
        &mut br1,
        json!({
            "protocol": "cmux.protocol/2",
            "id": "list-1",
            "operation": "client.list",
            "params": {}
        }),
    )
    .await;
    assert_eq!(list["ok"], true);
    let clients = list["result"].as_array().unwrap();
    assert_eq!(clients.len(), 2);
    let c2_id = clients
        .iter()
        .find(|c| c["name"] == "agent-2")
        .expect("second client present")["id"]
        .as_u64()
        .unwrap();

    // Disconnect client 2 -> client 1 receives client-detached!
    drop(w2);
    drop(br2);
    let det = next_event(&mut br1, |e| e["event"] == "client-detached").await;
    assert_eq!(det["client"], c2_id);
    assert_eq!(det["client_id"], c2_id);

    let _ = tx.send(true);
    let _ = tokio::time::timeout(Duration::from_secs(5), handle).await;
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn home_workspace_pinned_dock_and_project_actions_e2e() {
    let dir = temp_dir("home");
    let sock = dir.join("daemon.sock");
    let state = dir.join("state");

    // Create a temp project with .git and .cmux/actions.json (with JSONC comments).
    let repo = dir.join("my-repo");
    std::fs::create_dir_all(repo.join(".git")).unwrap();
    std::fs::create_dir_all(repo.join(".cmux")).unwrap();
    std::fs::write(
        repo.join(".cmux/actions.json"),
        "// project actions\n{\"actions\": {\"dev\": {\"title\": \"Dev\", \"command\": \"npm run dev\"}}}\n",
    )
    .unwrap();

    let (tx, handle) = spawn_daemon(sock.clone(), state.clone(), None);
    let (mut br, mut w) = connect_ready(&sock).await;

    // 1. workspace.ensure_home is idempotent and marks kind: "home".
    let (eh1, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "protocol": "cmux.protocol/2",
            "id": "eh-1",
            "operation": "workspace.ensure_home",
            "params": {}
        }),
    )
    .await;
    assert_eq!(eh1["ok"], true, "ensure_home failed: {eh1}");
    assert_eq!(eh1["result"]["replayed"], false);
    let home_ws_res = eh1["result"]["value"]["workspace_id"]
        .as_str()
        .unwrap()
        .to_string();
    let home_ws_h: u64 = home_ws_res.strip_prefix("ws_").unwrap().parse().unwrap();

    let (eh2, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "protocol": "cmux.protocol/2",
            "id": "eh-2",
            "operation": "workspace.ensure_home",
            "params": {}
        }),
    )
    .await;
    assert_eq!(eh2["result"]["replayed"], true);
    assert_eq!(eh2["result"]["value"]["workspace_id"], home_ws_res);

    // Home workspace cannot be closed!
    let (cls_home, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 10, "cmd": "close-workspace", "workspace": home_ws_h}),
    )
    .await;
    assert_eq!(cls_home["ok"], false);
    assert_eq!(cls_home["error_code"], "home_not_closable");

    // 2. Create Home page tab with (origin, mutation_id) idempotency replay.
    let (pt1, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "id": 11,
            "cmd": "new-conversation-tab",
            "page": "home-dock",
            "workspace": home_ws_h,
            "origin": "cmux-next-home-dock",
            "mutation_id": "home-dock-page-1"
        }),
    )
    .await;
    assert_eq!(pt1["ok"], true, "new-conversation-tab failed: {pt1}");
    assert_eq!(pt1["data"]["replayed"], false);
    let surf = pt1["data"]["surface"].as_u64().unwrap();

    let (pt2, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "id": 12,
            "cmd": "new-conversation-tab",
            "page": "home-dock",
            "workspace": home_ws_h,
            "origin": "cmux-next-home-dock",
            "mutation_id": "home-dock-page-1"
        }),
    )
    .await;
    assert_eq!(pt2["ok"], true);
    assert_eq!(pt2["data"]["replayed"], true);
    assert_eq!(pt2["data"]["surface"], surf);

    // 3. Dock Home's sole tab as a lone pinned left dock (pinned-dock-alone-v1)!
    let (tree1, _) = rpc(&mut w, &mut br, json!({"id": 13, "cmd": "get-tree"})).await;
    let home_ws = tree1["data"]["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .find(|ws| ws["kind"] == "home")
        .expect("home workspace in tree");
    let scr_h = home_ws["screens"][0]["id"].as_u64().unwrap();
    let pane_h = home_ws["screens"][0]["panes"][0]["id"].as_u64().unwrap();

    let (mv, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "id": 14,
            "cmd": "move-tab-to-column",
            "surface": surf,
            "pane": pane_h,
            "width": 0.35,
            "dock": {"edge": "left", "mode": "docked", "role": "agent_chat", "pinned": true}
        }),
    )
    .await;
    assert_eq!(mv["ok"], true, "move-tab-to-column failed: {mv}");

    // Verify tree has 1 column, pinned left dock; screen.get + column.update allow_tabs!
    let (tree2, _) = rpc(&mut w, &mut br, json!({"id": 15, "cmd": "get-tree"})).await;
    let cols = tree2["data"]["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .find(|ws| ws["kind"] == "home")
        .unwrap()["screens"][0]["columns"]
        .as_array()
        .unwrap();
    assert_eq!(cols.len(), 1);
    assert_eq!(cols[0]["dock"]["pinned"], true);
    assert_eq!(cols[0]["dock"]["edge"], "left");
    assert_eq!(cols[0]["dock"]["role"], "agent_chat");

    let (sg, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "protocol": "cmux.protocol/2",
            "id": "sg-1",
            "operation": "screen.get",
            "params": {"screen": format!("screen_{scr_h}")}
        }),
    )
    .await;
    assert_eq!(sg["ok"], true, "screen.get failed: {sg}");
    let col_id = sg["result"]["layout"]["root"]["columns"][0]["column_id"]
        .as_str()
        .unwrap()
        .to_string();

    let (cu, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "protocol": "cmux.protocol/2",
            "id": "cu-1",
            "operation": "column.update",
            "params": {"screen": format!("screen_{scr_h}"), "column": col_id, "allow_tabs": true}
        }),
    )
    .await;
    assert_eq!(cu["ok"], true, "column.update failed: {cu}");

    // Pinned dock protections: cannot close first tab, cannot undock!
    let (cls_pin, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 16, "cmd": "close-tabs", "surfaces": [surf]}),
    )
    .await;
    assert_eq!(cls_pin["ok"], false);
    assert_eq!(cls_pin["error_code"], "dock-column-pinned");

    let (undock, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 17, "cmd": "set-column-dock", "pane": pane_h, "dock": false}),
    )
    .await;
    assert_eq!(undock["ok"], false);
    assert_eq!(undock["error_code"], "dock-column-permanent");

    // 4. project.actions.list parses .cmux/actions.json from the temp repo.
    let (acts, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "protocol": "cmux.protocol/2",
            "id": "act-1",
            "operation": "project.actions.list",
            "params": {"path": repo.to_string_lossy()}
        }),
    )
    .await;
    assert_eq!(acts["ok"], true, "project.actions.list failed: {acts}");
    assert_eq!(acts["result"]["actions"][0]["name"], "dev");
    assert_eq!(acts["result"]["actions"][0]["command"], "npm run dev");

    // 5. DaemonBuildCommit format check (`<7..40-hex> <YYYY-MM-DD>`).
    assert!(
        (7..=40).contains(&CMUXD_BUILD_COMMIT.len())
            && CMUXD_BUILD_COMMIT.bytes().all(|b| b.is_ascii_hexdigit()),
        "CMUXD_BUILD_COMMIT must be valid hex commit: {CMUXD_BUILD_COMMIT}"
    );
    let mut parts = CMUXD_ACPMUX_BUILD.split(' ');
    let commit = parts.next().unwrap();
    let date = parts.next().unwrap();
    assert_eq!(commit, CMUXD_BUILD_COMMIT);
    assert_eq!(
        date.len(),
        10,
        "expected YYYY-MM-DD date in {CMUXD_ACPMUX_BUILD}"
    );
    assert!(parts.next().is_none());

    // 6. Restart daemon and confirm Home + pinned dock + allow_tabs survive!
    drop(w);
    drop(br);
    let _ = tx.send(true);
    let _ = tokio::time::timeout(Duration::from_secs(5), handle).await;
    let _ = std::fs::remove_file(&sock);

    let (tx2, handle2) = spawn_daemon(sock.clone(), state.clone(), None);
    let (mut br2, mut w2) = connect_ready(&sock).await;
    let (tree_after, _) = rpc(&mut w2, &mut br2, json!({"id": 1, "cmd": "get-tree"})).await;
    let home_after = tree_after["data"]["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .find(|ws| ws["kind"] == "home")
        .expect("Home workspace survived restart");
    assert_eq!(
        home_after["screens"][0]["columns"][0]["dock"]["pinned"],
        true
    );
    assert_eq!(
        home_after["screens"][0]["columns"][0]["dock"]["allow_tabs"],
        true
    );

    let _ = tx2.send(true);
    let _ = tokio::time::timeout(Duration::from_secs(5), handle2).await;
    let _ = std::fs::remove_dir_all(&dir);
}
