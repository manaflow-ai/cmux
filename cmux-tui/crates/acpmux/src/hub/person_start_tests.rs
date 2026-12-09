//! A pass through the fleet hold for the person's own turn, and nothing else (`person_start.rs`).

use super::*;

/// A hub, its store in memory, with the fleet hold on (`coord*` allowed).
fn held_hub() -> (Arc<Hub>, tempfile::TempDir) {
    use crate::config::{Config, StoreMode};
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let cfg = json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let dir = tempfile::tempdir().unwrap();
    hub.fleet_hold.lock().unwrap().path = Some(dir.path().join(crate::hub::session_hold::FILE));
    hub.set_fleet_hold(&json!({"on": true, "allow": ["coord*"], "reason": "Leo"})).unwrap();
    (hub, dir)
}

fn meta_for(ids: &[&str]) -> Value {
    json!({ META_KEY: ids })
}

const MSG: &str = "msg-0001-person";

#[tokio::test]
async fn a_granted_turn_starts_through_the_hold_once() {
    let (hub, _dir) = held_hub();
    hub.grant_person_start(&json!({"clientMsgId": MSG})).unwrap();
    let meta = meta_for(&["msg-other-0001", MSG]);
    assert!(
        hub.fleet_hold_refuses_start(Some("optchat-6b68ac4a-2008"), None, false, Some(&meta), true)
            .is_none(),
        "the person's own turn was refused"
    );
    let replay =
        hub.fleet_hold_refuses_start(Some("optchat-6b68ac4a-2009"), None, false, Some(&meta), true);
    assert_eq!(replay.unwrap().data.unwrap()["reason"], "fleet_hold", "a spent pass started again");
}

#[tokio::test]
async fn an_agent_start_without_a_pass_is_refused() {
    let (hub, _dir) = held_hub();
    hub.grant_person_start(&json!({"clientMsgId": MSG})).unwrap();
    assert!(hub.fleet_hold_refuses_start(Some("lane-x"), None, false, None, true).is_some());
    let empty = meta_for(&[]);
    assert!(
        hub.fleet_hold_refuses_start(Some("lane-x"), None, false, Some(&empty), true).is_some()
    );
    let unknown = meta_for(&["msg-never-granted"]);
    assert!(
        hub.fleet_hold_refuses_start(Some("lane-x"), None, false, Some(&unknown), true).is_some(),
        "a pass never granted let a start through"
    );
    // Not a list: nothing is named.
    let wrong = json!({ META_KEY: MSG });
    assert!(
        hub.fleet_hold_refuses_start(Some("lane-x"), None, false, Some(&wrong), true).is_some()
    );
}

#[tokio::test]
async fn an_agent_connection_never_spends_a_pass() {
    let (hub, _dir) = held_hub();
    hub.grant_person_start(&json!({"clientMsgId": MSG})).unwrap();
    let meta = meta_for(&[MSG]);
    assert!(
        hub.fleet_hold_refuses_start(Some("lane-x"), None, false, Some(&meta), false).is_some(),
        "an agent's connection spent the person's pass"
    );
    // Still live for the Chief host's start.
    assert!(
        hub.fleet_hold_refuses_start(Some("optchat-t"), None, false, Some(&meta), true).is_none()
    );
}

#[tokio::test]
async fn an_expired_pass_is_refused() {
    let (hub, _dir) = held_hub();
    hub.grant_person_start(&json!({"clientMsgId": MSG})).unwrap();
    let meta = meta_for(&[MSG]);
    let later = Instant::now() + TTL + Duration::from_secs(1);
    assert!(
        hub.fleet_hold_refuses_start_at(Some("optchat-t"), None, false, Some(&meta), true, later)
            .is_some(),
        "an expired pass let a start through"
    );
}

#[tokio::test]
async fn a_pass_is_not_spent_where_the_hold_lets_the_start_go() {
    let (hub, _dir) = held_hub();
    hub.grant_person_start(&json!({"clientMsgId": MSG})).unwrap();
    let meta = meta_for(&[MSG]);
    // Allowlisted, or the person's own connection: no pass is needed, none is spent.
    assert!(
        hub.fleet_hold_refuses_start(Some("coord-2"), None, false, Some(&meta), true).is_none()
    );
    assert!(hub.fleet_hold_refuses_start(Some("lane-x"), None, true, Some(&meta), true).is_none());
    assert!(
        hub.fleet_hold_refuses_start(Some("optchat-t"), None, false, Some(&meta), true).is_none()
    );
    assert!(
        hub.fleet_hold_refuses_start(Some("optchat-u"), None, false, Some(&meta), true).is_some()
    );
}

#[tokio::test]
async fn the_hold_is_unchanged_for_everything_else() {
    let (hub, _dir) = held_hub();
    assert!(hub.fleet_hold_refuses_start(Some("lane-x"), None, false, None, true).is_some());
    assert!(hub.fleet_hold_refuses_start(None, None, false, None, true).is_some());
    assert!(hub.fleet_hold_refuses_start(Some("coord-2"), None, false, None, false).is_none());
    assert!(hub.fleet_hold_refuses_start(Some("lane-x"), None, true, None, false).is_none());
    hub.set_fleet_hold(&json!({"on": false})).unwrap();
    assert!(hub.fleet_hold_refuses_start(Some("lane-x"), None, false, None, false).is_none());
}

#[test]
fn a_grant_takes_only_a_message_id_and_stays_bounded() {
    let mut passes = PersonStartPasses::default();
    let now = Instant::now();
    assert!(passes.grant("", now).is_err());
    assert!(passes.grant("short", now).is_err());
    assert!(passes.grant("has a space in it", now).is_err());
    assert!(passes.grant(&"x".repeat(129), now).is_err());
    for i in 0..CAP {
        passes.grant(&format!("msg-{i:06}"), now).unwrap();
    }
    assert!(passes.grant("msg-one-too-many", now).is_err(), "the store grew past its cap");
    // Expired passes make room.
    assert!(passes.grant("msg-one-too-many", now + TTL + Duration::from_secs(1)).is_ok());
}
