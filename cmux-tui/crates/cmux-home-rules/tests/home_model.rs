//! The wire the Swift Home model types speak (`HomeNewMessageDraft`, `HomeContact.merged`,
//! `HomeClipboardLog`, `HomeGroupInfoModel`): the exact JSON they send and read back.

use cmux_home_rules::call;
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(name, &request).unwrap_or_else(|e| panic!("{name}: {e:?}"))
}

fn contacts() -> Value {
    json!([
        {"id": "ada", "name": "Ada Lovelace", "source": "team"},
        {"id": "chief-1", "name": "Chief", "source": "agent"},
    ])
}

#[test]
fn a_draft_round_trips_through_the_swift_wire() {
    let draft = json!({"tokens": [], "query": " Austin@Manaflow.ai "});
    let out = op("compose.draft.commit", json!({"draft": draft, "contacts": contacts()}));
    assert_eq!(out["changed"], json!(true));
    assert_eq!(out["draft"]["query"], json!(""));
    assert_eq!(
        out["draft"]["tokens"],
        json!([{"text": "austin@manaflow.ai", "recipient": {"kind": "address",
            "address": {"kind": "email", "value": "austin@manaflow.ai"}}}])
    );
    // A token the way Swift encodes it (no `recipient` key for an invalid one) is read back.
    let draft = json!({"tokens": [{"text": "nobody"}], "query": ""});
    let state = op("compose.draft.state", json!({"draft": draft}));
    assert_eq!(state["hasInvalidTokens"], json!(true));
    assert_eq!(state["sendBlocker"], json!({"kind": "unknownRecipient", "text": "nobody"}));
}

#[test]
fn an_unmatched_resolve_is_null_and_a_limit_applies() {
    assert_eq!(
        op("compose.draft.resolve", json!({"text": "zzz", "contacts": contacts()})),
        Value::Null
    );
    let draft = json!({"tokens": [], "query": "a"});
    let out = op(
        "compose.draft.suggestions",
        json!({"draft": draft, "contacts": contacts(), "limit": 1}),
    );
    assert_eq!(out.as_array().map(Vec::len), Some(1));
}

#[test]
fn the_existing_conversation_is_an_id_or_null() {
    let draft = json!({"tokens": [{"text": "Ada Lovelace", "recipient": {"kind": "contact",
        "contact": {"id": "ada", "name": "Ada Lovelace", "source": "team"}}}], "query": ""});
    let rows = json!([{"id": "dm", "kind": "direct", "participants": [
        {"id": "me", "displayName": "Me"}, {"id": "ada", "displayName": "Ada Lovelace"}]}]);
    let out =
        op("compose.draft.existingConversation", json!({"draft": draft, "rows": rows, "me": "me"}));
    assert_eq!(out, json!("dm"));
    let none =
        op("compose.draft.existingConversation", json!({"draft": draft, "rows": [], "me": "me"}));
    assert_eq!(none, Value::Null);
}

#[test]
fn merged_contacts_put_the_team_first_by_name() {
    let team = json!([
        {"id": "b", "name": "bob", "source": "team"},
        {"id": "a", "name": "Alice", "source": "team"},
    ]);
    let connections = json!([
        {"id": "a", "name": "Alice", "source": "connection"},
        {"id": "c", "name": "Cy", "source": "connection"},
    ]);
    let agents = json!([{"id": "c", "name": "Cy", "source": "agent"}, {"id": "k", "name": "K", "source": "agent"}]);
    let out = op(
        "inbox.contacts_merged",
        json!({"team": team, "connections": connections, "agents": agents}),
    );
    let ids: Vec<&str> = out.as_array().unwrap().iter().filter_map(|c| c["id"].as_str()).collect();
    assert_eq!(ids, ["a", "b", "c", "k"]);
}

#[test]
fn the_clipboard_log_keeps_the_newest_within_its_caps() {
    let rows = json!([{"bytes": 4, "same": false}, {"bytes": 2, "same": true}, {"bytes": 4, "same": false}]);
    let out = op(
        "compose.clipboard.record",
        json!({"rows": rows, "bytes": 4, "capacity": 20, "maxTotalBytes": 9}),
    );
    assert_eq!(out, json!({"keep": [0]}));
}

#[test]
fn the_group_sheet_view_follows_search_and_rename() {
    let sheet = json!({"title": "Team", "addable": contacts(), "nameDraft": " Team ", "search": " ada ", "running": null});
    let view = op("inbox.group_sheet_view", json!({"sheet": sheet}));
    assert_eq!(view["shownAddable"].as_array().map(Vec::len), Some(1));
    assert_eq!(view["canRename"], json!(false));
    let sheet = json!({"title": "Team", "addable": [], "nameDraft": "Crew", "search": "", "running": "rename"});
    let view = op("inbox.group_sheet_view", json!({"sheet": sheet}));
    assert_eq!(view["canRename"], json!(false), "no rename while an action runs");
    assert_eq!(view["isRunning"], json!(true));
}
