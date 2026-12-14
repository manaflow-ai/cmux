//! Parity with `HomeDirectory.swift`'s owner calls before they moved to `compose.directory.step`: each
//! case is the calls the Swift sent and what it stored and answered for the same replies
//! (`readTeamMembers`, `cloudArchive`, `readChiefs`, `createChief`, `createChannel`, `deleteChief`,
//! `renameChief`, `makePrimaryChief`, `ensuringUser`).

use cmux_home_rules::call;
use serde_json::{Value, json};
use std::collections::BTreeSet;

/// What Swift's driver loop saw: each call it sent, the list and hidden ids it stored, the answer.
struct Run {
    calls: Vec<Value>,
    chiefs: Value,
    hidden: BTreeSet<String>,
    done: Value,
}

/// Runs `flow` as `HomeDirectory.run` does, answering the calls with `events` in order.
fn drive(flow: Value, chiefs: Value, events: Vec<Value>) -> Run {
    let mut run = Run { calls: vec![], chiefs, hidden: BTreeSet::new(), done: Value::Null };
    let mut step = Value::Null;
    let mut event = Value::Null;
    let mut events = events.into_iter();
    for nonce in 0.. {
        let request = json!({"flow": flow, "chiefs": run.chiefs, "step": step, "event": event, "nonce": format!("n{nonce}")});
        let answer = call("compose.directory.step", &request).unwrap_or_else(|e| panic!("{e:?}"));
        if let Some(list) = answer.get("chiefs") {
            run.chiefs = list.clone();
        }
        if let Some(hidden) = answer.get("hidden").and_then(Value::as_array) {
            run.hidden = hidden.iter().filter_map(Value::as_str).map(str::to_owned).collect();
        }
        for id in answer.get("hide").and_then(Value::as_array).into_iter().flatten() {
            run.hidden.insert(id.as_str().unwrap_or_default().to_owned());
        }
        if let Some(done) = answer.get("done") {
            run.done = done.clone();
            assert!(events.next().is_none(), "events left over");
            return run;
        }
        run.calls.push(answer["call"].clone());
        step = answer["step"].clone();
        event = events.next().unwrap_or_else(|| panic!("no event for call {}", answer["call"]));
    }
    unreachable!()
}

fn ok(value: Value) -> Value {
    json!({"kind": "reply", "reply": {"value": value}})
}

fn refused(code: &str, message: &str) -> Value {
    json!({"kind": "reply", "reply": {"_tag": "Error", "code": code, "message": message}})
}

fn thrown(error: Value) -> Value {
    json!({"kind": "error", "error": error})
}

fn offline() -> Value {
    thrown(json!({"kind": "other"}))
}

fn record(id: &str, name: &str, rev: i64, conversation: &str, is_default: bool) -> Value {
    json!({"id": id, "name": name, "isDefault": is_default, "rev": rev, "mainConversation": conversation, "placed": false})
}

fn owner_chief(id: &str, name: &str, rev: i64, conversation: &str) -> Value {
    json!({"id": id, "display_name": name, "rev": rev, "main_conversation": conversation})
}

// MARK: readTeamMembers

#[test]
fn members_in_a_team_mirror_the_teams_first_then_read_in_the_team() {
    let value = json!({"members": [{"user": "me"}, {"user": "b", "display_name": "Bo"}]});
    // `user.teams.list`'s failure does not matter (`try?`).
    let run = drive(
        json!({"kind": "members", "team": "t1", "me": "me"}),
        json!([]),
        vec![offline(), ok(value)],
    );
    assert_eq!(
        run.calls,
        vec![
            json!({"path": "v1/read", "body": {"op": "user.teams.list", "params": {}}}),
            json!({"path": "v1/read", "body": {"op": "team.members.list", "params": {"limit": 200}}, "team": "t1"}),
        ]
    );
    assert_eq!(run.done, json!({"members": [{"id": "user_b", "name": "Bo"}]}));
}

#[test]
fn members_without_a_team_read_the_personal_team_and_a_failure_is_nil() {
    let run = drive(
        json!({"kind": "members", "team": null, "me": null}),
        json!([]),
        vec![refused("forbidden", "guest")],
    );
    assert_eq!(
        run.calls,
        vec![
            json!({"path": "v1/read", "body": {"op": "team.members.list", "params": {"limit": 200}}})
        ]
    );
    assert_eq!(run.done, json!({"members": null}));
    let run =
        drive(json!({"kind": "members", "team": null, "me": null}), json!([]), vec![offline()]);
    assert_eq!(run.done, json!({"members": null}));
}

// MARK: readChiefs

#[test]
fn read_chiefs_stores_the_list_and_the_archived_ones() {
    let value = json!({"chiefs": [owner_chief("c1", "A", 2, "k1"),
        {"id": "c2", "archived_at": "2026-01-01"}], "tombstones": [{"id": "c3"}]});
    let run = drive(json!({"kind": "readChiefs"}), json!([]), vec![ok(value)]);
    assert_eq!(
        run.calls,
        vec![
            json!({"path": "v1/read", "body": {"op": "chief.list", "params": {"include_archived": true}}})
        ]
    );
    assert_eq!(run.chiefs, json!([record("c1", "A", 2, "k1", false)]));
    assert_eq!(run.hidden, ["c2".to_owned(), "c3".to_owned()].into());
    assert_eq!(run.done, json!({"read": true}));
}

#[test]
fn read_chiefs_that_fail_keep_the_last_list() {
    let last = json!([record("c1", "A", 2, "k1", false)]);
    for event in [offline(), refused("x", "y")] {
        let run = drive(json!({"kind": "readChiefs"}), last.clone(), vec![event]);
        assert_eq!(run.chiefs, last);
        assert_eq!(run.done, json!({"read": false}));
    }
}

// MARK: cloudArchive

#[test]
fn archive_sends_the_record_revision_and_reads_each_refusal() {
    let flow = json!({"kind": "archive", "id": "c1", "rev": 4});
    let run = drive(flow.clone(), json!([]), vec![ok(json!({}))]);
    assert_eq!(
        run.calls,
        vec![json!({"path": "v1/ops", "body": {"op": "chief.archive",
        "params": {"chief": "c1", "expected_rev": 4}, "idempotency_key": "chief-archive-c1-4", "origin": "user"}})]
    );
    assert_eq!(run.done, json!({"kind": "archived"}));
    let cases = [
        (refused("revision.conflict", "m"), json!({"kind": "conflict"})),
        (refused("chief_is_default", "m"), json!({"kind": "isDefault"})),
        (refused("selector.not_found", "m"), json!({"kind": "notFound"})),
        (refused("nope", "why"), json!({"kind": "refused", "reason": "why"})),
        (
            thrown(json!({"kind": "owner", "code": "nope", "message": "thrown"})),
            json!({"kind": "refused", "reason": "thrown"}),
        ),
        (thrown(json!({"kind": "signedOut"})), json!({"kind": "unreachable"})),
        (offline(), json!({"kind": "unreachable"})),
    ];
    for (event, answer) in cases {
        assert_eq!(drive(flow.clone(), json!([]), vec![event]).done, answer);
    }
}

// MARK: createChief and ensuringUser

#[test]
fn create_adds_the_new_chief_once_last() {
    let chiefs =
        json!([record("c9", "Old", 1, "k9", false), record("c1", "Stale", 1, "k1", false)]);
    let run = drive(
        json!({"kind": "create", "name": "Nova"}),
        chiefs,
        vec![ok(owner_chief("c1", "Nova", 1, "k1"))],
    );
    assert_eq!(
        run.calls,
        vec![
            json!({"path": "v1/ops", "body": {"op": "chief.create", "params": {"display_name": "Nova"},
        "idempotency_key": "chief-create-n0", "origin": "user"}})
        ]
    );
    assert_eq!(
        run.chiefs,
        json!([record("c9", "Old", 1, "k9", false), record("c1", "Nova", 1, "k1", false)])
    );
    assert_eq!(run.done, json!({"record": record("c1", "Nova", 1, "k1", false)}));
}

#[test]
fn create_ensures_the_user_then_retries_under_a_new_key() {
    let run = drive(
        json!({"kind": "create", "name": "Nova"}),
        json!([]),
        vec![
            refused("validation.invalid", "call user.ensure first"),
            ok(json!({})),
            ok(owner_chief("c1", "Nova", 1, "k1")),
        ],
    );
    let keys: Vec<&str> = run
        .calls
        .iter()
        .map(|c| c["body"]["idempotency_key"].as_str().unwrap_or_default())
        .collect();
    assert_eq!(keys, ["chief-create-n0", "home-user-ensure-n1", "chief-create-n2"]);
    assert_eq!(run.calls[1]["body"]["op"], "user.ensure");
    assert_eq!(run.done["record"]["id"], "c1");
}

#[test]
fn create_ensures_once_and_throws_the_rest() {
    // A second refusal after ensure is thrown, not ensured again.
    let run = drive(
        json!({"kind": "create", "name": "N"}),
        json!([]),
        vec![
            refused("validation.invalid", "user.ensure"),
            ok(json!({})),
            refused("validation.invalid", "user.ensure"),
        ],
    );
    assert_eq!(
        run.done,
        json!({"throw": {"code": "validation.invalid", "message": "user.ensure"}})
    );
    // A thrown owner error that wants ensure ensures too.
    let run = drive(
        json!({"kind": "create", "name": "N"}),
        json!([]),
        vec![
            thrown(
                json!({"kind": "owner", "code": "validation.invalid", "message": "user.ensure"}),
            ),
            offline(),
        ],
    );
    assert_eq!(run.calls.len(), 2);
    assert_eq!(run.done, json!({"rethrow": true}));
    // Other validation errors are not about ensure.
    let run = drive(
        json!({"kind": "create", "name": "N"}),
        json!([]),
        vec![refused("validation.invalid", "name")],
    );
    assert_eq!(run.done, json!({"throw": {"code": "validation.invalid", "message": "name"}}));
    // The reply's message defaults to its code.
    let run = drive(
        json!({"kind": "create", "name": "N"}),
        json!([]),
        vec![json!({"kind": "reply", "reply": {"_tag": "E", "code": "quota"}})],
    );
    assert_eq!(run.done, json!({"throw": {"code": "quota", "message": "quota"}}));
    let run = drive(json!({"kind": "create", "name": "N"}), json!([]), vec![offline()]);
    assert_eq!(run.done, json!({"rethrow": true}));
}

#[test]
fn create_with_an_unreadable_or_archived_reply_is_a_bad_reply() {
    for value in
        [json!(null), json!({"display_name": "x"}), json!({"id": "c1", "archived_at": "t"})]
    {
        let run = drive(json!({"kind": "create", "name": "N"}), json!([]), vec![ok(value)]);
        assert_eq!(run.done, json!({"badReply": true}));
        assert_eq!(run.chiefs, json!([]));
    }
}

// MARK: createChannel

fn channel_flow(title: &str) -> Value {
    json!({"kind": "channel", "title": title, "chiefName": null, "people": [
        {"email": "a@x.com", "label": "a@x.com"},
        {"account": "user_b", "label": "Bo"},
        {"account": "user_c", "label": "Cy"},
        {"email": "d@x.com", "label": "d@x.com"},
    ]})
}

#[test]
fn channel_with_no_title_throws_before_any_call() {
    for title in ["", "   "] {
        let run = drive(channel_flow(title), json!([]), vec![]);
        assert!(run.calls.is_empty());
        assert_eq!(run.done, json!({"throw": {"code": "validation.invalid", "message": "title"}}));
    }
}

#[test]
fn channel_creates_then_invites_each_person_with_their_own_result() {
    let run = drive(
        channel_flow(" Ops "),
        json!([]),
        vec![
            ok(owner_chief("c1", "Ops Chief", 1, "conv")),
            ok(json!({})),
            refused("not_reachable", "m"),
            thrown(json!({"kind": "owner", "code": "invite_limit", "message": "m"})),
            offline(),
        ],
    );
    assert_eq!(
        run.calls[0],
        json!({"path": "v1/ops", "body": {"op": "channel.create", "params": {"title": "Ops"},
        "idempotency_key": "channel-create-n0", "origin": "user"}})
    );
    assert_eq!(
        run.calls[1]["body"],
        json!({"op": "invite.create", "idempotency_key": "channel-create-n0:invite:0",
        "origin": "user", "params": {"conversation": "conv", "address": {"email": "a@x.com"}, "display_name": "a"}})
    );
    assert_eq!(run.calls[2]["body"]["idempotency_key"], "channel-create-n0:add:1");
    assert_eq!(
        run.calls[2]["body"]["params"],
        json!({"conversation": "conv", "participant": {"id": "user_b", "kind": "human"}})
    );
    assert_eq!(run.calls[4]["body"]["idempotency_key"], "channel-create-n0:invite:3");
    assert_eq!(run.chiefs, json!([record("c1", "Ops Chief", 1, "conv", false)]));
    assert_eq!(
        run.done,
        json!({"record": record("c1", "Ops Chief", 1, "conv", false), "conversation": "conv", "invited": [
            {"who": "a@x.com", "ok": true},
            {"who": "Bo", "ok": false, "code": "not_reachable"},
            {"who": "Cy", "ok": false, "code": "invite_limit"},
            {"who": "d@x.com", "ok": false, "code": "unreachable"},
        ]})
    );
}

#[test]
fn channel_keeps_its_key_across_the_ensure_retry() {
    let flow = json!({"kind": "channel", "title": "T", "chiefName": "Boss", "people": []});
    let run = drive(
        flow,
        json!([]),
        vec![
            refused("validation.invalid", "user.ensure"),
            ok(json!({})),
            ok(owner_chief("c1", "Boss", 1, "conv")),
        ],
    );
    let keys: Vec<&str> = run
        .calls
        .iter()
        .map(|c| c["body"]["idempotency_key"].as_str().unwrap_or_default())
        .collect();
    assert_eq!(keys, ["channel-create-n0", "home-user-ensure-n1", "channel-create-n0"]);
    assert_eq!(run.calls[2]["body"]["params"], json!({"title": "T", "display_name": "Boss"}));
    assert_eq!(run.done["invited"], json!([]));
}

#[test]
fn channel_whose_chief_has_no_conversation_is_a_bad_reply_and_refusals_throw() {
    let run = drive(channel_flow("T"), json!([]), vec![ok(json!({"id": "c1"}))]);
    assert_eq!(run.done, json!({"badReply": true}));
    let run = drive(channel_flow("T"), json!([]), vec![refused("quota", "full")]);
    assert_eq!(run.done, json!({"throw": {"code": "quota", "message": "full"}}));
    let run = drive(channel_flow("T"), json!([]), vec![offline()]);
    assert_eq!(run.done, json!({"rethrow": true}));
}

// MARK: deleteChief

#[test]
fn delete_sends_the_revision_and_hides_the_chief() {
    let chiefs = json!([record("c1", "A", 3, "k1", false), record("c2", "B", 1, "k2", false)]);
    let run = drive(json!({"kind": "delete", "id": "c1"}), chiefs.clone(), vec![ok(json!({}))]);
    assert_eq!(
        run.calls,
        vec![json!({"path": "v1/ops", "body": {"op": "chief.delete",
        "params": {"chief": "c1", "expected_rev": 3}, "idempotency_key": "chief-delete-c1-3", "origin": "user"}})]
    );
    assert_eq!(run.chiefs, json!([record("c2", "B", 1, "k2", false)]));
    assert_eq!(run.hidden, ["c1".to_owned()].into());
    assert_eq!(run.done, json!({}));
    let run = drive(
        json!({"kind": "delete", "id": "c1"}),
        chiefs.clone(),
        vec![refused("revision.conflict", "m")],
    );
    assert_eq!(run.chiefs, chiefs);
    assert_eq!(run.done, json!({"throw": {"code": "revision.conflict", "message": "m"}}));
    let run = drive(json!({"kind": "delete", "id": "c1"}), chiefs, vec![offline()]);
    assert_eq!(run.done, json!({"rethrow": true}));
}

#[test]
fn delete_of_an_unknown_chief_throws_not_found() {
    let run = drive(json!({"kind": "delete", "id": "zz"}), json!([]), vec![]);
    assert_eq!(run.done, json!({"throw": {"code": "selector.not_found", "message": "zz"}}));
}

// MARK: renameChief

fn rename(conversation: &str) -> Value {
    json!({"kind": "rename", "conversation": conversation, "name": "New"})
}

#[test]
fn rename_of_a_listed_chief_sends_at_its_revision_and_bumps_it_without_a_record() {
    let chiefs = json!([record("c1", "Old", 3, "k1", true), record("c2", "B", 1, "k2", false)]);
    let run = drive(rename("k1"), chiefs, vec![ok(json!({"ok": true}))]);
    assert_eq!(
        run.calls,
        vec![json!({"path": "v1/ops", "body": {"op": "chief.update", "origin": "user",
        "idempotency_key": "chief-rename-c1-3-n0", "params": {"chief": "c1", "expected_rev": 3, "display_name": "New"}}})]
    );
    assert_eq!(
        run.chiefs,
        json!([record("c1", "New", 4, "k1", true), record("c2", "B", 1, "k2", false)])
    );
    assert_eq!(run.done, json!({"failure": null}));
}

#[test]
fn rename_takes_the_owners_record_when_it_sends_one() {
    let chiefs = json!([record("c1", "Old", 3, "k1", false)]);
    let run = drive(rename("k1"), chiefs, vec![ok(owner_chief("c1", "Owner's", 9, "k1"))]);
    assert_eq!(run.chiefs, json!([record("c1", "Owner's", 9, "k1", false)]));
}

#[test]
fn rename_of_an_unlisted_chief_reads_the_list_first() {
    let list =
        json!({"chiefs": [owner_chief("c1", "Old", 5, "k1")], "tombstones": [{"id": "gone"}]});
    let run = drive(rename("k1"), json!([]), vec![ok(list.clone()), ok(json!({}))]);
    assert_eq!(run.calls[0]["body"]["op"], "chief.list");
    assert_eq!(run.calls[1]["body"]["idempotency_key"], "chief-rename-c1-5-n1");
    assert_eq!(run.hidden, ["gone".to_owned()].into());
    assert_eq!(run.chiefs, json!([record("c1", "New", 6, "k1", false)]));
    // Still not there: not found.
    let run = drive(rename("k9"), json!([]), vec![ok(list)]);
    assert_eq!(run.done, json!({"failure": {"kind": "notFound"}}));
    assert_eq!(run.chiefs, json!([record("c1", "Old", 5, "k1", false)]));
    // The list read failing is that failure.
    let run = drive(rename("k9"), json!([]), vec![thrown(json!({"kind": "signedOut"}))]);
    assert_eq!(run.done, json!({"failure": {"kind": "signedOut"}}));
}

#[test]
fn rename_retries_one_conflict_after_reading_the_list_again() {
    let chiefs = json!([record("c1", "Old", 3, "k1", false)]);
    let list = json!({"chiefs": [owner_chief("c1", "Other", 4, "k1")]});
    let run = drive(
        rename("k1"),
        chiefs.clone(),
        vec![refused("revision.conflict", "m"), ok(list.clone()), ok(json!({}))],
    );
    let ops: Vec<&str> =
        run.calls.iter().map(|c| c["body"]["op"].as_str().unwrap_or_default()).collect();
    assert_eq!(ops, ["chief.update", "chief.list", "chief.update"]);
    assert_eq!(run.calls[2]["body"]["idempotency_key"], "chief-rename-c1-4-n2");
    assert_eq!(run.chiefs, json!([record("c1", "New", 5, "k1", false)]));
    assert_eq!(run.done, json!({"failure": null}));
    // A second conflict is the answer: changed elsewhere.
    let run = drive(
        rename("k1"),
        chiefs.clone(),
        vec![
            refused("revision.conflict", "m"),
            ok(list.clone()),
            thrown(json!({"kind": "owner", "code": "revision.conflict", "message": "m"})),
        ],
    );
    assert_eq!(run.done, json!({"failure": {"kind": "changedElsewhere"}}));
    // A thrown conflict retries as a replied one does.
    let run = drive(
        rename("k1"),
        chiefs.clone(),
        vec![
            thrown(json!({"kind": "owner", "code": "revision.conflict", "message": "m"})),
            ok(list),
            ok(json!({})),
        ],
    );
    assert_eq!(run.done, json!({"failure": null}));
    // The re-read failing is its failure.
    let run = drive(rename("k1"), chiefs, vec![refused("revision.conflict", "m"), offline()]);
    assert_eq!(run.done, json!({"failure": {"kind": "noConnection"}}));
}

#[test]
fn rename_refusals_become_the_cards_reason() {
    let chiefs = json!([record("c1", "Old", 3, "k1", false)]);
    let cases = [
        (refused("validation.invalid", "m"), json!({"kind": "invalidName"})),
        (refused("chief_archived", "m"), json!({"kind": "notFound"})),
        (refused("selector.not_found", "m"), json!({"kind": "notFound"})),
        (refused("nope", "why"), json!({"kind": "refused", "reason": "why"})),
        (
            thrown(json!({"kind": "owner", "code": "nope", "message": ""})),
            json!({"kind": "refused", "reason": "nope"}),
        ),
        (thrown(json!({"kind": "signedOut"})), json!({"kind": "signedOut"})),
        (offline(), json!({"kind": "noConnection"})),
    ];
    for (event, failure) in cases {
        let run = drive(rename("k1"), chiefs.clone(), vec![event]);
        assert_eq!(run.done, json!({"failure": failure}));
        assert_eq!(run.chiefs, chiefs);
    }
}

// MARK: makePrimaryChief

fn primary(id: &str) -> Value {
    json!({"kind": "primary", "id": id})
}

#[test]
fn primary_already_default_sends_nothing() {
    let run = drive(primary("c1"), json!([record("c1", "A", 3, "k1", true)]), vec![]);
    assert!(run.calls.is_empty());
    assert_eq!(run.done, json!({"failure": null}));
}

#[test]
fn primary_sets_the_flag_and_clears_every_other_chief() {
    let chiefs = json!([record("c1", "A", 3, "k1", true), record("c2", "B", 7, "k2", false)]);
    let run = drive(primary("c2"), chiefs.clone(), vec![ok(json!({}))]);
    assert_eq!(
        run.calls,
        vec![json!({"path": "v1/ops", "body": {"op": "chief.update", "origin": "user",
        "idempotency_key": "chief-primary-c2-7-n0", "params": {"chief": "c2", "expected_rev": 7, "is_default": true}}})]
    );
    assert_eq!(
        run.chiefs,
        json!([record("c1", "A", 3, "k1", false), record("c2", "B", 8, "k2", true)])
    );
    // The owner's record wins, its flag set either way.
    let run = drive(primary("c2"), chiefs, vec![ok(owner_chief("c2", "B2", 20, "k2"))]);
    assert_eq!(
        run.chiefs,
        json!([record("c1", "A", 3, "k1", false), record("c2", "B2", 20, "k2", true)])
    );
}

#[test]
fn primary_of_an_unlisted_chief_reads_the_list_and_retries_one_conflict() {
    let list = json!({"chiefs": [owner_chief("c1", "A", 1, "k1")]});
    let run = drive(
        primary("c1"),
        json!([]),
        vec![ok(list.clone()), refused("revision.conflict", "m"), ok(list.clone()), ok(json!({}))],
    );
    let ops: Vec<&str> =
        run.calls.iter().map(|c| c["body"]["op"].as_str().unwrap_or_default()).collect();
    assert_eq!(ops, ["chief.list", "chief.update", "chief.list", "chief.update"]);
    assert_eq!(run.done, json!({"failure": null}));
    let run = drive(primary("zz"), json!([]), vec![ok(list.clone())]);
    assert_eq!(run.done, json!({"failure": {"kind": "notFound"}}));
    // Read again after a conflict and now default: done.
    let default = json!({"chiefs": [{"id": "c1", "is_default": true, "rev": 2}]});
    let run = drive(
        primary("c1"),
        json!([]),
        vec![ok(list), refused("revision.conflict", "m"), ok(default)],
    );
    assert_eq!(run.done, json!({"failure": null}));
    let run = drive(
        primary("c1"),
        json!([record("c1", "A", 1, "k1", false)]),
        vec![refused("nope", "why")],
    );
    assert_eq!(run.done, json!({"failure": {"kind": "refused", "reason": "why"}}));
}

#[test]
fn step_is_listed() {
    assert!(cmux_home_rules::ops::has(cmux_home_rules::compose::OPS, "directory.step"));
}
