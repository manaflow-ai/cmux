//! Stateful split-tree layout operations through the app FFI JSON channel.

use cmux_layout_reducer_ffi::{ERR_BUFFER, ERR_INVALID, OK, cmux_layout_reducer_json};
use serde_json::Value;
use std::ffi::CString;

fn call(handle: &str, operation: &str, request: Value) -> (i32, Value) {
    let operation = CString::new(operation).unwrap();
    let request = serde_json::to_vec(&request).unwrap();
    let mut capacity = 4096;
    loop {
        let mut output = vec![0u8; capacity];
        let mut length = 0usize;
        let code = unsafe {
            cmux_layout_reducer_json(
                request.as_ptr(),
                request.len(),
                operation.as_ptr(),
                output.as_mut_ptr(),
                output.len(),
                &mut length,
            )
        };
        if code == ERR_BUFFER {
            capacity = length;
            continue;
        }
        let body = if code == OK {
            serde_json::from_slice(&output[..length]).unwrap()
        } else {
            Value::Null
        };
        // Keep every test handle unique so the process-global trees do not leak between cases.
        assert!(!handle.is_empty());
        return (code, body);
    }
}

fn root() -> Value {
    serde_json::json!({
        "split": "root",
        "axis": "horizontal",
        "ratio": 0.5,
        "a": {"pane": "left"},
        "b": {"pane": "right"}
    })
}

fn style() -> Value {
    serde_json::json!({
        "minimumPane": {"width": 10.0, "height": 10.0},
        "dividerThickness": 1.0,
        "dividerHitThickness": 7.0,
        "scale": 2.0
    })
}

fn new_request(handle: &str) -> Value {
    serde_json::json!({
        "handle": handle,
        "root": root(),
        "viewport": {"x": 0.0, "y": 0.0, "w": 1000.0, "h": 600.0},
        "style": style()
    })
}

#[test]
fn new_ratio_and_resize_return_incremental_changes() {
    let handle = "ffi-test-layout-tree-main";
    let (code, first) = call(handle, "layout_tree_new", new_request(handle));
    assert_eq!(code, OK);
    assert_eq!(first["panes"].as_array().unwrap().len(), 2);
    assert_eq!(first["dividers"].as_array().unwrap().len(), 1);
    assert_eq!(first["generation"], 0);
    assert_eq!(first["ops"]["frameApplies"], 2);

    let (code, unchanged) = call(
        handle,
        "layout_tree_set_ratio",
        serde_json::json!({"handle": handle, "split": "root", "ratio": 0.5}),
    );
    assert_eq!(code, OK);
    assert!(unchanged["panes"].as_array().unwrap().is_empty());
    assert!(unchanged["dividers"].as_array().unwrap().is_empty());
    assert_eq!(unchanged["generation"], 0);

    let (code, moved) = call(
        handle,
        "layout_tree_set_ratio",
        serde_json::json!({"handle": handle, "split": "root", "ratio": 0.7}),
    );
    assert_eq!(code, OK);
    assert_eq!(moved["panes"].as_array().unwrap().len(), 2);
    assert_eq!(moved["dividers"].as_array().unwrap().len(), 1);
    assert_eq!(moved["generation"], 1);
    assert!(moved["ops"]["visits"].as_u64().unwrap() > 0);

    let (code, resized) = call(
        handle,
        "layout_tree_resize",
        serde_json::json!({"handle": handle, "viewport": {"x": 0.0, "y": 0.0, "w": 1200.0, "h": 600.0}}),
    );
    assert_eq!(code, OK);
    assert_eq!(resized["panes"].as_array().unwrap().len(), 2);
    assert_eq!(resized["generation"], 2);

    let (code, freed) = call(handle, "layout_tree_free", serde_json::json!({"handle": handle}));
    assert_eq!(code, OK);
    assert_eq!(freed["removed"], true);
    assert_eq!(
        call(handle, "layout_tree_free", serde_json::json!({"handle": handle})).1["removed"],
        false
    );
}

#[test]
fn handles_reject_duplicates_missing_handles_and_bad_requests() {
    let handle = "ffi-test-layout-tree-errors";
    assert_eq!(call(handle, "layout_tree_new", new_request(handle)).0, OK);
    assert_eq!(call(handle, "layout_tree_new", new_request(handle)).0, ERR_INVALID);
    assert_eq!(
        call(
            handle,
            "layout_tree_seed",
            serde_json::json!({"handle": "ffi-test-layout-tree-missing", "root": root(), "viewport": {"x": 0.0, "y": 0.0, "w": 100.0, "h": 100.0}, "style": style()})
        )
        .0,
        ERR_INVALID
    );
    assert_eq!(
        call(
            handle,
            "layout_tree_set_ratio",
            serde_json::json!({"handle": "ffi-test-layout-tree-missing", "split": "root", "ratio": 0.2})
        )
        .0,
        ERR_INVALID
    );
    assert_eq!(
        call(handle, "layout_tree_new", serde_json::json!({"handle": handle})).0,
        ERR_INVALID
    );
    assert_eq!(call(handle, "layout_tree_not_an_op", serde_json::json!({})).0, ERR_INVALID);
    assert_eq!(call(handle, "layout_tree_free", serde_json::json!({"handle": handle})).0, OK);
}
