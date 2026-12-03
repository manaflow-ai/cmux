//! The document drag's drop rules must reach the app through the shipped JSON ABI, not only Rust unit tests.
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

fn slot(key: &str, parent: Option<&str>, y: f64, kind: &str) -> Value {
    json!({"key": key, "item": if kind == "section" { None } else { Some(key) }, "section": "s",
        "parent": parent, "frame": {"x": 0, "y": y, "width": 200, "height": 20}, "kind": kind})
}

fn slots() -> Value {
    json!([
        slot("s", None, 0.0, "section"),
        slot("w1", None, 20.0, "row"),
        slot("g1", None, 40.0, "group"),
        slot("m1", Some("g1"), 60.0, "row"),
    ])
}

#[test]
fn hit_beside_and_edge_y_answer_through_the_json_abi() {
    let hit = ask(c"window_sidebar_doc_drag_hit", json!({"slots": slots(), "x": 100, "y": 25}));
    assert_eq!(hit["hit"]["target"], json!({"section": "s", "before": "w1"}));
    let into = ask(c"window_sidebar_doc_drag_hit", json!({"slots": slots(), "x": 100, "y": 50}));
    assert_eq!(into["hit"]["target"], json!({"section": "s", "parent": "g1"}));

    let acceptance = json!({"w1": {"before": true, "after": true}, "m1": {"refusal": "nesting"}});
    let beside = ask(
        c"window_sidebar_doc_drag_beside",
        json!({"slots": slots(), "acceptance": acceptance, "key": "w1", "after": true}),
    );
    assert_eq!(beside["hit"]["target"], json!({"section": "s", "after": "w1"}));
    let refused = ask(
        c"window_sidebar_doc_drag_beside",
        json!({"slots": slots(), "acceptance": acceptance, "key": "m1", "after": false}),
    );
    assert_eq!(refused["hit"], Value::Null);

    let edge = ask(
        c"window_sidebar_doc_drag_edge_y",
        json!({"slots": slots(), "top": 61, "bottom": 81, "x": 100, "movingUp": true, "gapY": 80, "gapHeight": 20}),
    );
    assert_eq!(edge["y"], json!(61.0));
}

#[test]
fn malformed_facts_are_refused() {
    assert_eq!(call(b"{\"slots\": 3}", c"window_sidebar_doc_drag_hit").0, ERR_INVALID);
}
