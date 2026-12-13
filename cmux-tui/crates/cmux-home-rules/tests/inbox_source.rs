//! The `inbox.source_*` ops against `HomeInboxSource`'s branches, one case per Swift branch.

use cmux_home_rules::ops::call;
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(&format!("inbox.{name}"), &request).unwrap_or_else(|e| panic!("{name}: {e}"))
}

fn row(id: &str, pinned: bool, position: Option<u64>) -> Value {
    let mut row = json!({ "id": id, "kind": "direct", "name": id, "unread": 0, "pinned": pinned, "marked_unread": false });
    if let Some(position) = position {
        row["pin_position"] = json!(position);
    }
    row
}

fn ids(rows: &Value) -> Vec<&str> {
    rows.as_array().unwrap().iter().map(|r| r["id"].as_str().unwrap()).collect()
}

#[test]
fn refresh_follows_owner_and_event() {
    let ask = |cloud: bool, event: Value| {
        op("source_refresh_on", json!({ "isCloud": cloud, "event": event }))
    };
    let changed = json!({ "kind": "conversationChanged" });
    assert_eq!(ask(false, changed.clone()), json!(true));
    assert_eq!(ask(true, changed), json!(false));
    for name in ["conversation-inbox-changed", "chief-changed"] {
        let event = json!({ "kind": "unknown", "name": name });
        assert_eq!(ask(false, event.clone()), json!(true), "{name}");
        assert_eq!(ask(true, event), json!(false), "{name}");
    }
    assert_eq!(ask(false, json!({ "kind": "unknown", "name": "typing" })), json!(false));
    for cloud in ["inboxChanged", "inboxReset", "resynced", "subscriptionState"] {
        let event = json!({ "kind": "cloud", "cloud": cloud });
        assert_eq!(ask(true, event.clone()), json!(true), "{cloud}");
        assert_eq!(ask(false, event), json!(false), "{cloud}");
    }
    assert_eq!(ask(true, json!({ "kind": "cloud", "cloud": "live" })), json!(false));
}

#[test]
fn accept_keeps_last_rows_for_an_unavailable_cloud_and_waits_for_writes() {
    let reply = json!({ "me": "u", "rows": [row("new", false, None)], "cloud": "unavailable" });
    let last = json!({ "me": "u", "rows": [row("old", false, None)], "cloud": "included" });
    let kept = op("source_accept", json!({ "reply": reply, "last": last, "pendingWrites": 0 }));
    assert_eq!(ids(&kept["reply"]["rows"]), ["old"]);
    assert_eq!(kept["reply"]["cloud"], "unavailable");
    assert_eq!(kept["reply"]["me"], "u");
    let first = op("source_accept", json!({ "reply": reply, "pendingWrites": 0 }));
    assert_eq!(ids(&first["reply"]["rows"]), ["new"]);
    let included = json!({ "me": "u", "rows": [row("new", false, None)], "cloud": "included" });
    let fresh = op("source_accept", json!({ "reply": included, "last": last, "pendingWrites": 0 }));
    assert_eq!(ids(&fresh["reply"]["rows"]), ["new"]);
    let busy = op("source_accept", json!({ "reply": included, "last": last, "pendingWrites": 2 }));
    assert_eq!(busy["reply"], Value::Null);
}

#[test]
fn pin_goes_after_the_pinned_rows_and_sends_the_time() {
    let rows = json!([row("a", true, Some(1)), row("b", false, None), row("c", false, None)]);
    let out = op("source_pin", json!({ "rows": rows, "id": "c", "on": true, "now": 99 }));
    assert_eq!(ids(&out["rows"]), ["a", "c", "b"]);
    assert_eq!(out["rows"][1]["pinned"], true);
    assert_eq!(out["rows"][1]["pin_position"], 99);
    assert_eq!(out["ops"], json!([{ "id": "c", "on": true, "position": 99 }]));
}

#[test]
fn pin_of_a_pinned_row_sends_nothing_and_unpin_clears_the_position() {
    let rows = json!([row("a", true, Some(1)), row("b", false, None)]);
    let out = op("source_pin", json!({ "rows": rows, "id": "a", "on": true, "now": 5 }));
    assert_eq!(out["ops"], json!([]));
    assert_eq!(out["rows"], rows);
    let out = op("source_pin", json!({ "rows": rows, "id": "a", "on": false, "now": 5 }));
    assert_eq!(ids(&out["rows"]), ["a", "b"]);
    assert_eq!(out["rows"][0]["pinned"], false);
    assert!(out["rows"][0].get("pin_position").is_none());
    assert_eq!(out["ops"], json!([{ "id": "a", "on": false }]));
}

#[test]
fn pin_without_rows_or_row_still_sends() {
    let out = op("source_pin", json!({ "id": "x", "on": true, "now": 7 }));
    assert_eq!(out["rows"], Value::Null);
    assert_eq!(out["ops"], json!([{ "id": "x", "on": true, "position": 7 }]));
    let out = op(
        "source_pin",
        json!({ "rows": [row("a", false, None)], "id": "x", "on": true, "now": 7 }),
    );
    assert_eq!(ids(&out["rows"]), ["a"]);
    assert_eq!(out["ops"].as_array().unwrap().len(), 1);
}

#[test]
fn place_moves_rows_ahead_of_the_unpinned_in_the_given_order() {
    let rows = json!([
        row("a", true, Some(1)),
        row("b", true, Some(2)),
        row("c", false, None),
        row("d", false, None)
    ]);
    let positions = json!([{ "id": "d", "position": 10 }, { "id": "a", "position": 11 }, { "id": "zz", "position": 12 }]);
    let out = op("source_place", json!({ "rows": rows, "positions": positions }));
    assert_eq!(ids(&out["rows"]), ["b", "d", "a", "c"]);
    assert_eq!(out["rows"][1]["pin_position"], 10);
    assert_eq!(out["rows"][1]["pinned"], true);
    assert_eq!(
        out["ops"],
        json!([{ "id": "d", "on": true, "position": 10 }, { "id": "a", "on": true, "position": 11 }])
    );
}

#[test]
fn place_without_rows_does_nothing() {
    let out = op("source_place", json!({ "positions": [{ "id": "a", "position": 1 }] }));
    assert_eq!(out, json!({ "rows": null, "ops": [] }));
}

#[test]
fn adopt_numbers_ids_from_the_base() {
    let out = op("source_adopt_positions", json!({ "ids": ["a", "b", "c"], "base": 100 }));
    assert_eq!(
        out,
        json!([{ "id": "a", "position": 100 }, { "id": "b", "position": 101 }, { "id": "c", "position": 102 }])
    );
}

#[test]
fn mark_unread_sends_only_a_change_on_a_known_row() {
    let rows = json!([row("a", false, None)]);
    let out = op("source_mark_unread", json!({ "rows": rows, "id": "a", "on": true }));
    assert_eq!(out["send"], true);
    assert_eq!(out["rows"][0]["marked_unread"], true);
    for (id, on) in [("a", false), ("x", true)] {
        let out = op("source_mark_unread", json!({ "rows": rows, "id": id, "on": on }));
        assert_eq!(out["send"], false);
        assert_eq!(out["rows"], rows);
    }
    assert_eq!(op("source_mark_unread", json!({ "id": "a", "on": true }))["send"], false);
}

#[test]
fn mute_is_cloud_only_and_sends_only_a_change() {
    let rows = json!([row("a", false, None)]);
    let out = op("source_mute", json!({ "isCloud": true, "rows": rows, "id": "a", "on": true }));
    assert_eq!(out["send"], true);
    assert_eq!(out["rows"][0]["muted"], true);
    assert_eq!(
        op("source_mute", json!({ "isCloud": false, "rows": rows, "id": "a", "on": true }))["send"],
        false
    );
    assert_eq!(
        op("source_mute", json!({ "isCloud": true, "rows": rows, "id": "a", "on": false }))["send"],
        false
    );
    let muted = json!([{ "id": "a", "muted": true }]);
    assert_eq!(
        op("source_mute", json!({ "isCloud": true, "rows": muted, "id": "a", "on": false }))["send"],
        true
    );
    assert_eq!(
        op("source_mute", json!({ "isCloud": true, "rows": rows, "id": "x", "on": true }))["send"],
        false
    );
}

#[test]
fn can_mute_needs_cloud_and_a_listed_row() {
    let rows = json!([row("a", false, None)]);
    assert_eq!(
        op("source_can_mute", json!({ "isCloud": true, "rows": rows, "id": "a" })),
        json!(true)
    );
    assert_eq!(
        op("source_can_mute", json!({ "isCloud": false, "rows": rows, "id": "a" })),
        json!(false)
    );
    assert_eq!(
        op("source_can_mute", json!({ "isCloud": true, "rows": rows, "id": "x" })),
        json!(false)
    );
    assert_eq!(op("source_can_mute", json!({ "isCloud": true, "id": "a" })), json!(false));
}
