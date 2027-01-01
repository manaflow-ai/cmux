//! The app must receive the notification routing decisions through the shipped JSON ABI.
use cmux_layout_reducer_ffi::{OK, cmux_layout_reducer_json};
use serde_json::{Value, json};
use std::ffi::CStr;

fn call(operation: &CStr, facts: Value) -> Value {
    let request = serde_json::to_vec(&facts).unwrap();
    let mut output = [0_u8; 4096];
    let mut written = 0_usize;
    // SAFETY: request and output remain live for the call; each pointer has its stated length,
    // the operation is NUL-terminated, and written is a valid exclusive output pointer.
    let code = unsafe {
        cmux_layout_reducer_json(
            request.as_ptr(),
            request.len(),
            operation.as_ptr(),
            output.as_mut_ptr(),
            output.len(),
            &mut written,
        )
    };
    assert_eq!(code, OK);
    serde_json::from_slice(&output[..written]).unwrap()
}

#[test]
fn a_strip_click_reads_its_pane_and_a_drag_reads_nothing() {
    let click = json!({"down": [10.0, 10.0], "at": [10.0, 10.0], "distance": 4.0,
        "targetCurrent": true, "paneReady": true});
    assert_eq!(
        call(c"window_notification_routing_press_release", click),
        json!({"holdEnds": true, "click": "pane"})
    );
    let drag = json!({"down": [10.0, 10.0], "at": [54.0, -110.0], "distance": 4.0,
        "targetCurrent": true, "paneReady": true});
    assert_eq!(
        call(c"window_notification_routing_press_release", drag),
        json!({"holdEnds": false, "click": "none"})
    );
}

#[test]
fn a_held_tab_is_no_look_and_approvals_route() {
    let pass = call(
        c"window_notification_routing_view_pass",
        json!({"all": ["moved"], "holds": ["moved"], "previous": []}),
    );
    assert_eq!(pass["looked"], json!([]));
    assert_eq!(pass["next"], json!(["moved"]));
    let approval = call(
        c"window_notification_routing_approval",
        json!({"approval": {"hasTab": true, "hasAnswerer": true, "fromAgent": true,
            "warning": true, "hasSession": true, "onLocalHost": true},
            "marker": [5, false], "id": 5, "banner": "hand-approval.x", "handsWired": true,
            "answered": true}),
    );
    assert_eq!(
        approval,
        json!({"applies": "read", "stillUnread": false, "route": "hand", "step": "acknowledge"})
    );
}
