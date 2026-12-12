//! The group drag's drop rules must reach the app through the shipped JSON ABI, not only Rust unit tests.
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

fn row(kind: &str, y: f64, group: Option<&str>, index: i64) -> Value {
    json!({"kind": kind, "keyGroup": if kind == "group" { group } else { None }, "y": y, "height": 20,
        "section": "pinned", "group": group, "siblingIndex": index})
}

fn base() -> Value {
    json!([
        row("section", 0.0, None, 0),
        row("workspace", 26.0, None, 0),
        row("group", 52.0, Some("g"), 1),
        row("workspace", 74.0, Some("g"), 0),
        row("workspace", 98.0, Some("g"), 0),
        row("workspace", 124.0, None, 2),
        row("workspace", 150.0, None, 3),
    ])
}

#[test]
fn blocks_drop_and_plan_answer_through_the_json_abi() {
    let blocks =
        ask(c"window_sidebar_group_drag_blocks", json!({"rows": base()}))["blocks"].clone();
    assert_eq!(blocks.as_array().unwrap().len(), 5);
    assert_eq!(blocks[2]["range"], json!({"lower": 52.0, "upper": 118.0}));

    let drop = ask(c"window_sidebar_group_drag_external_drop", json!({"blocks": blocks, "y": 74}));
    assert_eq!(
        drop["drop"],
        json!({"kind": "newWorkspace", "section": "pinned", "group": null, "index": 1})
    );

    let plan = ask(
        c"window_sidebar_group_drag_plan",
        json!({"blocks": blocks, "groupTop": 52, "card": 60, "lead": 6, "trail": 6,
            "allowed": [false, true, false, false, true, false], "cardCentre": 1000}),
    );
    assert_eq!(plan["origin"], 2);
    assert_eq!(plan["allowed"], json!([false, true, true, false, true, false]));
    assert_eq!(plan["gap"], 66.0);
    assert_eq!(plan["tops"], json!([0.0, 26.0, 52.0, 124.0, 150.0, 176.0]));
    assert_eq!(plan["slot"], 4);
}

#[test]
fn card_height_cuts_a_tall_group_and_an_empty_list_has_no_drop() {
    let rows: Vec<Value> = [(100, 128), (130, 158), (160, 188), (190, 218), (220, 248), (250, 278)]
        .iter()
        .map(|(lower, upper)| json!({"lower": lower, "upper": upper}))
        .collect();
    let answer = ask(
        c"window_sidebar_group_drag_card_height",
        json!({"rows": rows, "top": 100, "full": 178}),
    );
    assert_eq!(answer["height"], 118.0);
    let none = ask(c"window_sidebar_group_drag_external_drop", json!({"blocks": [], "y": 5}));
    assert_eq!(none["drop"], Value::Null);
}

#[test]
fn a_malformed_request_is_invalid() {
    assert_eq!(call(b"{\"rows\": 3}", c"window_sidebar_group_drag_blocks").0, ERR_INVALID);
}
