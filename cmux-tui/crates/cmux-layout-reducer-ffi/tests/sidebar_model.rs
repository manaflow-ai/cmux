//! `sidebar_model` over the shipped JSON ABI: the Swift `SidebarModel` rules (toggle,
//! selection order, close, machine marks) answer through the app's one entry.

use cmux_layout_reducer_ffi::{ERR_BUFFER, ERR_INVALID, OK, cmux_layout_reducer_json};
use serde_json::{Value, json};
use std::ffi::CString;

fn call(op: &str, request: &[u8]) -> (i32, Vec<u8>) {
    let operation = CString::new(op).unwrap();
    let mut capacity = 256;
    loop {
        let mut output = vec![0_u8; capacity];
        let mut written = 0_usize;
        // SAFETY: request and output stay live for the call, each pointer has its stated length,
        // the operation is NUL-terminated and written is a valid exclusive output pointer.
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
        if code == ERR_BUFFER {
            capacity *= 4;
            continue;
        }
        output.truncate(written);
        return (code, output);
    }
}

fn answer(request: &Value) -> Value {
    let (code, output) = call("sidebar_model", &serde_json::to_vec(request).unwrap());
    assert_eq!(code, OK, "{request}");
    serde_json::from_slice(&output).unwrap()
}

#[test]
fn sidebar_model_answers_through_the_json_abi() {
    let toggled =
        answer(&json!({"rule": "toggle", "view": {"presentation": "shown", "style": "rail"}}));
    assert_eq!(toggled["view"]["railOpen"], json!(true));
    assert_eq!(toggled["changed"], json!(false));
    let closed = answer(
        &json!({"rule": "dropClosed", "selection": ["a", "b"], "active": "a", "closed": ["a"]}),
    );
    assert_eq!(closed, json!({"selection": [], "active": null, "moved": true}));
}

#[test]
fn sidebar_model_refuses_bad_requests() {
    assert_eq!(call("sidebar_model", b"{}").0, ERR_INVALID);
    assert_eq!(call("sidebar_model", b"{\"rule\": \"nope\"}").0, ERR_INVALID);
    assert_eq!(call("sidebar_model", b"not json").0, ERR_INVALID);
}

#[test]
fn the_selection_gestures_answer_through_the_abi() {
    let state = json!({ "selection": ["b"], "anchor": "b", "shown": "b" });
    let stepped = answer(&json!({
        "rule": "moveActive", "state": state, "delta": 1, "extending": true, "visibleOrder": ["a", "b", "c"]
    }));
    assert_eq!(stepped["selection"], json!(["b", "c"]));
    assert_eq!(stepped["select"], json!("c"));
    assert_eq!(stepped["preserve"], json!(true));
    let clicked = answer(&json!({ "rule": "click", "state": { "pending": ["p"] }, "id": "p" }));
    assert_eq!(clicked, Value::Null);
    let opened = answer(
        &json!({ "rule": "expandSections", "listings": [{ "section": "s", "sectionCollapsed": true }] }),
    );
    assert_eq!(opened, json!({ "sections": ["s"], "layoutSections": [] }));
    let splices = answer(
        &json!({ "rule": "looseEdits", "edits": [{ "inserted": [{ "workspace": "a", "listed": 1 }] }] }),
    );
    assert_eq!(splices, json!({ "splices": false }));
}

#[test]
fn a_selection_gesture_without_its_row_is_refused() {
    let (code, _) = call("sidebar_model", br#"{"rule":"click"}"#);
    assert_eq!(code, ERR_INVALID);
    let (code, _) = call("sidebar_model", br#"{"rule":"moveActive","visibleOrder":["a"]}"#);
    assert_eq!(code, ERR_INVALID);
}
