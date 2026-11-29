//! `sidebar_model` over the shipped JSON ABI: the Swift `SidebarModel` rules (presentation,
//! toggle, selection targets, close, expand, machine marks) answer through the app's one entry.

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
    let geometry = answer(&json!({"rule": "presentation", "view": {"presentation": "shown"},
        "widths": {"width": 160, "titlebarControlsWidth": 214, "minWidth": 180, "maxWidth": 480, "railWidth": 6}}));
    assert_eq!(geometry["width"], json!(214.0));
    assert_eq!(geometry["contentInset"], json!(214.0));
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
