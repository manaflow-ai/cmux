//! `sidebar_row_content` through the C ABI: a row title, a badge and a profile step answer as
//! the Swift they replaced did, and a bad request is refused.

use cmux_layout_reducer_ffi::{ERR_INVALID, OK, cmux_layout_reducer_json};
use serde_json::{Value, json};

fn call(request: &[u8]) -> (i32, Option<Value>) {
    let mut output = vec![0u8; 1 << 16];
    let mut len = 0usize;
    let code = unsafe {
        cmux_layout_reducer_json(
            request.as_ptr(),
            request.len(),
            c"sidebar_row_content".as_ptr(),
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
    body.expect("a body")
}

#[test]
fn a_row_title_crosses_the_abi() {
    let reply = ask(json!({
        "op": "row_title", "mode": "breadcrumb", "title": "Sidebar breadcrumb",
        "tabs": [{ "id": "a", "title": "zsh" }], "focused": "a",
    }));
    assert_eq!(
        reply,
        json!({ "title": "Sidebar breadcrumb › zsh", "spoken": "Sidebar breadcrumb › zsh" })
    );
}

#[test]
fn a_badge_and_a_step_cross_the_abi() {
    let reply = ask(json!({
        "op": "badges", "unread": "dot", "activity": { "state": "working" }, "detailed": false,
    }));
    assert_eq!(reply["items"], json!([{ "state": "success" }]));
    assert_eq!(ask(json!({ "op": "step", "delta": -1, "count": 3 })), json!({ "index": 2 }));
}

#[test]
fn bad_requests_are_refused() {
    assert_eq!(call(br#"{"op":"nope"}"#).0, ERR_INVALID);
    assert_eq!(call(b"not json").0, ERR_INVALID);
}
