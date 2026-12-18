//! End-to-end regression tests for daemon ordering fixes and Rust typestate invariants:
//! 1. Persistent monotonic `split_id`s + `resize-split` targeting owning screen across workspaces
//!    (reproducing the live `ws-2`/`ws-3` bug) and zero renumbering when sibling panes close.
//! 2. Split direction & placement ordering (`left`, `right`, `up`, `down`) + `surface` targeting
//!    for both `split` and `new-conversation-tab`.
//! 3. Event-sourced `move-workspace` (`index`/`before`/`after` + Home pinned at index 0) and
//!    indexed `move-tab` (same-pane reorder + cross-pane indexed move) surviving daemon restart.
//! 4. Deterministic dock column ordering (`left` -> scrolling -> `right`) in `get-tree` and
//!    `screen.get`, plus stale dock pruning on pane/workspace close.
//! 5. Strictly monotonic causal `reply -> tree-changed(rev)` delivery under a 30-command
//!    pipelined burst and loss-free cross-connection `watch::Receiver<u64>` delivery.
//! 6. `ClientHelloPhase` typestate rejecting unsolicited proof, nonce replay, double verify,
//!    and post-rejection re-challenge.

use cmuxd::{DaemonConfig, DaemonServer};
use cmuxd_conversations::FrontendKey;
use cmuxd_net::connect_local_raw;
use serde_json::{Value, json};
use std::path::PathBuf;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::watch;

fn temp_dir(tag: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!("cmuxd_ord_{tag}_{}_{nanos}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

async fn connect_ready(
    sock: &std::path::Path,
) -> (
    BufReader<tokio::io::ReadHalf<cmuxd_net::LocalStream>>,
    tokio::io::WriteHalf<cmuxd_net::LocalStream>,
) {
    let stream = connect_local_raw(sock).await.unwrap();
    let (r, w) = tokio::io::split(stream);
    (BufReader::new(r), w)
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

fn collect_split_ids(layout: &Value, out: &mut Vec<u64>) {
    if layout["type"] == "split" {
        out.push(layout["split"].as_u64().unwrap());
        collect_split_ids(&layout["a"], out);
        collect_split_ids(&layout["b"], out);
    }
}

fn find_split_ratio(layout: &Value, split_id: u64) -> Option<f64> {
    if layout["type"] == "split" {
        if layout["split"].as_u64() == Some(split_id) {
            return layout["ratio"].as_f64();
        }
        return find_split_ratio(&layout["a"], split_id)
            .or_else(|| find_split_ratio(&layout["b"], split_id));
    }
    None
}

fn layout_leaves(layout: &Value, out: &mut Vec<u64>) {
    if layout["type"] == "leaf" {
        out.push(layout["pane"].as_u64().unwrap());
    } else if layout["type"] == "split" {
        layout_leaves(&layout["a"], out);
        layout_leaves(&layout["b"], out);
    }
}

fn workspace_by_id(tree: &Value, ws_h: u64) -> &Value {
    tree["data"]["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .find(|w| w["id"].as_u64() == Some(ws_h))
        .expect("workspace in tree")
}

#[tokio::test]
async fn resize_split_targets_owning_screen_across_workspaces_and_preserves_split_ids_on_close() {
    let dir = temp_dir("split_ids");
    let sock = dir.join("cmuxd.sock");
    let cfg = DaemonConfig {
        socket_path: sock.clone(),
        state_dir: Some(dir.join("state")),
        session_name: "ord-split".into(),
        ..Default::default()
    };
    let srv = DaemonServer::bind(cfg).unwrap();
    let (sh_tx, sh_rx) = watch::channel(false);
    let task = tokio::spawn(async move { srv.run_until_shutdown(sh_rx).await });

    let (mut br, mut w) = connect_ready(&sock).await;
    let (w1, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 1, "cmd": "create-workspace", "name": "Alpha"}),
    )
    .await;
    let (w2, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 2, "cmd": "create-workspace", "name": "Beta"}),
    )
    .await;
    let ws2 = w2["data"]["workspace"].as_u64().unwrap();
    assert!(w1["ok"].as_bool().unwrap());

    // Create 3 splits in ws-2 (4 panes: P0, P1, P2, P3).
    let (s1, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 3, "cmd": "split", "workspace": ws2, "dir": "right"}),
    )
    .await;
    let p1 = s1["data"]["pane"].as_u64().unwrap();
    let (s2, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 4, "cmd": "split", "pane": p1, "dir": "down"}),
    )
    .await;
    let p2 = s2["data"]["pane"].as_u64().unwrap();
    let (s3, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 5, "cmd": "split", "pane": p2, "dir": "right"}),
    )
    .await;
    assert_eq!(s3["ok"], true);

    let (tree_before, _) = rpc(&mut w, &mut br, json!({"id": 6, "cmd": "get-tree"})).await;
    let ws2_layout_before = &workspace_by_id(&tree_before, ws2)["screens"][0]["layout"];
    let mut splits_before = Vec::new();
    collect_split_ids(ws2_layout_before, &mut splits_before);
    assert_eq!(splits_before.len(), 3);
    let split_root = splits_before[0];
    let split_mid = splits_before[1];
    let split_deep = splits_before[2];
    assert_ne!(split_root, split_mid);
    assert_ne!(split_mid, split_deep);

    // Create ws-3 and make ws-3 active (single leaf, zero splits!).
    let (w3, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 7, "cmd": "create-workspace", "name": "Gamma"}),
    )
    .await;
    assert_eq!(w3["ok"], true);

    // Send resize-split WITHOUT `screen` while ws-3 is active -> MUST resize ws-2's split_mid!
    let (rs, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 8, "cmd": "resize-split", "split": split_mid, "ratio": 0.33}),
    )
    .await;
    assert_eq!(rs["ok"], true, "resize-split failed: {rs}");

    let (tree_after_resize, _) = rpc(&mut w, &mut br, json!({"id": 9, "cmd": "get-tree"})).await;
    let ws2_layout = &workspace_by_id(&tree_after_resize, ws2)["screens"][0]["layout"];
    let got_ratio = find_split_ratio(ws2_layout, split_mid).expect("split_mid in ws-2");
    assert!((got_ratio - 0.33).abs() < 0.002, "got ratio {got_ratio}");

    // Close p1 (collapsing split_mid) -> split_root and split_deep MUST retain exact IDs!
    let (cp, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 10, "cmd": "close-pane", "pane": p1}),
    )
    .await;
    assert_eq!(cp["ok"], true, "close-pane failed: {cp}");

    let (tree_after_close, _) = rpc(&mut w, &mut br, json!({"id": 11, "cmd": "get-tree"})).await;
    let mut splits_after = Vec::new();
    collect_split_ids(
        &workspace_by_id(&tree_after_close, ws2)["screens"][0]["layout"],
        &mut splits_after,
    );
    assert_eq!(splits_after, vec![split_root, split_deep]);

    // Resizing split_deep by its original persistent ID still works!
    let (rs2, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 12, "cmd": "resize-split", "split": split_deep, "ratio": 0.72}),
    )
    .await;
    assert_eq!(rs2["ok"], true);
    let (tree_final, _) = rpc(&mut w, &mut br, json!({"id": 13, "cmd": "get-tree"})).await;
    let deep_ratio = find_split_ratio(
        &workspace_by_id(&tree_final, ws2)["screens"][0]["layout"],
        split_deep,
    )
    .expect("split_deep preserved");
    assert!((deep_ratio - 0.72).abs() < 0.002);

    let _ = sh_tx.send(true);
    let _ = task.await;
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn split_placement_ordering_left_right_up_down_and_surface_targeting() {
    let dir = temp_dir("placement");
    let sock = dir.join("cmuxd.sock");
    let srv = DaemonServer::bind(DaemonConfig {
        socket_path: sock.clone(),
        state_dir: Some(dir.join("state")),
        session_name: "ord-place".into(),
        ..Default::default()
    })
    .unwrap();
    let (sh_tx, sh_rx) = watch::channel(false);
    let task = tokio::spawn(async move { srv.run_until_shutdown(sh_rx).await });

    let (mut br, mut w) = connect_ready(&sock).await;
    let (ws, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 1, "cmd": "create-workspace", "name": "Grid"}),
    )
    .await;
    let ws_h = ws["data"]["workspace"].as_u64().unwrap();
    let (t0, _) = rpc(&mut w, &mut br, json!({"id": 2, "cmd": "new-tab"})).await;
    let surf0 = t0["data"]["surface"].as_u64().unwrap();
    let (tree0, _) = rpc(&mut w, &mut br, json!({"id": 3, "cmd": "get-tree"})).await;
    let p0 = workspace_by_id(&tree0, ws_h)["screens"][0]["panes"][0]["id"]
        .as_u64()
        .unwrap();

    // Split LEFT targeting surf0 -> new_left MUST appear BEFORE p0!
    let (sl, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 4, "cmd": "split", "surface": surf0, "dir": "left"}),
    )
    .await;
    let p_left = sl["data"]["pane"].as_u64().unwrap();
    let (tree1, _) = rpc(&mut w, &mut br, json!({"id": 5, "cmd": "get-tree"})).await;
    let l1 = &workspace_by_id(&tree1, ws_h)["screens"][0]["layout"];
    assert_eq!(l1["dir"], "right");
    assert_eq!(l1["a"]["pane"].as_u64(), Some(p_left));
    assert_eq!(l1["b"]["pane"].as_u64(), Some(p0));

    // Active pane is now p_left; split UP targeting non-active surf0 (owned by p0)!
    // Must split p0 horizontally ("down") with new_up in `a` and p0 in `b`!
    let (su, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 6, "cmd": "split", "surface": surf0, "dir": "up"}),
    )
    .await;
    let p_up = su["data"]["pane"].as_u64().unwrap();
    let (tree2, _) = rpc(&mut w, &mut br, json!({"id": 7, "cmd": "get-tree"})).await;
    let l2 = &workspace_by_id(&tree2, ws_h)["screens"][0]["layout"];
    assert_eq!(l2["a"]["pane"].as_u64(), Some(p_left));
    assert_eq!(l2["b"]["type"], "split");
    assert_eq!(l2["b"]["dir"], "down");
    assert_eq!(l2["b"]["a"]["pane"].as_u64(), Some(p_up));
    assert_eq!(l2["b"]["b"]["pane"].as_u64(), Some(p0));

    // Also verify new-conversation-tab with split direction "left" places chat pane BEFORE target!
    let (conv, _) = rpc(
        &mut w,
        &mut br,
        json!({
            "id": 8,
            "cmd": "new-conversation-tab",
            "surface": surf0,
            "title": "Chief",
            "split": { "direction": "left" }
        }),
    )
    .await;
    assert_eq!(conv["ok"], true);
    let (tree3, _) = rpc(&mut w, &mut br, json!({"id": 9, "cmd": "get-tree"})).await;
    let mut leaves = Vec::new();
    layout_leaves(
        &workspace_by_id(&tree3, ws_h)["screens"][0]["layout"],
        &mut leaves,
    );
    // p0 must now be the LAST leaf because chat pane was inserted BEFORE p0!
    assert_eq!(leaves.len(), 4);
    assert_eq!(*leaves.last().unwrap(), p0);

    let _ = sh_tx.send(true);
    let _ = task.await;
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn move_workspace_and_move_tab_persist_across_restart_and_keep_home_pinned() {
    let dir = temp_dir("move_persist");
    let sock = dir.join("cmuxd.sock");
    let state_dir = dir.join("state");

    let (ws_home, ws1, ws2, ws3, t1, t2, t3, t4, pane_b);
    {
        let srv = DaemonServer::bind(DaemonConfig {
            socket_path: sock.clone(),
            state_dir: Some(state_dir.clone()),
            session_name: "ord-move".into(),
            ..Default::default()
        })
        .unwrap();
        let (sh_tx, sh_rx) = watch::channel(false);
        let task = tokio::spawn(async move { srv.run_until_shutdown(sh_rx).await });
        let (mut br, mut w) = connect_ready(&sock).await;

        let (home_resp, _) = rpc(
            &mut w,
            &mut br,
            json!({"protocol": "cmux.protocol/2", "id": "h1", "operation": "workspace.ensure_home", "params": {}}),
        )
        .await;
        ws_home = home_resp["result"]["value"]["workspace_id"]
            .as_str()
            .unwrap()
            .strip_prefix("ws_")
            .unwrap()
            .parse::<u64>()
            .unwrap();

        let (r1, _) = rpc(
            &mut w,
            &mut br,
            json!({"id": 1, "cmd": "create-workspace", "name": "W1"}),
        )
        .await;
        ws1 = r1["data"]["workspace"].as_u64().unwrap();
        let (r2, _) = rpc(
            &mut w,
            &mut br,
            json!({"id": 2, "cmd": "create-workspace", "name": "W2"}),
        )
        .await;
        ws2 = r2["data"]["workspace"].as_u64().unwrap();
        let (r3, _) = rpc(
            &mut w,
            &mut br,
            json!({"id": 3, "cmd": "create-workspace", "name": "W3"}),
        )
        .await;
        ws3 = r3["data"]["workspace"].as_u64().unwrap();

        // Move W3 before W1 -> [Home, W3, W1, W2]
        let (mv1, _) = rpc(
            &mut w,
            &mut br,
            json!({"id": 4, "cmd": "move-workspace", "workspace": ws3, "before": ws1}),
        )
        .await;
        assert_eq!(mv1["ok"], true);
        assert_eq!(mv1["data"]["changed"], true);

        // Attempt to move W2 to index 0 -> Home MUST remain anchored at index 0! -> [Home, W2, W3, W1]
        let (mv2, _) = rpc(
            &mut w,
            &mut br,
            json!({"id": 5, "cmd": "move-workspace", "workspace": ws2, "index": 0}),
        )
        .await;
        assert_eq!(mv2["ok"], true);
        assert_eq!(mv2["data"]["changed"], true);

        let (tr_ws, _) = rpc(&mut w, &mut br, json!({"id": 6, "cmd": "get-tree"})).await;
        let ws_ids: Vec<u64> = tr_ws["data"]["workspaces"]
            .as_array()
            .unwrap()
            .iter()
            .map(|x| x["id"].as_u64().unwrap())
            .collect();
        assert_eq!(ws_ids, vec![ws_home, ws2, ws3, ws1]);

        // Create 3 tabs in W1's pane, reorder T3 to index 0, then move T2 into split pane at index 0!
        let (rt1, _) = rpc(
            &mut w,
            &mut br,
            json!({"id": 7, "cmd": "new-tab", "workspace": ws1}),
        )
        .await;
        t1 = rt1["data"]["surface"].as_u64().unwrap();
        let (rt2, _) = rpc(
            &mut w,
            &mut br,
            json!({"id": 8, "cmd": "new-tab", "workspace": ws1}),
        )
        .await;
        t2 = rt2["data"]["surface"].as_u64().unwrap();
        let (rt3, _) = rpc(
            &mut w,
            &mut br,
            json!({"id": 9, "cmd": "new-tab", "workspace": ws1}),
        )
        .await;
        t3 = rt3["data"]["surface"].as_u64().unwrap();

        let (rev_before_tr, _) = rpc(&mut w, &mut br, json!({"id": 10, "cmd": "get-tree"})).await;
        let rev_before = rev_before_tr["data"]["workspace_revision"]
            .as_u64()
            .unwrap();

        let (mt1, _) = rpc(
            &mut w,
            &mut br,
            json!({"id": 11, "cmd": "move-tab", "surface": t3, "index": 0}),
        )
        .await;
        assert_eq!(mt1["ok"], true);
        assert_eq!(mt1["data"]["index"], 0);

        let (tr_after_reorder, _) =
            rpc(&mut w, &mut br, json!({"id": 12, "cmd": "get-tree"})).await;
        assert!(
            tr_after_reorder["data"]["workspace_revision"]
                .as_u64()
                .unwrap()
                > rev_before,
            "same-pane move-tab MUST bump workspace_revision"
        );

        let (sp, _) = rpc(
            &mut w,
            &mut br,
            json!({"id": 13, "cmd": "split", "workspace": ws1, "dir": "right"}),
        )
        .await;
        pane_b = sp["data"]["pane"].as_u64().unwrap();
        t4 = sp["data"]["surface"].as_u64().unwrap();

        let (mt2, _) = rpc(
            &mut w,
            &mut br,
            json!({"id": 14, "cmd": "move-tab", "surface": t2, "pane": pane_b, "index": 0}),
        )
        .await;
        assert_eq!(mt2["ok"], true);
        assert_eq!(mt2["data"]["index"], 0);

        let _ = sh_tx.send(true);
        let _ = task.await;
    }

    // Restart daemon from the same state_dir and verify ALL orderings survived WAL/snapshot!
    {
        let srv = DaemonServer::bind(DaemonConfig {
            socket_path: sock.clone(),
            state_dir: Some(state_dir.clone()),
            session_name: "ord-move".into(),
            ..Default::default()
        })
        .unwrap();
        let (sh_tx, sh_rx) = watch::channel(false);
        let task = tokio::spawn(async move { srv.run_until_shutdown(sh_rx).await });
        let (mut br, mut w) = connect_ready(&sock).await;

        let (tr, _) = rpc(&mut w, &mut br, json!({"id": 1, "cmd": "get-tree"})).await;
        let ws_ids: Vec<u64> = tr["data"]["workspaces"]
            .as_array()
            .unwrap()
            .iter()
            .map(|x| x["id"].as_u64().unwrap())
            .collect();
        assert_eq!(ws_ids, vec![ws_home, ws2, ws3, ws1]);

        let w1_panes = workspace_by_id(&tr, ws1)["screens"][0]["panes"]
            .as_array()
            .unwrap();
        assert_eq!(w1_panes.len(), 2);
        let p0_tabs: Vec<u64> = w1_panes[0]["tabs"]
            .as_array()
            .unwrap()
            .iter()
            .map(|t| t["surface"].as_u64().unwrap())
            .collect();
        let pb_tabs: Vec<u64> = w1_panes
            .iter()
            .find(|p| p["id"].as_u64() == Some(pane_b))
            .unwrap()["tabs"]
            .as_array()
            .unwrap()
            .iter()
            .map(|t| t["surface"].as_u64().unwrap())
            .collect();
        assert_eq!(p0_tabs, vec![t3, t1]);
        assert_eq!(pb_tabs, vec![t2, t4]);

        let _ = sh_tx.send(true);
        let _ = task.await;
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn dock_columns_order_left_scrolling_right_and_prune_on_close() {
    let dir = temp_dir("dock_order");
    let sock = dir.join("cmuxd.sock");
    let srv = DaemonServer::bind(DaemonConfig {
        socket_path: sock.clone(),
        state_dir: Some(dir.join("state")),
        session_name: "ord-dock".into(),
        ..Default::default()
    })
    .unwrap();
    let (sh_tx, sh_rx) = watch::channel(false);
    let task = tokio::spawn(async move { srv.run_until_shutdown(sh_rx).await });
    let (mut br, mut w) = connect_ready(&sock).await;

    let (ws, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 1, "cmd": "create-workspace", "name": "Docks"}),
    )
    .await;
    let ws_h = ws["data"]["workspace"].as_u64().unwrap();
    let (tree0, _) = rpc(&mut w, &mut br, json!({"id": 2, "cmd": "get-tree"})).await;
    let scr_h = workspace_by_id(&tree0, ws_h)["screens"][0]["id"]
        .as_u64()
        .unwrap();
    let p1 = workspace_by_id(&tree0, ws_h)["screens"][0]["panes"][0]["id"]
        .as_u64()
        .unwrap();
    let (sp2, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 3, "cmd": "split", "pane": p1, "dir": "right"}),
    )
    .await;
    let p2 = sp2["data"]["pane"].as_u64().unwrap();
    let (sp3, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 4, "cmd": "split", "pane": p2, "dir": "right"}),
    )
    .await;
    let p3 = sp3["data"]["pane"].as_u64().unwrap();

    // Intentionally dock RIGHT first, then LEFT -> output MUST still order [left(p1), scroll(p2), right(p3)]!
    let (dr, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 5, "cmd": "set-column-dock", "pane": p3, "dock": true, "edge": "right", "mode": "docked"}),
    )
    .await;
    assert_eq!(dr["ok"], true);
    let (dl, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 6, "cmd": "set-column-dock", "pane": p1, "dock": true, "edge": "left", "mode": "docked"}),
    )
    .await;
    assert_eq!(dl["ok"], true);

    let (tr, _) = rpc(&mut w, &mut br, json!({"id": 7, "cmd": "get-tree"})).await;
    let cols = workspace_by_id(&tr, ws_h)["screens"][0]["columns"]
        .as_array()
        .unwrap();
    let col_panes: Vec<u64> = cols
        .iter()
        .map(|c| c["layout"]["pane"].as_u64().unwrap())
        .collect();
    assert_eq!(col_panes, vec![p1, p2, p3]);
    assert_eq!(cols[0]["dock"]["edge"], "left");
    assert!(cols[1].get("dock").is_none());
    assert_eq!(cols[2]["dock"]["edge"], "right");

    // Verify screen.get matches the EXACT same [left, scrolling, right] order!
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
    let sg_panes: Vec<&str> = sg["result"]["layout"]["root"]["columns"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| c["root"]["pane_id"].as_str().unwrap())
        .collect();
    assert_eq!(
        sg_panes,
        vec![
            format!("pane_{p1}"),
            format!("pane_{p2}"),
            format!("pane_{p3}")
        ]
    );

    // Close p3 -> right dock is pruned cleanly!
    let (cp, _) = rpc(
        &mut w,
        &mut br,
        json!({"id": 8, "cmd": "close-pane", "pane": p3}),
    )
    .await;
    assert_eq!(cp["ok"], true);
    let (tr2, _) = rpc(&mut w, &mut br, json!({"id": 9, "cmd": "get-tree"})).await;
    let cols2: Vec<u64> = workspace_by_id(&tr2, ws_h)["screens"][0]["columns"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| c["layout"]["pane"].as_u64().unwrap())
        .collect();
    assert_eq!(cols2, vec![p1, p2]);

    let _ = sh_tx.send(true);
    let _ = task.await;
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn monotonic_tree_changed_causal_ordering_under_pipelined_burst_and_cross_client_watch() {
    let dir = temp_dir("monotonic_burst");
    let sock = dir.join("cmuxd.sock");
    let srv = DaemonServer::bind(DaemonConfig {
        socket_path: sock.clone(),
        state_dir: Some(dir.join("state")),
        session_name: "ord-burst".into(),
        ..Default::default()
    })
    .unwrap();
    let (sh_tx, sh_rx) = watch::channel(false);
    let task = tokio::spawn(async move { srv.run_until_shutdown(sh_rx).await });

    let (mut br_a, mut w_a) = connect_ready(&sock).await;
    let (mut br_b, mut w_b) = connect_ready(&sock).await;

    let (sub_a, _) = rpc(&mut w_a, &mut br_a, json!({"id": 1, "cmd": "subscribe"})).await;
    let (sub_b, _) = rpc(&mut w_b, &mut br_b, json!({"id": 1, "cmd": "subscribe"})).await;
    assert_eq!(sub_a["ok"], true);
    assert_eq!(sub_b["ok"], true);

    let (ws, _) = rpc(
        &mut w_a,
        &mut br_a,
        json!({"id": 2, "cmd": "create-workspace", "name": "Burst"}),
    )
    .await;
    let ws_h = ws["data"]["workspace"].as_u64().unwrap();

    // Send 30 pipelined rename-workspace commands back-to-back in a single write!
    let mut batch = String::new();
    for i in 1..=30u64 {
        let cmd = json!({
            "id": 100 + i,
            "cmd": "rename-workspace",
            "workspace": ws_h,
            "name": format!("Burst-{i}"),
        });
        batch.push_str(&serde_json::to_string(&cmd).unwrap());
        batch.push('\n');
    }
    w_a.write_all(batch.as_bytes()).await.unwrap();
    w_a.flush().await.unwrap();

    // On client A, every reply MUST be followed causally by tree-changed with strictly increasing rev!
    let mut seen_replies = 0usize;
    let mut last_rev_a = 0u64;
    let mut last_name_a = String::new();
    let mut pending_causal_tree = false;
    let mut line = String::new();
    while seen_replies < 30 || pending_causal_tree {
        line.clear();
        let n = tokio::time::timeout(Duration::from_secs(5), br_a.read_line(&mut line))
            .await
            .expect("burst read timeout")
            .unwrap();
        assert!(n > 0);
        let v: Value = serde_json::from_str(&line).unwrap();
        if v.get("event").and_then(Value::as_str) == Some("tree-changed") {
            let rev = v["tree"]["workspace_revision"].as_u64().unwrap();
            assert!(
                rev > last_rev_a,
                "non-monotonic tree-changed on client A: {rev} <= {last_rev_a}"
            );
            last_rev_a = rev;
            last_name_a = v["tree"]["workspaces"][0]["name"]
                .as_str()
                .unwrap()
                .to_string();
            pending_causal_tree = false;
        } else if v
            .get("id")
            .and_then(Value::as_u64)
            .is_some_and(|id| id >= 101)
        {
            assert!(
                !pending_causal_tree,
                "pipelined reply {v} arrived BEFORE prior command's causal tree-changed!"
            );
            assert_eq!(v["ok"], true);
            seen_replies += 1;
            pending_causal_tree = true;
        }
    }
    assert_eq!(last_name_a, "Burst-30");

    // Client B (watcher) MUST converge cleanly to rev == last_rev_a & name == "Burst-30"
    // with strictly increasing revisions (zero lag drops of final state!).
    let mut last_rev_b = 0u64;
    let mut last_name_b = String::new();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while last_rev_b < last_rev_a {
        line.clear();
        let rem = deadline.saturating_duration_since(tokio::time::Instant::now());
        let n = tokio::time::timeout(rem, br_b.read_line(&mut line))
            .await
            .expect("client B did not converge to latest tree_rev")
            .unwrap();
        assert!(n > 0);
        let v: Value = serde_json::from_str(&line).unwrap();
        if v.get("event").and_then(Value::as_str) == Some("tree-changed") {
            let rev = v["tree"]["workspace_revision"].as_u64().unwrap();
            assert!(
                rev > last_rev_b,
                "non-monotonic tree-changed on client B: {rev} <= {last_rev_b}"
            );
            last_rev_b = rev;
            last_name_b = v["tree"]["workspaces"][0]["name"]
                .as_str()
                .unwrap()
                .to_string();
        }
    }
    assert_eq!(last_rev_b, last_rev_a);
    assert_eq!(last_name_b, "Burst-30");

    let _ = sh_tx.send(true);
    let _ = task.await;
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn client_hello_typestate_rejects_unsolicited_proof_nonce_replay_and_rechallenge() {
    let dir = temp_dir("hello_typestate");
    let sock = dir.join("cmuxd.sock");
    let key_bytes = [0x42u8; 32];
    let key_hex = cmuxd_conversations::frontend_auth::hex_encode(&key_bytes);
    let install_key = FrontendKey::parse(&format!("cmuxik1 inst-ts {key_hex}")).unwrap();

    let srv = DaemonServer::bind(DaemonConfig {
        socket_path: sock.clone(),
        state_dir: Some(dir.join("state")),
        session_name: "ord-hello".into(),
        install_key: Some(install_key),
        ..Default::default()
    })
    .unwrap();
    let (sh_tx, sh_rx) = watch::channel(false);
    let task = tokio::spawn(async move { srv.run_until_shutdown(sh_rx).await });

    // 1. Unsolicited proof without prior challenge -> Rejected, cannot re-challenge!
    let (mut br1, mut w1) = connect_ready(&sock).await;
    let (unsol, _) = rpc(
        &mut w1,
        &mut br1,
        json!({"id": 1, "cmd": "client-hello", "install_id": "inst-ts", "proof": "00".repeat(32)}),
    )
    .await;
    assert_eq!(unsol["data"]["verified"], false);
    assert_eq!(unsol["data"]["user_origin_allowed"], false);

    let (rechal, _) = rpc(
        &mut w1,
        &mut br1,
        json!({"id": 2, "cmd": "client-hello", "install_id": "inst-ts"}),
    )
    .await;
    assert!(
        rechal["data"].get("nonce").is_none(),
        "rejected connection must NOT be allowed to re-challenge: {rechal}"
    );
    assert_eq!(rechal["data"]["user_origin_allowed"], false);

    // 2. Valid challenge + proof -> Verified, then replaying same proof MUST fail!
    let (mut br2, mut w2) = connect_ready(&sock).await;
    let (chal, _) = rpc(
        &mut w2,
        &mut br2,
        json!({"id": 1, "cmd": "client-hello", "install_id": "inst-ts"}),
    )
    .await;
    let nonce_hex = chal["data"]["nonce"].as_str().unwrap();
    let mut nonce = [0u8; 32];
    for (i, slot) in nonce.iter_mut().enumerate() {
        *slot = u8::from_str_radix(&nonce_hex[i * 2..i * 2 + 2], 16).unwrap();
    }
    let mut payload = b"cmux-frontend-hello-v1\0inst-ts\0".to_vec();
    payload.extend_from_slice(&nonce);
    let proof = cmuxd_conversations::frontend_auth::hex_encode(&cmuxd_conversations::hmac_sha256(
        &key_bytes, &payload,
    ));

    let (ok_proof, _) = rpc(
        &mut w2,
        &mut br2,
        json!({"id": 2, "cmd": "client-hello", "install_id": "inst-ts", "proof": proof}),
    )
    .await;
    assert_eq!(ok_proof["data"]["verified"], true);
    assert_eq!(ok_proof["data"]["user_origin_allowed"], true);

    let (replay, _) = rpc(
        &mut w2,
        &mut br2,
        json!({"id": 3, "cmd": "client-hello", "install_id": "inst-ts", "proof": proof}),
    )
    .await;
    assert_eq!(replay["data"]["verified"], false);
    assert_eq!(replay["data"]["user_origin_allowed"], false);

    let _ = sh_tx.send(true);
    let _ = task.await;
    let _ = std::fs::remove_dir_all(&dir);
}
