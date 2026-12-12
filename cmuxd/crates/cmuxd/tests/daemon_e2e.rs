use cmuxd::{DaemonConfig, DaemonServer};
use cmuxd_net::connect_local_raw;
use cmuxd_rpc::RpcClient;
use serde_json::{Value, json};
use std::time::{Duration, Instant};
use tokio::sync::watch;

fn temp_socket(name: &str) -> std::path::PathBuf {
    std::env::temp_dir().join(format!(
        "cmuxd_e2e_{name}_{}_{}.sock",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ))
}

#[tokio::test]
async fn unified_daemon_end_to_end_workspace_pty_agent_and_stats() {
    let sock = temp_socket("full");
    let state_dir = std::env::temp_dir().join(format!("cmuxd_state_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&state_dir);

    let server = DaemonServer::bind(DaemonConfig {
        socket_path: sock.clone(),
        state_dir: Some(state_dir.clone()),
        ..DaemonConfig::default()
    })
    .expect("bind cmuxd");

    let sock_bound = server.socket_path().to_path_buf();
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let srv_handle = tokio::spawn(async move { server.run_until_shutdown(shutdown_rx).await });

    let stream = connect_local_raw(&sock_bound).await.expect("connect cmuxd");
    let mut client = RpcClient::json_lines(stream);

    // 1. Identify + ping + schema catalog
    let pong: Value = client.call("ping", &json!({})).await.unwrap().unwrap();
    assert_eq!(pong["pong"], true);

    let id: Value = client.call("identify", &json!({})).await.unwrap().unwrap();
    assert_eq!(id["daemon"], "cmuxd");
    assert_eq!(id["protocol_version"], 2);

    let catalog: Value = client
        .call("methods.list", &json!({}))
        .await
        .unwrap()
        .unwrap();
    let methods = catalog["methods"].as_array().unwrap();
    assert!(methods.len() >= 20, "expected >= 20 registered RPC methods");

    // 2. Workspace -> Pane split -> Tab create
    let ws: Value = client
        .call(
            "workspace.create",
            &json!({ "title": "v2-alpha", "cwd": "/tmp" }),
        )
        .await
        .unwrap()
        .unwrap();
    let pane1 = ws["pane_id"].as_str().unwrap().to_string();

    let split: Value = client
        .call(
            "pane.split",
            &json!({ "pane_id": pane1, "direction": "vertical" }),
        )
        .await
        .unwrap()
        .unwrap();
    let pane2 = split["pane_id"].as_str().unwrap().to_string();

    let tab: Value = client
        .call(
            "tab.create",
            &json!({ "pane_id": pane2, "kind": "terminal", "title": "shell" }),
        )
        .await
        .unwrap()
        .unwrap();
    let tab_id = tab["tab_id"].as_str().unwrap().to_string();

    // 3. Real PTY spawn -> write -> read/snapshot -> close
    let term: Value = client
        .call(
            "terminal.spawn",
            &json!({ "program": "/bin/sh", "cwd": "/tmp", "tab_id": tab_id }),
        )
        .await
        .unwrap()
        .unwrap();
    let term_id = term["terminal_id"].as_str().unwrap().to_string();

    let _: Value = client
        .call(
            "terminal.write",
            &json!({ "terminal_id": term_id, "data": "printf 'DAEMON_V2_PTY_OK\\n'\n" }),
        )
        .await
        .unwrap()
        .unwrap();

    let deadline = Instant::now() + Duration::from_secs(4);
    let mut saw_pty = false;
    while Instant::now() < deadline {
        let out: Value = client
            .call("terminal.read", &json!({ "terminal_id": term_id }))
            .await
            .unwrap()
            .unwrap();
        if out["text"]
            .as_str()
            .unwrap_or("")
            .contains("DAEMON_V2_PTY_OK")
        {
            saw_pty = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert!(saw_pty, "daemon PTY did not echo DAEMON_V2_PTY_OK");

    let _: Value = client
        .call("terminal.close", &json!({ "terminal_id": term_id }))
        .await
        .unwrap()
        .unwrap();

    // 4. Unified agent start -> send with permission gate -> approve -> transcript
    let agt: Value = client
        .call(
            "_acpmux/start",
            &json!({ "kind": "mock", "title": "assistant", "cwd": "/tmp" }),
        )
        .await
        .unwrap()
        .unwrap();
    let sid = agt["session_id"].as_str().unwrap().to_string();

    let _: Value = client
        .call(
            "agent.send",
            &json!({ "session_id": sid, "prompt": "[require-permission:git] status" }),
        )
        .await
        .unwrap()
        .unwrap();

    let perm_deadline = Instant::now() + Duration::from_secs(3);
    let mut perm_id = None;
    while Instant::now() < perm_deadline {
        let st: Value = client
            .call("agent.status", &json!({ "session_id": sid }))
            .await
            .unwrap()
            .unwrap();
        if let Some(pid) = st["pending_permission_id"].as_str() {
            perm_id = Some(pid.to_string());
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let perm_id = perm_id.expect("agent should enter awaiting_permission");

    let _: Value = client
        .call(
            "agent.approve",
            &json!({ "session_id": sid, "request_id": perm_id, "decision": "allow" }),
        )
        .await
        .unwrap()
        .unwrap();

    let done_deadline = Instant::now() + Duration::from_secs(3);
    let mut saw_done = false;
    while Instant::now() < done_deadline {
        let tr: Value = client
            .call(
                "agent.transcript",
                &json!({ "session_id": sid, "after_seq": 0 }),
            )
            .await
            .unwrap()
            .unwrap();
        if tr["entries"]
            .as_array()
            .unwrap()
            .iter()
            .any(|e| e["event"]["event"] == "turn_completed")
        {
            saw_done = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(saw_done, "agent turn did not complete after approval");

    // 5. Daemon stats + event replay
    let stats: Value = client
        .call("daemon.stats", &json!({}))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(stats["protocol_version"], 2);
    assert!(stats["rss_bytes"].as_u64().unwrap() > 0);
    assert!(stats["event_seq"].as_u64().unwrap() >= 5);

    let replay: Value = client
        .call("events.subscribe", &json!({ "after_seq": 0 }))
        .await
        .unwrap()
        .unwrap();
    assert!(replay["events"].as_array().unwrap().len() >= 5);

    // 6. Graceful shutdown & clean journal file persisted on disk
    let _ = shutdown_tx.send(true);
    drop(client);
    srv_handle.await.unwrap().unwrap();
    assert!(state_dir.join("kernel.journal.ndjson").is_file());
    let _ = std::fs::remove_dir_all(&state_dir);
}

#[tokio::test]
async fn daemon_restart_preserves_layout_chats_transcripts_and_search() {
    let dir = std::env::temp_dir().join(format!(
        "cmuxd_restart_e2e_{}_{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    let sock = dir.join("cmuxd.sock");
    let state_dir = dir.join("state");

    let sid: String;
    {
        let server = DaemonServer::bind(DaemonConfig {
            socket_path: sock.clone(),
            state_dir: Some(state_dir.clone()),
            ..DaemonConfig::default()
        })
        .unwrap();
        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let srv_handle = tokio::spawn(server.run_until_shutdown(shutdown_rx));

        let stream = connect_local_raw(&sock).await.unwrap();
        let mut client = RpcClient::json_lines(stream);

        let ws: Value = client
            .call(
                "workspace.create",
                &json!({ "title": "prod-ws", "cwd": "/tmp" }),
            )
            .await
            .unwrap()
            .unwrap();
        let pane_id = ws["pane_id"].as_str().unwrap().to_string();
        let _: Value = client
            .call(
                "pane.split",
                &json!({ "pane_id": pane_id, "direction": "vertical" }),
            )
            .await
            .unwrap()
            .unwrap();
        let agt: Value = client
            .call(
                "agent.start",
                &json!({ "kind": "mock", "title": "incident-triage", "cwd": "/tmp", "model": "claude-opus-4-6" }),
            )
            .await
            .unwrap()
            .unwrap();
        sid = agt["session_id"].as_str().unwrap().to_string();
        let _: Value = client
            .call(
                "agent.send",
                &json!({ "session_id": sid, "prompt": "investigate zstd-patch-v2 checksum mismatch" }),
            )
            .await
            .unwrap()
            .unwrap();

        let deadline = Instant::now() + Duration::from_secs(3);
        let mut completed = false;
        while Instant::now() < deadline {
            let tr: Value = client
                .call(
                    "agent.transcript",
                    &json!({ "session_id": sid, "after_seq": 0 }),
                )
                .await
                .unwrap()
                .unwrap();
            if tr["entries"]
                .as_array()
                .unwrap()
                .iter()
                .any(|e| e["event"]["event"] == "turn_completed")
            {
                completed = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(completed, "turn did not finish before restart");

        let _: Value = client
            .call(
                "agent.rename",
                &json!({ "session_id": sid, "title": "Zstd Checksum RCA" }),
            )
            .await
            .unwrap()
            .unwrap();

        // Shut down daemon (compact_all runs)
        let _ = shutdown_tx.send(true);
        drop(client);
        srv_handle.await.unwrap().unwrap();
    }

    // Boot fresh DaemonServer from same state_dir
    let server2 = DaemonServer::bind(DaemonConfig {
        socket_path: sock.clone(),
        state_dir: Some(state_dir.clone()),
        ..DaemonConfig::default()
    })
    .unwrap();
    let (shutdown_tx2, shutdown_rx2) = watch::channel(false);
    let srv_handle2 = tokio::spawn(server2.run_until_shutdown(shutdown_rx2));

    let stream2 = connect_local_raw(&sock).await.unwrap();
    let mut client2 = RpcClient::json_lines(stream2);

    let ws_list: Value = client2
        .call("workspace.list", &json!({}))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(ws_list["workspaces"].as_array().unwrap().len(), 1);
    assert_eq!(ws_list["workspaces"][0]["title"], "prod-ws");

    let panes: Value = client2
        .call("pane.list", &json!({}))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(panes["panes"].as_array().unwrap().len(), 2);

    let agt_st: Value = client2
        .call("agent.status", &json!({ "session_id": sid }))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(agt_st["title"], "Zstd Checksum RCA");
    assert_eq!(agt_st["model"], "claude-opus-4-6");

    let tr2: Value = client2
        .call(
            "agent.transcript",
            &json!({ "session_id": sid, "after_seq": 0 }),
        )
        .await
        .unwrap()
        .unwrap();
    assert!(tr2["entries"].as_array().unwrap().len() >= 3);

    let hits: Value = client2
        .call("agent.search", &json!({ "query": "checksum mismatch" }))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(hits["hits"].as_array().unwrap().len(), 1);
    assert_eq!(hits["hits"][0]["session_id"], sid);

    let _ = shutdown_tx2.send(true);
    drop(client2);
    srv_handle2.await.unwrap().unwrap();
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn v12_compat_control_and_binary_attach_frames_e2e() {
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

    let key_bytes = [0x5au8; 32];
    let key_hex = cmuxd_conversations::frontend_auth::hex_encode(&key_bytes);
    let install_key =
        cmuxd_conversations::FrontendKey::parse(&format!("cmuxik1 inst-test {key_hex}\n"));
    let sock = temp_socket("v12");
    let server = DaemonServer::bind(DaemonConfig {
        socket_path: sock.clone(),
        session_name: "cmux-app-v12test".to_string(),
        install_key,
        ..DaemonConfig::default()
    })
    .expect("bind v12 cmuxd");
    let bound = server.socket_path().to_path_buf();
    let (_tx, rx) = watch::channel(false);
    let srv_handle = tokio::spawn(server.run_until_shutdown(rx));

    // Control connection
    let ctrl = connect_local_raw(&bound).await.expect("connect ctrl");
    let (ctrl_r, mut ctrl_w) = tokio::io::split(ctrl);
    let mut ctrl_br = BufReader::new(ctrl_r);

    async fn send_cmd(
        w: &mut (impl AsyncWriteExt + Unpin),
        br: &mut BufReader<impl tokio::io::AsyncRead + Unpin>,
        msg: Value,
    ) -> Value {
        let mut s = serde_json::to_string(&msg).unwrap();
        s.push('\n');
        w.write_all(s.as_bytes()).await.unwrap();
        w.flush().await.unwrap();
        let mut line = String::new();
        loop {
            line.clear();
            let n = tokio::time::timeout(Duration::from_secs(5), br.read_line(&mut line))
                .await
                .expect("timed out waiting for v12 reply")
                .unwrap();
            assert!(n > 0, "unexpected EOF waiting for v12 reply");
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("event").is_none() {
                return v;
            }
        }
    }

    let id = send_cmd(
        &mut ctrl_w,
        &mut ctrl_br,
        json!({"id": 1, "cmd": "identify"}),
    )
    .await;
    assert_eq!(id["ok"], true);
    assert_eq!(id["data"]["app"], "cmux-tui");
    assert_eq!(id["data"]["protocol"], 12);
    assert_eq!(id["data"]["session"], "cmux-app-v12test");
    assert!(
        id["data"]["generation"].is_string(),
        "cmux-daemon-conn-core Identity::from_reply requires string generation, got: {}",
        id["data"]["generation"]
    );
    let caps: Vec<&str> = id["data"]["capabilities"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(Value::as_str)
        .collect();
    for req in [
        "workspace-registry-v1",
        "viewport-splits-v1",
        "viewport-column-resize-v1",
        "layout-undo-v1",
        "view-attachment-lease-v1",
        "view-attachment-detach-v1",
        "attach-initial-size",
        "attach-frames-v1",
        "attach-identity-v1",
        "create-terminal-workspace-v1",
    ] {
        assert!(caps.contains(&req), "missing required capability {req}");
    }

    let hello = send_cmd(
        &mut ctrl_w,
        &mut ctrl_br,
        json!({"id": 2, "cmd": "client-hello", "role": "main", "install_id": "inst-test"}),
    )
    .await;
    assert_eq!(hello["ok"], true);
    assert!(hello["data"]["connection_id"].is_string());
    assert!(hello["data"]["nonce"].is_string());

    let nonce_hex = hello["data"]["nonce"].as_str().unwrap();
    let mut nonce = [0u8; 32];
    for (i, slot) in nonce.iter_mut().enumerate() {
        *slot = u8::from_str_radix(&nonce_hex[i * 2..i * 2 + 2], 16).unwrap();
    }
    let mut msg = b"cmux-frontend-hello-v1\0inst-test\0".to_vec();
    msg.extend_from_slice(&nonce);
    let proof = cmuxd_conversations::frontend_auth::hex_encode(&cmuxd_conversations::hmac_sha256(
        &key_bytes, &msg,
    ));

    let hello_proof = send_cmd(
        &mut ctrl_w,
        &mut ctrl_br,
        json!({"id": 20, "cmd": "client-hello", "install_id": "inst-test", "proof": proof}),
    )
    .await;
    assert_eq!(hello_proof["ok"], true);
    assert_eq!(hello_proof["data"]["verified"], true);
    assert_eq!(hello_proof["data"]["user_origin_allowed"], true);

    let ws_key = "11111111-2222-4333-8444-555555555555";
    let ws = send_cmd(
        &mut ctrl_w,
        &mut ctrl_br,
        json!({"id": 3, "cmd": "create-workspace", "name": "Alpha", "key": ws_key, "cwd": "/tmp"}),
    )
    .await;
    assert_eq!(ws["ok"], true);
    assert_eq!(ws["data"]["key"], ws_key);
    assert_eq!(ws["data"]["replayed"], false);
    assert!(ws["data"]["generation"].is_string());

    let ct = send_cmd(
        &mut ctrl_w,
        &mut ctrl_br,
        json!({"id": 30, "cmd": "create-terminal", "key": ws_key, "cwd": "/tmp", "argv": ["/bin/sh"], "cols": 80, "rows": 24}),
    )
    .await;
    assert_eq!(ct["ok"], true);
    assert_eq!(ct["data"]["key"], ws_key);
    assert_eq!(ct["data"]["lifecycle"], "running");
    assert_eq!(ct["data"]["replayed"], false);
    let surface = ct["data"]["surface"].as_u64().unwrap();

    let tree = send_cmd(
        &mut ctrl_w,
        &mut ctrl_br,
        json!({"id": 4, "cmd": "list-workspaces"}),
    )
    .await;
    assert_eq!(tree["ok"], true);
    assert!(tree["data"]["generation"].is_string());
    let ws0 = &tree["data"]["workspaces"][0];
    assert_eq!(ws0["name"], "Alpha");
    assert_eq!(ws0["key"], ws_key);
    assert!(ws0["screens"][0].get("zoomed_pane").is_some());
    assert!(ws0["screens"][0]["panes"][0].get("name").is_some());
    let tab0 = &ws0["screens"][0]["panes"][0]["tabs"][0];
    assert!(tab0.get("browser_source").is_some());
    let res_id = tab0["terminal_resource_id"].as_str().unwrap();
    assert!(
        res_id.starts_with("term_") && res_id.len() == 37,
        "terminal_resource_id must match ^term_[0-9a-f]{{32}}$, got {res_id}"
    );

    // Dedicated attach connection declaring `attach-frames-v1`
    let att = connect_local_raw(&bound).await.expect("connect attach");
    let (att_r, mut att_w) = tokio::io::split(att);
    let mut att_br = BufReader::new(att_r);

    let sci = send_cmd(
        &mut att_w,
        &mut att_br,
        json!({"id": 10, "cmd": "set-client-info", "capabilities": ["attach-frames-v1", "shared-sizing-v1"]}),
    )
    .await;
    assert_eq!(sci["ok"], true);

    att_w
        .write_all(
            format!(
                "{}\n",
                json!({"id": 11, "cmd": "attach-surface", "surface": surface, "cols": 100, "rows": 30})
            )
            .as_bytes(),
        )
        .await
        .unwrap();
    att_w.flush().await.unwrap();

    // TerminalAttachment expects vt-state BEFORE attach-surface reply, plus full SizeState schema
    let mut vt_line = String::new();
    att_br.read_line(&mut vt_line).await.unwrap();
    let vt_ev: Value = serde_json::from_str(&vt_line).unwrap();
    assert_eq!(vt_ev["event"], "vt-state");
    assert_eq!(vt_ev["cols"], 100);
    assert_eq!(vt_ev["rows"], 30);

    let mut reply_line = String::new();
    att_br.read_line(&mut reply_line).await.unwrap();
    let att_reply: Value = serde_json::from_str(&reply_line).unwrap();
    assert_eq!(att_reply["ok"], true);
    assert!(att_reply["data"]["lease"].as_str().is_some());
    let ss = &att_reply["data"]["size_state"];
    assert_eq!(ss["generation"], 1);
    assert_eq!(ss["reason"], "latest");
    assert!(ss["owners"].is_array());
    assert!(ss["policy"].is_object());
    assert!(ss["participants"].is_array());

    // Send input and verify we receive a real 0xFF 16-byte LE binary OUTPUT frame!
    let send_res = send_cmd(
        &mut ctrl_w,
        &mut ctrl_br,
        json!({"id": 5, "cmd": "send", "surface": surface, "text": "printf 'V12_ATTACH_FRAME_OK\\n'\n"}),
    )
    .await;
    assert_eq!(send_res["ok"], true);

    let mut captured = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(4);
    while Instant::now() < deadline {
        let mut first = [0u8; 1];
        let rd = tokio::time::timeout(Duration::from_millis(500), att_br.read_exact(&mut first))
            .await
            .expect("timed out waiting for attach frame")
            .unwrap();
        assert_eq!(rd, 1);
        assert_eq!(
            first[0], 0xFF,
            "expected binary attach-frames-v1 magic 0xFF"
        );
        let mut hdr = [0u8; 15];
        att_br.read_exact(&mut hdr).await.unwrap();
        assert_eq!(hdr[0], 1, "expected OUTPUT kind=1");
        let len = u32::from_le_bytes([hdr[3], hdr[4], hdr[5], hdr[6]]) as usize;
        let mut payload = vec![0u8; len];
        att_br.read_exact(&mut payload).await.unwrap();
        captured.extend_from_slice(&payload);
        if String::from_utf8_lossy(&captured).contains("V12_ATTACH_FRAME_OK") {
            break;
        }
    }
    assert!(
        String::from_utf8_lossy(&captured).contains("V12_ATTACH_FRAME_OK"),
        "missing V12_ATTACH_FRAME_OK in binary attach frames: {:?}",
        String::from_utf8_lossy(&captured)
    );

    let rsz = send_cmd(
        &mut ctrl_w,
        &mut ctrl_br,
        json!({"id": 6, "cmd": "resize-surface", "surface": surface, "cols": 120, "rows": 40}),
    )
    .await;
    assert_eq!(rsz["ok"], true);
    assert_eq!(rsz["data"]["cols"], 120);

    // Frontend projections (required by WindowManager.restore at launch)
    let gp0 = send_cmd(
        &mut ctrl_w,
        &mut ctrl_br,
        json!({"id": 61, "cmd": "get-frontend-projection", "frontend": "cmux-next", "scope": "personal", "subject_key": "windows"}),
    )
    .await;
    assert_eq!(gp0["ok"], true);
    assert_eq!(gp0["data"]["projection_revision"], 0);
    assert!(gp0["data"]["projection"].is_null());

    let pp1 = send_cmd(
        &mut ctrl_w,
        &mut ctrl_br,
        json!({"id": 62, "cmd": "put-frontend-projection", "frontend": "cmux-next", "scope": "personal", "subject_key": "windows", "schema_version": 2, "expected_projection_revision": 0, "projection": {"windows": []}}),
    )
    .await;
    assert_eq!(pp1["ok"], true);
    assert_eq!(pp1["data"]["projection_revision"], 1);

    let pp_bad = send_cmd(
        &mut ctrl_w,
        &mut ctrl_br,
        json!({"id": 63, "cmd": "put-frontend-projection", "frontend": "cmux-next", "scope": "personal", "subject_key": "windows", "schema_version": 2, "expected_projection_revision": 0, "projection": {"windows": []}}),
    )
    .await;
    assert_eq!(pp_bad["ok"], false);
    assert!(
        pp_bad["error"]
            .as_str()
            .unwrap()
            .contains("revision conflict")
    );

    let shut = send_cmd(
        &mut ctrl_w,
        &mut ctrl_br,
        json!({"id": 7, "cmd": "shutdown-daemon"}),
    )
    .await;
    assert_eq!(shut["ok"], true);
    drop(ctrl_w);
    drop(att_w);
    srv_handle.await.unwrap().unwrap();
}
