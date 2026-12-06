//! `home_service.*`: the list rules `HomeService.updateList`, `reloadList` and `markRead` had in Swift.

use cmux_home_rules::call;
use serde_json::json;

fn plan(known: Option<u64>, event: u64) -> serde_json::Value {
    call("home_service.list_update_plan", &json!({ "knownRev": known, "eventRev": event })).unwrap()
}

#[test]
fn unknown_head_reloads() {
    assert_eq!(plan(None, 3), json!({ "action": "reload", "reload": true }));
}

#[test]
fn stale_or_same_rev_skips() {
    assert_eq!(plan(Some(5), 5), json!({ "action": "skip", "reload": false }));
    assert_eq!(plan(Some(5), 2), json!({ "action": "skip", "reload": false }));
}

#[test]
fn next_rev_applies_and_a_gap_reloads_too() {
    assert_eq!(plan(Some(5), 6), json!({ "action": "apply", "reload": false }));
    assert_eq!(plan(Some(5), 7), json!({ "action": "apply", "reload": true }));
}

fn index(list: &[&str], at: &str) -> u64 {
    call("home_service.list_insert_index", &json!({ "updatedAts": list, "updatedAt": at })).unwrap()
        ["index"]
        .as_u64()
        .unwrap()
}

#[test]
fn insert_goes_before_the_first_not_newer() {
    let list = ["2026-12-01T03", "2026-12-01T02", "2026-12-01T01"];
    assert_eq!(index(&list, "2026-12-01T04"), 0);
    assert_eq!(index(&list, "2026-12-01T02"), 1, "an equal stamp goes first");
    assert_eq!(index(&list, "2026-12-01T00"), 3);
    assert_eq!(index(&[], "x"), 0);
}

#[test]
fn merge_keeps_only_newer_known_heads() {
    let reply = call(
        "home_service.list_merge_plan",
        &json!({
            "current": [{"id": "a", "rev": 5}, {"id": "b", "rev": 2}, {"id": "a", "rev": 9}],
            "listed": [{"id": "a", "rev": 6}, {"id": "b", "rev": 2}, {"id": "c", "rev": 1}],
        }),
    )
    .unwrap();
    // the later duplicate wins, as `uniquingKeysWith: { $1 }` did
    assert_eq!(reply, json!({ "keepKnown": [true, false, false] }));
}

#[test]
fn read_moves_only_forward() {
    let moves = |cursor, seq| {
        call("home_service.mark_read_plan", &json!({ "cursor": cursor, "seq": seq })).unwrap()["moves"].as_bool().unwrap()
    };
    assert!(moves(3, 4));
    assert!(!moves(4, 4));
    assert!(!moves(5, 4));
}
