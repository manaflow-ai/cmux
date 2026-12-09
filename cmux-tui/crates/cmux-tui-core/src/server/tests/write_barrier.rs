//! Causal daemon -> client write barrier and incremental drag-to-split / drag-to-column deltas:
//!
//! 1. A mutating command's `ok: true` reply on a subscribed connection must NEVER overtake the
//!    `mux-events-out` events emitted by that command on the wire.
//! 2. `move-tab-to-split` and `move-tab-to-column` (both multi-tab and single-tab source panes)
//!    must emit incremental deltas (`pane-added`, `tab-changed(tx)`, optional `pane-closed`,
//!    `layout-changed`) strictly BEFORE the `ok: true` reply, with zero coarse `tree-changed`.

use super::*;

struct TestConn {
    mux: Arc<Mux>,
    client: u64,
    writer: MessageWriter,
    outbound: Arc<BoundedOutbound>,
    scheduler: Arc<ConnectionSurfaceScheduler>,
}

impl Drop for TestConn {
    fn drop(&mut self) {
        self.scheduler.close();
        self.writer.close();
        disconnect_client(&self.mux, self.client, false);
    }
}

fn connect_subscribed(mux: &Arc<Mux>) -> TestConn {
    let (writer, outbound) = captured_writer();
    let client = mux.control_clients().register(ClientTransport::Unix, writer.clone());
    let scheduler =
        Arc::new(ConnectionSurfaceScheduler::new(mux.surface_operation_admission.clone()));
    let conn = TestConn { mux: Arc::clone(mux), client, writer, outbound, scheduler };
    let info = send_and_collect_until_reply(
        mux,
        &conn,
        json!({
            "id": "info",
            "cmd": "set-client-info",
            "name": "cmux-next",
            "capabilities": [TREE_SELECTION_DELTAS_CAPABILITY],
        }),
        "info",
    );
    assert_eq!(info.1["ok"], true, "set-client-info failed: {}", info.1);
    let sub = send_and_collect_until_reply(
        mux,
        &conn,
        json!({"id": "sub", "cmd": "subscribe", "tree_events": "deltas"}),
        "sub",
    );
    assert_eq!(sub.1["ok"], true, "subscribe failed: {}", sub.1);
    let _ = drain_json(&conn.outbound);
    conn
}

/// Sends `request` on `conn` and collects every outbound JSON line in exact wire order
/// until the reply carrying `id == expected_id` is popped.
fn send_and_collect_until_reply(
    mux: &Arc<Mux>,
    conn: &TestConn,
    request: Value,
    expected_id: &str,
) -> (Vec<Value>, Value) {
    assert!(handle_connection_frame(
        mux,
        conn.client,
        ClientTransport::Unix,
        &request.to_string(),
        &conn.writer,
        &conn.scheduler,
    ));
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut before_reply = Vec::new();
    loop {
        if let Some(raw) = conn.outbound.try_pop() {
            let value: Value = serde_json::from_str(&raw).expect("outbound JSON");
            if value.get("id").and_then(Value::as_str) == Some(expected_id) {
                return (before_reply, value);
            }
            before_reply.push(value);
        } else {
            assert!(
                Instant::now() < deadline,
                "timed out waiting for reply {expected_id}; saw before: {before_reply:?}"
            );
            std::thread::sleep(Duration::from_millis(1));
        }
    }
}

fn drain_until_status(conn: &TestConn, marker: &str) -> Vec<Value> {
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut seen: Vec<Value> = Vec::new();
    while !seen.iter().any(|m| m["event"] == "status" && m["message"] == marker) {
        assert!(Instant::now() < deadline, "status marker {marker} never arrived: {seen:?}");
        if let Some(raw) = conn.outbound.try_pop() {
            seen.push(serde_json::from_str(&raw).expect("outbound JSON"));
        } else {
            std::thread::sleep(Duration::from_millis(1));
        }
    }
    seen
}

fn event_index(messages: &[Value], name: &str) -> Option<usize> {
    messages.iter().position(|m| m["event"] == name)
}

#[test]
fn move_tab_emits_tab_changed_before_ok_reply() {
    let mux = test_mux();
    let app = connect_subscribed(&mux);

    let s1 = mux.new_workspace(Some("barrier".into()), Some((80, 24))).unwrap().id;
    let p1 = mux.with_state(|s| s.pane_of(s1)).unwrap();
    let (_, tab2_reply) = send_and_collect_until_reply(
        &mux,
        &app,
        json!({"id": "tab2", "cmd": "new-tab", "pane": p1}),
        "tab2",
    );
    assert_eq!(tab2_reply["ok"], true, "{tab2_reply}");
    let s2 = tab2_reply["data"]["surface"].as_u64().unwrap();
    let (_, split_reply) = send_and_collect_until_reply(
        &mux,
        &app,
        json!({"id": "split", "cmd": "split", "pane": p1, "dir": "right"}),
        "split",
    );
    assert_eq!(split_reply["ok"], true, "{split_reply}");
    let s3 = split_reply["data"]["surface"].as_u64().unwrap();
    let p2 = mux.with_state(|s| s.pane_of(s3)).unwrap();

    // Flush setup events before asserting per-move ordering.
    mux.emit(MuxEvent::Status("setup-done".into()));
    let _ = drain_until_status(&app, "setup-done");

    for round in 0..10u64 {
        let target_pane = if round % 2 == 0 { p2 } else { p1 };
        let tx = format!("tx-move-{round}");
        let id = format!("move-{round}");
        let (before, reply) = send_and_collect_until_reply(
            &mux,
            &app,
            json!({
                "id": id,
                "cmd": "move-tab",
                "surface": s2,
                "pane": target_pane,
                "index": 0,
                "transaction": tx,
            }),
            &id,
        );
        assert_eq!(reply["ok"], true, "round {round}: {reply}");
        let saw_echo = before.iter().any(|m| {
            m["event"] == "tab-changed"
                && m["surface"].as_u64() == Some(s2)
                && m["pane"].as_u64() == Some(target_pane)
                && m["transaction"].as_str() == Some(tx.as_str())
        });
        assert!(
            saw_echo,
            "round {round}: move-tab ok reply overtook its tab-changed(tx={tx}) event; before reply: {before:?}"
        );
    }
}

#[test]
fn move_tab_to_split_emits_incremental_deltas_before_ok_reply_without_tree_changed() {
    let mux = test_mux();
    let app = connect_subscribed(&mux);

    let s1 = mux.new_workspace(Some("split-drag".into()), Some((80, 24))).unwrap().id;
    let p1 = mux.with_state(|s| s.pane_of(s1)).unwrap();
    let (_, tab2_reply) = send_and_collect_until_reply(
        &mux,
        &app,
        json!({"id": "tab2", "cmd": "new-tab", "pane": p1}),
        "tab2",
    );
    assert_eq!(tab2_reply["ok"], true, "{tab2_reply}");
    let s2 = tab2_reply["data"]["surface"].as_u64().unwrap();
    mux.emit(MuxEvent::Status("split-setup".into()));
    let _ = drain_until_status(&app, "split-setup");

    // Case A: multi-tab source pane -> drag s2 to split right of p1 (p1 stays alive).
    let tx_multi = "tx-split-multi";
    let (before_multi, reply_multi) = send_and_collect_until_reply(
        &mux,
        &app,
        json!({
            "id": "drag-split-multi",
            "cmd": "move-tab-to-split",
            "surface": s2,
            "pane": p1,
            "edge": "right",
            "transaction": tx_multi,
        }),
        "drag-split-multi",
    );
    assert_eq!(reply_multi["ok"], true, "{reply_multi}");
    let new_pane_a = reply_multi["data"]["pane"].as_u64().unwrap();

    mux.emit(MuxEvent::Status("after-multi".into()));
    let after_multi = drain_until_status(&app, "after-multi");
    assert!(
        !before_multi.iter().chain(after_multi.iter()).any(|m| m["event"] == "tree-changed"),
        "multi-tab move-tab-to-split must not emit coarse tree-changed; before={before_multi:?}, after={after_multi:?}"
    );
    let idx_added = event_index(&before_multi, "pane-added")
        .unwrap_or_else(|| panic!("missing pane-added before reply: {before_multi:?}"));
    let idx_tab = before_multi
        .iter()
        .position(|m| {
            m["event"] == "tab-changed"
                && m["surface"].as_u64() == Some(s2)
                && m["pane"].as_u64() == Some(new_pane_a)
                && m["transaction"].as_str() == Some(tx_multi)
        })
        .unwrap_or_else(|| panic!("missing tab-changed(tx) before reply: {before_multi:?}"));
    let idx_layout = event_index(&before_multi, "layout-changed")
        .unwrap_or_else(|| panic!("missing layout-changed before reply: {before_multi:?}"));
    assert!(
        idx_added < idx_layout && idx_layout < idx_tab,
        "expected pane-added ({idx_added}) < layout-changed ({idx_layout}) < tab-changed ({idx_tab}): {before_multi:?}"
    );

    // Case B: single-tab source pane (new_pane_a has only s2) -> drag s2 to split down on p1,
    // emptying and closing new_pane_a.
    let tx_empty = "tx-split-empty";
    let (before_empty, reply_empty) = send_and_collect_until_reply(
        &mux,
        &app,
        json!({
            "id": "drag-split-empty",
            "cmd": "move-tab-to-split",
            "surface": s2,
            "pane": p1,
            "edge": "down",
            "transaction": tx_empty,
        }),
        "drag-split-empty",
    );
    assert_eq!(reply_empty["ok"], true, "{reply_empty}");
    let new_pane_b = reply_empty["data"]["pane"].as_u64().unwrap();

    mux.emit(MuxEvent::Status("after-empty".into()));
    let after_empty = drain_until_status(&app, "after-empty");
    assert!(
        !before_empty.iter().chain(after_empty.iter()).any(|m| m["event"] == "tree-changed"),
        "single-tab move-tab-to-split must not emit coarse tree-changed; before={before_empty:?}, after={after_empty:?}"
    );
    let idx_added_b = event_index(&before_empty, "pane-added")
        .unwrap_or_else(|| panic!("missing pane-added before reply: {before_empty:?}"));
    let idx_tab_b = before_empty
        .iter()
        .position(|m| {
            m["event"] == "tab-changed"
                && m["surface"].as_u64() == Some(s2)
                && m["pane"].as_u64() == Some(new_pane_b)
                && m["transaction"].as_str() == Some(tx_empty)
        })
        .unwrap_or_else(|| panic!("missing tab-changed(tx) before reply: {before_empty:?}"));
    let idx_closed_b = before_empty
        .iter()
        .position(|m| m["event"] == "pane-closed" && m["pane"].as_u64() == Some(new_pane_a))
        .unwrap_or_else(|| {
            panic!(
                "missing pane-closed for emptied pane {new_pane_a} before reply: {before_empty:?}"
            )
        });
    let idx_layout_b = event_index(&before_empty, "layout-changed")
        .unwrap_or_else(|| panic!("missing layout-changed before reply: {before_empty:?}"));
    assert!(
        idx_added_b < idx_closed_b && idx_closed_b < idx_layout_b && idx_layout_b < idx_tab_b,
        "expected pane-added ({idx_added_b}) < pane-closed ({idx_closed_b}) < layout-changed ({idx_layout_b}) < tab-changed ({idx_tab_b}): {before_empty:?}"
    );
}

#[test]
fn move_tab_to_split_with_client_pane_id_emits_keyed_pane_added_before_ok_reply() {
    let mux = test_mux();
    let app = connect_subscribed(&mux);

    let s1 = mux.new_workspace(Some("split-keyed".into()), Some((80, 24))).unwrap().id;
    let p1 = mux.with_state(|s| s.pane_of(s1)).unwrap();
    let (_, tab2_reply) = send_and_collect_until_reply(
        &mux,
        &app,
        json!({"id": "tab2", "cmd": "new-tab", "pane": p1}),
        "tab2",
    );
    assert_eq!(tab2_reply["ok"], true, "{tab2_reply}");
    let s2 = tab2_reply["data"]["surface"].as_u64().unwrap();
    mux.emit(MuxEvent::Status("keyed-setup".into()));
    let _ = drain_until_status(&app, "keyed-setup");

    let minted = "pane_0123456789abcdef0123456789abcdef";
    let tx = "tx-split-keyed";
    let (before, reply) = send_and_collect_until_reply(
        &mux,
        &app,
        json!({
            "id": "drag-split-keyed",
            "cmd": "move-tab-to-split",
            "surface": s2,
            "pane": p1,
            "edge": "right",
            "pane_id": minted,
            "transaction": tx,
        }),
        "drag-split-keyed",
    );
    assert_eq!(reply["ok"], true, "{reply}");
    let new_pane = reply["data"]["pane"].as_u64().unwrap();

    mux.emit(MuxEvent::Status("after-keyed".into()));
    let after = drain_until_status(&app, "after-keyed");
    assert!(
        !before.iter().chain(after.iter()).any(|m| m["event"] == "tree-changed"),
        "keyed move-tab-to-split must not emit coarse tree-changed; before={before:?}, after={after:?}"
    );
    let added = before
        .iter()
        .find(|m| m["event"] == "pane-added" && m["pane"].as_u64() == Some(new_pane))
        .unwrap_or_else(|| panic!("missing pane-added before reply: {before:?}"));
    assert_eq!(
        added["entity"]["resource_id"].as_str(),
        Some(minted),
        "pane-added must carry the caller-minted pane_id: {added}"
    );
    let idx_added = event_index(&before, "pane-added").unwrap();
    let idx_layout = event_index(&before, "layout-changed")
        .unwrap_or_else(|| panic!("missing layout-changed before reply: {before:?}"));
    let idx_tab = before
        .iter()
        .position(|m| {
            m["event"] == "tab-changed"
                && m["surface"].as_u64() == Some(s2)
                && m["pane"].as_u64() == Some(new_pane)
                && m["transaction"].as_str() == Some(tx)
        })
        .unwrap_or_else(|| panic!("missing tab-changed(tx) before reply: {before:?}"));
    assert!(
        idx_added < idx_layout && idx_layout < idx_tab,
        "expected pane-added ({idx_added}) < layout-changed ({idx_layout}) < tab-changed ({idx_tab}): {before:?}"
    );
}

#[test]
fn move_tab_to_column_emits_incremental_deltas_before_ok_reply_without_tree_changed() {
    let mux = test_mux();
    let app = connect_subscribed(&mux);

    let s1 = mux.new_workspace(Some("col-drag".into()), Some((80, 24))).unwrap().id;
    let p1 = mux.with_state(|s| s.pane_of(s1)).unwrap();
    let (_, tab2_reply) = send_and_collect_until_reply(
        &mux,
        &app,
        json!({"id": "tab2", "cmd": "new-tab", "pane": p1}),
        "tab2",
    );
    assert_eq!(tab2_reply["ok"], true, "{tab2_reply}");
    let s2 = tab2_reply["data"]["surface"].as_u64().unwrap();
    mux.emit(MuxEvent::Status("col-setup".into()));
    let _ = drain_until_status(&app, "col-setup");

    let tx_col = "tx-col-1";
    let (before_col, reply_col) = send_and_collect_until_reply(
        &mux,
        &app,
        json!({
            "id": "drag-col",
            "cmd": "move-tab-to-column",
            "surface": s2,
            "pane": p1,
            "width": 0.4,
            "transaction": tx_col,
        }),
        "drag-col",
    );
    assert_eq!(reply_col["ok"], true, "{reply_col}");
    let new_pane = reply_col["data"]["pane"].as_u64().unwrap();

    mux.emit(MuxEvent::Status("after-col".into()));
    let after_col = drain_until_status(&app, "after-col");
    assert!(
        !before_col.iter().chain(after_col.iter()).any(|m| m["event"] == "tree-changed"),
        "move-tab-to-column must not emit coarse tree-changed; before={before_col:?}, after={after_col:?}"
    );
    let idx_added = event_index(&before_col, "pane-added")
        .unwrap_or_else(|| panic!("missing pane-added before reply: {before_col:?}"));
    let idx_tab = before_col
        .iter()
        .position(|m| {
            m["event"] == "tab-changed"
                && m["surface"].as_u64() == Some(s2)
                && m["pane"].as_u64() == Some(new_pane)
                && m["transaction"].as_str() == Some(tx_col)
        })
        .unwrap_or_else(|| panic!("missing tab-changed(tx) before reply: {before_col:?}"));
    let idx_layout = event_index(&before_col, "layout-changed")
        .unwrap_or_else(|| panic!("missing layout-changed before reply: {before_col:?}"));
    assert!(
        idx_added < idx_layout && idx_layout < idx_tab,
        "expected pane-added ({idx_added}) < layout-changed ({idx_layout}) < tab-changed ({idx_tab}): {before_col:?}"
    );
}

#[test]
fn lone_pinned_dock_column_emits_pane_closed_not_screen_closed() {
    let mux = test_mux();
    let app = connect_subscribed(&mux);

    // Single-pane, single-tab screen moving its only tab into a lone pinned dock column
    // (`pinned-dock-alone-v1`): the source pane is removed while the screen stays alive
    // holding the new pinned dock pane. Must emit `pane-closed`, NEVER `screen-closed`.
    let s1 = mux.new_workspace(Some("lone-dock".into()), Some((80, 24))).unwrap().id;
    let p1 = mux.with_state(|s| s.pane_of(s1)).unwrap();
    mux.emit(MuxEvent::Status("lone-dock-setup".into()));
    let _ = drain_until_status(&app, "lone-dock-setup");

    let tx = "tx-lone-pinned-dock";
    let (before_reply, reply) = send_and_collect_until_reply(
        &mux,
        &app,
        json!({
            "id": "drag-lone-dock",
            "cmd": "move-tab-to-column",
            "surface": s1,
            "pane": p1,
            "dock": {"edge": "left", "mode": "docked", "pinned": true},
            "transaction": tx,
        }),
        "drag-lone-dock",
    );
    assert_eq!(reply["ok"], true, "{reply}");
    let new_pane = reply["data"]["pane"].as_u64().unwrap();

    mux.emit(MuxEvent::Status("after-lone-dock".into()));
    let after_reply = drain_until_status(&app, "after-lone-dock");
    let all: Vec<&Value> = before_reply.iter().chain(after_reply.iter()).collect();
    assert!(
        !all.iter().any(|m| m["event"] == "tree-changed"),
        "lone pinned dock move must not emit coarse tree-changed: {all:?}"
    );
    assert!(
        !all.iter().any(|m| m["event"] == "screen-closed"),
        "lone pinned dock move must NOT emit screen-closed for the surviving target screen: {all:?}"
    );
    let idx_added = before_reply
        .iter()
        .position(|m| m["event"] == "pane-added" && m["pane"].as_u64() == Some(new_pane))
        .unwrap_or_else(|| panic!("missing pane-added before reply: {before_reply:?}"));
    let idx_closed = before_reply
        .iter()
        .position(|m| m["event"] == "pane-closed" && m["pane"].as_u64() == Some(p1))
        .unwrap_or_else(|| panic!("missing pane-closed for {p1} before reply: {before_reply:?}"));
    let idx_layout = event_index(&before_reply, "layout-changed")
        .unwrap_or_else(|| panic!("missing layout-changed before reply: {before_reply:?}"));
    let idx_tab = before_reply
        .iter()
        .position(|m| {
            m["event"] == "tab-changed"
                && m["surface"].as_u64() == Some(s1)
                && m["pane"].as_u64() == Some(new_pane)
                && m["transaction"].as_str() == Some(tx)
        })
        .unwrap_or_else(|| panic!("missing tab-changed(tx) before reply: {before_reply:?}"));
    assert!(
        idx_added < idx_closed && idx_closed < idx_layout && idx_layout < idx_tab,
        "expected pane-added ({idx_added}) < pane-closed ({idx_closed}) < layout-changed ({idx_layout}) < tab-changed ({idx_tab}): {before_reply:?}"
    );
}

#[test]
fn overflowed_subscribe_stream_on_same_connection_never_blocks_control_reply() {
    let mux = test_mux();
    let app = connect_subscribed(&mux);

    // Flood the SAME connection's subscribe stream past MAX_PENDING_EVENTS (4096) without draining
    // `app.outbound`, overflowing the subscribe mailbox so `mux-events-out` sends `overflow`
    // and exits while the connection itself stays open.
    for i in 0..10_000 {
        mux.emit(MuxEvent::Status(format!("flood-{i}")));
    }
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut saw_overflow = false;
    while Instant::now() < deadline && !saw_overflow {
        let mut drained_any = false;
        while let Some(raw) = app.outbound.try_pop() {
            drained_any = true;
            if let Ok(msg) = serde_json::from_str::<Value>(&raw)
                && msg["event"] == "overflow"
            {
                saw_overflow = true;
                break;
            }
        }
        if !drained_any {
            std::thread::sleep(Duration::from_millis(2));
        }
    }
    assert!(saw_overflow, "expected overflow notice after flooding undrained subscribe stream");
    // Drain any remaining queued messages from the flood.
    while app.outbound.try_pop().is_some() {}

    // Now send a mutating command on the SAME connection: it must answer promptly (< 100ms),
    // proving BarrierGuard cleared/closed the dead barrier instead of blocking until timeout.
    let started = Instant::now();
    let (_, reply) = send_and_collect_until_reply(
        &mux,
        &app,
        json!({"id": "same-conn-after-overflow", "cmd": "create-workspace", "name": "no-block"}),
        "same-conn-after-overflow",
    );
    let elapsed = started.elapsed();
    assert_eq!(reply["ok"], true, "{reply}");
    assert!(
        elapsed < Duration::from_millis(150),
        "control reply after subscribe stream exit should not stall on barrier timeout (took {elapsed:?})"
    );
}

#[cfg(unix)]
#[test]
fn unix_socket_concurrent_move_tab_burst_preserves_causal_order() {
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::UnixStream;
    use std::sync::atomic::{AtomicBool, Ordering};

    let mux = test_mux();
    let s1 = mux.new_workspace(Some("sock-drag".into()), Some((80, 24))).unwrap().id;
    let p1 = mux.with_state(|s| s.pane_of(s1)).unwrap();

    let (daemon_side, mut client_write) = UnixStream::pair().unwrap();
    client_write.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    let client_read = client_write.try_clone().unwrap();
    let mut reader = BufReader::new(client_read);

    let server_mux = Arc::clone(&mux);
    let server_thread = std::thread::spawn(move || {
        handle_connection(server_mux, Box::new(daemon_side));
    });

    let mut send_line = |value: Value| {
        let mut line = serde_json::to_string(&value).unwrap();
        line.push('\n');
        client_write.write_all(line.as_bytes()).unwrap();
        client_write.flush().unwrap();
    };
    let read_until_id = |reader: &mut BufReader<UnixStream>, id: &str| -> (Vec<Value>, Value) {
        let mut before = Vec::new();
        let mut buf = String::new();
        loop {
            buf.clear();
            let n = reader.read_line(&mut buf).expect("socket read");
            assert!(n > 0, "socket closed while waiting for {id}; saw={before:?}");
            let msg: Value = serde_json::from_str(buf.trim()).expect("valid json line");
            if msg.get("id").and_then(Value::as_str) == Some(id) {
                return (before, msg);
            }
            before.push(msg);
        }
    };

    send_line(json!({
        "id": "info-1",
        "cmd": "set-client-info",
        "name": "cmux-next",
        "capabilities": [TREE_SELECTION_DELTAS_CAPABILITY, "tab-drag-v1"],
    }));
    let (_, info_reply) = read_until_id(&mut reader, "info-1");
    assert_eq!(info_reply["ok"], true, "{info_reply}");

    send_line(json!({"id": "sub-1", "cmd": "subscribe", "tree_events": "deltas"}));
    let (_, sub_reply) = read_until_id(&mut reader, "sub-1");
    assert_eq!(sub_reply["ok"], true, "{sub_reply}");

    send_line(json!({"id": "t2", "cmd": "new-tab", "pane": p1}));
    let (_, t2_reply) = read_until_id(&mut reader, "t2");
    assert_eq!(t2_reply["ok"], true, "{t2_reply}");
    let s2 = t2_reply["data"]["surface"].as_u64().unwrap();

    send_line(json!({"id": "sp", "cmd": "split", "pane": p1, "dir": "right"}));
    let (_, sp_reply) = read_until_id(&mut reader, "sp");
    assert_eq!(sp_reply["ok"], true, "{sp_reply}");
    let s_split = sp_reply["data"]["surface"].as_u64().unwrap();
    let p2 = mux.with_state(|s| s.pane_of(s_split)).unwrap();

    // Background noise thread emitting coalesced bell + status events concurrently with socket I/O.
    let stop = Arc::new(AtomicBool::new(false));
    let noise_stop = Arc::clone(&stop);
    let noise_mux = Arc::clone(&mux);
    let noise_thread = std::thread::spawn(move || {
        let mut n = 0u64;
        while !noise_stop.load(Ordering::Relaxed) {
            noise_mux.emit(MuxEvent::Bell(s1));
            noise_mux.emit(MuxEvent::Status(format!("noise-{n}")));
            n = n.wrapping_add(1);
            std::thread::sleep(Duration::from_micros(200));
        }
    });

    for round in 0..16 {
        let target = if round % 2 == 0 { p2 } else { p1 };
        let req_id = format!("sock-mv-{round}");
        let tx = format!("sock-tx-{round}");
        send_line(json!({
            "id": req_id,
            "cmd": "move-tab",
            "surface": s2,
            "pane": target,
            "index": 0,
            "transaction": tx,
        }));
        let (before, reply) = read_until_id(&mut reader, &req_id);
        assert_eq!(reply["ok"], true, "round {round}: {reply}");
        let saw_tab_changed = before.iter().any(|m| {
            m["event"] == "tab-changed"
                && m["surface"].as_u64() == Some(s2)
                && m["pane"].as_u64() == Some(target)
                && m["transaction"].as_str() == Some(tx.as_str())
        });
        assert!(
            saw_tab_changed,
            "round {round}: real UnixSocket ok reply overtook tab-changed({tx}); before={before:?}"
        );
    }

    stop.store(true, Ordering::Relaxed);
    noise_thread.join().unwrap();
    drop(client_write);
    drop(reader);
    server_thread.join().unwrap();
}

#[test]
fn ordered_reply_sink_preserves_causal_barrier_for_split_and_new_tab() {
    let mux = test_mux();
    let app = connect_subscribed(&mux);

    let s1 = mux.new_workspace(Some("ordered-sink".into()), Some((80, 24))).unwrap().id;
    let p1 = mux.with_state(|s| s.pane_of(s1)).unwrap();
    mux.emit(MuxEvent::Status("ordered-setup".into()));
    let _ = drain_until_status(&app, "ordered-setup");

    // Off-dispatcher `new-tab` and `split` run through `OrderedReplySink`. Under a regular-queue
    // backlog (undrained `app.outbound`), `OrderedReplySink::send_control_after` MUST preserve
    // `after_regular` so `tab-added` / `pane-added` pop strictly ahead of the `ok: true` reply.
    for round in 0..4u64 {
        let tab_id = format!("ordered-tab-{round}");
        let (before_tab, tab_reply) = send_and_collect_until_reply(
            &mux,
            &app,
            json!({"id": tab_id, "cmd": "new-tab", "pane": p1}),
            &tab_id,
        );
        assert_eq!(tab_reply["ok"], true, "{tab_reply}");
        let surface = tab_reply["data"]["surface"].as_u64().unwrap();
        assert!(
            before_tab.iter().any(|m| m["event"] == "tab-added" && m["surface"].as_u64() == Some(surface)),
            "round {round}: OrderedReplySink let new-tab reply overtake tab-added({surface}); before={before_tab:?}"
        );

        let split_id = format!("ordered-split-{round}");
        let (before_split, split_reply) = send_and_collect_until_reply(
            &mux,
            &app,
            json!({"id": split_id, "cmd": "split", "pane": p1, "dir": "right"}),
            &split_id,
        );
        assert_eq!(split_reply["ok"], true, "{split_reply}");
        let split_surface = split_reply["data"]["surface"].as_u64().unwrap();
        let split_pane = mux.with_state(|s| s.pane_of(split_surface)).unwrap();
        assert!(
            before_split.iter().any(|m| m["event"] == "pane-added" && m["pane"].as_u64() == Some(split_pane)),
            "round {round}: OrderedReplySink let split reply overtake pane-added({split_pane}); before={before_split:?}"
        );
    }
}

#[test]
fn emptying_source_pane_before_target_shifts_pane_added_index_to_match_projected() {
    let mux = test_mux();
    let app = connect_subscribed(&mux);

    let s1 = mux.new_workspace(Some("pane-order".into()), Some((80, 24))).unwrap().id;
    let p1 = mux.with_state(|s| s.pane_of(s1)).unwrap();
    let (_, split_reply) = send_and_collect_until_reply(
        &mux,
        &app,
        json!({"id": "sp", "cmd": "split", "pane": p1, "dir": "right"}),
        "sp",
    );
    assert_eq!(split_reply["ok"], true, "{split_reply}");
    let s2 = split_reply["data"]["surface"].as_u64().unwrap();
    let p2 = mux.with_state(|s| s.pane_of(s2)).unwrap();
    mux.emit(MuxEvent::Status("order-setup".into()));
    let _ = drain_until_status(&app, "order-setup");

    let screen_panes = |mux: &Arc<Mux>, surface: SurfaceId| -> Vec<u64> {
        mux.with_state(|s| {
            let p = s.pane_of(surface).unwrap();
            let (wi, si) = s.screen_of(p).unwrap();
            s.workspaces[wi].screens[si].root.pane_ids_vec()
        })
    };
    let apply_pane_deltas = |initial: Vec<u64>, events: &[Value]| -> Vec<u64> {
        let mut panes = initial;
        for msg in events {
            match msg["event"].as_str() {
                Some("pane-added") => {
                    let id = msg["pane"].as_u64().unwrap();
                    let idx = msg["index"].as_u64().unwrap() as usize;
                    let clamped = idx.min(panes.len());
                    panes.insert(clamped, id);
                }
                Some("pane-closed") => {
                    let id = msg["pane"].as_u64().unwrap();
                    panes.retain(|&p| p != id);
                }
                _ => {}
            }
        }
        panes
    };

    // Case 1: source pane `p1` (index 0) empties and splits RIGHT of `p2` -> projected `[p2, p_new]`.
    // Because `pane-added` is applied BEFORE `pane-closed(p1)`, `pane-added.index` must be 2 (not 1).
    let before_panes_1 = screen_panes(&mux, s1);
    assert_eq!(before_panes_1, vec![p1, p2]);
    let (events_1, reply_1) = send_and_collect_until_reply(
        &mux,
        &app,
        json!({"id": "mv-right", "cmd": "move-tab-to-split", "surface": s1, "pane": p2, "edge": "right"}),
        "mv-right",
    );
    assert_eq!(reply_1["ok"], true, "{reply_1}");
    let p_new_1 = reply_1["data"]["pane"].as_u64().unwrap();
    let expected_1 = screen_panes(&mux, s1);
    assert_eq!(expected_1, vec![p2, p_new_1]);
    assert_eq!(
        apply_pane_deltas(before_panes_1, &events_1),
        expected_1,
        "applying pane-added then pane-closed must match projected pane order when source closes at earlier index: {events_1:?}"
    );

    // Case 2: source pane `p_new_1` (index 1) empties and splits LEFT of `p2` -> projected `[p_new_2, p2]`.
    let before_panes_2 = screen_panes(&mux, s1);
    assert_eq!(before_panes_2, vec![p2, p_new_1]);
    let (events_2, reply_2) = send_and_collect_until_reply(
        &mux,
        &app,
        json!({"id": "mv-left", "cmd": "move-tab-to-split", "surface": s1, "pane": p2, "edge": "left"}),
        "mv-left",
    );
    assert_eq!(reply_2["ok"], true, "{reply_2}");
    let p_new_2 = reply_2["data"]["pane"].as_u64().unwrap();
    let expected_2 = screen_panes(&mux, s1);
    assert_eq!(expected_2, vec![p_new_2, p2]);
    assert_eq!(
        apply_pane_deltas(before_panes_2, &events_2),
        expected_2,
        "applying pane-added then pane-closed must match projected pane order when source closes at later index: {events_2:?}"
    );
}
