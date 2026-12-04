//! Parity with `HomeDirectory.swift` before its decisions moved here: each case is what the Swift
//! code did with the same input (`readTeamMembers`, `follow(session:)`, `createChannel`,
//! `makePrimaryChief`).

use cmux_home_rules::call;
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(&format!("compose.{name}"), &request).unwrap_or_else(|e| panic!("{name}: {e:?}"))
}

#[test]
fn members_keep_each_id_once_first_in_name_order() {
    // Swift: `members(from:excluding:)` sorted, then `seen.insert($0.id).inserted`.
    let value = json!({"members": [
        {"user": "b", "display_name": "Zoe"},
        {"user": "user_b", "display_name": "Amy"},
        {"user": "c"},
    ]});
    let out = op("directory.members", json!({"value": value, "me": null}));
    assert_eq!(out, json!([{"id": "user_b", "name": "Amy"}, {"id": "user_c", "name": "c"}]));
}

#[test]
fn members_me_matches_with_or_without_prefix() {
    let value = json!({"members": [{"user": "user_me"}, {"user": "x", "display_name": ""}]});
    assert_eq!(
        op("directory.members", json!({"value": value, "me": "me"})),
        json!([{"id": "user_x", "name": "x"}])
    );
    assert_eq!(op("directory.members", json!({"value": null, "me": "me"})), json!([]));
    assert_eq!(op("directory.members", json!({"value": {"members": 3}, "me": null})), json!([]));
}

#[test]
fn members_sort_numbers_as_numbers_case_blind() {
    let value = json!({"members": [
        {"user": "a", "display_name": "agent 10"},
        {"user": "b", "display_name": "Agent 9"},
        {"user": "c", "display_name": "bob"},
    ]});
    let names: Vec<Value> = op("directory.members", json!({"value": value, "me": null}))
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["name"].clone())
        .collect();
    assert_eq!(names, vec![json!("Agent 9"), json!("agent 10"), json!("bob")]);
}

#[test]
fn session_scope_is_account_and_team() {
    // Swift: `split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).prefix(2)`.
    let s = |key: &str, previous: Option<&str>| {
        op("directory.sessionScope", json!({"key": key, "previous": previous}))
    };
    assert_eq!(
        s("acct|team|rest|more", None),
        json!({"scope": ["acct", "team"], "changed": false})
    );
    assert_eq!(s("acct", None)["scope"], json!(["acct"]));
    assert_eq!(s("|", None)["scope"], json!(["", ""]));
    assert_eq!(s("a|t|x", Some("a|t|y"))["changed"], false);
    assert_eq!(s("a|t2|x", Some("a|t|x"))["changed"], true);
}

#[test]
fn channel_plan_title_counts_graphemes_like_swift() {
    let plan = |title: &str| {
        op("directory.channelPlan", json!({"title": title, "key": "k", "conversation": "c"}))
    };
    // 200 family emoji are 200 Swift Characters (and 1400 chars): allowed.
    let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}".repeat(200);
    assert_eq!(plan(&family)["params"]["title"], json!(family));
    assert_eq!(
        plan(&"x".repeat(201))["error"],
        json!({"code": "validation.invalid", "field": "title"})
    );
    assert_eq!(plan(&"x".repeat(200))["params"]["title"], json!("x".repeat(200)));
    assert_eq!(plan("\n\t ")["error"]["field"], "title");
    assert_eq!(plan("\n Launch \u{2028}")["params"]["title"], "Launch");
}

#[test]
fn channel_plan_ops_match_swift_bodies() {
    let people = json!([{"email": "ada@x.io"}, {"account": "user_bo"}, {"email": "noat"}]);
    let plan = op(
        "directory.channelPlan",
        json!({"title": "T", "chiefName": "  Muse ", "people": people, "key": "channel-create-u", "conversation": "conv_1"}),
    );
    assert_eq!(plan["params"], json!({"title": "T", "display_name": "Muse"}));
    assert_eq!(
        plan["ops"][0],
        json!({"op": "invite.create", "idempotency_key": "channel-create-u:invite:0", "origin": "user",
               "params": {"conversation": "conv_1", "address": {"email": "ada@x.io"}, "display_name": "ada"}})
    );
    assert_eq!(
        plan["ops"][1],
        json!({"op": "participants.add", "idempotency_key": "channel-create-u:add:1", "origin": "user",
               "params": {"conversation": "conv_1", "participant": {"id": "user_bo", "kind": "human"}}})
    );
    assert_eq!(plan["ops"][2]["params"]["display_name"], "noat");
    let blank = op(
        "directory.channelPlan",
        json!({"title": "T", "chiefName": " ", "key": "k", "conversation": "c"}),
    );
    assert_eq!(blank["params"], json!({"title": "T"}));
    assert_eq!(blank["ops"], json!([]));
}

#[test]
fn make_primary_sends_only_when_not_default() {
    assert_eq!(op("directory.makePrimary", json!({"isDefault": true})), json!(false));
    assert_eq!(op("directory.makePrimary", json!({"isDefault": false})), json!(true));
}
