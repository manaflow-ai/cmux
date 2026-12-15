//! The phone's `list-personal` reply followed by `personal-changed` change sets: it ends with what
//! a fresh read answers, and anything it cannot be sure of is a whole read.

use super::*;
use cmux_layout_reducer::personal_rows::changes;

fn rows(keys: &[&str]) -> Vec<Value> {
    keys.iter()
        .enumerate()
        .map(|(index, key)| {
            json!({"session_id": "s", "workspace_key": key, "index": index, "group": null,
                   "browser_profile_id": null, "theme": null, "remote_localhost": null})
        })
        .collect()
}

/// A whole `list-personal` reply to a request with `known`, as the phone gets it.
fn reply(keys: &[&str], revision: u64) -> Value {
    json!({"ok": true, "id": "r1", "data": {
        "personal_revision": revision, "registry_id": "reg",
        "sessions": [{"session_id": "s"}], "profiles": [], "pins": [], "groups": [],
        "workspaces": rows(keys), "terminals": [], "browser_profiles": [],
    }})
}

/// The daemon's event for the step from `before` at `previous` to `after` at `revision`.
fn event(before: &[&str], previous: u64, after: &[&str], revision: u64) -> Value {
    json!({"event": "personal-changed", "personal_revision": revision,
           "previous_revision": previous,
           "workspaces": changes(&rows(before), &rows(after)).unwrap()})
}

fn follow(keys: &[&str], revision: u64) -> PersonalFollow {
    PersonalFollow::load(reply(keys, revision).to_string().as_bytes()).expect("a reply to follow")
}

fn applied(step: Step) -> Value {
    match step {
        Step::Applied(reply) => serde_json::from_slice(&reply).unwrap(),
        other => panic!("not applied: {other:?}"),
    }
}

#[test]
fn an_added_workspace_arrives_as_its_row_and_the_reply_is_a_fresh_reads() {
    let mut follow = follow(&["a", "b"], 4);
    let step = follow.apply(event(&["a", "b"], 4, &["a", "b", "c"], 6).to_string().as_bytes());
    assert_eq!(applied(step), reply(&["a", "b", "c"], 6));
    assert_eq!(follow.revision(), 6);
    // The next one follows the revision this one left.
    let step = follow.apply(event(&["a", "b", "c"], 6, &["c", "a", "b"], 7).to_string().as_bytes());
    assert_eq!(applied(step), reply(&["c", "a", "b"], 7));
    assert_eq!(
        serde_json::from_slice::<Value>(&follow.reply()).unwrap(),
        reply(&["c", "a", "b"], 7)
    );
}

/// The row is placed after the row before it: one added in the middle of a long list changes no
/// other row of the event, and every row after it is numbered again on the phone.
#[test]
fn a_row_placed_in_the_middle_numbers_the_rows_after_it_again() {
    let mut follow = follow(&["a", "b", "c", "d"], 1);
    let event = event(&["a", "b", "c", "d"], 1, &["a", "x", "b", "c", "d"], 2);
    assert_eq!(event["workspaces"]["placed"].as_array().unwrap().len(), 1);
    assert_eq!(
        event["workspaces"]["placed"][0]["after"],
        json!({"session_id": "s", "workspace_key": "a"})
    );
    let now = applied(follow.apply(event.to_string().as_bytes()));
    let indexes: Vec<u64> = now["data"]["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["index"].as_u64().unwrap())
        .collect();
    assert_eq!(indexes, vec![0, 1, 2, 3, 4]);
    assert_eq!(now, reply(&["a", "x", "b", "c", "d"], 2));
}

#[test]
fn an_event_at_or_below_the_revision_held_changes_nothing() {
    let mut follow = follow(&["a", "b"], 5);
    let held = follow.reply();
    // The reply was read after the change: its event comes late.
    assert_eq!(follow.apply(event(&["a"], 3, &["a", "b"], 5).to_string().as_bytes()), Step::Held);
    assert_eq!(follow.apply(br#"{"event":"personal-changed","personal_revision":4}"#), Step::Held);
    assert_eq!(follow.reply(), held);
    assert_eq!(follow.revision(), 5);
}

/// Each of these is a whole read, and the reply held is left as it was.
#[test]
fn an_event_the_phone_cannot_be_sure_of_is_a_whole_read() {
    let mut follow = follow(&["a", "b"], 5);
    let held = follow.reply();
    let good = event(&["a", "b"], 5, &["a", "b", "c"], 6);
    let with = |edit: &dyn Fn(&mut Value)| {
        let mut changed = good.clone();
        edit(&mut changed);
        changed.to_string()
    };
    let cases = [
        // An older Mac's event: no revision it starts from, no change set.
        r#"{"event":"personal-changed","personal_revision":6}"#.to_string(),
        // One was lost: it starts from a revision the phone does not hold.
        event(&["a", "b", "c"], 6, &["a", "b", "c", "d"], 7).to_string(),
        // It starts below the revision held and ends above it.
        event(&["a"], 4, &["a", "b", "c"], 6).to_string(),
        // The Mac could not say the change as rows (a group, a profile, a pin changed).
        with(&|event| {
            event.as_object_mut().unwrap().remove("workspaces");
        }),
        // A part a newer Mac added.
        with(&|event| event["groups"] = json!({"placed": []})),
        with(&|event| event["workspaces"]["under"] = json!("g")),
        // The rows that result are not the ones the Mac says.
        with(&|event| event["workspaces"]["count"] = json!(9)),
        with(&|event| event["workspaces"]["order"] = json!("0000000000000000")),
        with(&|event| event["workspaces"]["placed"][0]["after"]["workspace_key"] = json!("zz")),
        // Not an event of the personal state, and not JSON.
        with(&|event| event["event"] = json!("tree-changed")),
        "not json".to_string(),
    ];
    for case in cases {
        assert_eq!(follow.apply(case.as_bytes()), Step::Reread, "{case}");
        assert_eq!(follow.reply(), held, "the reply held changed: {case}");
        assert_eq!(follow.revision(), 5);
    }
    // The good one still applies after all of them.
    assert_eq!(applied(follow.apply(good.to_string().as_bytes())), reply(&["a", "b", "c"], 6));
}

#[test]
fn a_reply_whose_rows_a_change_set_cannot_apply_to_is_not_followed() {
    let load = |reply: Value| PersonalFollow::load(reply.to_string().as_bytes());
    assert!(load(reply(&["a", "b"], 1)).is_some());
    assert!(load(reply(&[], 1)).is_some());
    // The bare data, as a client without the `ok` wrapper holds it.
    assert!(load(reply(&["a"], 1)["data"].clone()).is_some());

    let mut twice = reply(&["a", "a"], 1);
    assert!(load(twice.clone()).is_none(), "one key twice");
    twice["data"]["workspaces"][1]["workspace_key"] = json!("b");
    assert!(load(twice).is_some());
    let mut off = reply(&["a", "b"], 1);
    off["data"]["workspaces"][1]["index"] = json!(5);
    assert!(load(off).is_none(), "a row not at its index");
    let mut keyless = reply(&["a"], 1);
    keyless["data"]["workspaces"][0].as_object_mut().unwrap().remove("session_id");
    assert!(load(keyless).is_none(), "a row without a key");
    let mut unversioned = reply(&["a"], 1);
    unversioned["data"].as_object_mut().unwrap().remove("personal_revision");
    assert!(load(unversioned).is_none(), "no revision");
    assert!(load(json!({"ok": false, "error": "no"})).is_none());
    assert!(
        load(json!({"ok": true, "data": {"unchanged": true, "personal_revision": 1}})).is_none()
    );
    assert!(PersonalFollow::load(b"not json").is_none());
}

/// The parts of the reply the change set does not name (the registry, the other tables) stay as
/// read: the phone sends `registry_id` back as `known`.
#[test]
fn the_rest_of_the_reply_stays_as_read() {
    let mut whole = reply(&["a"], 1);
    whole["data"]["groups"] = json!([{"id": "g1", "name": "Work", "index": 0}]);
    whole["data"]["from_a_newer_mac"] = json!({"kept": true});
    let mut follow = PersonalFollow::load(whole.to_string().as_bytes()).unwrap();
    let now = applied(follow.apply(event(&["a"], 1, &["a", "b"], 2).to_string().as_bytes()));
    assert_eq!(now["data"]["registry_id"], "reg");
    assert_eq!(now["data"]["groups"], whole["data"]["groups"]);
    assert_eq!(now["data"]["from_a_newer_mac"], whole["data"]["from_a_newer_mac"]);
    assert_eq!(now["id"], "r1");
    assert_eq!(now["data"]["personal_revision"], 2);
}

fn pins(entries: &[(&str, &str)]) -> Vec<Value> {
    entries
        .iter()
        .map(|(workspace, profile)| {
            json!({"session_id": "s", "workspace_key": workspace, "profile": profile})
        })
        .collect()
}

/// A workspace the Mac app adds is pinned to its window's room too: the event carries the pins'
/// change set beside the rows', and both go into the reply held.
#[test]
fn an_add_with_its_pin_applies_both() {
    let mut follow = follow(&["a"], 7);
    let mut event = event(&["a"], 7, &["a", "b"], 9);
    event["pins"] =
        cmux_layout_reducer::personal_pins::changes(&[], &pins(&[("b", "work")])).unwrap();
    let reply = applied(follow.apply(event.to_string().as_bytes()));
    assert_eq!(reply["data"]["pins"], json!(pins(&[("b", "work")])));
    assert_eq!(reply["data"]["workspaces"], json!(rows(&["a", "b"])));
    assert_eq!(reply["data"]["personal_revision"], json!(9));
    assert_eq!(follow.revision(), 9);
}

/// A pins' change set that does not fit the pins held is a whole read, and nothing of the event
/// went in: not its rows either.
#[test]
fn pins_that_do_not_fit_are_a_whole_read_and_change_nothing() {
    let mut follow = follow(&["a"], 7);
    let before = follow.reply();
    let mut event = event(&["a"], 7, &["a", "b"], 9);
    // The sender starts from a pin this reply does not hold.
    event["pins"] = cmux_layout_reducer::personal_pins::changes(
        &pins(&[("a", "work")]),
        &pins(&[("a", "work"), ("b", "work")]),
    )
    .unwrap();
    assert_eq!(follow.apply(event.to_string().as_bytes()), Step::Reread);
    assert_eq!(follow.reply(), before);
    assert_eq!(follow.revision(), 7);
}
