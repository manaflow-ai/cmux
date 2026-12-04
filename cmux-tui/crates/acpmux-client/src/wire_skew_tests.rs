//! Frames from a daemon one release ahead of this client.
//!
//! Leo: "ok well we need to add better gracefulness for all our various version changes".
//! A newer daemon may add fields, and op kinds this client was built before. The client keeps
//! every op it knows and skips the rest; a malformed op of a kind it knows still fails.

use super::*;

#[test]
fn a_list_delta_from_a_newer_daemon_keeps_every_op_this_client_knows() {
    let frame = r#"{"sid":"s","replay":"end","layoutEpoch":2,"ops":[
        {"op":"gone","seq":1,"origin":"local","chatId":"a","reason":"archived"},
        {"op":"pinned","seq":2,"chatId":"b","at":7},
        {"op":"queue","seq":3,"bytes":9}
    ]}"#;
    let decoded: DeltaFrame<serde_json::Value> = serde_json::from_str(frame).unwrap();
    assert_eq!(
        decoded.ops,
        vec![
            DeltaOp::Gone { seq: 1, origin: "local".into(), chat_id: "a".into() },
            DeltaOp::Queue { seq: 3, bytes: 9 },
        ]
    );
}

#[test]
fn a_chat_delta_from_a_newer_daemon_keeps_every_op_this_client_knows() {
    let frame = r#"{"sid":"s","ops":[
        {"op":"reaction","seq":4,"rowId":1,"emoji":"+1"},
        {"op":"patch","seq":5,"row":{"rowId":1,"rev":2},"tint":"blue"}
    ]}"#;
    let decoded: ChatDelta = serde_json::from_str(frame).unwrap();
    assert_eq!(decoded.ops.len(), 1);
    assert!(matches!(decoded.ops[0], ChatOp::Patch { seq: 5, .. }));
}

#[test]
fn a_known_op_that_is_wrong_not_just_newer_still_fails_its_frame() {
    let missing = r#"{"sid":"s","ops":[{"op":"gone","seq":1,"origin":"local"}]}"#;
    assert!(serde_json::from_str::<DeltaFrame<serde_json::Value>>(missing).is_err());
    let wrong_type = r#"{"sid":"s","ops":[{"op":"queue","seq":1,"bytes":"nine"}]}"#;
    assert!(serde_json::from_str::<DeltaFrame<serde_json::Value>>(wrong_type).is_err());
    let missing_text = r#"{"sid":"s","ops":[{"op":"text","seq":1,"rowId":1}]}"#;
    assert!(serde_json::from_str::<ChatDelta>(missing_text).is_err());
}

#[test]
fn a_lone_op_of_an_unknown_kind_is_still_refused_outside_a_frame() {
    let error = serde_json::from_str::<ChatOp>(r#"{"op":"reaction","seq":1}"#).unwrap_err();
    assert!(error.to_string().contains("unknown variant `reaction`"), "{error}");
    let error = serde_json::from_str::<DeltaOp<serde_json::Value>>(r#"{"op":"pinned","seq":1}"#)
        .unwrap_err();
    assert!(error.to_string().contains("unknown variant `pinned`"), "{error}");
}

#[test]
fn a_hello_reply_from_a_newer_daemon_still_decodes() {
    let reply = r#"{"daemonId":"d","protocol":3,"capabilities":["pins"],"limits":{
        "creditWindow":1,"connectionBudget":2,"maxSubscriptions":3,"maxFrame":4,
        "maxReplayFrame":5,"maxPins":6}}"#;
    let decoded: HelloReply = serde_json::from_str(reply).unwrap();
    assert_eq!(decoded.daemon_id, "d");
    assert_eq!(decoded.limits.max_frame, 4);
}
