//! End-to-end tests proving genuine session persistence across `cmuxd` restarts:
//! - Terminal VT screen + scrollback + `[session restored]` seed restore (byte-replay & GHOSTSNP)
//! - Live OS/OSC CWD + tab title + grid size persistence (including `pwd` inside respawned shell)
//! - `V12Meta` persistence (`workspace_keys`, client-minted 32-hex `terminal_id`s, `conversation_refs`)
//! - Crash-safe `projections.json` + `launch-snapshot.json` (`launch-snapshot-v1` / `flush-launch-snapshot`)
//! - Cleanup of persisted terminal files on explicit `close-terminal`
//! - Unclean crash recovery from periodic `checkpoint_terminals`

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as B64;
use cmuxd::{DaemonConfig, DaemonServer};
use cmuxd_net::connect_local_raw;
use serde_json::{Value, json};
use std::path::PathBuf;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::watch;

fn temp_dir(tag: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!("cmuxd_sp_{tag}_{}_{nanos}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

async fn send_v12_with_events(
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
            .expect("v12 reply timeout")
            .unwrap();
        assert!(n > 0, "unexpected EOF waiting for v12 reply");
        let v: Value = serde_json::from_str(&buf).unwrap();
        if v.get("event").is_some() && v.get("id").is_none() {
            events.push(v);
            continue;
        }
        return (v, events);
    }
}

async fn send_v12(
    w: &mut (impl AsyncWriteExt + Unpin),
    br: &mut BufReader<impl tokio::io::AsyncRead + Unpin>,
    msg: Value,
) -> Value {
    send_v12_with_events(w, br, msg).await.0
}

async fn wait_for_screen_contains(
    w: &mut (impl AsyncWriteExt + Unpin),
    br: &mut BufReader<impl tokio::io::AsyncRead + Unpin>,
    surface: u64,
    needle: &str,
    timeout: Duration,
) -> String {
    let deadline = Instant::now() + timeout;
    let mut req_id = 9000u64;
    let mut last = String::new();
    while Instant::now() < deadline {
        req_id += 1;
        let resp = send_v12(
            w,
            br,
            json!({"id": req_id, "cmd": "read-screen", "surface": surface}),
        )
        .await;
        if resp["ok"] == true {
            last = resp["data"]["text"].as_str().unwrap_or("").to_string();
            if last.contains(needle) {
                return last;
            }
        }
        tokio::time::sleep(Duration::from_millis(40)).await;
    }
    panic!("timed out waiting for `{needle}` in screen; last screen:\n{last}");
}

#[tokio::test]
async fn full_session_survives_graceful_relaunch_with_vt_scrollback_cwd_title_v12_meta_and_launch_snapshot()
 {
    let root = temp_dir("graceful");
    let state_dir = root.join("state");
    let sock = root.join("cmuxd.sock");
    let target_cwd = root.join("project-alpha");
    std::fs::create_dir_all(&target_cwd).unwrap();
    let canonical_cwd = std::fs::canonicalize(&target_cwd)
        .unwrap_or_else(|_| target_cwd.clone())
        .display()
        .to_string();

    let custom_ws_key = "11111111-2222-4333-8444-555555555555";
    let custom_term_wire = "aabbccddeeff00112233445566778899";

    // --- Boot #1 ---
    let server1 = DaemonServer::bind(DaemonConfig {
        socket_path: sock.clone(),
        state_dir: Some(state_dir.clone()),
        session_name: "persist-test".into(),
        ..DaemonConfig::default()
    })
    .unwrap();
    let bound1 = server1.socket_path().to_path_buf();
    let (tx1, rx1) = watch::channel(false);
    let srv1 = tokio::spawn(server1.run_until_shutdown(rx1));

    let stream1 = connect_local_raw(&bound1).await.unwrap();
    let (r1, mut w1) = tokio::io::split(stream1);
    let mut br1 = BufReader::new(r1);

    let ident1 = send_v12(&mut w1, &mut br1, json!({"id": 1, "cmd": "identify"})).await;
    assert_eq!(ident1["ok"], true);
    let caps = ident1["data"]["capabilities"].as_array().unwrap();
    assert!(
        caps.iter()
            .any(|v| v.as_str() == Some("launch-snapshot-v1"))
    );
    assert!(
        caps.iter()
            .any(|v| v.as_str() == Some("launch-snapshot-flush-v1"))
    );
    let snap_path_str = ident1["data"]["launch_snapshot_path"]
        .as_str()
        .expect("identify should advertise launch_snapshot_path");
    assert!(snap_path_str.ends_with("launch-snapshot.json"));
    let registry_id = ident1["data"]["registry_id"].as_str().unwrap().to_string();

    // Workspace with explicit client UUID key.
    let ws = send_v12(
        &mut w1,
        &mut br1,
        json!({"id": 2, "cmd": "create-workspace", "name": "Alpha", "key": custom_ws_key}),
    )
    .await;
    assert_eq!(ws["ok"], true);
    assert_eq!(ws["data"]["key"], custom_ws_key);

    // Conversation/chat tab with bound agent_session ref.
    let chat = send_v12(
        &mut w1,
        &mut br1,
        json!({
            "id": 3,
            "cmd": "new-conversation-tab",
            "title": "Design Chat",
            "agent_session": {
                "host": format!("install:{registry_id}"),
                "host_name": "local",
                "session": "sess-initial",
                "harness": "claude"
            }
        }),
    )
    .await;
    assert_eq!(chat["ok"], true);
    let chat_surf = chat["data"]["surface"].as_u64().unwrap();
    let bound_chat = send_v12(
        &mut w1,
        &mut br1,
        json!({
            "id": 4,
            "cmd": "bind-conversation-tab-session",
            "surface": chat_surf,
            "session": "sess-persisted-99",
            "harness": "codex"
        }),
    )
    .await;
    assert_eq!(bound_chat["ok"], true);

    // Split into a second pane and adjust split ratio to 0.35.
    let split = send_v12(
        &mut w1,
        &mut br1,
        json!({
            "id": 5,
            "cmd": "split",
            "dir": "right",
            "argv": ["/bin/sh"],
            "terminal_id": custom_term_wire,
            "cols": 105,
            "rows": 34
        }),
    )
    .await;
    assert_eq!(split["ok"], true);
    let term_surf = split["data"]["surface"].as_u64().unwrap();
    assert_eq!(split["data"]["terminal_id"], custom_term_wire);

    let rsplit = send_v12(
        &mut w1,
        &mut br1,
        json!({"id": 6, "cmd": "resize-split", "split": 1, "ratio": 0.35}),
    )
    .await;
    assert_eq!(rsplit["ok"], true);

    // Run real shell commands: cd into target_cwd, set OSC 0 title, emit 80 scrollback lines + marker.
    let script = format!(
        "cd '{}' && printf '\\033]0;PERSIST_TITLE_42\\007' && for i in $(seq -w 1 80); do echo PERSIST_LINE_$i; done && printf '%s%s\\n' PERSIST_DONE _MARKER\n",
        canonical_cwd
    );
    let send_ok = send_v12(
        &mut w1,
        &mut br1,
        json!({"id": 7, "cmd": "send", "surface": term_surf, "text": script}),
    )
    .await;
    assert_eq!(send_ok["ok"], true);
    wait_for_screen_contains(
        &mut w1,
        &mut br1,
        term_surf,
        "PERSIST_DONE_MARKER",
        Duration::from_secs(5),
    )
    .await;

    // Persist WindowStateDocument frontend projection and explicitly flush launch snapshot.
    let proj_doc = json!({
        "windows": [{
            "id": "win-primary",
            "workspace_key": custom_ws_key,
            "workspace_keys": [custom_ws_key]
        }]
    });
    let put_p = send_v12(
        &mut w1,
        &mut br1,
        json!({
            "id": 8,
            "cmd": "put-frontend-projection",
            "frontend": "cmux-next",
            "scope": "personal",
            "subject_key": "windows",
            "schema_version": 1,
            "projection": proj_doc
        }),
    )
    .await;
    assert_eq!(put_p["ok"], true);

    let flushed = send_v12(
        &mut w1,
        &mut br1,
        json!({"id": 9, "cmd": "flush-launch-snapshot"}),
    )
    .await;
    assert_eq!(flushed["ok"], true);
    assert_eq!(flushed["data"]["flushed"], true);

    // Verify launch-snapshot.json on disk matches LaunchSnapshot.File schema!
    let snap_bytes = std::fs::read(snap_path_str).expect("launch-snapshot.json should exist");
    let snap_json: Value = serde_json::from_slice(&snap_bytes).unwrap();
    assert_eq!(snap_json["schema_version"], 1);
    assert_eq!(snap_json["session"], "persist-test");
    assert_eq!(snap_json["registry_id"], registry_id);
    assert_eq!(snap_json["tree"]["workspaces"][0]["key"], custom_ws_key);
    assert_eq!(
        snap_json["frontend_projections"][0]["subject_key"],
        "windows"
    );

    drop(w1);
    drop(br1);
    let _ = tx1.send(true);
    srv1.await.unwrap().unwrap();

    // --- Boot #2 (fresh process state from same state_dir) ---
    let server2 = DaemonServer::bind(DaemonConfig {
        socket_path: sock.clone(),
        state_dir: Some(state_dir.clone()),
        session_name: "persist-test".into(),
        ..DaemonConfig::default()
    })
    .unwrap();
    let bound2 = server2.socket_path().to_path_buf();
    let (tx2, rx2) = watch::channel(false);
    let srv2 = tokio::spawn(server2.run_until_shutdown(rx2));

    let stream2 = connect_local_raw(&bound2).await.unwrap();
    let (r2, mut w2) = tokio::io::split(stream2);
    let mut br2 = BufReader::new(r2);

    // 1. Check get-tree BEFORE attaching any terminal!
    let tree = send_v12(&mut w2, &mut br2, json!({"id": 10, "cmd": "get-tree"})).await;
    assert_eq!(tree["ok"], true);
    let ws0 = &tree["data"]["workspaces"][0];
    assert_eq!(
        ws0["key"], custom_ws_key,
        "workspace UUID key must survive restart"
    );
    let scr0 = &ws0["screens"][0];
    assert_eq!(scr0["layout"]["type"], "split");
    let ratio = scr0["layout"]["ratio"].as_f64().unwrap();
    assert!(
        (ratio - 0.35).abs() < 0.01,
        "split ratio should survive restart, got {ratio}"
    );

    let all_tabs: Vec<&Value> = scr0["panes"]
        .as_array()
        .unwrap()
        .iter()
        .flat_map(|p| p["tabs"].as_array().unwrap().iter())
        .collect();
    let restored_chat = all_tabs
        .iter()
        .find(|t| t["surface"].as_u64() == Some(chat_surf))
        .expect("chat tab missing after restart");
    assert_eq!(
        restored_chat["conversation"]["agent_session"]["session"], "sess-persisted-99",
        "conversation_refs must survive restart (prevents blank pane!)"
    );
    assert_eq!(
        restored_chat["conversation"]["agent_session"]["harness"],
        "codex"
    );

    let restored_term = all_tabs
        .iter()
        .find(|t| t["surface"].as_u64() == Some(term_surf))
        .expect("terminal tab missing after restart");
    assert_eq!(
        restored_term["terminal_id"], custom_term_wire,
        "client-minted 32-hex terminal_id must survive restart"
    );
    assert_eq!(
        restored_term["title"], "PERSIST_TITLE_42",
        "terminal OSC title must survive restart"
    );
    let restored_cwd = restored_term["cwd"].as_str().unwrap_or("");
    let restored_canon = std::fs::canonicalize(restored_cwd)
        .map(|p| p.display().to_string())
        .unwrap_or_else(|_| restored_cwd.to_string());
    assert_eq!(
        restored_canon, canonical_cwd,
        "live shell CWD must survive restart"
    );
    assert_eq!(restored_term["size"]["cols"], 105);
    assert_eq!(restored_term["size"]["rows"], 34);

    // 2. Verify projections.json restored cleanly.
    let got_p = send_v12(
        &mut w2,
        &mut br2,
        json!({
            "id": 11,
            "cmd": "get-frontend-projection",
            "frontend": "cmux-next",
            "scope": "personal",
            "subject_key": "windows"
        }),
    )
    .await;
    assert_eq!(got_p["ok"], true);
    assert_eq!(
        got_p["data"]["projection"]["windows"][0]["workspace_key"],
        custom_ws_key
    );

    // 3. Attach restored terminal in byte-replay mode -> verify scrollback + viewport + marker!
    let (att, att_evs) = send_v12_with_events(
        &mut w2,
        &mut br2,
        json!({
            "id": 12,
            "cmd": "attach-surface",
            "surface": term_surf,
            "cols": 105,
            "rows": 34
        }),
    )
    .await;
    assert_eq!(att["ok"], true, "attach-surface failed: {att}");
    let vt_ev = att_evs
        .iter()
        .find(|e| e["event"] == "vt-state")
        .expect("expected vt-state event on byte attach");
    let replay_bytes = B64
        .decode(vt_ev["data"].as_str().unwrap_or(""))
        .unwrap_or_default();
    let replay_text = String::from_utf8_lossy(&replay_bytes);
    assert!(
        replay_text.contains("PERSIST_LINE_01") || replay_text.contains("PERSIST_LINE_1"),
        "vt-state replay should contain early scrollback; len={}",
        replay_bytes.len()
    );
    assert!(
        replay_text.contains("PERSIST_DONE_MARKER"),
        "vt-state replay should contain recent output"
    );
    assert!(
        replay_text.contains("[session restored]"),
        "vt-state replay should include dim [session restored] marker"
    );

    // 4. Verify live respawned shell actually started inside `canonical_cwd`!
    let send_pwd = send_v12(
        &mut w2,
        &mut br2,
        json!({"id": 13, "cmd": "send", "surface": term_surf, "text": "printf '%s=%s\\n' PWD_NOW \"$(pwd)\"\n"}),
    )
    .await;
    assert_eq!(send_pwd["ok"], true);
    let after_pwd = wait_for_screen_contains(
        &mut w2,
        &mut br2,
        term_surf,
        "PWD_NOW=",
        Duration::from_secs(5),
    )
    .await;
    assert!(
        after_pwd.contains(&canonical_cwd)
            || after_pwd.contains(target_cwd.file_name().unwrap().to_str().unwrap()),
        "respawned shell pwd should be inside {canonical_cwd}; got:\n{after_pwd}"
    );

    // 5. Verify GHOSTSNP snapshot attach works seamlessly on the restored terminal too.
    if cmuxd_term::host_snapshot_version() > 0 {
        let stream_snap = connect_local_raw(&bound2).await.unwrap();
        let (rs, mut ws_s) = tokio::io::split(stream_snap);
        let mut br_s = BufReader::new(rs);
        let (att_s, evs_s) = send_v12_with_events(
            &mut ws_s,
            &mut br_s,
            json!({
                "id": 14,
                "cmd": "attach-surface",
                "surface": term_surf,
                "snapshot": "ghostsnp",
                "snapshot_version": cmuxd_term::host_snapshot_version(),
                "cols": 105,
                "rows": 34
            }),
        )
        .await;
        assert_eq!(att_s["ok"], true, "ghostsnp attach failed: {att_s}");
        assert!(
            evs_s
                .iter()
                .any(|e| e["event"] == "snapshot" && e["phase"] == "ready"),
            "expected snapshot(phase=ready) event on restored terminal, got {evs_s:?}"
        );
    }

    // 6. Explicitly closing the terminal deletes its persisted `.json` & `.vt` files.
    let closed = send_v12(
        &mut w2,
        &mut br2,
        json!({"id": 15, "cmd": "close-terminal", "terminal_id": custom_term_wire}),
    )
    .await;
    assert_eq!(closed["ok"], true);
    let terms_dir = state_dir.join("terminals");
    let remaining: Vec<_> = std::fs::read_dir(&terms_dir)
        .ok()
        .into_iter()
        .flatten()
        .filter_map(Result::ok)
        .collect();
    assert!(
        remaining.is_empty(),
        "closing terminal should delete persisted .json/.vt files, remaining={remaining:?}"
    );

    drop(w2);
    drop(br2);
    let _ = tx2.send(true);
    srv2.await.unwrap().unwrap();
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test]
async fn periodic_checkpoint_recovers_terminal_output_and_cwd_without_graceful_shutdown() {
    let root = temp_dir("crash");
    let state_dir = root.join("state");
    let sock = root.join("cmuxd.sock");
    let sub = root.join("crash-subdir");
    std::fs::create_dir_all(&sub).unwrap();
    let canonical_sub = std::fs::canonicalize(&sub)
        .unwrap_or_else(|_| sub.clone())
        .display()
        .to_string();

    let server1 = DaemonServer::bind(DaemonConfig {
        socket_path: sock.clone(),
        state_dir: Some(state_dir.clone()),
        session_name: "crash-test".into(),
        ..DaemonConfig::default()
    })
    .unwrap();
    let bound1 = server1.socket_path().to_path_buf();
    let rt1 = std::sync::Arc::clone(server1.runtime());
    let (_tx1, rx1) = watch::channel(false);
    let srv1 = tokio::spawn(server1.run_until_shutdown(rx1));

    let stream1 = connect_local_raw(&bound1).await.unwrap();
    let (r1, mut w1) = tokio::io::split(stream1);
    let mut br1 = BufReader::new(r1);

    let ws = send_v12(
        &mut w1,
        &mut br1,
        json!({"id": 1, "cmd": "create-workspace", "name": "Crash"}),
    )
    .await;
    assert_eq!(ws["ok"], true);
    let tab = send_v12(
        &mut w1,
        &mut br1,
        json!({"id": 2, "cmd": "new-tab", "argv": ["/bin/sh"]}),
    )
    .await;
    assert_eq!(tab["ok"], true);
    let surf = tab["data"]["surface"].as_u64().unwrap();

    let cmd = format!(
        "cd '{}' && printf '%s%s\\n' CRASH_SURVIVAL _TOKEN_777\n",
        canonical_sub
    );
    let _ = send_v12(
        &mut w1,
        &mut br1,
        json!({"id": 3, "cmd": "send", "surface": surf, "text": cmd}),
    )
    .await;
    wait_for_screen_contains(
        &mut w1,
        &mut br1,
        surf,
        "CRASH_SURVIVAL_TOKEN_777",
        Duration::from_secs(5),
    )
    .await;

    // Simulate periodic background checkpoint then abrupt abort (no graceful shutdown!).
    rt1.checkpoint_terminals(true);
    drop(w1);
    drop(br1);
    srv1.abort();
    let _ = srv1.await;
    rt1.terminals.close_all();
    let _ = std::fs::remove_file(&sock);

    // Restart fresh daemon from the same state_dir.
    let server2 = DaemonServer::bind(DaemonConfig {
        socket_path: sock.clone(),
        state_dir: Some(state_dir.clone()),
        session_name: "crash-test".into(),
        ..DaemonConfig::default()
    })
    .unwrap();
    let bound2 = server2.socket_path().to_path_buf();
    let (tx2, rx2) = watch::channel(false);
    let srv2 = tokio::spawn(server2.run_until_shutdown(rx2));

    let stream2 = connect_local_raw(&bound2).await.unwrap();
    let (r2, mut w2) = tokio::io::split(stream2);
    let mut br2 = BufReader::new(r2);

    let tree = send_v12(&mut w2, &mut br2, json!({"id": 4, "cmd": "get-tree"})).await;
    let tab_cwd = tree["data"]["workspaces"][0]["screens"][0]["panes"][0]["tabs"][0]["cwd"]
        .as_str()
        .unwrap_or("");
    let canon_restored = std::fs::canonicalize(tab_cwd)
        .map(|p| p.display().to_string())
        .unwrap_or_else(|_| tab_cwd.to_string());
    assert_eq!(
        canon_restored, canonical_sub,
        "checkpointed CWD must survive unclean restart"
    );

    let screen = send_v12(
        &mut w2,
        &mut br2,
        json!({"id": 5, "cmd": "read-screen", "surface": surf}),
    )
    .await;
    assert_eq!(screen["ok"], true);
    let text = screen["data"]["text"].as_str().unwrap_or("");
    assert!(
        text.contains("CRASH_SURVIVAL_TOKEN_777"),
        "checkpointed terminal output must survive unclean restart; got:\n{text}"
    );
    assert!(
        text.contains("[session restored]"),
        "restarted terminal should display [session restored]; got:\n{text}"
    );

    drop(w2);
    drop(br2);
    let _ = tx2.send(true);
    srv2.await.unwrap().unwrap();
    let _ = std::fs::remove_dir_all(&root);
}
