//! The C ABI the macOS app calls (src/ffi.rs, include/cmux_update_handoff.h):
//! every op through `cmux_update_handoff_call`, and the codes.

use cmux_update_handoff_core::ffi::*;
use serde_json::{Value, json};
use std::ffi::CString;

fn empty() -> CmuxUpdateHandoffBytes {
    CmuxUpdateHandoffBytes { ptr: std::ptr::null_mut(), len: 0 }
}

fn take(slot: &mut CmuxUpdateHandoffBytes) -> Value {
    let bytes = std::mem::replace(slot, empty());
    let value = if bytes.ptr.is_null() {
        Value::Null
    } else {
        // SAFETY: a reply buffer of `len` bytes from the library.
        serde_json::from_slice(unsafe { std::slice::from_raw_parts(bytes.ptr, bytes.len) })
            .expect("JSON reply")
    };
    // SAFETY: freed once.
    unsafe { cmux_update_handoff_bytes_free(bytes) };
    value
}

fn call_bytes(op: &str, body: &[u8]) -> Result<Value, i32> {
    let op = CString::new(op).expect("op");
    let mut out = empty();
    // SAFETY: valid pointers for the call.
    let code =
        unsafe { cmux_update_handoff_call(op.as_ptr(), body.as_ptr(), body.len(), &mut out) };
    if code == CMUX_UPDATE_HANDOFF_OK { Ok(take(&mut out)) } else { Err(code) }
}

fn call(op: &str, request: &Value) -> Result<Value, i32> {
    call_bytes(op, &serde_json::to_vec(request).expect("request"))
}

#[test]
fn c_abi_a_hand_off_from_plan_to_claim() {
    assert_eq!(
        call("handoff.plan", &json!({"has_bundle": true})),
        Ok(json!({"beside": true, "reason": "beside"}))
    );
    assert_eq!(
        call("handoff.plan", &json!({"has_bundle": true, "sparkle_staged": true})),
        Ok(json!({"beside": false, "reason": "sparkle_staged"}))
    );
    assert_eq!(
        call("handoff.ready", &json!({"daemon_loaded": true, "restore": "gave_up", "windows": 1})),
        Ok(json!({"ready": true, "reason": "ready"}))
    );
    assert_eq!(
        call("handoff.deadlines", &json!({})),
        Ok(
            json!({"ready_ms": 10000, "shown_ms": 5500, "drawn_cap_ms": 5000, "new_give_up_ms": 15000, "argument": "--cmux-handoff-from"})
        )
    );
    assert_eq!(
        call("new.next", &json!({"state": "restoring", "event": "ready", "elapsed_ms": 900})),
        Ok(json!({"state": "ready_sent", "action": "post_ready"}))
    );
    assert_eq!(
        call(
            "new.drawn",
            &json!({"panes": [{"name": "browser p1", "still": true}, {"name": "home", "painted": false}], "elapsed_ms": 40})
        ),
        Ok(json!({"verdict": "wait"}))
    );
    assert_eq!(
        call("new.drawn", &json!({"panes": [{"name": "home"}], "elapsed_ms": 5000})),
        Ok(json!({"verdict": "show_on_timeout", "pending": ["home"]}))
    );
    assert_eq!(call("new.drawn", &json!({})), Ok(json!({"verdict": "show"})));
    assert_eq!(
        call("old.next", &json!({"state": "waiting_ready", "event": "ready"})),
        Ok(json!({"state": "waiting_shown", "action": "post_leaving"}))
    );
    assert_eq!(
        call("old.next", &json!({"state": "waiting_ready", "event": "tick", "elapsed_ms": 10000})),
        Ok(json!({"state": "fell_back", "action": "fall_back", "reason": "ready_timeout"}))
    );
    assert_eq!(
        call("new.next", &json!({"state": "shown", "event": "old_exited"})),
        Ok(json!({"state": "owner", "action": "claim"}))
    );
}

#[test]
fn c_abi_the_codes() {
    assert_eq!(cmux_update_handoff_abi_version(), CMUX_UPDATE_HANDOFF_ABI_VERSION);
    assert_eq!(call("nope", &json!({})), Err(CMUX_UPDATE_HANDOFF_ERR_UNKNOWN_OP));
    assert_eq!(call("handoff.plan", &json!([1])), Err(CMUX_UPDATE_HANDOFF_ERR_INVALID));
    assert_eq!(call_bytes("handoff.plan", b"{not json"), Err(CMUX_UPDATE_HANDOFF_ERR_INVALID));
    assert_eq!(
        call("old.next", &json!({"state": "nowhere", "event": "tick"})),
        Err(CMUX_UPDATE_HANDOFF_ERR_INVALID)
    );

    let mut out = empty();
    // SAFETY: a null op is refused before any read.
    let code = unsafe { cmux_update_handoff_call(std::ptr::null(), std::ptr::null(), 0, &mut out) };
    assert_eq!(code, CMUX_UPDATE_HANDOFF_ERR_NULL);
    let op = CString::new("handoff.ready").expect("op");
    // SAFETY: a null out is refused before any write.
    let code =
        unsafe { cmux_update_handoff_call(op.as_ptr(), std::ptr::null(), 0, std::ptr::null_mut()) };
    assert_eq!(code, CMUX_UPDATE_HANDOFF_ERR_NULL);
    // SAFETY: a null request with a length is refused before any read.
    let code = unsafe { cmux_update_handoff_call(op.as_ptr(), std::ptr::null(), 4, &mut out) };
    assert_eq!(code, CMUX_UPDATE_HANDOFF_ERR_NULL);
    // SAFETY: an empty request is `{}`, which has no restore phase.
    let code = unsafe { cmux_update_handoff_call(op.as_ptr(), std::ptr::null(), 0, &mut out) };
    assert_eq!(code, CMUX_UPDATE_HANDOFF_ERR_INVALID);
    let bad = [b'm', 0xff, 0];
    // SAFETY: a NUL-terminated op that is not UTF-8.
    let code =
        unsafe { cmux_update_handoff_call(bad.as_ptr().cast(), std::ptr::null(), 0, &mut out) };
    assert_eq!(code, CMUX_UPDATE_HANDOFF_ERR_INVALID);
    // SAFETY: a null buffer is ignored.
    unsafe { cmux_update_handoff_bytes_free(empty()) };
}
