use super::*;

#[tokio::test]
async fn raw_connection_admission_is_bounded() {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let listener = TcpListener::from_std(listener).unwrap();
    let config = RelayConfig { allow_open: true, ..RelayConfig::default() };
    let admission = AdmissionListener::new(listener, &config);
    assert_eq!(admission.permits.available_permits(), config.max_http_connections);
}

#[test]
fn swar_header_end_matches_across_all_alignments_and_splits() {
    for prefix_len in 0..24_usize {
        let mut req = vec![b'A'; prefix_len];
        req.extend_from_slice(b"\r\nX-A: 1\r\n\r\ntail");
        assert_eq!(find_header_end(&req), Some(prefix_len + 12));
    }
    assert_eq!(find_header_end(b"GET / HTTP/1.1\r\nHost: a\r\n"), None);
    assert_eq!(trailing_delimiter_state(b"abc\r"), 1);
    assert_eq!(trailing_delimiter_state(b"abc\r\n"), 2);
    assert_eq!(trailing_delimiter_state(b"abc\r\n\r"), 3);
    assert_eq!(trailing_delimiter_state(b"abc"), 0);
}
