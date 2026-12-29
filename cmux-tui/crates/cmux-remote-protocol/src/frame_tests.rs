use super::*;

#[test]
fn session_close_has_a_canonical_wire_shape() {
    let frame = WireFrame {
        session: SessionId([8; 16]),
        generation: 2,
        lane: Lane::Control,
        flags: FrameFlags::RELIABLE.union(FrameFlags::SESSION_CLOSE),
        sequence: 4,
        acknowledgement: 3,
        stream: 0,
        payload: Vec::new(),
    };
    assert_eq!(WireFrame::decode(&frame.encode().unwrap()).unwrap(), frame);

    let mut invalid = frame.clone();
    invalid.stream = 1;
    assert_eq!(invalid.encode(), Err(FrameDecodeError::InvalidSessionClose));

    invalid = frame;
    invalid.flags = FrameFlags::SESSION_CLOSE;
    assert_eq!(invalid.encode(), Err(FrameDecodeError::InvalidSessionClose));
}

#[test]
fn heartbeat_has_a_canonical_wire_shape() {
    let frame = WireFrame {
        session: SessionId([8; 16]),
        generation: 2,
        lane: Lane::Control,
        flags: FrameFlags::RELIABLE.union(FrameFlags::HEARTBEAT_REQUEST),
        sequence: 4,
        acknowledgement: 3,
        stream: 0,
        payload: Vec::new(),
    };
    assert_eq!(WireFrame::decode(&frame.encode().unwrap()).unwrap(), frame);

    let mut invalid = frame;
    invalid.flags = invalid.flags.union(FrameFlags::HEARTBEAT_RESPONSE);
    assert_eq!(invalid.encode(), Err(FrameDecodeError::InvalidHeartbeat));
}

#[test]
fn decode_header_and_encode_with_payload_match_wire_frame() -> Result<(), FrameDecodeError> {
    let payload = b"{\"event\":\"output\",\"data\":\"hello\"}\n".to_vec();
    let frame = WireFrame {
        session: SessionId([0x42; 16]),
        generation: 7,
        lane: Lane::Bulk,
        flags: FrameFlags::RELIABLE,
        sequence: 99,
        acknowledgement: 88,
        stream: 5,
        payload: payload.clone(),
    };
    let encoded_via_frame = frame.encode()?;
    let encoded_via_header =
        frame.header().encode_with_payload(REMOTE_PROTOCOL_VERSION, &payload)?;
    assert_eq!(encoded_via_frame, encoded_via_header);
    assert_eq!(encoded_via_header.len(), WIRE_FRAME_HEADER_BYTES + payload.len());

    let (header, decoded_payload) = WireFrame::decode_header(&encoded_via_header)?;
    assert_eq!(header, frame.header());
    assert_eq!(decoded_payload, payload.as_slice());
    // Borrowed payload points directly into the input slice without copying.
    let expected_ptr = encoded_via_header.get(WIRE_FRAME_HEADER_BYTES..).map(<[u8]>::as_ptr);
    assert_eq!(Some(decoded_payload.as_ptr()), expected_ptr);
    Ok(())
}

#[test]
fn session_id_hex_lut_roundtrip_and_debug_format() {
    let raw = [
        0x00, 0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66,
        0xff,
    ];
    let id = SessionId(raw);
    let hex = id.to_hex();
    assert_eq!(hex, "00123456789abcdef0112233445566ff");
    assert_eq!(format!("{id:?}"), hex);
    assert_eq!(SessionId::from_hex(&hex), Ok(id));
    assert_eq!(SessionId::from_hex(&hex.to_uppercase()), Ok(id));
    assert!(SessionId::from_hex("0012").is_err());
    assert!(SessionId::from_hex("zz123456789abcdef0112233445566ff").is_err());
    assert!(SessionId::from_hex("+0123456789abcdef0112233445566ff").is_err());
}
