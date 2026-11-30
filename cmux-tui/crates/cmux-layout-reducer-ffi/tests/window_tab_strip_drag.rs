//! The tab strip drag rules must reach the app through the shipped JSON ABI, not only Rust unit tests.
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
fn tab_strip_drag_ops_answer_through_the_abi() {
    let past = ask(
        c"window_tab_strip_drag_past_tear_off",
        json!({"x": 10, "y": -30, "width": 200, "height": 30, "distance": 20}),
    );
    assert_eq!(past["past"], true);
    let limit = ask(
        c"window_tab_strip_drag_trailing_limit",
        json!({"isPinned": false, "regionEnd": 100, "viewportEnd": 400}),
    );
    assert_eq!(limit["limit"], 400.0);
    let held = ask(
        c"window_tab_strip_drag_held_index",
        json!({"index": 2, "currentIndex": 0, "groupChanged": false, "otherWidths": [100, 200, 100],
            "draggedWidth": 100, "contentX": 15, "lastMoveX": 0, "reorderThreshold": 16, "maxWidth": 200}),
    );
    assert_eq!(held["index"], 0);
    let speed = ask(
        c"window_tab_strip_drag_autoscroll_speed",
        json!({"local": 10, "band": 0, "edge": 40, "viewportWidth": 300, "gain": 0.5}),
    );
    assert_eq!(speed["speed"], -15.0);
    let ids = ask(
        c"window_tab_strip_drag_reordered_ids",
        json!({"ids": ["a", "b", "c"], "id": "a", "index": 2}),
    );
    assert_eq!(ids["ids"], json!(["b", "c", "a"]));
    assert_eq!(call(b"{\"ids\": 3}", c"window_tab_strip_drag_reordered_ids").0, ERR_INVALID);
}
