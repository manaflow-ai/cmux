use super::{URGENT_STEER_NOTE, carries_blocker, running_calls};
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

/// The call the step stop killed (2026-12-05 03:42Z): a coordinator's foreground shell note,
/// 120 s in when a page's blocker steer came due. A running shell is moved to the background,
/// never stopped. `FOREGROUND_WORK` lists it by id once its Bash call came (`foreground_work.rs`).
#[test]
fn a_running_shell_is_moved_not_stopped() {
    let answer = json!({"work": [{"toolCallId": "toolu_incident_note", "runningMs": 120_002}]});
    assert_eq!(running_calls(&answer), vec!["toolu_incident_note".to_owned()]);
}

#[test]
fn a_step_with_nothing_running_is_left_to_the_stop() {
    // A model request that never ends: no call to move, so the step is stopped as before.
    assert!(running_calls(&json!({"work": []})).is_empty());
    assert!(running_calls(&json!({})).is_empty());
}

#[test]
fn the_note_names_the_rule_and_what_claude_code_says() {
    assert!(URGENT_STEER_NOTE.starts_with("[acpmux urgent-steer]"));
    for said in
        ["manually backgrounded by user", "The user doesn't want to proceed", "not a person"]
    {
        assert!(URGENT_STEER_NOTE.contains(said), "{said}");
    }
}
