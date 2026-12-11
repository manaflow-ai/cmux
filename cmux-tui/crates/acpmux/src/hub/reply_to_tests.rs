//! `hub/reply_to.rs`: a short-lived session's name answers as its answering session.

use super::super::former_names::tests::{chat, hub};
use super::*;

fn tag(hub: &Hub, s: &Session, target: &str) {
    let mut set = serde_json::Map::new();
    set.insert(TAG.into(), Value::String(target.into()));
    hub.set_tags_answered(s, Some(&set), &[], None).unwrap();
}

fn id_of(found: Result<Arc<Session>, RpcError>) -> String {
    found.map(|s| s.id.clone()).unwrap_or_else(|e| format!("error: {}", e.message))
}

#[test]
fn a_tagged_session_is_stamped_as_its_live_answerer() {
    let hub = hub();
    let boss = chat(&hub, "boss-id", "boss");
    let turn = chat(&hub, "turn-id", "turn-1");
    assert_eq!(hub.answering(turn.clone()).id, "turn-id", "no tag: itself");
    tag(&hub, &turn, "boss");
    assert_eq!(hub.answering(turn.clone()).id, "boss-id");
    boss.edit_meta_for_test(|m| m.status = SessionStatus::Closed);
    assert_eq!(hub.answering(turn).id, "turn-id", "a closed answerer answers nothing");
}

#[test]
fn a_resting_tagged_session_and_a_gone_name_resolve_to_the_answerer() {
    let hub = hub();
    chat(&hub, "boss-id", "boss");
    let turn = chat(&hub, "turn-id", "turn-1");
    tag(&hub, &turn, "boss");
    turn.edit_meta_for_test(|m| m.status = SessionStatus::Running);
    assert_eq!(id_of(hub.resolve("turn-1")), "turn-id", "a running turn is itself");
    turn.edit_meta_for_test(|m| m.status = SessionStatus::Idle);
    assert_eq!(id_of(hub.resolve("turn-1")), "boss-id", "an idle one reads no message");
    hub.keep_reply_to(&turn);
    hub.sessions.lock().unwrap().remove("turn-id");
    hub.remove_live_session_index("turn-id");
    assert_eq!(id_of(hub.resolve("turn-1")), "boss-id", "a deleted one's name still answers");
    assert!(id_of(hub.resolve("turn-2")).starts_with("error"), "an unknown name is no session");
    let plain = chat(&hub, "plain-id", "plain");
    plain.edit_meta_for_test(|m| m.status = SessionStatus::Idle);
    assert_eq!(id_of(hub.resolve("plain")), "plain-id", "an untagged idle session is itself");
}

#[test]
fn mini_peer_regression_archive_resting_turn() {
    let hub = hub();
    chat(&hub, "boss-id", "boss");
    let turn = chat(&hub, "turn-id", "turn-1");
    tag(&hub, &turn, "boss");
    turn.edit_meta_for_test(|m| {
        m.status = SessionStatus::Idle;
        m.handle = Some("Fig".into());
    });
    for key in ["turn-1", "turn-id", "Fig"] {
        assert_eq!(id_of(hub.resolve(key)), "boss-id");
        assert_eq!(id_of(hub.resolve_archive(key)), "turn-id");
    }
}
