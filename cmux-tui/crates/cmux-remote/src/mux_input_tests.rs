use super::*;
use base64::engine::general_purpose::STANDARD;
use cmux_remote_protocol::Service;
use serde_json::{Value, json};

#[test]
fn one_way_send_round_trips_without_base64_on_the_wire() {
    let packet =
        encode_local_line(br#"{"id":17,"cmd":"send","surface":23,"bytes":"AP+A","no_reply":true}"#)
            .unwrap()
            .unwrap();
    assert_eq!(packet.len(), HEADER_BYTES + 3);
    assert!(!packet.windows(4).any(|window| window == b"AP+A"));

    let input = decode_packet(&packet).unwrap().unwrap();
    assert_eq!(input.request, 17);
    assert_eq!(input.surface, 23);
    assert_eq!(input.bytes, b"\0\xff\x80".as_slice());
    assert_eq!(
        serde_json::from_slice::<Value>(&input.into_local_line().unwrap()).unwrap(),
        json!({"id": 17, "cmd": "send", "surface": 23, "bytes": "AP+A"})
    );
}

#[test]
fn into_local_line_matches_serde_json_byte_for_byte() {
    for (req, surf, payload) in [
        (0u64, 0u64, Vec::new()),
        (17, 23, vec![0x00, 0xff, 0x80]),
        (u64::MAX, u64::MAX - 1, (0u8..=255).collect()),
    ] {
        let mut expected = serde_json::to_vec(&json!({
            "id": req,
            "cmd": "send",
            "surface": surf,
            "bytes": STANDARD.encode(&payload),
        }))
        .unwrap();
        expected.push(b'\n');
        let actual = MuxInput { request: req, surface: surf, bytes: Bytes::from(payload) }
            .into_local_line()
            .unwrap();
        assert_eq!(actual, expected);
    }
}

#[test]
fn encode_local_line_handles_edge_cases_and_exact_size_boundary() {
    // Explicit paste=false and text="" remain eligible; any other paste/text value stays JSON.
    assert!(
        encode_local_line(
            br#"{"id":1,"cmd":"send","surface":2,"bytes":"QQ==","no_reply":true,"paste":false,"text":""}"#
        )
        .unwrap()
        .is_some()
    );
    assert!(
        encode_local_line(
            br#"{"id":1,"cmd":"send","surface":2,"bytes":"QQ==","no_reply":true,"paste":true}"#
        )
        .unwrap()
        .is_none()
    );
    assert!(
        encode_local_line(
            br#"{"id":1,"cmd":"send","surface":2,"bytes":"QQ==","no_reply":true,"paste":null}"#
        )
        .unwrap()
        .is_none()
    );
    assert!(
        encode_local_line(
            br#"{"id":1,"cmd":"send","surface":2,"bytes":"QQ==","no_reply":true,"text":null}"#
        )
        .unwrap()
        .is_none()
    );
    assert!(
        encode_local_line(
            br#"{"id":1,"cmd":"send","surface":2,"bytes":"QQ==","no_reply":true,"text":"hi"}"#
        )
        .unwrap()
        .is_none()
    );
    // Duplicate keys obey last-key-wins parity with serde_json::Value.
    assert!(
        encode_local_line(
            br#"{"id":1,"cmd":"other","cmd":"send","surface":2,"bytes":"QQ==","no_reply":false,"no_reply":true,"paste":true,"paste":false,"text":"x","text":""}"#
        )
        .unwrap()
        .is_some()
    );
    // Escaped strings in cmd/bytes still decode identically.
    assert!(
        encode_local_line(
            br#"{"id":9,"cmd":"s\u0065nd","surface":4,"bytes":"QQ==","no_reply":true}"#
        )
        .unwrap()
        .is_some()
    );
    // Invalid base64 or negative/non-integer id returns Ok(None).
    assert!(
        encode_local_line(br#"{"id":1,"cmd":"send","surface":2,"bytes":"!!!","no_reply":true}"#)
            .unwrap()
            .is_none()
    );
    assert!(
        encode_local_line(br#"{"id":-1,"cmd":"send","surface":2,"bytes":"QQ==","no_reply":true}"#)
            .unwrap()
            .is_none()
    );
    // Exact MAX_INPUT_BYTES boundary must succeed; MAX_INPUT_BYTES + 1 must return Ok(None).
    let exact_max_line = format!(
        r#"{{"id":1,"cmd":"send","surface":2,"bytes":"{}","no_reply":true}}"#,
        STANDARD.encode(vec![0x55u8; MAX_INPUT_BYTES])
    );
    let encoded_max = encode_local_line(exact_max_line.as_bytes()).unwrap().unwrap();
    assert_eq!(encoded_max.len(), HEADER_BYTES + MAX_INPUT_BYTES);

    let over_max_line = format!(
        r#"{{"id":1,"cmd":"send","surface":2,"bytes":"{}","no_reply":true}}"#,
        STANDARD.encode(vec![0x55u8; MAX_INPUT_BYTES + 1])
    );
    assert!(encode_local_line(over_max_line.as_bytes()).unwrap().is_none());
}

#[test]
fn reply_matching_and_decode_opened_preserve_edge_semantics() {
    let null_id = Value::Null;
    let present_null = Bytes::from_static(br#"{"id":null,"ok":true}"#);
    let absent_id = Bytes::from_static(br#"{"event":"output","data":"abc"}"#);
    assert_eq!(
        crate::mux_client::reply_matching(&present_null, &null_id),
        Some(json!({"id": null, "ok": true}))
    );
    assert_eq!(crate::mux_client::reply_matching(&absent_id, &null_id), None);
    assert_eq!(
        crate::mux_client::reply_matching(
            &Bytes::from_static(br#"{"id":42,"ok":true}"#),
            &json!(42)
        ),
        Some(json!({"id": 42, "ok": true}))
    );
    assert_eq!(
        crate::mux_client::reply_matching(
            &Bytes::from_static(br#"{"id":43,"ok":true}"#),
            &json!(42)
        ),
        None
    );

    // Non-string entries in features array are ignored without failing decode_opened.
    let mixed = br#"{"type":"opened","service":"mux-control","features":[123,null,{"k":"v"},["x"],"mux-input-v1","mux-line-zlib-v1"]}"#;
    let flags = crate::bridge::decode_opened(mixed, Service::MuxControl).unwrap();
    assert!(flags.mux_input_v1);
    assert!(flags.mux_line_zlib_v1);

    let non_array = br#"{"type":"opened","service":"mux-control","features":"bogus"}"#;
    let flags = crate::bridge::decode_opened(non_array, Service::MuxControl).unwrap();
    assert!(!flags.mux_input_v1);
    assert!(!flags.mux_line_zlib_v1);
}

#[test]
fn provider_icase_and_tailnet_mode_edge_cases() {
    let refused = crate::provider::ProviderError::Link(crate::link::LinkError::Transport(
        "dial tcp 127.0.0.1:443: CoNnEcTiOn ReFuSeD".to_owned(),
    ));
    assert!(refused.is_connection_refused());
    let other = crate::provider::ProviderError::Link(crate::link::LinkError::Transport(
        "connection reset by peer".to_owned(),
    ));
    assert!(!other.is_connection_refused());

    assert_eq!(
        crate::provider::TailnetCarrierMode::parse("  DiReCt-OnLy \n"),
        crate::provider::TailnetCarrierMode::DirectOnly
    );
    assert_eq!(
        crate::provider::TailnetCarrierMode::parse("DIRECT_ONLY"),
        crate::provider::TailnetCarrierMode::DirectOnly
    );
    assert_eq!(
        crate::provider::TailnetCarrierMode::parse(" On "),
        crate::provider::TailnetCarrierMode::On
    );
    assert_eq!(
        crate::provider::TailnetCarrierMode::parse("enabled"),
        crate::provider::TailnetCarrierMode::Off
    );
}
