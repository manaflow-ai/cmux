use super::*;

fn test_hub() -> (Arc<Hub>, cmux_unix_socket::TestDir) {
    let dir = cmux_unix_socket::short_test_dir("acpmux-mr");
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    let store = crate::store::open(&cfg.store, dir.path()).unwrap();
    (Hub::new(cfg, store), dir)
}

fn row(id: &str, name: &str, tags: Value) -> Value {
    json!({"id": id, "sessionId": id, "name": name, "status": "ready", "createdAt": 1, "tags": tags})
}

#[test]
fn the_relay_goes_first_only_after_the_link_failed_most_of_the_hour() {
    let mut book = PathBook::default();
    let t = 10 * WINDOW_MS;
    assert!(!book.prefer_relay("m", t), "nothing known: the link, as before");
    book.record("m", MsgPath::Link, false, t);
    book.record("m", MsgPath::Link, false, t);
    assert!(!book.prefer_relay("m", t), "two failures are not enough to decide");
    book.record("m", MsgPath::Link, false, t);
    assert!(book.prefer_relay("m", t), "three failures, relay untried: the relay");
    book.record("m", MsgPath::Relay, false, t);
    assert!(!book.prefer_relay("m", t), "the relay did no better");
    book.record("m", MsgPath::Relay, true, t);
    assert!(book.prefer_relay("m", t), "the relay did better: 1/2 against 0/3");
    assert!(!book.prefer_relay("m", t + WINDOW_MS + 1), "an hour on, the failures no longer count");
    for _ in 0..4 {
        book.record("m", MsgPath::Link, true, t);
    }
    assert!(!book.prefer_relay("m", t), "4/7 on the link: most went, the link stays first");
}

#[test]
fn the_book_holds_a_bounded_number_of_machines_and_samples() {
    let mut book = PathBook::default();
    for n in 0..(MAX_HOSTS + 10) {
        book.record(&format!("m{n}"), MsgPath::Link, true, n as u64);
    }
    assert_eq!(book.hosts.len(), MAX_HOSTS);
    assert!(!book.hosts.contains_key("m0"), "the oldest machine went first");
    for _ in 0..(SAMPLES * 3) {
        book.record("x", MsgPath::Relay, true, 1);
    }
    assert_eq!(book.hosts["x"].relay.len(), SAMPLES);
}

#[test]
fn a_bare_starter_is_a_session_of_the_row_s_own_machine() {
    let r = row("s1", "lane", json!({"lane.reportsTo": "lead-id"}));
    assert_eq!(successor_key(&r, "far").as_deref(), Some("far/lead-id"));
    let r = row("s1", "lane", json!({"spawnedBy": "near/coord"}));
    assert_eq!(successor_key(&r, "far").as_deref(), Some("near/coord"));
    assert_eq!(successor_key(&row("s1", "lane", json!({})), "far"), None);
}

#[tokio::test]
async fn a_down_peer_is_unreachable_only_two_minutes_after_the_send() {
    let (hub, _dir) = test_hub();
    hub.seed_down_peer("far", vec![row("s1", "lane", json!({"lane.reportsTo": "near/coord"}))]);
    let now = crate::store::now_ms();
    assert_eq!(hub.unreachable_host("far/lane", now, now), None, "just sent: not yet");
    assert_eq!(
        hub.unreachable_host("far/lane", now - UNREACHABLE_MS, now).as_deref(),
        Some("far"),
        "silent two minutes since the send: unreachable"
    );
    assert_eq!(hub.unreachable_host("nowhere/lane", 0, now), None, "a machine nobody knows");
    assert_eq!(hub.unreachable_host("lane", 0, now), None, "no machine named");
}

#[tokio::test]
async fn a_successor_must_answer_and_be_on_another_machine() {
    let (hub, _dir) = test_hub();
    hub.seed_down_peer(
        "far",
        vec![
            row("s1", "lane", json!({"lane.reportsTo": "near/coord"})),
            row("s2", "solo", json!({})),
            row("s3", "sib", json!({"lane.reportsTo": "lead"})),
        ],
    );
    let now = crate::store::now_ms();
    assert_eq!(hub.message_successor("far/lane", now), None, "near does not answer either");
    hub.seed_down_peer("near", vec![row("c1", "coord", json!({}))]);
    hub.peer_by_name("near").unwrap().connected.store(true, Ordering::SeqCst);
    assert_eq!(hub.message_successor("far/lane", now).as_deref(), Some("near/coord"));
    assert_eq!(hub.message_successor("far/solo", now), None, "no starter: it waits");
    assert_eq!(hub.message_successor("far/sib", now), None, "its lead is on the same dead machine");
}

#[tokio::test]
async fn the_gauge_counts_old_open_messages_to_unreachable_machines() {
    let (hub, _dir) = test_hub();
    hub.seed_down_peer("far", vec![row("s1", "lane", json!({}))]);
    let now = crate::store::now_ms();
    assert_eq!(hub.stale_to_unreachable(now), (0, 0));
    let view = hub.message_routes_view(now);
    assert_eq!(view["staleToUnreachable"], 0);
}
