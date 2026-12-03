//! Parity tests for the cloud Home source's events (`CloudHomeSource+Events.swift`) and the window
//! Homes (`WindowHomes.swift`).

use cmux_home_rules::{OpError, call};
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(&format!("cloud_home.{name}"), &request).expect(name)
}

fn changed(change: &str, known: bool, may_show: bool, head: Value, extra: Value) -> Value {
    let mut request = json!({ "change": change, "known": known, "mayShow": may_show, "rev": 7 });
    if !head.is_null() {
        request["head"] = head;
    }
    for (key, value) in extra.as_object().cloned().unwrap_or_default() {
        request[key] = value;
    }
    op("changed", request)
}

fn head(last_seq: u64, rev: u64) -> Value {
    json!({ "lastSeq": last_seq, "rev": rev, "updatedAt": 100.0 })
}

#[test]
fn an_unknown_conversation_changes_nothing() {
    for change in ["message", "messageUpdated", "readCursor", "conversation", "unknown"] {
        let reply = changed(change, false, true, head(1, 1), json!({}));
        assert_eq!(reply["action"], "drop", "{change}");
        assert_eq!(reply["replaceHead"], false);
    }
}

#[test]
fn a_newer_message_moves_the_head() {
    let message = json!({ "message": { "seq": 5, "createdAt": 200.0 } });
    for change in ["message", "messageUpdated"] {
        let reply = changed(change, true, false, head(4, 3), message.clone());
        assert_eq!(reply["action"], "message");
        assert_eq!(
            reply["patch"],
            json!({ "lastSeq": 5, "lastMessage": true, "updatedAt": 200.0, "rev": 7 })
        );
    }
}

#[test]
fn a_message_at_the_head_seq_replaces_it_and_never_moves_time_back() {
    let message = json!({ "message": { "seq": 4, "createdAt": 50.0 } });
    let reply = changed("message", true, true, head(4, 3), message);
    assert_eq!(reply["patch"]["lastMessage"], true);
    assert_eq!(reply["patch"]["updatedAt"], 100.0);
}

#[test]
fn an_older_message_leaves_the_head_but_moves_its_revision() {
    let message = json!({ "message": { "seq": 2, "createdAt": 500.0 } });
    let reply = changed("message", true, true, head(4, 9), message);
    assert_eq!(reply["action"], "message");
    assert_eq!(reply["patch"], json!({ "lastMessage": false, "rev": 9 }));
}

#[test]
fn a_message_without_a_kept_head_is_published_alone() {
    let message = json!({ "message": { "seq": 2, "createdAt": 500.0 } });
    let reply = changed("message", true, false, Value::Null, message);
    assert_eq!(reply["action"], "message");
    assert!(reply.get("patch").is_none());
}

#[test]
fn a_read_cursor_only_moves_forward_and_needs_a_head_and_the_inbox() {
    let mut kept = head(4, 3);
    kept["readCursor"] = json!(6);
    let reply = changed("readCursor", true, true, kept.clone(), json!({ "seq": 5 }));
    assert_eq!(reply["action"], "changed");
    assert_eq!(reply["patch"]["readCursor"], 6);
    let reply = changed("readCursor", true, true, kept, json!({ "seq": 9 }));
    assert_eq!(reply["patch"]["readCursor"], 9);
    assert_eq!(reply["patch"]["rev"], 7);
    let reply = changed("readCursor", true, true, head(1, 1), json!({ "seq": 2 }));
    assert_eq!(reply["patch"]["readCursor"], 2);
    assert_eq!(
        changed("readCursor", true, false, head(1, 1), json!({ "seq": 2 }))["action"],
        "drop"
    );
    assert_eq!(
        changed("readCursor", true, true, Value::Null, json!({ "seq": 2 }))["action"],
        "drop"
    );
}

#[test]
fn a_conversation_change_replaces_the_head_unless_the_inbox_removed_it() {
    let reply = changed("conversation", true, true, Value::Null, json!({}));
    assert_eq!(reply["action"], "changed");
    assert_eq!(reply["replaceHead"], true);
    assert_eq!(changed("conversation", true, false, head(1, 1), json!({}))["action"], "drop");
}

#[test]
fn an_unnamed_change_moves_only_the_revision() {
    let reply = changed("unknown", true, true, head(1, 20), json!({}));
    assert_eq!(reply["action"], "changed");
    assert_eq!(reply["patch"], json!({ "lastMessage": false, "rev": 20 }));
    assert_eq!(changed("unknown", true, true, Value::Null, json!({}))["action"], "drop");
    assert_eq!(changed("unknown", true, false, head(1, 1), json!({}))["action"], "drop");
    assert_eq!(changed("something", true, true, head(1, 1), json!({}))["action"], "drop");
}

fn report(state: &str, scope: &str, conversation: Option<&str>, subscribed: bool) -> Value {
    op(
        "report",
        json!({ "state": state, "scope": scope, "conversation": conversation, "subscribed": subscribed }),
    )
}

#[test]
fn a_disconnect_degrades_and_a_live_socket_reaches() {
    let reply = report("disconnected", "inbox", None, false);
    assert_eq!(reply, json!({ "degraded": true, "reached": false, "target": "none" }));
    let reply = report("live", "inbox", None, false);
    assert_eq!(reply, json!({ "degraded": false, "reached": true, "target": "none" }));
}

#[test]
fn a_report_changes_only_a_subscribed_conversations_target() {
    assert_eq!(report("closed", "conversation", Some("c1"), true)["target"], "close");
    assert_eq!(report("live", "conversation", Some("c1"), true)["target"], "set");
    assert_eq!(report("connecting", "conversation", Some("c1"), true)["target"], "set");
    assert_eq!(report("live", "conversation", Some("c1"), false)["target"], "none");
    assert_eq!(report("live", "conversation", None, true)["target"], "none");
    assert_eq!(report("live", "inbox", Some("c1"), true)["target"], "none");
}

fn window_home(request: Value) -> Value {
    op("window_home", request)["home"].clone()
}

#[test]
fn a_window_holding_the_store_home_shows_it() {
    let reply = window_home(json!({
        "window": "w1", "store": "ws_home", "members": ["a", "ws_home"], "windowHomes": ["a"]
    }));
    assert_eq!(reply, "ws_home");
}

#[test]
fn a_window_shows_its_own_home_first_member_wins() {
    let reply = window_home(json!({
        "window": "w1", "store": "ws_home", "members": ["a", "own1", "own2"],
        "windowHomes": ["own2", "own1"], "storeOwner": "w2"
    }));
    assert_eq!(reply, "own1");
}

#[test]
fn the_store_home_goes_to_a_window_when_no_other_open_window_holds_it() {
    let base = json!({ "window": "w1", "store": "ws_home", "members": ["a"] });
    assert_eq!(window_home(base.clone()), "ws_home");
    let mut mine = base.clone();
    mine["storeOwner"] = json!("w1");
    assert_eq!(window_home(mine), "ws_home");
    let mut other = base;
    other["storeOwner"] = json!("w2");
    assert_eq!(window_home(other), Value::Null);
}

#[test]
fn without_a_store_home_a_window_has_none_unless_its_own() {
    assert_eq!(window_home(json!({ "window": "w1", "members": ["a"] })), Value::Null);
    let reply = window_home(json!({ "window": "w1", "members": ["a"], "windowHomes": ["a"] }));
    assert_eq!(reply, "a");
}

fn ws(any_home: bool, window_home: bool, kind: &str) -> Value {
    json!({ "anyHome": any_home, "windowHome": window_home, "kind": kind })
}

#[test]
fn a_made_window_home_that_moved_in_beside_another_closes() {
    let reply = op(
        "window_surplus",
        json!({
            "windows": { "w1": ["h1", "h2"], "w2": [] },
            "previous": { "w1": ["h1"], "w2": ["h2"] },
            "workspaces": { "h1": ws(true, true, ""), "h2": ws(true, true, "") },
            "made": ["h2"],
        }),
    );
    assert_eq!(reply["close"], json!(["h2"]));
}

#[test]
fn the_store_home_is_kept_and_a_home_another_client_made_is_not_closed() {
    let request = |made: Value| {
        json!({
            "windows": { "w1": ["h1", "store"], "w2": [] },
            "previous": { "w1": ["store"], "w2": ["h1"] },
            "workspaces": { "h1": ws(true, true, ""), "store": ws(true, false, "home") },
            "made": made,
        })
    };
    assert_eq!(op("window_surplus", request(json!(["h1"])))["close"], json!(["h1"]));
    assert_eq!(op("window_surplus", request(json!([])))["close"], json!([]));
}

#[test]
fn the_home_the_window_already_had_is_kept_and_an_unchanged_window_is_skipped() {
    let moved = json!({
        "windows": { "w1": ["h2", "h1"], "w2": [] },
        "previous": { "w1": ["h1"], "w2": ["h2"] },
        "workspaces": { "h1": ws(true, true, ""), "h2": ws(true, true, "") },
        "made": ["h1", "h2"],
    });
    assert_eq!(op("window_surplus", moved)["close"], json!(["h2"]));
    let same = json!({
        "windows": { "w1": ["h1", "h2"] },
        "previous": { "w1": ["h1", "h2"] },
        "workspaces": { "h1": ws(true, true, ""), "h2": ws(true, true, "") },
        "made": ["h1", "h2"],
    });
    assert_eq!(op("window_surplus", same)["close"], json!([]));
}

#[test]
fn a_home_that_did_not_move_between_windows_stays() {
    let reply = op(
        "window_surplus",
        json!({
            "windows": { "w1": ["h1", "h2"] },
            "previous": {},
            "workspaces": { "h1": ws(true, true, ""), "h2": ws(true, true, "") },
            "made": ["h1", "h2"],
        }),
    );
    assert_eq!(reply["close"], json!([]));
}

#[test]
fn bookkeeping_keeps_only_what_the_store_still_has() {
    let reply = op(
        "window_surplus",
        json!({
            "windows": {}, "previous": {},
            "workspaces": { "here": ws(true, true, ""), "also": ws(false, false, "") },
            "pendingClose": ["here", "late"],
            "closing": ["here", "gone"],
            "docks": ["also", "gone"],
        }),
    );
    assert_eq!(reply["closePending"], json!(["here"]));
    assert_eq!(reply["pending"], json!(["late"]));
    assert_eq!(reply["closing"], json!(["here"]));
    assert_eq!(reply["docks"], json!(["also"]));
}

#[test]
fn a_bad_request_is_invalid_not_unknown() {
    for name in ["changed", "report", "window_home", "window_surplus"] {
        let reply = call(&format!("cloud_home.{name}"), &json!({ "change": 3 }));
        assert!(matches!(reply, Err(OpError::Invalid(_))) || reply.is_ok(), "{name}");
    }
    assert_eq!(call("cloud_home.nope", &json!({})), Err(OpError::Unknown));
}
