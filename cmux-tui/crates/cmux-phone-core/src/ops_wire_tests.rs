use super::find_op;
use crate::{feedback, replica, respond, service};
use serde_json::{Value, json};

#[test]
fn find_op_handles_first_last_middle_escaped_and_nested() {
    assert_eq!(find_op(br#"{"op":"replica_keys"}"#), Some("replica_keys"));
    assert_eq!(find_op(br#"{"limit":8,"ndjson":"a\nb\"c","op":"log_tail"}"#), Some("log_tail"));
    assert_eq!(find_op(br#"{"a":[1,{"op":"fake"}],"op":"swipe","z":true}"#), Some("swipe"));
    // Nested `"op"` at end of nested object ends with `}}`, must NOT match tail peek:
    assert_eq!(find_op(br#"{"a":{"op":"fake"}}"#), None);
    // Escaped op falls back cleanly to serde in respond():
    assert_eq!(find_op(br#"{"\u006fp":"replica_keys"}"#), None);
    let reply: Value =
        serde_json::from_slice(&respond(br#"{"\u006fp":"replica_keys"}"#).unwrap()).unwrap();
    assert_eq!(reply["host_name_limit"], json!(replica::HOST_NAME_LIMIT));
}

#[test]
fn respond_handles_op_last_and_unknown_and_invalid_json() {
    let req = br#"{"argv":["echo","it's fine"],"op":"shell_line"}"#;
    let reply: Value = serde_json::from_slice(&respond(req).unwrap()).unwrap();
    assert_eq!(reply["line"], json!("'echo' 'it'\\''s fine'"));

    assert!(respond(br#"{"op":"does_not_exist"}"#).is_err());
    assert!(respond(b"not json").is_err());
}

#[test]
fn feedback_service_and_replica_helpers_match_edge_cases() {
    assert_eq!(feedback::clock(0.0), "0:00.0");
    assert_eq!(feedback::clock(7.4), "0:07.4");
    assert_eq!(feedback::clock(125.9), "2:05.9");
    assert_eq!(service::frame_file("sim:A:B"), "frame-sim-A-B.png");
    assert_eq!(service::shell_line(&[]), "");
    assert_eq!(service::shell_line(&["a".into(), "b'c".into()]), "'a' 'b'\\''c'");
    assert_eq!(replica::host_name("   "), "Mac");
    assert_eq!(replica::host_name(&"a".repeat(80)).len(), 64);
    assert_eq!(replica::host_name(&"é".repeat(80)).chars().count(), 64);
}
