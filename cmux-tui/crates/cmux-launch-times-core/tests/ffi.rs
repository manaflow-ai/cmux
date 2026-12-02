//! The C ABI the macOS app calls (src/ffi.rs, include/cmux_launch_times.h):
//! the ops through `cmux_launch_times_call`, and the codes.

use cmux_launch_times_core::ffi::*;
use serde_json::{Value, json};
use std::ffi::CString;

fn empty() -> CmuxLaunchTimesBytes {
    CmuxLaunchTimesBytes { ptr: std::ptr::null_mut(), len: 0 }
}

fn take(slot: &mut CmuxLaunchTimesBytes) -> Value {
    let bytes = std::mem::replace(slot, empty());
    let value = if bytes.ptr.is_null() {
        Value::Null
    } else {
        // SAFETY: a reply buffer of `len` bytes from the library.
        serde_json::from_slice(unsafe { std::slice::from_raw_parts(bytes.ptr, bytes.len) })
            .expect("JSON reply")
    };
    // SAFETY: freed once.
    unsafe { cmux_launch_times_bytes_free(bytes) };
    value
}

fn call_bytes(op: &str, body: &[u8]) -> Result<Value, i32> {
    let op = CString::new(op).expect("op");
    let mut out = empty();
    // SAFETY: valid pointers for the call.
    let code = unsafe { cmux_launch_times_call(op.as_ptr(), body.as_ptr(), body.len(), &mut out) };
    if code == CMUX_LAUNCH_TIMES_OK { Ok(take(&mut out)) } else { Err(code) }
}

fn call(op: &str, request: &Value) -> Result<Value, i32> {
    call_bytes(op, &serde_json::to_vec(request).expect("request"))
}

fn launch(marks: Value) -> Value {
    json!({"marks": marks, "started_at": 1_800_000_000.0, "version": "1.0.0", "build": "200",
           "commit": "31583607", "prewarmed": false})
}

#[test]
fn c_abi_a_launch_appended_and_read_back() {
    let dir = tempfile::tempdir().expect("temp dir");
    let path = dir.path().join("launch-times.jsonl");
    let path = path.to_str().expect("utf-8 path");
    let marks = json!({"main_start": 41.25, "first_window_frame_committed": 512.04});
    let reply =
        call("file.append", &json!({"path": path, "launch": launch(marks)})).expect("append");
    let line = reply["line"].as_str().expect("line");
    assert!(line.starts_with(r#"{"build":"200","commit":"31583607","first_launch_of_build":true,"first_window_frame_ms":512,"launch_kind":"cold","main_ms":470.8,"#), "{line}");
    let rows = call("file.records", &json!({"path": path})).expect("records");
    assert_eq!(rows["records"][0]["pre_main_ms"], json!(41.3));
    assert_eq!(call("file.lines", &json!({"path": path})), Ok(json!({"lines": [line]})));
}

#[test]
fn c_abi_the_tables_and_the_pure_ops() {
    let constants = call("constants", &json!({})).expect("constants");
    assert_eq!(constants["file_name"], json!("launch-times.jsonl"));
    assert_eq!(constants["capacity"], json!(50));
    assert_eq!(constants["max_bytes"], json!(262_144));
    assert_eq!(constants["binder_count"], json!(16));
    assert_eq!(constants["front_mark"], json!("launch.front_chat_shown"));
    let table = call("stages.table", &json!({})).expect("table");
    assert_eq!(table["stages"][1], json!({"stage": "premain", "marks": ["main_start"]}));
    let spans = call("stages.spans", &json!({"marks": {"main_start": 41.0}})).expect("spans");
    assert_eq!(spans, json!({"spans": {"premain": 41.0}}));
    let chat = json!({"launch.front_chat_shown": 700.0, "agent_pane.painted": 1234.0, "agent_pane.transport_open": 1490.0});
    assert_eq!(
        call("prior_chat.times", &json!({"marks": chat})),
        Ok(json!({"shown": 1234.0, "live": 1490.0}))
    );
    assert_eq!(call("prior_chat.times", &json!({"marks": {}})), Ok(json!({})));
    let made = call("record.make", &json!({"launch": launch(json!({"main_start": 41.25}))}))
        .expect("make");
    assert_eq!(made["record"]["pre_main_ms"], json!(41.3));
    assert_eq!(made["record"]["started_at"], json!("2027-01-15T08:00:00Z"));
}

#[test]
fn c_abi_codes() {
    assert_eq!(cmux_launch_times_abi_version(), CMUX_LAUNCH_TIMES_ABI_VERSION);
    assert_eq!(call("nope", &json!({})), Err(CMUX_LAUNCH_TIMES_ERR_UNKNOWN_OP));
    assert_eq!(call("record.make", &json!({})), Err(CMUX_LAUNCH_TIMES_ERR_INVALID));
    assert_eq!(call_bytes("constants", b"[1]"), Err(CMUX_LAUNCH_TIMES_ERR_INVALID));
    assert_eq!(call_bytes("constants", b""), call("constants", &json!({})));
    let mut out = empty();
    // SAFETY: a null op is refused before any read.
    let code = unsafe { cmux_launch_times_call(std::ptr::null(), std::ptr::null(), 0, &mut out) };
    assert_eq!(code, CMUX_LAUNCH_TIMES_ERR_NULL);
    let op = CString::new("constants").expect("op");
    // SAFETY: a null request with a length is refused before any read.
    let code = unsafe { cmux_launch_times_call(op.as_ptr(), std::ptr::null(), 4, &mut out) };
    assert_eq!(code, CMUX_LAUNCH_TIMES_ERR_NULL);
}
