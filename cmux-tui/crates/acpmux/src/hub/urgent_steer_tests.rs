use super::{carries_blocker, waits_for_tool};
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

#[test]
fn a_tool_call_in_flight_defers_the_stop_to_its_end() {
    // 2026-12-06 05:20:00Z: a blocker notice unread for 120 s cut a running
    // repo_publish, and the agent read the cut as the person stopping it.
    let mut doing = crate::hub::activity::TurnActivity::default();
    assert!(!waits_for_tool(&doing, &[]), "a model request with no call in flight may be stopped");
    doing.open_tools.insert("toolu_publish".into());
    assert!(waits_for_tool(&doing, &[]), "a running call is never cut for a steer");
    let asked = json!({"toolCall": {"toolCallId": "toolu_publish"}});
    assert!(
        !waits_for_tool(&doing, &[("r".into(), asked)]),
        "a call that only waits on the person's permission has not started"
    );
}
