//! Parity with `HomeGroupActionsTests`, `HomeDirectoryTests`, `HomeTeamSeatImpactTests` and
//! `HomeTeamInviteRunTests`.

use cmux_home_rules::call;
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(&format!("compose.{name}"), &request).unwrap_or_else(|e| panic!("{name}: {e:?}"))
}

fn book() -> Value {
    json!({
        "me": "me",
        "contacts": [{"id": "ada", "name": "Ada Lovelace", "source": "team"}],
        "rows": [
            {"id": "g", "kind": "group", "title": "Launch", "summaryTitle": "conv_abc", "owner": "cloud",
             "participants": [
                {"id": "ada", "displayName": "Ada Lovelace"},
                {"id": "me", "displayName": "Me"},
                {"id": "c", "kind": "agent", "agentClass": "chief", "displayName": "Chief", "ownerUser": "me"},
             ]},
            {"id": "d", "kind": "direct", "participants": [{"id": "me"}, {"id": "bob", "displayName": "Bob"}]},
        ],
    })
}

fn with(mut base: Value, extra: Value) -> Value {
    for (k, v) in extra.as_object().unwrap() {
        base[k] = v.clone();
    }
    base
}

#[test]
fn names_split_on_commas() {
    assert_eq!(op("group.names", json!({"list": " ada, ,bob ,"})), json!(["ada", "bob"]));
}

#[test]
fn contact_finds_known_people_across_groups() {
    assert_eq!(op("group.contact", with(book(), json!({"text": "bob"}))), "bob");
    assert_eq!(op("group.contact", with(book(), json!({"text": "ADA LOVELACE"}))), "ada");
    assert_eq!(op("group.contact", with(book(), json!({"text": "me"}))), Value::Null);
}

#[test]
fn info_puts_me_first_and_hides_internal_titles() {
    let info = op("group.info", with(book(), json!({"conversation": "g", "canMute": true})));
    assert_eq!(info["members"][0]["id"], "me");
    assert_eq!(info["title"], "");
    assert_eq!(info["displayTitle"], "Launch");
    assert_eq!(info["chiefReplies"], "auto");
    assert_eq!(info["canRename"], true);
}

#[test]
fn named_people_asks_for_an_email_lookup() {
    let req = with(book(), json!({"list": "ada, x@y.com", "conversation": "g", "purpose": "add"}));
    assert_eq!(op("group.namedPeople", req.clone()), json!({"kind": "lookup", "email": "x@y.com"}));
    let answered = with(req.clone(), json!({"lookups": {"x@y.com": "user_x"}}));
    assert_eq!(op("group.namedPeople", answered)["people"], json!(["ada", "user_x"]));
    let missing = with(req, json!({"lookups": {"x@y.com": null}}));
    assert_eq!(
        op("group.namedPeople", missing)["outcome"],
        json!({"kind": "notReachable", "name": "x@y.com"})
    );
    let nobody = with(book(), json!({"list": "zed", "purpose": "create"}));
    assert_eq!(op("group.namedPeople", nobody)["outcome"]["kind"], "unknownPerson");
}

#[test]
fn outcomes_from_rejections() {
    let o = |rej: Value, removing: bool| {
        op("group.outcome", json!({"rejection": rej, "naming": "Ada", "removing": removing}))["outcome"].clone()
    };
    assert_eq!(o(json!({"kind": "ownerUnreachable"}), false), json!({"kind": "offline"}));
    assert_eq!(o(json!({"kind": "notAuthorized"}), true), json!({"kind": "ownerOnly"}));
    assert_eq!(o(json!({"kind": "notAuthorized"}), false), json!({"kind": "forbidden"}));
    assert_eq!(
        o(json!({"kind": "invalid", "reason": "not_participant"}), false),
        json!({"kind": "notAMember", "name": "Ada"})
    );
    assert_eq!(
        o(json!({"kind": "invalid", "reason": "weird"}), false),
        json!({"kind": "refused", "reason": "weird"})
    );
}

#[test]
fn gates_check_before_the_owner() {
    let g = |extra: Value| op("group.gate", with(book(), extra));
    assert_eq!(
        g(json!({"change": "send", "conversation": "g", "text": "  "}))["outcome"]["kind"],
        "emptyText"
    );
    assert_eq!(g(json!({"change": "send", "conversation": "g", "text": " hi "}))["text"], "hi");
    assert_eq!(g(json!({"change": "rename", "conversation": "d"}))["outcome"]["kind"], "notAGroup");
    assert_eq!(
        g(json!({"change": "rename", "conversation": "zz"}))["outcome"]["kind"],
        "unknownConversation"
    );
    assert_eq!(g(json!({"change": "remove", "conversation": "g", "person": "me"}))["leave"], true);
    assert_eq!(
        op("group.settle", json!({"change": "send", "outcome": {"kind": "offline"}})),
        json!({"kind": "queued"})
    );
}

#[test]
fn chief_named_by_id_or_name() {
    let chiefs =
        json!([{"id": "agent_muse", "name": "Muse"}, {"id": "agent_b", "name": "Bo  Peep"}]);
    assert_eq!(op("directory.chiefNamed", json!({"chiefs": chiefs, "text": "muse"})), "agent_muse");
    assert_eq!(op("directory.chiefNamed", json!({"chiefs": chiefs, "text": "bo peep"})), "agent_b");
    assert_eq!(op("directory.chiefNamed", json!({"chiefs": chiefs, "text": "x"})), Value::Null);
}

#[test]
fn members_skip_me_and_sort() {
    let value = json!({"members": [{"user": "z", "display_name": "Zed"}, {"user": "me"}, {"user": "a"}, {"user": ""}]});
    let out = op("directory.members", json!({"value": value, "me": "me"}));
    assert_eq!(out, json!([{"id": "user_a", "name": "a"}, {"id": "user_z", "name": "Zed"}]));
}

#[test]
fn rename_and_archive_failures() {
    let f = |code: &str| json!({"error": {"kind": "owner", "code": code, "message": ""}});
    assert_eq!(op("directory.renameFailure", f("revision.conflict"))["kind"], "changedElsewhere");
    assert_eq!(
        op("directory.renameFailure", f("x.y")),
        json!({"kind": "refused", "reason": "x.y"})
    );
    assert_eq!(op("directory.archiveOutcome", f("chief_is_default"))["kind"], "isDefault");
    assert_eq!(
        op("directory.archiveOutcome", json!({"error": {"kind": "other"}}))["kind"],
        "unreachable"
    );
}

#[test]
fn channel_plan_checks_title_and_lists_ops() {
    let people = json!([{"email": "a@b.co"}, {"account": "user_x"}]);
    let plan = op(
        "directory.channelPlan",
        json!({"title": " T ", "people": people, "key": "k", "conversation": "c"}),
    );
    assert_eq!(plan["params"]["title"], "T");
    assert_eq!(plan["ops"][0]["idempotency_key"], "k:invite:0");
    assert_eq!(plan["ops"][0]["params"]["display_name"], "a");
    assert_eq!(plan["ops"][1]["op"], "participants.add");
    let bad = op("directory.channelPlan", json!({"title": " ", "key": "k", "conversation": "c"}));
    assert_eq!(bad["error"]["field"], "title");
}

#[test]
fn seat_impact() {
    let s = |r: Value| op("team.seatImpact", r);
    assert_eq!(s(json!({"canInvite": false}))["allowsSending"], false);
    let capped = s(json!({"canInvite": true, "memberCount": 2, "memberLimit": 3}));
    assert_eq!(capped["impact"], json!({"kind": "capped", "members": 2, "limit": 3}));
    let paid =
        s(json!({"canInvite": true, "hasSubscription": true, "planID": "Team", "memberCount": 4}));
    assert_eq!(paid["impact"]["kind"], "paidSeat");
    assert_eq!(s(json!({"canInvite": true, "hasSubscription": true}))["impact"]["kind"], "unknown");
    assert_eq!(s(json!({"canInvite": true, "memberCount": 1}))["impact"]["kind"], "free");
}

#[test]
fn invite_email_refuses_non_emails() {
    assert_eq!(op("team.inviteEmail", json!({"text": "bob"}))["refused"]["kind"], "invalidAddress");
    assert_eq!(op("team.inviteEmail", json!({"text": " a@b.co "}))["prefill"], "a@b.co");
}

/// The book plus my Cloud Chief's conversation (no group, though people are added and removed there).
fn book_with_my_chief() -> Value {
    let mut b = book();
    b["rows"].as_array_mut().unwrap().push(json!({
        "id": "mc", "kind": "chief", "declaredKind": "chief", "owner": "cloud",
        "participants": [
            {"id": "me", "displayName": "Me"},
            {"id": "mychief", "kind": "agent", "agentClass": "chief", "displayName": "Chief", "ownerUser": "me"},
        ],
    }));
    b
}

fn kind(v: &Value) -> Value {
    if v["kind"] == "stop" { v["outcome"]["kind"].clone() } else { v["kind"].clone() }
}

/// Every branch of `HomeGroupActions.run(on:naming:removing:requiresGroup:)` and the checks before
/// it, change by change, in Swift's order.
#[test]
fn gate_mirrors_each_swift_change() {
    let g = |extra: Value| op("group.gate", with(book_with_my_chief(), extra));
    // rename and setChiefReplies: a listed group.
    assert_eq!(kind(&g(json!({"change": "rename", "conversation": "zz"}))), "unknownConversation");
    assert_eq!(kind(&g(json!({"change": "rename", "conversation": "d"}))), "notAGroup");
    assert_eq!(kind(&g(json!({"change": "rename", "conversation": "mc"}))), "notAGroup");
    assert_eq!(g(json!({"change": "rename", "conversation": "g"})), json!({"kind": "run"}));
    assert_eq!(kind(&g(json!({"change": "setChiefReplies", "conversation": "d"}))), "notAGroup");
    assert_eq!(
        kind(&g(json!({"change": "setChiefReplies", "conversation": "zz"}))),
        "unknownConversation"
    );
    // setChiefReplies(waiting: true): unlisted goes without the checks; listed takes them.
    assert_eq!(
        g(json!({"change": "setChiefReplies", "conversation": "zz", "waiting": true})),
        json!({"kind": "run", "unlisted": true})
    );
    assert_eq!(
        kind(&g(json!({"change": "setChiefReplies", "conversation": "d", "waiting": true}))),
        "notAGroup"
    );
    // add: no people first, then listed, then a group or my Cloud Chief.
    assert_eq!(kind(&g(json!({"change": "add", "conversation": "zz", "people": []}))), "noPeople");
    assert_eq!(
        kind(&g(json!({"change": "add", "conversation": "zz", "people": ["ada"]}))),
        "unknownConversation"
    );
    assert_eq!(
        kind(&g(json!({"change": "add", "conversation": "d", "people": ["ada"]}))),
        "notAGroup"
    );
    assert_eq!(
        g(json!({"change": "add", "conversation": "mc", "people": ["ada"]})),
        json!({"kind": "run"})
    );
    assert_eq!(
        g(json!({"change": "add", "conversation": "g", "people": ["ada"]})),
        json!({"kind": "run"})
    );
    // remove someone else: a group or my Cloud Chief.
    assert_eq!(
        kind(&g(json!({"change": "remove", "conversation": "d", "person": "bob"}))),
        "notAGroup"
    );
    assert_eq!(
        g(json!({"change": "remove", "conversation": "mc", "person": "mychief"})),
        json!({"kind": "run"})
    );
    assert_eq!(
        kind(&g(json!({"change": "remove", "conversation": "zz", "person": "bob"}))),
        "unknownConversation"
    );
    // removing me is leave(_:), which needs a group.
    assert_eq!(
        g(json!({"change": "remove", "conversation": "g", "person": "me"})),
        json!({"kind": "run", "leave": true})
    );
    assert_eq!(
        kind(&g(json!({"change": "remove", "conversation": "d", "person": "me"}))),
        "notAGroup"
    );
    assert_eq!(
        kind(&g(json!({"change": "remove", "conversation": "mc", "person": "me"}))),
        "notAGroup"
    );
    // leave: offline without me, then listed, then a group.
    let no_me = with(book(), json!({"me": null, "change": "leave", "conversation": "g"}));
    assert_eq!(kind(&op("group.gate", no_me)), "offline");
    assert_eq!(kind(&g(json!({"change": "leave", "conversation": "zz"}))), "unknownConversation");
    assert_eq!(kind(&g(json!({"change": "leave", "conversation": "d"}))), "notAGroup");
    assert_eq!(g(json!({"change": "leave", "conversation": "g"})), json!({"kind": "run"}));
    // send: text first, then listed; any kind of conversation.
    assert_eq!(
        kind(&g(json!({"change": "send", "conversation": "zz", "text": "\n "}))),
        "emptyText"
    );
    assert_eq!(
        kind(&g(json!({"change": "send", "conversation": "zz", "text": "hi"}))),
        "unknownConversation"
    );
    assert_eq!(
        g(json!({"change": "send", "conversation": "d", "text": "\thi\n"})),
        json!({"kind": "run", "text": "hi"})
    );
}

#[test]
fn settle_maps_only_send_offline_and_leave_done() {
    let s = |change: &str, outcome: Value| {
        op("group.settle", json!({"change": change, "outcome": outcome}))
    };
    assert_eq!(s("send", json!({"kind": "offline"})), json!({"kind": "queued"}));
    assert_eq!(s("send", json!({"kind": "done"})), json!({"kind": "done"}));
    assert_eq!(s("leave", json!({"kind": "done"})), json!({"kind": "left"}));
    assert_eq!(s("leave", json!({"kind": "offline"})), json!({"kind": "offline"}));
    assert_eq!(s("rename", json!({"kind": "offline"})), json!({"kind": "offline"}));
    assert_eq!(s("remove", json!({"kind": "done"})), json!({"kind": "done"}));
}

#[test]
fn mute_remove_and_create_checks() {
    let m = |conversation: &str, can_mute: bool| {
        op(
            "group.muteGate",
            with(
                book(),
                // The request `HomeGroupActions.setMuted` sends: no `change` (muting is not a
                // gated change). With `GateRequest` every mute failed to decode: a DEV build
                // trapped in `HomeComposeRules.call`, a release one answered "refused".
                json!({"conversation": conversation, "canMute": can_mute}),
            ),
        )
    };
    assert_eq!(m("zz", true)["kind"], "unknownConversation");
    assert_eq!(m("g", false)["kind"], "cannotMute");
    assert_eq!(m("d", true)["kind"], "done");

    let r = |text: &str, conversation: &str| {
        op("group.removeNamed", with(book(), json!({"text": text, "conversation": conversation})))
    };
    assert_eq!(r("  ", "zz")["outcome"]["kind"], "noPeople");
    assert_eq!(r("ada", "zz")["outcome"]["kind"], "unknownConversation");
    assert_eq!(r(" zed ", "g")["outcome"], json!({"kind": "notAMember", "name": "zed"}));
    assert_eq!(r(" ada lovelace ", "g")["person"], "ada");

    let naming = |person: &str| {
        op("group.removalNaming", with(book(), json!({"text": person, "conversation": "g"})))
    };
    assert_eq!(naming("ada"), "Ada Lovelace");
    assert_eq!(naming("user_x"), "user_x");

    let sets = |replies: Value| op("group.createSetsReplies", json!({"replies": replies}));
    assert_eq!(sets(Value::Null), false);
    assert_eq!(sets(json!("auto")), false);
    assert_eq!(sets(json!("mentions")), true);
}

#[test]
fn named_people_for_create_skips_me_and_repeats() {
    // A contact with my id (a team list can hold me) is skipped; the rest dedupe.
    let mut mine = book();
    mine["contacts"]
        .as_array_mut()
        .unwrap()
        .push(json!({"id": "me", "name": "Me", "source": "team"}));
    let n = |list: &str, lookups: Value| {
        op(
            "group.namedPeople",
            with(mine.clone(), json!({"list": list, "purpose": "create", "lookups": lookups})),
        )
    };
    assert_eq!(
        n("me, ada, Ada Lovelace", json!({})),
        json!({"kind": "people", "people": ["ada"], "naming": "me, ada, Ada Lovelace"})
    );
    assert_eq!(n("me", json!({}))["outcome"]["kind"], "noPeople");
    assert_eq!(n(" , ", json!({}))["outcome"]["kind"], "noPeople");
    assert_eq!(n("ada, x@y.com", json!({"x@y.com": "ada"}))["people"], json!(["ada"]));
    // An add keeps repeats and needs a listed conversation.
    let add = |conversation: &str| {
        op(
            "group.namedPeople",
            with(
                book(),
                json!({"list": "ada, ada", "purpose": "add", "conversation": conversation}),
            ),
        )
    };
    assert_eq!(add("g")["people"], json!(["ada", "ada"]));
    assert_eq!(add("zz")["outcome"]["kind"], "unknownConversation");
}
