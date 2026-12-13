use super::*;

fn caller(verified_app: bool) -> Caller {
    Caller { verified_app, peer_pid: None, peer_token: None }
}

#[test]
fn stop_and_spotlight_are_open_to_local_callers_and_resume_needs_the_app() {
    let stop = json!({"action": "stop", "session": "s1"});
    let spotlight = json!({"action": "spotlight", "session": "s1"});
    let resume = json!({"action": "resume", "session": "s1"});
    assert!(computer_use_session(&caller(false), &stop).is_ok());
    assert!(computer_use_session(&caller(false), &spotlight).is_ok());
    let refused = computer_use_session(&caller(false), &resume).unwrap_err();
    assert_eq!(refused.code, ORIGIN_FORBIDDEN);
    assert!(computer_use_session(&caller(true), &resume).is_ok());
}

/// Show Window (the menu bar's `raise_window`) brings the agent's app to
/// the front: the cmux app may ask, another local connection may not.
#[test]
fn raise_window_needs_the_app() {
    let raise = json!({"action": "raise_window", "session": "s1"});
    assert!(computer_use_session(&caller(true), &raise).is_ok());
    let refused = computer_use_session(&caller(false), &raise).unwrap_err();
    assert_eq!(refused.code, ORIGIN_FORBIDDEN);
}

#[test]
fn a_session_and_a_known_action_are_required() {
    for params in [
        json!({"action": "stop"}),
        json!({"action": "stop", "session": ""}),
        json!({"action": "stop", "session": "x".repeat(257)}),
        json!({"action": "end", "session": "s1"}),
    ] {
        assert_eq!(computer_use_session(&caller(true), &params).unwrap_err().code, "bad_request");
    }
}

#[test]
fn iphone_mirroring_is_the_verified_apps_only_and_names_a_known_op() {
    let window = json!({"op": "window"});
    assert!(computer_use_iphone_mirroring(&caller(true), &window).is_ok());
    assert!(
        computer_use_iphone_mirroring(&caller(true), &json!({"op": "perform", "steps": []}))
            .is_ok()
    );
    let refused = computer_use_iphone_mirroring(&caller(false), &window).unwrap_err();
    assert_eq!(refused.code, ORIGIN_FORBIDDEN);
    for params in [json!({}), json!({"op": "delete"})] {
        assert_eq!(
            computer_use_iphone_mirroring(&caller(true), &params).unwrap_err().code,
            "bad_request"
        );
    }
}

#[test]
fn iphone_bluetooth_is_the_verified_apps_only_and_names_a_known_op() {
    for op in ["start", "connect", "write", "capture"] {
        assert!(computer_use_iphone_bluetooth(&caller(true), &json!({ "op": op })).is_ok());
    }
    let connect = json!({"op": "connect", "address": "AA:BB:CC:DD:EE:FF"});
    let refused = computer_use_iphone_bluetooth(&caller(false), &connect).unwrap_err();
    assert_eq!(refused.code, ORIGIN_FORBIDDEN);
    for params in [json!({}), json!({"op": "pair"}), json!({"op": "window"})] {
        assert_eq!(
            computer_use_iphone_bluetooth(&caller(true), &params).unwrap_err().code,
            "bad_request"
        );
    }
}
