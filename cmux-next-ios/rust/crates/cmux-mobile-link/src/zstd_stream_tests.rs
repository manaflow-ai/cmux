use super::*;

fn event(i: usize) -> String {
    serde_json::json!({"jsonrpc": "2.0", "method": "session/update", "params": {
        "sessionId": "0b6a4c1e-7d2f-4f39-9a51-2c8e5d7f1a30",
        "update": {"sessionUpdate": "agent_message_chunk",
            "content": {"type": "text", "text": format!("Step {i}: the tests pass and the change is ready.")}}}})
    .to_string()
}

#[test]
fn a_stream_of_messages_decodes_in_order() {
    let mut encoder = StreamEncoder::new();
    let mut decoder = StreamDecoder::new();
    for i in 0..200 {
        let text = event(i);
        let envelope = encoder.envelope(text.as_bytes()).unwrap();
        let (text_len, zstd_len) = header(&envelope).unwrap();
        assert_eq!((text_len, zstd_len + HEADER_BYTES), (text.len(), envelope.len()));
        assert_eq!(decoder.decode(&envelope[HEADER_BYTES..], text_len).unwrap(), text.as_bytes());
    }
}

#[test]
fn a_large_message_and_an_empty_one_round_trip() {
    let mut encoder = StreamEncoder::new();
    let mut decoder = StreamDecoder::new();
    let large: String = (0..40_000).map(|i| format!("{{\"row\":{i}}},")).collect();
    for text in [large.as_str(), "", "{}"] {
        let envelope = encoder.envelope(text.as_bytes()).unwrap();
        let (text_len, _) = header(&envelope).unwrap();
        assert_eq!(decoder.decode(&envelope[HEADER_BYTES..], text_len).unwrap(), text.as_bytes());
    }
}

#[test]
fn a_wrong_length_is_refused_and_the_stream_is_lost() {
    let mut encoder = StreamEncoder::new();
    let mut decoder = StreamDecoder::new();
    let text = event(1);
    let envelope = encoder.envelope(text.as_bytes()).unwrap();
    let body = &envelope[HEADER_BYTES..];
    assert!(matches!(decoder.decode(body, text.len() - 1), Err(StreamError::Length { .. })));
    assert_eq!(decoder.decode(body, text.len()), Err(StreamError::Lost));
    let mut decoder = StreamDecoder::new();
    assert!(matches!(decoder.decode(body, text.len() + 1), Err(StreamError::Length { .. })));
    assert!(matches!(StreamDecoder::new().decode(body, MAX_TEXT + 1), Err(StreamError::TooLong(_))));
}

#[test]
fn a_window_over_one_mib_is_refused() {
    let mut cctx = CCtx::create();
    cctx.set_parameter(CParameter::WindowLog(23)).unwrap();
    let text = event(1);
    let mut out = Vec::with_capacity(4096);
    let mut input = InBuffer::around(text.as_bytes());
    let mut output = OutBuffer::around(&mut out);
    while cctx.compress_stream2(&mut output, &mut input, zstd_sys::ZSTD_EndDirective::ZSTD_e_flush).unwrap()
        > 0
    {}
    assert!(matches!(StreamDecoder::new().decode(&out, text.len()), Err(StreamError::Zstd(_))));
}

#[test]
fn garbage_is_refused() {
    let garbage: Vec<u8> = (0..300u32).map(|i| (i * 37 % 251) as u8).collect();
    assert!(StreamDecoder::new().decode(&garbage, 1000).is_err());
    assert!(StreamDecoder::new().decode(&[], 10).is_err());
}

#[test]
fn a_message_out_of_order_does_not_decode_to_its_text() {
    let mut encoder = StreamEncoder::new();
    let first = encoder.envelope(event(1).as_bytes()).unwrap();
    let second = encoder.envelope(event(2).as_bytes()).unwrap();
    let mut decoder = StreamDecoder::new();
    let skipped = decoder.decode(&second[HEADER_BYTES..], event(2).len());
    assert_ne!(skipped.ok(), Some(event(2).into_bytes()));
    let _ = first;
}
