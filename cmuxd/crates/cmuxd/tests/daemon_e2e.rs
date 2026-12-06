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
