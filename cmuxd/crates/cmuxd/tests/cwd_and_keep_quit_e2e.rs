//! End-to-end tests for:
//! 1. Ghostty `kitty-shell-cwd://` & `file://` OSC 7 parsing + spec-compliant `tab-changed`
//!    (`TabDelta`) updates + daemon-side CWD inheritance, Ghostty `working-directory` config,
//!    remembering latest directory, and never stranding new shells in `/`.
//! 2. Keeping live running processes alive across multiple `Cmd-Q` (`keep` quit) disconnect
//!    & reconnect cycles with zero respawn and zero `[session restored]`.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as B64;
use cmuxd::{DaemonConfig, DaemonServer};
use cmuxd_net::connect_local_raw;
use cmuxd_term::{
    GhosttyWorkingDir, GhosttyWorkingDirConfig, parse_ghostty_working_dir_text, parse_osc7_cwd,
};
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
    let dir = std::env::temp_dir().join(format!("cmuxd_ck_{tag}_{}_{nanos}", std::process::id()));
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
    let mut req_id = 7000u64;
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

#[test]
fn osc7_parses_kitty_shell_cwd_and_ghostty_working_directory_config() {
    assert_eq!(
        parse_osc7_cwd("kitty-shell-cwd://lawrences-MacBook-Pro-2.local/Users/lawrence/fun"),
        Some("/Users/lawrence/fun".to_string())
    );
    assert_eq!(
        parse_osc7_cwd("file://localhost/tmp/my%20folder"),
        Some("/tmp/my folder".to_string())
    );
    assert_eq!(parse_osc7_cwd("https://example.com/nope"), None);
    assert_eq!(parse_osc7_cwd(""), None);

    let mut cfg = GhosttyWorkingDirConfig::default();
    assert!(cfg.window_inherit && cfg.tab_inherit && cfg.split_inherit);
    parse_ghostty_working_dir_text(
        "# comment\n\
         window-inherit-working-directory = true\n\
         tab-inherit-working-directory = false\n\
         working-directory = \"~/fun\"\n",
        &mut cfg,
    );
    assert!(cfg.window_inherit);
    assert!(!cfg.tab_inherit);
    assert!(cfg.split_inherit);
    assert_eq!(
        cfg.working_directory,
        Some(GhosttyWorkingDir::Path("~/fun".to_string()))
    );

    // Empty value resets working-directory to unset (Ghostty spec).
    parse_ghostty_working_dir_text("working-directory =\n", &mut cfg);
    assert_eq!(cfg.working_directory, None);
}

#[tokio::test]
async fn kitty_shell_cwd_tab_delta_inheritance_and_remembered_latest_dir_never_land_in_root() {
    let root = temp_dir("cwd");
    let state_dir = root.join("state");
    let sock = root.join("cmuxd.sock");
    let dir_a = root.join("workspace-alpha");
    std::fs::create_dir_all(&dir_a).unwrap();
    let canon_a = std::fs::canonicalize(&dir_a)
        .unwrap_or_else(|_| dir_a.clone())
        .display()
        .to_string();

    let server = DaemonServer::bind(DaemonConfig {
        socket_path: sock.clone(),
        state_dir: Some(state_dir.clone()),
        session_name: "cwd-test".into(),
        ..DaemonConfig::default()
    })
    .unwrap();
    let bound = server.socket_path().to_path_buf();
    let (tx, rx) = watch::channel(false);
    let srv = tokio::spawn(server.run_until_shutdown(rx));

    // Subscribed control connection to verify spec-compliant `tab-changed` TabDelta events.
    let sub_stream = connect_local_raw(&bound).await.unwrap();
    let (sr, mut sw) = tokio::io::split(sub_stream);
    let mut sbr = BufReader::new(sr);
    let sub_ok = send_v12(&mut sw, &mut sbr, json!({"id": 1, "cmd": "subscribe"})).await;
    assert_eq!(sub_ok["ok"], true);

    let stream = connect_local_raw(&bound).await.unwrap();
    let (r, mut w) = tokio::io::split(stream);
    let mut br = BufReader::new(r);

    let ws = send_v12(
        &mut w,
        &mut br,
        json!({"id": 1, "cmd": "create-workspace", "name": "CwdWS"}),
    )
    .await;
    assert_eq!(ws["ok"], true);
    let t1 = send_v12(&mut w, &mut br, json!({"id": 2, "cmd": "new-tab"})).await;
    assert_eq!(t1["ok"], true);
    let surf1 = t1["data"]["surface"].as_u64().unwrap();

    // Emit Ghostty's `kitty-shell-cwd://` OSC 7 sequence after `cd` into `canon_a`.
    let cmd = format!(
        "cd '{}' && printf '\\033]7;kitty-shell-cwd://localhost{}\\007' && printf 'CWD_SET_%s\\n' 'OK'\n",
        canon_a, canon_a
    );
    let _ = send_v12(
        &mut w,
        &mut br,
        json!({"id": 3, "cmd": "send", "surface": surf1, "text": cmd}),
    )
    .await;
    wait_for_screen_contains(&mut w, &mut br, surf1, "CWD_SET_OK", Duration::from_secs(5)).await;

    // Verify subscribed client received a valid `tab-changed` TabDelta with clean decoded `entity.cwd`!
    let mut saw_clean_tab_delta = false;
    let deadline = Instant::now() + Duration::from_secs(3);
    while Instant::now() < deadline && !saw_clean_tab_delta {
        let mut line = String::new();
        if let Ok(Ok(n)) =
            tokio::time::timeout(Duration::from_millis(200), sbr.read_line(&mut line)).await
            && n > 0
            && let Ok(ev) = serde_json::from_str::<Value>(&line)
            && ev["event"] == "tab-changed"
            && ev["surface"].as_u64() == Some(surf1)
        {
            assert!(
                ev["workspace"].as_u64().is_some(),
                "TabDelta missing workspace: {ev}"
            );
            assert!(ev["pane"].as_u64().is_some(), "TabDelta missing pane: {ev}");
            assert!(
                ev["entity"].is_object(),
                "TabDelta missing entity object: {ev}"
            );
            let ecwd = ev["entity"]["cwd"].as_str().unwrap_or("");
            assert!(
                !ecwd.starts_with("kitty-shell-cwd://"),
                "unparsed kitty-shell-cwd URI leaked into TabDelta: {ecwd}"
            );
            let ecwd_canon = std::fs::canonicalize(ecwd)
                .map(|p| p.display().to_string())
                .unwrap_or_else(|_| ecwd.to_string());
            if ecwd_canon == canon_a {
                saw_clean_tab_delta = true;
            }
        }
    }
    assert!(
        saw_clean_tab_delta,
        "expected spec-compliant tab-changed TabDelta with decoded cwd {canon_a}"
    );

    // 1. Even if a client sends a raw `kitty-shell-cwd://` URI in `new-tab`, sanitize_cwd decodes it!
    let t2 = send_v12(
        &mut w,
        &mut br,
        json!({"id": 4, "cmd": "new-tab", "cwd": format!("kitty-shell-cwd://localhost{canon_a}")}),
    )
    .await;
    assert_eq!(t2["ok"], true);
    let surf2 = t2["data"]["surface"].as_u64().unwrap();
    let _ = send_v12(
        &mut w,
        &mut br,
        json!({"id": 5, "cmd": "send", "surface": surf2, "text": "printf 'T2_%s=%s\\n' 'PWD' \"$(pwd)\"\n"}),
    )
    .await;
    let s2 =
        wait_for_screen_contains(&mut w, &mut br, surf2, "T2_PWD=", Duration::from_secs(5)).await;
    assert!(
        s2.contains(dir_a.file_name().unwrap().to_str().unwrap()),
        "new-tab with kitty-shell-cwd URI must start in {canon_a}, not `/`; got:\n{s2}"
    );

    // 2. `new-tab` with NO `cwd` inherits active terminal's live directory (`canon_a`)!
    let t3 = send_v12(&mut w, &mut br, json!({"id": 6, "cmd": "new-tab"})).await;
    assert_eq!(t3["ok"], true);
    let surf3 = t3["data"]["surface"].as_u64().unwrap();
    let _ = send_v12(
        &mut w,
        &mut br,
        json!({"id": 7, "cmd": "send", "surface": surf3, "text": "printf 'T3_%s=%s\\n' 'PWD' \"$(pwd)\"\n"}),
    )
    .await;
    let s3 =
        wait_for_screen_contains(&mut w, &mut br, surf3, "T3_PWD=", Duration::from_secs(5)).await;
    assert!(
        s3.contains(dir_a.file_name().unwrap().to_str().unwrap()),
        "new-tab without cwd must inherit {canon_a}; got:\n{s3}"
    );

    // 3. `split` with NO `cwd` inherits source pane's live directory (`canon_a`)!
    let sp = send_v12(
        &mut w,
        &mut br,
        json!({"id": 8, "cmd": "split", "dir": "right"}),
    )
    .await;
    assert_eq!(sp["ok"], true);
    let surf4 = sp["data"]["surface"].as_u64().unwrap();
    let _ = send_v12(
        &mut w,
        &mut br,
        json!({"id": 9, "cmd": "send", "surface": surf4, "text": "printf 'T4_%s=%s\\n' 'PWD' \"$(pwd)\"\n"}),
    )
    .await;
    let s4 =
        wait_for_screen_contains(&mut w, &mut br, surf4, "T4_PWD=", Duration::from_secs(5)).await;
    assert!(
        s4.contains(dir_a.file_name().unwrap().to_str().unwrap()),
        "split without cwd must inherit {canon_a}; got:\n{s4}"
    );

    // 4. `new-tab` with a nonexistent cwd falls back safely (never `/`)!
    let t5 = send_v12(
        &mut w,
        &mut br,
        json!({"id": 10, "cmd": "new-tab", "cwd": "/nonexistent-dir-999999/nope"}),
    )
    .await;
    assert_eq!(t5["ok"], true);
    let surf5 = t5["data"]["surface"].as_u64().unwrap();
    let _ = send_v12(
        &mut w,
        &mut br,
        json!({"id": 11, "cmd": "send", "surface": surf5, "text": "printf 'T5_%s=%s\\n' 'PWD' \"$(pwd)\"\n"}),
    )
    .await;
    let s5 =
        wait_for_screen_contains(&mut w, &mut br, surf5, "T5_PWD=", Duration::from_secs(5)).await;
    assert!(
        !s5.contains("T5_PWD=/\n") && !s5.contains("T5_PWD=/\r"),
        "invalid cwd must never land shell in `/`; got:\n{s5}"
    );

    drop(w);
    drop(br);
    drop(sw);
    drop(sbr);
    let _ = tx.send(true);
    srv.await.unwrap().unwrap();
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test]
async fn live_running_process_survives_keep_quit_disconnect_and_reattach_twice_without_respawn() {
    let root = temp_dir("keepquit");
    let state_dir = root.join("state");
    let sock = root.join("cmuxd.sock");

    let server = DaemonServer::bind(DaemonConfig {
        socket_path: sock.clone(),
        state_dir: Some(state_dir.clone()),
        session_name: "keepquit-test".into(),
        ..DaemonConfig::default()
    })
    .unwrap();
    let bound = server.socket_path().to_path_buf();
    let (tx, rx) = watch::channel(false);
    let srv = tokio::spawn(server.run_until_shutdown(rx));

    // Launch #1: start a live foreground process that continuously prints its PID + tick count.
    let (daemon_gen, surf, orig_shell_pid, live_proc_marker) = {
        let stream = connect_local_raw(&bound).await.unwrap();
        let (r, mut w) = tokio::io::split(stream);
        let mut br = BufReader::new(r);

        let ident = send_v12(&mut w, &mut br, json!({"id": 1, "cmd": "identify"})).await;
        let generation = ident["data"]["generation"].as_str().unwrap().to_string();
        let _ = send_v12(
            &mut w,
            &mut br,
            json!({"id": 2, "cmd": "create-workspace", "name": "Live"}),
        )
        .await;
        let tab = send_v12(&mut w, &mut br, json!({"id": 3, "cmd": "new-tab"})).await;
        let surf = tab["data"]["surface"].as_u64().unwrap();
        let pi = send_v12(
            &mut w,
            &mut br,
            json!({"id": 4, "cmd": "process-info", "surface": surf}),
        )
        .await;
        let shell_pid = pi["data"]["pid"].as_i64().unwrap();

        let _ = send_v12(
            &mut w,
            &mut br,
            json!({
                "id": 5,
                "cmd": "send",
                "surface": surf,
                "text": "sh -c 'i=0; while [ $i -lt 200 ]; do i=$((i+1)); printf \"PROC_%s=%s TICK=%d\\n\" PID $$ $i; sleep 0.05; done'\n"
            }),
        )
        .await;
        let screen =
            wait_for_screen_contains(&mut w, &mut br, surf, "PROC_PID=", Duration::from_secs(5))
                .await;
        let marker = screen
            .lines()
            .find_map(|l| {
                let idx = l.find("PROC_PID=")?;
                l[idx..].split_whitespace().next().map(ToOwned::to_owned)
            })
            .expect("missing PROC_PID= line");
        (generation, surf, shell_pid, marker)
    };
    // All sockets from Launch #1 are now closed (simulating Cmd-Q #1 keep-quit).

    for relaunch in 1..=2 {
        tokio::time::sleep(Duration::from_millis(200)).await;
        let stream = connect_local_raw(&bound).await.unwrap();
        let (r, mut w) = tokio::io::split(stream);
        let mut br = BufReader::new(r);

        let ident = send_v12(&mut w, &mut br, json!({"id": 10, "cmd": "identify"})).await;
        assert_eq!(
            ident["data"]["generation"].as_str(),
            Some(daemon_gen.as_str()),
            "relaunch #{relaunch}: daemon must stay alive with same generation"
        );

        let pi = send_v12(
            &mut w,
            &mut br,
            json!({"id": 11, "cmd": "process-info", "surface": surf}),
        )
        .await;
        assert_eq!(
            pi["data"]["pid"].as_i64(),
            Some(orig_shell_pid),
            "relaunch #{relaunch}: shell PID must stay identical (never respawned)"
        );

        let (att, evs) = send_v12_with_events(
            &mut w,
            &mut br,
            json!({"id": 12, "cmd": "attach-surface", "surface": surf, "cols": 80, "rows": 24}),
        )
        .await;
        assert_eq!(att["ok"], true);
        let vt = evs
            .iter()
            .find(|e| e["event"] == "vt-state")
            .expect("expected vt-state");
        let replay = String::from_utf8_lossy(
            &B64.decode(vt["data"].as_str().unwrap_or(""))
                .unwrap_or_default(),
        )
        .into_owned();
        assert!(
            replay.contains(&live_proc_marker),
            "relaunch #{relaunch}: live process {live_proc_marker} missing from screen"
        );
        assert!(
            !replay.contains("[session restored]"),
            "relaunch #{relaunch}: live keep-quit MUST NOT respawn or emit [session restored]!"
        );
    }

    let _ = tx.send(true);
    srv.await.unwrap().unwrap();
    let _ = std::fs::remove_dir_all(&root);
}
