//! `sidebar_metrics` through the C ABI: a row's columns, the rail's ticks and a row's height, each
//! answer worked out from the Swift (`SidebarColumns`, `SidebarRailLayout`, `SidebarLayoutMetrics`).

use cmux_layout_reducer_ffi::{ERR_INVALID, OK, cmux_layout_reducer_json};
use serde_json::{Value, json};
use std::ffi::CStr;

fn call(request: &[u8]) -> (i32, Option<Value>) {
    let op: &CStr = c"sidebar_metrics";
    let mut output = vec![0u8; 1 << 16];
    let mut len = 0usize;
    let code = unsafe {
        cmux_layout_reducer_json(
            request.as_ptr(),
            request.len(),
            op.as_ptr(),
            output.as_mut_ptr(),
            output.len(),
            &mut len,
        )
    };
    let body =
        (code == OK).then(|| serde_json::from_slice(&output[..len]).expect("answer is JSON"));
    (code, body)
}

fn ask(request: Value) -> Value {
    let (code, body) = call(request.to_string().as_bytes());
    assert_eq!(code, OK, "{request}");
    body.expect("reply")
}

#[test]
fn columns_answer_as_the_swift_did() {
    let columns = json!({"rowWidth": 200, "comfortable": false});
    let lines = ask(json!({"rule": "columns", "columns": columns, "query": "lines", "height": 28}));
    assert_eq!(lines["lead"], 8.0);
    assert_eq!(lines["text"], 8.0, "no leading mark: text starts on lead");
    assert_eq!(lines["iconFrame"], json!({"x": 8.0, "y": 6.0, "width": 16.0, "height": 16.0}));
    let end = ask(
        json!({"rule": "columns", "columns": columns, "query": "text_end", "trailingMarks": 2}),
    );
    assert_eq!(end["value"], 152.0);
    let badge =
        ask(json!({"rule": "columns", "columns": columns, "query": "trailing_frame_before",
                           "edge": 192, "centerY": 10, "width": 30, "height": 12}));
    assert_eq!(badge["frame"], json!({"x": 162.0, "y": 4.0, "width": 30.0, "height": 12.0}));
    let edge = ask(json!({"rule": "columns", "columns": columns, "query": "trailing_edge_before",
                          "frame": badge["frame"]}));
    assert_eq!(edge["value"], 152.0);
}

#[test]
fn the_rail_and_row_heights_answer_as_the_swift_did() {
    let rail = ask(json!({"rule": "rail", "top": 40, "available": 600,
        "groups": [[{"target": "a"}, {"target": "b", "isSelected": true}], [], [{"target": "c"}]]}));
    let ys: Vec<f64> = rail["ticks"]
        .as_array()
        .expect("ticks")
        .iter()
        .map(|t| t["rect"]["y"].as_f64().expect("y"))
        .collect();
    assert_eq!(ys, [42.0, 48.0, 62.0]);
    assert_eq!(rail["scale"], 1.0);
    let heights = ask(
        json!({"rule": "row_height", "metrics": {"rowHeight": 28, "rowHeightWithSubtitle": 44},
        "rows": [{}, {"detail": true, "meta": true}, {"statusLines": 2, "progress": true}]}),
    );
    assert_eq!(heights["heights"], json!([28.0, 60.0, 68.0]));
    assert_eq!(heights["statusHeights"], json!([0.0, 0.0, 40.0]));
}

#[test]
fn a_request_without_a_known_rule_is_refused() {
    assert_eq!(call(br#"{"rule":"nope"}"#).0, ERR_INVALID);
    assert_eq!(call(b"not json").0, ERR_INVALID);
}
