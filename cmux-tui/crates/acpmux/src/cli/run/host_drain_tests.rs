use super::*;

#[test]
fn to_is_auto_or_another_machine() {
    assert_eq!(to_of("auto", "old").unwrap(), hd::To::Auto);
    assert_eq!(to_of("", "old").unwrap(), hd::To::Auto);
    assert_eq!(to_of("new", "old").unwrap(), hd::To::Peer("new".into()));
    assert!(to_of("old", "old").unwrap_err().to_string().contains("being emptied"));
}

#[test]
fn only_a_chat_with_something_running_is_asked_what_a_move_interrupts() {
    assert!(!asks(&json!({"bgTasksRunning": 0, "workingBelow": false})));
    assert!(asks(&json!({"bgTasksRunning": 1})));
    assert!(asks(&json!({"workingBelow": true})));
    assert!(asks(&json!({"subagentsRunning": 1})));
}

#[test]
fn an_answer_is_kept_only_when_it_names_the_interrupts_schema() {
    assert!(interrupts_of(json!({"schema": "acpmux.move-interrupts.v1", "lines": []})).is_some());
    assert!(interrupts_of(json!({"schema": "other"})).is_none());
    assert!(interrupts_of(json!({})).is_none());
}

#[test]
fn a_machine_s_roles_are_read_by_its_name_or_alias() {
    let reg = json!({"machines": {
        "mini-3": {"aliases": ["Box-3.local"], "roles": ["ci", "broker"]},
        "mini-4": {"roles": ["archive"]}}});
    assert_eq!(roles(Some(&reg), "mini-3"), ["ci", "broker"]);
    assert_eq!(roles(Some(&reg), "box-3"), ["ci", "broker"]);
    assert!(roles(Some(&reg), "mini-9").is_empty());
    assert!(roles(None, "mini-3").is_empty());
}

#[test]
fn a_drain_s_receipts_are_those_of_its_machine_since_its_hold() {
    let log = [
        json!({"kind": "move", "host": "mini-3", "atMs": 50, "sessionId": "early"}),
        json!({"kind": "move", "host": "Mini-3.local", "atMs": 150, "sessionId": "a"}),
        json!({"kind": "move", "host": "mini-4", "atMs": 160, "sessionId": "other"}),
        json!({"kind": "report", "host": "mini-3", "atMs": 170}),
    ]
    .map(|v| v.to_string())
    .join("\n");
    let got = receipts_in(&format!("{log}\nnot json\n"), "mini-3", 100);
    assert_eq!(got.len(), 1);
    assert_eq!(got[0]["sessionId"], "a");
}
