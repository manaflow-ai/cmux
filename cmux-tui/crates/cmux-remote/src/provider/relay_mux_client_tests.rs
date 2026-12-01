use super::*;

#[test]
fn only_a_plain_relay_socket_url_has_a_mux() {
    let (key, mux) = mux_target(&Url::parse("wss://relay.example/v1/relay").unwrap()).unwrap();
    assert_eq!(key, "wss://relay.example:443");
    assert_eq!(mux.as_str(), "wss://relay.example/v1/relay/mux");
    let (key, _) = mux_target(&Url::parse("ws://127.0.0.1:9/v1/relay").unwrap()).unwrap();
    assert_eq!(key, "ws://127.0.0.1:9");
    // A Durable Object slot's own path has no mux.
    assert!(mux_target(&Url::parse("wss://r.example/v1/slots/s/connect").unwrap()).is_none());
    assert!(mux_target(&Url::parse("https://r.example/v1/relay").unwrap()).is_none());
}

#[test]
fn frames_carry_kind_stream_and_payload() {
    let Message::Binary(bytes) = frame(KIND_TEXT, 7, b"{}") else { panic!("binary") };
    assert_eq!(parse(&bytes), Some((KIND_TEXT, 7, b"{}".as_slice())));
    let Message::Binary(bytes) = close_frame(3, 1013, "full") else { panic!("binary") };
    assert_eq!(
        parse(&bytes),
        Some((KIND_CLOSE, 3, [3_u8, 245, b'f', b'u', b'l', b'l'].as_slice()))
    );
    assert_eq!(parse(&[1, 0, 0]), None);
}
