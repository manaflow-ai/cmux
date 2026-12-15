use super::*;

fn hub_event(
    id: &str,
    seq: u64,
    dir: &str,
    kind: &str,
    msg: Value,
    peer: Option<&str>,
) -> HubEvent {
    HubEvent {
        session_id: id.to_owned(),
        record: Arc::new(EventRecord {
            seq,
            at: 1,
            dir: dir.to_owned(),
            kind: kind.to_owned(),
            msg,
            host_seq: None,
        }),
        remote: peer.map(|name| RemoteRef {
            peer: name.to_owned(),
            summary: PeerRow::new(&json!({"sessionId": id})),
        }),
        update_line: Default::default(),
        event_params: Default::default(),
        row: Default::default(),
        list_seq: 0,
        peer_batch: false,
    }
}

fn insert_session(hub: &Hub, id: &str, moved_to: Option<Value>) {
    let status = if moved_to.is_some() { "closed" } else { "idle" };
    let mut meta = json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": "chat", "harness": "fake",
        "cwd": "/work", "status": status, "createdAt": 1, "updatedAt": 1
    });
    if let Some(to) = moved_to {
        meta["movedTo"] = to;
    }
    hub.insert_test_session(serde_json::from_value(meta).unwrap());
}

#[tokio::test]
async fn local_to_peer_and_back_preserves_cursor_and_dedupes() {
    let dir = cmux_unix_socket::short_test_dir("acpmux-follow-rt");
    let hub = Hub::started_lazily_for_test(dir.path(), 2).await;
    let m0 = hub.peer_by_name("m0").unwrap();
    hub.seed_peer_back(&m0, vec![]);

    let id = "chat-rt";
    insert_session(&hub, id, Some(json!({"host": "m0", "sessionId": id})));
    let follows = Follows::default();

    // Local move begins: transfer_out (seq 6) is held; commit (seq 7) transitions to Follow(m0, 5).
    assert!(matches!(
        follows.step_with(&hub, true, &hub_event(id, 6, "mux", "transfer_out", json!({}), None)),
        Step::Drop
    ));
    match follows.step_with(&hub, true, &hub_event(id, 7, "mux", "transferred", json!({}), None)) {
        Step::Follow(peer, after) => {
            assert!(Arc::ptr_eq(&peer, &m0));
            assert_eq!(after, 5);
        }
        _ => panic!("expected Follow(m0, 5)"),
    }
    assert!(follows.following(id));

    // Peer emits live seq 6 and 7; duplicate seq 6 is dropped.
    assert!(matches!(
        follows.step_with(&hub, false, &hub_event(id, 6, "out", "text", json!({}), Some("m0"))),
        Step::Deliver
    ));
    assert!(matches!(
        follows.step_with(&hub, false, &hub_event(id, 6, "out", "text", json!({}), Some("m0"))),
        Step::Drop
    ));
    assert!(matches!(
        follows.step_with(&hub, false, &hub_event(id, 7, "out", "text", json!({}), Some("m0"))),
        Step::Deliver
    ));

    // Move back to local: peer emits transfer_out (seq 8), then local session replaces tombstone.
    assert!(matches!(
        follows.step_with(
            &hub,
            false,
            &hub_event(id, 8, "mux", "transfer_out", json!({}), Some("m0"))
        ),
        Step::Drop
    ));
    insert_session(&hub, id, None);
    // Local transferred_in arrives -> Step::Local(true), and to_local hands back cursor 7 for catch_up.
    assert!(matches!(
        follows.step_with(&hub, false, &hub_event(id, 8, "mux", "transferred_in", json!({}), None)),
        Step::Local(true)
    ));
    assert_eq!(follows.to_local(id), Some(7));
    assert!(!follows.following(id));
    assert!(follows.take_catch_up(id));

    hub.begin_shutdown();
}

#[tokio::test]
async fn forwarded_seeds_cursor_so_move_back_without_live_events_catches_up() {
    let dir = cmux_unix_socket::short_test_dir("acpmux-follow-seed");
    let hub = Hub::started_lazily_for_test(dir.path(), 1).await;
    let id = "chat-seed";
    insert_session(&hub, id, None);

    let follows = Follows::default();
    follows.forwarded(id, 12);
    assert!(follows.following(id));
    // Even with zero remote live events received after attach, returning local hands back seq 12.
    assert!(matches!(
        follows.step_with(
            &hub,
            false,
            &hub_event(id, 13, "mux", "transferred_in", json!({}), None)
        ),
        Step::Local(true)
    ));
    assert_eq!(follows.to_local(id), Some(12));
    assert!(follows.take_catch_up(id));

    hub.begin_shutdown();
}

#[tokio::test]
async fn peer_to_peer_hop_follows_next_ready_peer_instead_of_dropping_stream() {
    let dir = cmux_unix_socket::short_test_dir("acpmux-follow-hop2");
    let hub = Hub::started_lazily_for_test(dir.path(), 2).await;
    let m0 = hub.peer_by_name("m0").unwrap();
    let m1 = hub.peer_by_name("m1").unwrap();
    hub.seed_peer_back(&m0, vec![]);
    hub.seed_peer_back(&m1, vec![]);

    let id = "chat-hop2";
    insert_session(&hub, id, Some(json!({"host": "m0", "sessionId": id})));
    let follows = Follows::default();
    follows.forwarded(id, 10);

    // Peer m0 starts moving chat-hop2 to peer m1.
    assert!(matches!(
        follows.step_with(
            &hub,
            false,
            &hub_event(id, 11, "mux", "transfer_out", json!({}), Some("m0"))
        ),
        Step::Drop
    ));
    let moved_msg = json!({"transferId": "t2", "to": {"host": "m1", "sessionId": id}});
    match follows.step_with(
        &hub,
        false,
        &hub_event(id, 12, "mux", "transferred", moved_msg, Some("m0")),
    ) {
        Step::Follow(peer, after) => {
            assert!(Arc::ptr_eq(&peer, &m1), "hop 2 should stitch directly to m1");
            assert_eq!(after, 10);
        }
        _ => panic!("expected Follow(m1, 10) on peer-to-peer hop"),
    }
    assert!(follows.following(id));
    // Live events from m1 past seq 10 deliver cleanly.
    assert!(matches!(
        follows.step_with(&hub, false, &hub_event(id, 11, "out", "text", json!({}), Some("m1"))),
        Step::Deliver
    ));

    hub.begin_shutdown();
}
