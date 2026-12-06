use super::*;
use serde_json::json;

#[test]
fn a_repeat_of_the_same_announce_is_dropped_and_a_change_goes() {
    let gate = AnnounceGate::default();
    let note = json!({"peer": "mini", "state": "online", "load": [1, 2]});
    assert!(gate.fresh("_acpmux/peer_state_changed", Some(&note)));
    assert!(!gate.fresh("_acpmux/peer_state_changed", Some(&note)), "a repeat went out");
    let changed = json!({"peer": "mini", "state": "offline", "load": [1, 2]});
    assert!(gate.fresh("_acpmux/peer_state_changed", Some(&changed)));
    // Back to the first: a change from what was last said, so it goes.
    assert!(gate.fresh("_acpmux/peer_state_changed", Some(&note)));
}

/// A nudge's payload is not its state (the model lists are read apart): two identical
/// `harnesses_changed` can be two real changes, so the gate passes both.
#[test]
fn nudges_are_never_dropped() {
    let gate = AnnounceGate::default();
    let note = json!({"harnesses": ["claude", "codex"], "diagnostics": []});
    assert!(gate.fresh("_acpmux/harnesses_changed", Some(&note)));
    assert!(gate.fresh("_acpmux/harnesses_changed", Some(&note)));
    assert!(gate.fresh("_acpmux/start_mode_changed", Some(&json!({}))));
    assert!(gate.fresh("_acpmux/start_mode_changed", Some(&json!({}))));
}

#[test]
fn key_order_does_not_make_a_payload_new() {
    let gate = AnnounceGate::default();
    let a: Value =
        serde_json::from_str(r#"{"b": 1, "a": {"y": 2, "x": [1, {"q": 1, "p": 2}]}}"#).unwrap();
    let b: Value =
        serde_json::from_str(r#"{"a": {"x": [1, {"p": 2, "q": 1}], "y": 2}, "b": 1}"#).unwrap();
    assert!(gate.fresh("_acpmux/peer_state_changed", Some(&a)));
    assert!(!gate.fresh("_acpmux/peer_state_changed", Some(&b)));
}

#[test]
fn announces_are_compared_with_their_own_last_state_only() {
    let gate = AnnounceGate::default();
    let a = json!({"peer": "A", "state": "online"});
    let b = json!({"peer": "B", "state": "online"});
    assert!(gate.fresh("_acpmux/peer_state_changed", Some(&a)));
    assert!(gate.fresh("_acpmux/peer_state_changed", Some(&b)), "peer B hidden by peer A");
    assert!(!gate.fresh("_acpmux/peer_state_changed", Some(&a)), "peer A's repeat went out");
}

/// A row stream's equal notices can be two facts (one row of two peers, a window's full resend
/// after a reopen): never dropped.
#[test]
fn row_streams_are_never_dropped() {
    let gate = AnnounceGate::default();
    let window = json!({"window": "a", "revision": 1, "full": true, "rows": []});
    let row = json!({"sessionId": "s1", "state": "idle"});
    for m in [
        "_acpmux/chats_window_changed",
        "_acpmux/session_changed",
        "_acpmux/chat_changed",
        "_acpmux/peer_rows_changed",
    ] {
        let p = if m.contains("window") { &window } else { &row };
        assert!(gate.fresh(m, Some(p)));
        assert!(gate.fresh(m, Some(p)), "{m} repeat dropped");
    }
}

/// A request can ask for state again: after one, the next announce goes through.
#[test]
fn a_request_lets_the_next_announce_through() {
    let gate = AnnounceGate::default();
    let note = json!({"peer": "mini", "state": "online"});
    assert!(gate.fresh("_acpmux/peer_state_changed", Some(&note)));
    assert!(!gate.fresh("_acpmux/peer_state_changed", Some(&note)));
    gate.forget();
    assert!(gate.fresh("_acpmux/peer_state_changed", Some(&note)), "dropped after a request");
}

#[test]
fn other_methods_and_empty_announces() {
    let gate = AnnounceGate::default();
    let update = json!({"sessionId": "s1", "update": {"text": "x"}});
    assert!(gate.fresh("session/update", Some(&update)));
    assert!(gate.fresh("session/update", Some(&update)), "a non-announce was gated");
    assert!(gate.fresh("_acpmux/connections.changed", None));
    assert!(!gate.fresh("_acpmux/connections.changed", None));
}

#[test]
fn the_memory_is_bounded() {
    let gate = AnnounceGate::default();
    for i in 0..(MAX_KEYS + 10) {
        assert!(gate.fresh("_acpmux/peer_state_changed", Some(&json!({"peer": i.to_string()}))));
    }
    assert!(gate.last.lock_or_recover().len() <= MAX_KEYS);
}
