//! End-to-end regression tests for `Cmd-W` close/collapse (`close-terminal`, `close-tabs`,
//! `close-pane`), persisted-terminal lazy respawn across daemon restart, and concurrent / rapid
//! `server ensure` + shutdown lifecycle reliability.

use cmuxd::{DaemonConfig, DaemonServer};
use cmuxd_net::connect_local_raw;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::watch;

fn temp_dir(tag: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!("cmuxd_ce_{tag}_{}_{nanos}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

async fn send_v12(
    w: &mut (impl AsyncWriteExt + Unpin),
    br: &mut BufReader<impl tokio::io::AsyncRead + Unpin>,
    msg: Value,
) -> Value {
    let mut line = serde_json::to_string(&msg).unwrap();
    line.push('\n');
    w.write_all(line.as_bytes()).await.unwrap();
    w.flush().await.unwrap();
    let mut buf = String::new();
    loop {
        buf.clear();
        let n = tokio::time::timeout(Duration::from_secs(5), br.read_line(&mut buf))
            .await
            .expect("v12 reply timeout")
            .unwrap();
        assert!(n > 0, "unexpected EOF waiting for v12 reply");
        let v: Value = serde_json::from_str(&buf).unwrap();
        if v.get("event").is_some() && v.get("id").is_none() {
            continue;
        }
        return v;
    }
}

#[tokio::test]
async fn cmd_w_close_terminal_and_close_tabs_collapse_split_panes_to_sibling() {
    let dir = temp_dir("cmdw");
    let sock = dir.join("cmuxd.sock");
    let server = DaemonServer::bind(DaemonConfig {
        socket_path: sock.clone(),
        state_dir: Some(dir.join("state")),
        session_name: "cmdw-test".into(),
        ..DaemonConfig::default()
    })
    .unwrap();
    let bound = server.socket_path().to_path_buf();
    let (tx, rx) = watch::channel(false);
    let srv = tokio::spawn(server.run_until_shutdown(rx));

    let stream = connect_local_raw(&bound).await.unwrap();
    let (r, mut w) = tokio::io::split(stream);
    let mut br = BufReader::new(r);

    let ws = send_v12(
        &mut w,
        &mut br,
        json!({"id": 1, "cmd": "create-workspace", "name": "dev"}),
    )
    .await;
    assert_eq!(ws["ok"], true);

    // Create base terminal tab in pane 1, verify `process-info` reports live OS shell process!
    let t1 = send_v12(&mut w, &mut br, json!({"id": 2, "cmd": "new-tab"})).await;
    assert_eq!(t1["ok"], true);
    let base_surf = t1["data"]["surface"].as_u64().unwrap();
    let pi = send_v12(
        &mut w,
        &mut br,
        json!({"id": 3, "cmd": "process-info", "surface": base_surf}),
    )
    .await;
    assert_eq!(pi["ok"], true, "process-info failed: {pi}");
    assert!(pi["data"]["pid"].as_i64().unwrap_or(0) > 0);
    assert!(
        pi["data"]["foreground_executable"]
            .as_str()
            .is_some_and(|s| !s.is_empty()),
        "expected foreground_executable in process-info: {pi}"
    );
    let mut splits = Vec::new();
    let mut prev_pane = 1u64;
    for i in 0..4u64 {
        let sp = send_v12(
            &mut w,
            &mut br,
            json!({"id": 10 + i, "cmd": "split", "pane": prev_pane, "dir": "down"}),
        )
        .await;
        assert_eq!(sp["ok"], true, "split {i} failed: {sp}");
        let p = sp["data"]["pane"].as_u64().unwrap();
        let s = sp["data"]["surface"].as_u64().unwrap();
        let tid = sp["data"]["terminal_id"].as_str().unwrap().to_string();
        splits.push((p, s, tid));
        prev_pane = p;
    }

    let tree0 = send_v12(&mut w, &mut br, json!({"id": 20, "cmd": "get-tree"})).await;
    let scr0 = &tree0["data"]["workspaces"][0]["screens"][0];
    assert_eq!(scr0["panes"].as_array().unwrap().len(), 5);
    assert_eq!(scr0["active_pane"].as_u64().unwrap(), splits[3].0);

    // Cmd-W #1 & #2 via `close-terminal` (what CmuxNextApp sends when terminal-reaper-active-v1 is off):
    // must kill PTY, remove tab, collapse split pane, and shift active_pane to immediate sibling!
    for step in (2..4).rev() {
        let (closed_pane, closed_surf, ref tid) = splits[step];
        let expected_sibling = splits[step - 1].0;
        let rep = send_v12(
            &mut w,
            &mut br,
            json!({"id": 30 + step, "cmd": "close-terminal", "terminal_id": tid}),
        )
        .await;
        assert_eq!(rep["ok"], true, "close-terminal failed: {rep}");
        assert_eq!(rep["data"]["closed"], true);
        assert_eq!(rep["data"]["already_closed"], false);
        assert_eq!(rep["data"]["surface"].as_u64(), Some(closed_surf));

        let tree = send_v12(&mut w, &mut br, json!({"id": 40 + step, "cmd": "get-tree"})).await;
        let scr = &tree["data"]["workspaces"][0]["screens"][0];
        let pane_ids: Vec<u64> = scr["panes"]
            .as_array()
            .unwrap()
            .iter()
            .map(|p| p["id"].as_u64().unwrap())
            .collect();
        assert!(
            !pane_ids.contains(&closed_pane),
            "closed pane {closed_pane} lingered as empty ghost: {pane_ids:?}"
        );
        assert_eq!(pane_ids.len(), step + 1);
        assert_eq!(
            scr["active_pane"].as_u64().unwrap(),
            expected_sibling,
            "focus must move to immediate sibling {expected_sibling}, got {scr}"
        );
    }

    // Repeated `close-terminal` on already-closed terminal is idempotent (`already_closed: true`).
    let dup = send_v12(
        &mut w,
        &mut br,
        json!({"id": 50, "cmd": "close-terminal", "terminal_id": splits[3].2}),
    )
    .await;
    assert_eq!(dup["ok"], true);
    assert_eq!(dup["data"]["already_closed"], true);

    // Cmd-W #3 via `close-tabs` (batch / surface close) must ALSO collapse its emptied split pane!
    let (pane_b, surf_b, _) = splits[1];
    let rep_b = send_v12(
        &mut w,
        &mut br,
        json!({"id": 51, "cmd": "close-tabs", "surfaces": [surf_b], "transaction": "tx-cmdw"}),
    )
    .await;
    assert_eq!(rep_b["ok"], true);
    assert_eq!(rep_b["data"]["transaction"], "tx-cmdw");
    let tree_b = send_v12(&mut w, &mut br, json!({"id": 52, "cmd": "get-tree"})).await;
    let pane_ids_b: Vec<u64> = tree_b["data"]["workspaces"][0]["screens"][0]["panes"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| p["id"].as_u64().unwrap())
        .collect();
    assert!(!pane_ids_b.contains(&pane_b));
    assert_eq!(pane_ids_b.len(), 2);
    assert_eq!(
        tree_b["data"]["workspaces"][0]["screens"][0]["active_pane"]
            .as_u64()
            .unwrap(),
        splits[0].0
    );

    let _ = tx.send(true);
    srv.await.unwrap().unwrap();
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn restart_lazy_respawns_persisted_terminals_and_avoids_id_collision() {
    let dir = temp_dir("restart");
    let sock = dir.join("cmuxd.sock");
    let state_dir = dir.join("state");

    // 1. Start daemon, create workspace + split with 2 terminals, then shut down.
    let (surf1, surf2);
    {
        let server = DaemonServer::bind(DaemonConfig {
            socket_path: sock.clone(),
            state_dir: Some(state_dir.clone()),
            session_name: "restart-test".into(),
            ..DaemonConfig::default()
        })
        .unwrap();
        let bound = server.socket_path().to_path_buf();
        let (tx, rx) = watch::channel(false);
        let srv = tokio::spawn(server.run_until_shutdown(rx));

        let stream = connect_local_raw(&bound).await.unwrap();
        let (r, mut w) = tokio::io::split(stream);
        let mut br = BufReader::new(r);

        let _ = send_v12(
            &mut w,
            &mut br,
            json!({"id": 1, "cmd": "create-workspace", "name": "persist"}),
        )
        .await;
        let t1 = send_v12(&mut w, &mut br, json!({"id": 2, "cmd": "new-tab"})).await;
        surf1 = t1["data"]["surface"].as_u64().unwrap();
        let t2 = send_v12(
            &mut w,
            &mut br,
            json!({"id": 3, "cmd": "split", "dir": "right"}),
        )
        .await;
        surf2 = t2["data"]["surface"].as_u64().unwrap();

        let _ = tx.send(true);
        drop(w);
        drop(br);
        srv.await.unwrap().unwrap();
    }

    // 2. Restart daemon on the SAME state_dir.
    let server2 = DaemonServer::bind(DaemonConfig {
        socket_path: sock.clone(),
        state_dir: Some(state_dir.clone()),
        session_name: "restart-test".into(),
        ..DaemonConfig::default()
    })
    .unwrap();
    let bound2 = server2.socket_path().to_path_buf();
    let (tx2, rx2) = watch::channel(false);
    let srv2 = tokio::spawn(server2.run_until_shutdown(rx2));

    let stream = connect_local_raw(&bound2).await.unwrap();
    let (r, mut w) = tokio::io::split(stream);
    let mut br = BufReader::new(r);

    // Restored terminals must appear alive and have deterministic 32-hex IDs.
    let tree = send_v12(&mut w, &mut br, json!({"id": 10, "cmd": "get-tree"})).await;
    let panes = tree["data"]["workspaces"][0]["screens"][0]["panes"]
        .as_array()
        .unwrap();
    assert_eq!(panes.len(), 2);
    assert_eq!(panes[0]["tabs"][0]["dead"], false);
    assert_eq!(panes[0]["tabs"][0]["terminal_state"], "running");
    let restored_tid2 = panes[1]["tabs"][0]["terminal_id"]
        .as_str()
        .unwrap()
        .to_string();

    // Attaching to a persisted terminal after restart must lazily materialize its PTY (never [internal]).
    let att = send_v12(
        &mut w,
        &mut br,
        json!({"id": 11, "cmd": "attach-surface", "surface": surf1, "cols": 80, "rows": 24}),
    )
    .await;
    assert_eq!(att["ok"], true, "attach to restored terminal failed: {att}");

    // Creating a new terminal in pane 1 after restart must NOT collide with term-1 or term-2.
    let t3 = send_v12(
        &mut w,
        &mut br,
        json!({"id": 12, "cmd": "new-tab", "pane": 1}),
    )
    .await;
    assert_eq!(t3["ok"], true);
    let tid3 = t3["data"]["terminal_id"].as_str().unwrap().to_string();
    assert_ne!(tid3, panes[0]["tabs"][0]["terminal_id"].as_str().unwrap());
    assert_ne!(tid3, restored_tid2);

    // Closing a restored terminal by its deterministic 32-hex ID must resolve, close its tab, and collapse its split pane!
    let cls = send_v12(
        &mut w,
        &mut br,
        json!({"id": 13, "cmd": "close-terminal", "terminal_id": restored_tid2}),
    )
    .await;
    assert_eq!(
        cls["ok"], true,
        "close-terminal after restart failed: {cls}"
    );
    assert_eq!(cls["data"]["surface"].as_u64(), Some(surf2));
    let tree2 = send_v12(&mut w, &mut br, json!({"id": 14, "cmd": "get-tree"})).await;
    assert_eq!(
        tree2["data"]["workspaces"][0]["screens"][0]["panes"]
            .as_array()
            .unwrap()
            .len(),
        1
    );

    let _ = tx2.send(true);
    srv2.await.unwrap().unwrap();
    let _ = std::fs::remove_dir_all(&dir);
}

#[cfg(unix)]
#[test]
fn concurrent_server_ensure_and_rapid_shutdown_relaunch_never_timeout() {
    let bin = Path::new(env!("CARGO_BIN_EXE_cmuxd"));
    let dir = temp_dir("ensure_race");
    let sock = dir.join("race.sock");
    let state_dir = dir.join("state");

    // Seed a stale dead socket file on disk to prove ensure cleans it up cleanly under contention.
    {
        let listener = std::os::unix::net::UnixListener::bind(&sock).unwrap();
        drop(listener);
    }
    assert!(sock.exists());

    // Launch 8 concurrent `cmuxd ... server ensure` callers racing on the exact same socket!
    let mut threads = Vec::new();
    for _ in 0..8 {
        let bin_p = bin.to_path_buf();
        let sock_p = sock.clone();
        let state_p = state_dir.clone();
        threads.push(std::thread::spawn(move || {
            Command::new(&bin_p)
                .args([
                    "--socket",
                    sock_p.to_str().unwrap(),
                    "--state-dir",
                    state_p.to_str().unwrap(),
                    "--session",
                    "ensure-race-test",
                    "--json",
                    "server",
                    "ensure",
                ])
                .output()
                .expect("spawn cmuxd server ensure")
        }));
    }

    let mut pids = Vec::new();
    let mut gens = Vec::new();
    for (idx, h) in threads.into_iter().enumerate() {
        let out = h.join().unwrap();
        let stdout = String::from_utf8_lossy(&out.stdout);
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(
            out.status.success(),
            "concurrent ensure #{idx} failed ({:?}): stdout={stdout} stderr={stderr}",
            out.status
        );
        let parsed: Value = serde_json::from_str(stdout.trim()).unwrap();
        pids.push(parsed["pid"].as_u64().unwrap());
        gens.push(parsed["generation"].as_str().unwrap().to_string());
    }
    let winner_pid = pids[0];
    let winner_gen = gens[0].clone();
    assert!(
        pids.iter().all(|&p| p == winner_pid),
        "concurrent ensures spawned duplicate daemons: {pids:?}"
    );
    assert!(
        gens.iter().all(|g| g == &winner_gen),
        "concurrent ensures observed mismatched generations: {gens:?}"
    );

    // Spawn 4 live terminals in the running daemon, then trigger shutdown + immediate relaunch ensure!
    {
        let mut s = std::os::unix::net::UnixStream::connect(&sock).unwrap();
        use std::io::{BufRead, Write};
        let mut br = std::io::BufReader::new(s.try_clone().unwrap());
        let mut line = String::new();
        for i in 0..4 {
            writeln!(s, "{{\"id\":{i},\"cmd\":\"new-tab\"}}").unwrap();
            s.flush().unwrap();
            line.clear();
            br.read_line(&mut line).unwrap();
            assert!(line.contains("\"ok\":true"), "new-tab failed: {line}");
        }
        // Trigger shutdown and immediately fire `server ensure` right behind it (no sleep!).
        writeln!(s, "{{\"id\":99,\"cmd\":\"shutdown-daemon\"}}").unwrap();
        s.flush().unwrap();
    }

    let t0 = Instant::now();
    let out = Command::new(bin)
        .args([
            "--socket",
            sock.to_str().unwrap(),
            "--state-dir",
            state_dir.to_str().unwrap(),
            "--session",
            "ensure-race-test",
            "--json",
            "server",
            "ensure",
        ])
        .output()
        .expect("relaunch ensure");
    let elapsed = t0.elapsed();
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(
        out.status.success(),
        "rapid relaunch ensure failed ({:?}): stdout={stdout} stderr={stderr}",
        out.status
    );
    assert!(
        elapsed < Duration::from_secs(5),
        "rapid relaunch ensure took too long: {elapsed:?}"
    );

    // Cleanly stop the relaunched daemon.
    let _ = Command::new(bin)
        .args([
            "--socket",
            sock.to_str().unwrap(),
            "--session",
            "ensure-race-test",
            "--json",
            "server",
            "stop",
        ])
        .output();
    let _ = std::fs::remove_dir_all(&dir);
}
