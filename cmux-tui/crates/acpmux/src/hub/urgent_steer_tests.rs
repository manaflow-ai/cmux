use super::carries_blocker;
use serde_json::json;

#[test]
fn a_notice_with_a_blocker_thread_is_urgent() {
    let p = json!({"kind": "inbox_notice", "threads": [{"blocker": false}, {"blocker": true}]});
    assert!(carries_blocker(Some(&p)));
}

#[test]
fn a_notice_without_one_is_not() {
    let p = json!({"kind": "inbox_notice", "threads": [{"blocker": false}]});
    assert!(!carries_blocker(Some(&p)));
    assert!(!carries_blocker(None));
}

/// What the agent reads after the stop for an unread blocker names acpmux, never the person
/// (Leo, 2026-12-01: "you guys need to fix the message so it doesnt look like "I" have
/// personally told you to stop.").
#[test]
fn the_stop_for_an_unread_blocker_names_acpmux_not_the_person() {
    let note = crate::claude_stdio::cut_note(&super::step_cause());
    assert!(note.contains("came from acpmux stopping your current step"), "{note}");
    assert!(note.contains("not from the person"), "{note}");
    assert!(note.contains("no one asked you to stop or to wait"), "{note}");
    assert!(!note.to_lowercase().contains("user"), "{note}");
}
