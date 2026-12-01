//! The read ledger's rules, each branch the app's `CloudService` held in Swift before.

use super::*;

fn ids(names: &[&str]) -> Vec<String> {
    names.iter().map(|n| (*n).to_owned()).collect()
}

#[test]
fn tickets_grow_and_only_one_record_reads_are_outstanding() {
    let mut ledger = Ledger::default();
    let list = ledger.begin(None);
    let status = ledger.begin(Some("m".into()));
    assert_eq!((list, status), (1, 2));
    assert_eq!(ledger.outstanding.len(), 1);
    assert!(ledger.finish(list, false).is_empty(), "a list ticket is ordering only");
    assert_eq!(ledger.outstanding.len(), 1);
    ledger.finish(status, false);
    assert!(ledger.outstanding.is_empty());
}

#[test]
fn an_older_record_never_lands_after_a_newer_one() {
    let mut ledger = Ledger::default();
    let older = ledger.begin(None);
    let newer = ledger.begin(None);
    assert!(ledger.admit("m", newer));
    assert!(!ledger.admit("m", older));
    assert!(!ledger.admit("m", newer), "the same read lands once");
    assert!(ledger.admit("other", older), "another machine holds its own read");
}

#[test]
fn an_omission_is_confirmed_by_the_machines_own_record() {
    let mut ledger = Ledger::default();
    let list = ledger.begin(None);
    assert_eq!(ledger.omit(list, &ids(&["m"]), false), ids(&["m"]));
    assert!(ledger.deferred.is_empty());
}

#[test]
fn a_later_read_that_saw_the_machine_retires_the_omission() {
    let mut ledger = Ledger::default();
    let list = ledger.begin(None);
    let status = ledger.begin(Some("m".into()));
    assert!(ledger.admit("m", status));
    assert!(ledger.omit(list, &ids(&["m"]), false).is_empty());
    assert!(ledger.deferred.is_empty());
}

#[test]
fn a_newer_status_read_of_the_same_machine_holds_the_omission_until_it_finishes() {
    let mut ledger = Ledger::default();
    let list = ledger.begin(None);
    let status = ledger.begin(Some("m".into()));
    assert!(ledger.omit(list, &ids(&["m"]), false).is_empty());
    assert_eq!(ledger.deferred.get("m"), Some(&list));
    // The status read failed (never admitted): its finish releases the omission.
    assert_eq!(ledger.finish(status, false), ids(&["m"]));
    assert!(ledger.deferred.is_empty());
}

#[test]
fn a_status_read_that_lands_first_retires_the_omission_at_finish() {
    let mut ledger = Ledger::default();
    let list = ledger.begin(None);
    let status = ledger.begin(Some("m".into()));
    assert!(ledger.omit(list, &ids(&["m"]), false).is_empty());
    assert!(ledger.admit("m", status));
    assert!(ledger.finish(status, false).is_empty());
    assert!(ledger.deferred.is_empty());
}

#[test]
fn an_older_status_read_or_another_machines_never_delays_the_removal() {
    let mut ledger = Ledger::default();
    let older = ledger.begin(Some("m".into()));
    let list = ledger.begin(None);
    let _other = ledger.begin(Some("n".into()));
    assert_eq!(ledger.omit(list, &ids(&["m"]), false), ids(&["m"]));
    assert!(ledger.finish(older, false).is_empty());
}

#[test]
fn the_latest_omission_is_the_one_kept() {
    let mut ledger = Ledger::default();
    let first = ledger.begin(None);
    let status = ledger.begin(Some("m".into()));
    let second = ledger.begin(None);
    let newest = ledger.begin(Some("m".into()));
    assert!(ledger.omit(first, &ids(&["m"]), false).is_empty());
    assert!(ledger.omit(second, &ids(&["m"]), false).is_empty());
    assert_eq!(ledger.deferred.get("m"), Some(&second));
    assert!(ledger.finish(status, false).is_empty(), "newest still in flight");
    assert_eq!(ledger.finish(newest, false), ids(&["m"]));
    // A smaller omission after a larger one does not lower it.
    let mut ledger = Ledger::default();
    ledger.deferred.insert("m".into(), 5);
    ledger.outstanding.insert(9, "m".into());
    ledger.omit(3, &ids(&["m"]), false);
    assert_eq!(ledger.deferred.get("m"), Some(&5));
}

#[test]
fn nothing_is_confirmed_while_policy_turns_cloud_off() {
    let mut ledger = Ledger::default();
    let list = ledger.begin(None);
    assert!(ledger.omit(list, &ids(&["m"]), true).is_empty());
    assert_eq!(ledger.deferred.get("m"), Some(&list), "kept for when it is back");
    let status = ledger.begin(Some("x".into()));
    assert!(ledger.finish(status, true).is_empty());
    assert_eq!(ledger.omit(list, &[], false), ids(&["m"]));
}

#[test]
fn a_removed_machine_leaves_its_omission() {
    let mut ledger = Ledger::default();
    let list = ledger.begin(None);
    let _status = ledger.begin(Some("m".into()));
    ledger.omit(list, &ids(&["m"]), false);
    ledger.step(Event::Removed { machine: "m".into() });
    assert!(ledger.deferred.is_empty());
}

#[test]
fn reset_forgets_everything_but_the_ticket_counter() {
    let mut ledger = Ledger::default();
    let list = ledger.begin(None);
    let status = ledger.begin(Some("m".into()));
    ledger.admit("m", status);
    ledger.omit(list, &ids(&["n"]), true);
    ledger.step(Event::Reset);
    assert_eq!(ledger, Ledger { reads: 2, ..Ledger::default() });
    assert_eq!(ledger.begin(None), 3);
    assert!(ledger.admit("m", 1), "a dropped account's records no longer fence");
}

#[test]
fn the_wire_round_trips_state_and_answers() {
    let request: Request = serde_json::from_value(serde_json::json!({
        "event": {"event": "begin", "machine": "m"}
    }))
    .expect("request");
    let reply = serde_json::to_value(respond(request)).expect("reply");
    assert_eq!(reply["read"], 1);
    assert_eq!(reply["outstanding"], 1);
    assert_eq!(reply["state"]["outstanding"]["1"], "m");
    let request: Request = serde_json::from_value(serde_json::json!({
        "state": reply["state"],
        "event": {"event": "omit", "read": 1, "machines": ["m", "n"]}
    }))
    .expect("request");
    let reply = serde_json::to_value(respond(request)).expect("reply");
    assert_eq!(reply["confirm"], serde_json::json!(["m", "n"]));
    let request: Request = serde_json::from_value(serde_json::json!({
        "state": reply["state"],
        "event": {"event": "admit", "machine": "m", "read": 1}
    }))
    .expect("request");
    let reply = serde_json::to_value(respond(request)).expect("reply");
    assert_eq!(reply["admitted"], true);
    let request: Request = serde_json::from_value(serde_json::json!({
        "state": reply["state"], "event": {"event": "finish", "read": 1, "policyDisabled": false}
    }))
    .expect("request");
    let reply = serde_json::to_value(respond(request)).expect("reply");
    assert_eq!(reply["outstanding"], 0);
    assert!(reply.get("confirm").is_none());
    let request: Request = serde_json::from_value(serde_json::json!({
        "state": reply["state"], "event": {"event": "reset"}
    }))
    .expect("request");
    assert_eq!(serde_json::to_value(respond(request)).expect("reply")["state"]["reads"], 1);
}

#[test]
fn every_event_takes_the_apps_policy_flag() {
    for event in [
        serde_json::json!({"event": "begin", "machine": null, "policyDisabled": false}),
        serde_json::json!({"event": "admit", "machine": "m", "read": 1, "policyDisabled": false}),
        serde_json::json!({"event": "removed", "machine": "m", "policyDisabled": true}),
        serde_json::json!({"event": "reset", "policyDisabled": false}),
    ] {
        serde_json::from_value::<Event>(event.clone()).unwrap_or_else(|e| panic!("{event}: {e}"));
    }
}
