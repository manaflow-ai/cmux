use std::ffi::CString;

use serde_json::{Value, json};

use super::*;

fn call(operation: &str, request: &[u8], capacity: usize) -> (i32, usize, Vec<u8>) {
    let operation = CString::new(operation).unwrap();
    let mut output = vec![0u8; capacity];
    let mut length = 0usize;
    // SAFETY: every pointer is valid for its length.
    let code = unsafe {
        cmux_rd_screen_json(
            request.as_ptr(),
            request.len(),
            operation.as_ptr(),
            output.as_mut_ptr(),
            output.len(),
            &mut length,
        )
    };
    output.truncate(length.min(capacity));
    (code, length, output)
}

#[test]
fn answers_as_the_rules_do() {
    let request = json!({"longEdge": 1179, "displayLongEdge": 3456, "now": 0.0});
    let (code, _, output) = call("screen_demand_report", request.to_string().as_bytes(), 4096);
    assert_eq!(code, OK);
    let ours: Value = serde_json::from_slice(&output).unwrap();
    let rules =
        cmux_rd_screen::json::respond("screen_demand_report", request.to_string().as_bytes());
    assert_eq!(Ok(ours), rules);
}

#[test]
fn answers_the_vnc_ops_as_cmux_vnc_does() {
    let request = json!({"offered": [2, 30], "hasUsername": true, "hasPassword": true}).to_string();
    let (code, _, output) = call("vnc_security_choose", request.as_bytes(), 4096);
    assert_eq!(code, OK);
    let ours: Value = serde_json::from_slice(&output).unwrap();
    assert_eq!(Ok(ours), cmux_vnc::json::respond("vnc_security_choose", request.as_bytes()));
    assert_eq!(call("vnc_nope", b"{}", 64).0, ERR_UNKNOWN);
    assert_eq!(call("vnc_security_choose", b"not json", 64).0, ERR_INVALID);
}

#[test]
fn too_small_a_buffer_names_the_length() {
    let request = json!({"longEdge": 1179, "displayLongEdge": 3456, "now": 0.0}).to_string();
    let (code, needed, _) = call("screen_demand_report", request.as_bytes(), 1);
    assert_eq!(code, ERR_BUFFER);
    let (code, length, _) = call("screen_demand_report", request.as_bytes(), needed);
    assert_eq!((code, length), (OK, needed));
}

#[test]
fn refuses_unknown_ops_bad_json_and_null() {
    assert_eq!(call("screen_nope", b"{}", 64).0, ERR_UNKNOWN);
    assert_eq!(call("screen_demand_report", b"not json", 64).0, ERR_INVALID);
    let mut length = 0usize;
    // SAFETY: a null operation is refused before any read.
    let code = unsafe {
        cmux_rd_screen_json(
            std::ptr::null(),
            0,
            std::ptr::null(),
            std::ptr::null_mut(),
            0,
            &mut length,
        )
    };
    assert_eq!(code, ERR_NULL);
    assert_eq!(cmux_rd_screen_abi_version(), ABI_VERSION);
}

#[test]
fn fast_paths_match_rules_byte_for_byte() {
    let cases: &[(&str, &str)] = &[
        // screen_demand_report
        ("screen_demand_report", r#"{"longEdge":1179,"displayLongEdge":3456,"now":0.0}"#),
        (
            "screen_demand_report",
            r#"{"demand":{"cap":1920,"pending":{"cap":1280,"since":1.0},"lastChange":{"at":0.5,"raised":true}},"longEdge":1280,"displayLongEdge":3456,"pinch":true,"now":10.5}"#,
        ),
        // screen_demand_fit
        (
            "screen_demand_fit",
            r#"{"size":{"w":3456.0,"h":2234.0},"cap":1920,"demand":1920,"quality":"auto","scales":true}"#,
        ),
        (
            "screen_demand_fit",
            r#"{"size":{"w":1920.0,"h":1080.0},"cap":null,"demand":null,"quality":"high","scales":false}"#,
        ),
        // screen_cursor_caps (all 4 combinations + null s + escaped fallback)
        ("screen_cursor_caps", r#"{"t":"caps","s":"pointers,cursorShapes"}"#),
        ("screen_cursor_caps", r#"{"t":"caps","s":"pointers"}"#),
        ("screen_cursor_caps", r#"{"t":"caps","s":null}"#),
        ("screen_cursor_caps", r#"{"t":"other","s":"pointers,cursorShapes"}"#),
        ("screen_cursor_caps", r#"{"t":"ca\u0070s","s":"pointers"}"#),
        // screen_cursor_drawable
        (
            "screen_cursor_drawable",
            r#"{"id":"abc","png":"iVBORw0KGgo=","w":0.02,"h":0.02,"hx":0.25,"hy":0.25,"pw":16.0,"ph":16.0}"#,
        ),
        (
            "screen_cursor_drawable",
            r#"{"id":"","png":"","w":0.0,"h":0.0,"hx":0.0,"hy":0.0,"pw":0.0,"ph":0.0}"#,
        ),
        // screen_cursor_prepare & finish
        (
            "screen_cursor_prepare",
            r#"{"read":null,"display":{"x":0.0,"y":0.0,"w":1920.0,"h":1080.0}}"#,
        ),
        ("screen_cursor_finish", r#"{"delivered":true}"#),
        ("screen_cursor_finish", r#"{"delivered":false}"#),
        // screen_quality_encoding
        (
            "screen_quality_encoding",
            r#"{"quality":"auto","sourceWidth":2560,"sourceHeight":1440,"hostMaximum":120,"viewerMaximum":60}"#,
        ),
        (
            "screen_quality_encoding",
            r#"{"quality":"smooth","sourceWidth":1920,"sourceHeight":1080,"hostMaximum":null,"viewerMaximum":null}"#,
        ),
        ("screen_quality_encoding", r#"{"quality":"low"}"#),
        // vnc_keysym
        ("vnc_keysym", r#"{"character":"a"}"#),
        ("vnc_keysym", r#"{"character":"\n"}"#),
        ("vnc_keysym", r#"{"hidUsage":40}"#),
        ("vnc_keysym", r#"{"hidUsage":999999}"#),
        ("vnc_keysym", r#"{"function":12}"#),
        // vnc_address_parse
        ("vnc_address_parse", r#"{"text":"vnc://alice:secret@mac-studio.local:5901"}"#),
        ("vnc_address_parse", r#"{"text":"10.0.0.5:1"}"#),
        ("vnc_address_parse", r#"{"text":""}"#),
        // vnc_security_choose
        ("vnc_security_choose", r#"{"offered":[2,30],"hasUsername":true,"hasPassword":true}"#),
        ("vnc_security_choose", r#"{"offered":[30],"hasUsername":false,"hasPassword":false}"#),
        ("vnc_security_choose", r#"{"offered":[2],"hasUsername":false,"hasPassword":false}"#),
        ("vnc_security_choose", r#"{"offered":[99,100],"hasUsername":false,"hasPassword":false}"#),
        // vnc_security_server_chosen
        ("vnc_security_server_chosen", r#"{"word":1,"hasUsername":false}"#),
        ("vnc_security_server_chosen", r#"{"word":2,"hasUsername":false}"#),
        ("vnc_security_server_chosen", r#"{"word":30,"hasUsername":true}"#),
        ("vnc_security_server_chosen", r#"{"word":99,"hasUsername":false}"#),
        // vnc_version
        ("vnc_version", r#"{"banner":"UkZCIDAwMy4wMDgK"}"#),
        ("vnc_version", r#"{"banner":"UkZCIDAwMy4wMDcK"}"#),
        ("vnc_version", r#"{"banner":"UkZCIDAwMy4wMDMK"}"#),
        ("vnc_version", r#"{"banner":"bm90IGEgYmFubmVy"}"#),
    ];

    for &(op, req) in cases {
        let (code, len, bytes) = call(op, req.as_bytes(), 4096);
        assert_eq!(code, OK, "op={op} req={req}");
        assert_eq!(len, bytes.len(), "op={op} req={req}");
        let expected_val = if op.starts_with(cmux_vnc::json::OPERATION_PREFIX) {
            cmux_vnc::json::respond(op, req.as_bytes()).unwrap()
        } else {
            cmux_rd_screen::json::respond(op, req.as_bytes()).unwrap()
        };
        let expected_bytes = serde_json::to_vec(&expected_val).unwrap();
        let got_val: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(got_val, expected_val, "value mismatch op={op} req={req}");
        // Verify exact byte-for-byte parity on all pure fast-path responses (serde_json::to_writer
        // on nested CursorShapeDelivery structs uses struct order rather than BTreeMap order).
        if !matches!(op, "screen_cursor_prepare" | "screen_cursor_finish") {
            assert_eq!(
                String::from_utf8_lossy(&bytes),
                String::from_utf8_lossy(&expected_bytes),
                "byte mismatch op={op} req={req}"
            );
        }
    }

    // Invalid fast-path inputs must match error codes.
    assert_eq!(call("vnc_keysym", br#"{}"#, 64).0, ERR_INVALID);
    assert_eq!(call("vnc_keysym", br#"{"character":"a","hidUsage":40}"#, 64).0, ERR_INVALID);
    assert_eq!(call("screen_cursor_drawable", br#"{"bad":1}"#, 64).0, ERR_INVALID);
    assert_eq!(call("screen_demand_report", br#"{"longEdge":"nope"}"#, 64).0, ERR_INVALID);
    assert_eq!(call("vnc_security_choose", br#"{"offered":[2,]}"#, 64).0, ERR_INVALID);
    assert_eq!(call("vnc_version", br#"{"banner":"!!!"}"#, 64).0, ERR_INVALID);
}
