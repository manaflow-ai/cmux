use cmuxd_proto::{
    CodecError, ErrorEnvelope, EventRecord, EventSeq, KernelEvent, MAX_FRAME_BYTES, MethodSpec,
    PROTOCOL_VERSION, PaneId, ProtocolCatalog, Request, Response, ScreenId, StreamFrame,
    WorkspaceId, decode_binary_json, decode_json_line, encode_binary_json, encode_json_line,
};
use serde_json::json;

#[test]
fn json_line_request_and_response_roundtrip() {
    let req = Request::new("req-1", "workspace.create", json!({ "title": "main" }));
    let encoded = encode_json_line(&req).unwrap();
    assert!(encoded.ends_with(b"\n"));
    let decoded: Request = decode_json_line(&encoded).unwrap();
    assert_eq!(decoded, req);

    let resp = Response::ok("req-1", json!({ "workspace_id": "ws-1" }));
    let encoded_resp = encode_json_line(&resp).unwrap();
    let decoded_resp: Response = decode_json_line(&encoded_resp).unwrap();
    assert_eq!(decoded_resp, resp);

    let err = Response::err("req-2", ErrorEnvelope::method_not_found("nope"));
    let encoded_err = encode_json_line(&err).unwrap();
    let decoded_err: Response = decode_json_line(&encoded_err).unwrap();
    assert_eq!(decoded_err, err);
    assert!(!decoded_err.ok);
}

#[test]
fn binary_frame_roundtrip_and_checksum_verification() {
    let ev = StreamFrame::Event(EventRecord {
        seq: EventSeq(42),
        ts_ms: 1_700_000_000_000,
        event: KernelEvent::WorkspaceCreated {
            workspace_id: WorkspaceId::from_counter(1),
            screen_id: ScreenId::from_counter(1),
            pane_id: PaneId::from_counter(1),
            title: "dev".into(),
            cwd: "/tmp".into(),
        },
    });

    let mut framed = encode_binary_json(&ev).unwrap();
    let decoded: StreamFrame = decode_binary_json(&framed).unwrap();
    assert_eq!(decoded, ev);

    // Flip a payload byte and assert checksum mismatch
    let last = framed.len() - 1;
    framed[last] ^= 0xFF;
    let err = decode_binary_json::<StreamFrame>(&framed).unwrap_err();
    assert!(matches!(err, CodecError::ChecksumMismatch { .. }));
}

#[test]
fn oversized_frame_is_rejected() {
    let huge = vec![b'a'; MAX_FRAME_BYTES + 16];
    let err = decode_json_line::<Request>(&huge).unwrap_err();
    assert!(matches!(err, CodecError::FrameTooLarge { .. }));
}

#[test]
fn protocol_catalog_is_deterministically_sorted() {
    let catalog = ProtocolCatalog::new(vec![
        MethodSpec::new("workspace.list", "workspace", "List workspaces", json!({})),
        MethodSpec::new("agent.start", "agent", "Start an agent", json!({})),
        MethodSpec::new("ping", "system", "Ping daemon", json!({})),
    ]);
    assert_eq!(catalog.protocol_version, PROTOCOL_VERSION);
    let names: Vec<&str> = catalog.methods.iter().map(|m| m.name.as_str()).collect();
    assert_eq!(names, vec!["agent.start", "ping", "workspace.list"]);

    let json_text = catalog.to_pretty_json().unwrap();
    let parsed: ProtocolCatalog = serde_json::from_str(&json_text).unwrap();
    assert_eq!(parsed, catalog);
}

#[test]
fn typed_ids_validate_cleanly() {
    assert!("ws-1".parse::<WorkspaceId>().is_ok());
    assert!("bad/id".parse::<WorkspaceId>().is_err());
    assert!("".parse::<WorkspaceId>().is_err());
}
