//! The sidebar list drag rules must reach the app through the shipped JSON ABI, not only Rust unit tests.
use cmux_layout_reducer_ffi::{ERR_INVALID, OK, cmux_layout_reducer_json};
use serde_json::{Value, json};
use std::ffi::CStr;

fn call(request: &[u8], operation: &CStr) -> (i32, Vec<u8>) {
    let mut output = vec![0_u8; 16384];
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
    output.truncate(written);
    (code, output)
}

fn ask(operation: &CStr, facts: Value) -> Value {
    let request = serde_json::to_vec(&facts).unwrap();
    let (code, output) = call(&request, operation);
    assert_eq!(code, OK);
    serde_json::from_slice(&output).unwrap()
}

fn rect(x: f64, y: f64, width: f64, height: f64) -> Value {
    json!({"x": x, "y": y, "width": width, "height": height})
}

#[test]
fn sidebar_list_drag_ops_answer_through_the_abi() {
    let probe = ask(
        c"window_sidebar_list_drag_probe",
        json!({"card": rect(0.0, 100.0, 200.0, 90.0), "headHeight": 30, "y": 10, "lastY": 20, "movingUp": false}),
    );
    assert_eq!(probe["card"], rect(0.0, 100.0, 200.0, 30.0));
    assert_eq!(
        (probe["movingUp"].clone(), probe["leading"].clone(), probe["centre"].clone()),
        (json!(true), json!(100.0), json!(115.0))
    );
    let edge = ask(
        c"window_sidebar_list_drag_probe_edge",
        json!({"usedCentre": false, "movingUp": false, "centre": 115, "leading": 130, "baseY": 115, "rowY": 100, "rowHeight": 30}),
    );
    assert_eq!(
        (edge["edge"].clone(), edge["displayY"].clone(), edge["fraction"].clone()),
        (json!("bottom"), json!(130.0), json!(0.5))
    );
    let point = ask(
        c"window_sidebar_list_drag_doc_point",
        json!({"restCentred": true, "pointerY": 200, "grabOffsetY": 20, "rest": rect(0.0, 0.0, 200.0, 30.0), "liftHeight": 40, "probeMidY": 9}),
    );
    assert_eq!(point["y"], 200.0);
    let home = ask(
        c"window_sidebar_list_drag_over_home",
        json!({"displayY": 130, "rest": rect(0.0, 100.0, 200.0, 30.0)}),
    );
    assert_eq!(home["home"], false);
    let keeps = ask(
        c"window_sidebar_list_drag_keeps_gap",
        json!({"hitAccepted": false, "hadDocTarget": true, "showsGap": true}),
    );
    assert_eq!(keeps["keeps"], true);
    let lift = ask(
        c"window_sidebar_list_drag_lift",
        json!({"row": rect(28.0, 50.0, 180.0, 30.0), "inset": 8, "liftedRows": 1, "stacked": false, "shown": 0, "dragged": 1}),
    );
    assert_eq!(lift, json!({"rest": rect(8.0, 50.0, 200.0, 30.0), "morphs": true, "count": 1}));
    let morph = ask(
        c"window_sidebar_list_drag_morph",
        json!({"old": rect(8.0, 90.0, 200.0, 30.0), "shape": rect(0.0, 0.0, 100.0, 60.0), "rest": false, "groupStepIn": null,
            "inset": 8, "pointerX": 50, "pointerY": 100, "grabOffsetX": 40, "grabOffsetY": 10}),
    );
    assert_eq!(
        morph["morph"],
        json!({"frame": rect(30.0, 80.0, 100.0, 60.0), "grabOffsetX": 20.0, "grabOffsetY": 20.0})
    );
    let under = ask(
        c"window_sidebar_list_drag_under_card",
        json!({"frame": rect(0.0, 127.0, 200.0, 30.0), "cards": [rect(0.0, 100.0, 200.0, 30.0)]}),
    );
    assert_eq!(under["under"], true);
    let rows = ask(
        c"window_sidebar_list_drag_look_rows",
        json!({"withViews": [4], "rowTops": [0, 30, 60, 90, 120], "realizeTop": 60, "realizeBottom": 61}),
    );
    assert_eq!(rows["rows"], json!([2, 4]));
    let same = ask(
        c"window_sidebar_list_drag_same_frame",
        json!({"frame": rect(10.0, 20.0, 100.0, 30.0), "other": rect(10.5, 19.5, 100.5, 29.5)}),
    );
    assert_eq!(same["same"], true);
    assert_eq!(call(b"{\"cards\": 3}", c"window_sidebar_list_drag_under_card").0, ERR_INVALID);
    assert_eq!(call(b"{}", c"window_sidebar_list_drag_nope").0, ERR_INVALID);
}
