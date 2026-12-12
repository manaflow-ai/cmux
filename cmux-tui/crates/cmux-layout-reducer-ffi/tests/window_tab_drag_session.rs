//! The tab drag session rules must reach the app through the shipped JSON ABI, not only Rust unit tests.
use cmux_layout_reducer_ffi::{ERR_INVALID, OK, cmux_layout_reducer_json};
use serde_json::{Value, json};
use std::ffi::CStr;

fn call(request: &[u8], operation: &CStr) -> (i32, Vec<u8>) {
    let mut output = [0_u8; 16384];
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
    (code, output[..written].to_vec())
}

fn ask(operation: &CStr, facts: Value) -> Value {
    let request = serde_json::to_vec(&facts).unwrap();
    let (code, output) = call(&request, operation);
    assert_eq!(code, OK);
    serde_json::from_slice(&output).unwrap()
}

#[test]
fn tab_drag_session_ops_answer_through_the_abi() {
    let velocity = ask(
        c"window_tab_drag_session_sample_velocity",
        json!({"previous": {"dx": 0, "dy": 0}, "last": {"x": 0, "y": 0, "time": 1.0},
            "now": {"x": 10, "y": -20, "time": 1.1}}),
    );
    assert!((velocity["velocity"]["dx"].as_f64().unwrap() - 60.0).abs() < 1e-9);
    let release = ask(
        c"window_tab_drag_session_release_velocity",
        json!({"velocity": {"dx": 5, "dy": 6}, "last": {"x": 0, "y": 0, "time": 1.0}, "time": 2.0}),
    );
    assert_eq!(release["velocity"], json!({"dx": 0.0, "dy": 0.0}));
    let commit =
        ask(c"window_tab_drag_session_commit_path", json!({"item": "group", "outcome": "newDock"}));
    assert_eq!(commit["commit"], "springs");
    let slot = ask(
        c"window_tab_drag_session_gap_slot",
        json!({"last": {"newWorkspace": {"resolves": true}}}),
    );
    assert_eq!(slot["slot"], "gap");
    assert_eq!(ask(c"window_tab_drag_session_gap_slot", json!({}))["slot"], "none");
    let refuses = ask(
        c"window_tab_drag_session_refuses_generic",
        json!({"ok": false, "outcome": "strip", "shownBefore": 2, "shownNow": 2}),
    );
    assert_eq!(refuses["refuses"], true);
    let restores = ask(
        c"window_tab_drag_session_restores_early_reveal",
        json!({"ok": false, "revealedEarly": true, "hasRevealedFrom": true, "showsLanded": true, "fromExists": true}),
    );
    assert_eq!(restores["restores"], true);
    let reveals =
        ask(c"window_tab_drag_session_reveals_landed", json!({"landedOnOtherMachine": true}));
    assert_eq!(reveals["reveals"], false);
    assert_eq!(call(b"{\"item\": 3}", c"window_tab_drag_session_commit_path").0, ERR_INVALID);
}
