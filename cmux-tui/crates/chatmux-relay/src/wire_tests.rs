use super::*;

#[test]
fn hello_frame_serializes_the_v2_wire_shape() {
    let roots = vec!["/srv".to_owned()];
    let hello = HelloFrame {
        version: FRAME_VERSION,
        frame_type: "hello",
        relay_protocol_version: 2,
        cli_version: CLI_VERSION,
        machine_id: "dev_1",
        token: "tok_1",
        allowed_roots: Some(&roots),
        managed_enrollment: None,
    };
    let encoded = serde_json::to_value(&hello).expect("serializes");
    assert_eq!(encoded.get("type"), Some(&Value::from("hello")));
    assert_eq!(encoded.get("machineId"), Some(&Value::from("dev_1")));
    assert_eq!(encoded.get("allowedRoots"), Some(&serde_json::json!(["/srv"])));
    assert_eq!(encoded.get("managedEnrollment"), None);
}

#[test]
fn parse_server_frame_covers_all_variants_and_edge_cases() {
    assert!(matches!(
        parse_server_frame(r#"{"version":2,"type":"heartbeat_ack","extra":[1,{"k":"v"}]}"#),
        Some(ServerFrame::HeartbeatAck)
    ));
    assert!(parse_server_frame(r#"{"version":1,"type":"heartbeat_ack"}"#).is_none());
    assert!(parse_server_frame(r#"{"version":"2","type":"heartbeat_ack"}"#).is_none());
    assert!(parse_server_frame(r#"[1, 2, 3]"#).is_none());
    assert!(parse_server_frame(r#"null"#).is_none());

    match parse_server_frame(
        r#"{"version":6,"type":"hello_accepted","relayProtocolVersion":6,"heartbeatIntervalMs":15000,"machineName":"m1","scope":"user","trust":"observe","ownerUserId":"","managedSessionToken":"tok"}"#,
    ) {
        Some(ServerFrame::HelloAccepted(h)) => {
            assert_eq!(h.relay_protocol_version, 6);
            assert_eq!(h.heartbeat_interval_ms, 15_000);
            assert_eq!(h.machine_name, "m1");
            assert_eq!(h.scope, "user");
            assert_eq!(h.trust, "observe");
            assert_eq!(h.owner_user_id, None);
            assert_eq!(h.managed_session_token.as_deref(), Some("tok"));
        }
        other => panic!("expected HelloAccepted, got {other:?}"),
    }

    // Wrong type for optional field is tolerated (ignored), matching serde_json::Value::as_str.
    assert!(matches!(
        parse_server_frame(
            r#"{"version":2,"type":"error","code":"E_RATE","message":12345}"#
        ),
        Some(ServerFrame::Error { ref code, message: None }) if code == "E_RATE"
    ));

    // Escaped type naming a Value-carrying variant still decodes via Value fallback.
    assert!(matches!(
        parse_server_frame(r#"{"version":4,"type":"\u0070ty_input","id":"p1","data":"hi"}"#),
        Some(ServerFrame::Pty { ref frame_type, .. }) if frame_type == "pty_input"
    ));

    // Unknown future frame type passes through regardless of version field type.
    assert!(matches!(
        parse_server_frame(r#"{"version":"future","type":"brand_new_event","nested":{"a":1}}"#),
        Some(ServerFrame::Unknown { ref frame_type }) if frame_type == "brand_new_event"
    ));
}
