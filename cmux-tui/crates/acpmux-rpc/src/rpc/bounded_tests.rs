use super::*;

/// A reply too large for one frame goes as the error reply for its id; a request or a
/// notification that large is its sender's to fail. Neither goes out whole.
#[test]
fn a_message_too_large_for_one_frame_never_goes_out_whole() {
    let big = json!({"text": "x".repeat(MAX_MESSAGE_BYTES)});
    let reply = Message::ok(json!(7), big.clone()).bounded_line().unwrap();
    assert!(reply.len() < 1024, "{} bytes", reply.len());
    let Message::Response { id, error: Some(e), .. } = Message::parse(&reply).unwrap() else {
        panic!("not an error reply: {reply}");
    };
    assert_eq!(id, json!(7));
    assert_eq!(e.data.unwrap()["reason"], "message.too_large");
    assert!(Message::request(8, "session/prompt", big.clone()).bounded_line().is_err());
    assert!(Message::notification("_acpmux/event", big).bounded_line().is_err());
    let small = Message::ok(json!(9), json!({"ok": true}));
    assert_eq!(small.bounded_line().unwrap(), small.to_line());
}

/// `line_within` is `to_line` up to its cap, byte for byte, and nothing past it: a line one
/// byte over is refused, and one of a frame and more is refused without being written whole.
#[test]
fn a_line_is_written_only_up_to_its_cap() {
    let reply = Message::ok(json!(1), json!({"text": "x".repeat(1000), "n": [1, 2, 3]}));
    let line = reply.to_line();
    assert_eq!(reply.line_within(line.len()).as_deref(), Some(line.as_str()));
    assert_eq!(reply.line_within(line.len() - 1), None);
    let big = Message::ok(json!(2), json!({"text": "x".repeat(2 * MAX_MESSAGE_BYTES)}));
    assert_eq!(big.line_within(MAX_MESSAGE_BYTES), None);
    let refused = big.bounded_line().unwrap();
    assert!(refused.contains("message.too_large"), "{refused}");
    assert!(refused.len() < 1024, "{} bytes", refused.len());
}

/// A big line waits in a slow reader's queue counted by its length, so it holds no more than
/// that: the doubling buffer it was written into gives its slack back.
#[test]
fn a_big_line_holds_little_more_than_its_length() {
    let big = json!({ "text": "x".repeat(1_100_000) });
    let line = Message::ok(json!(1), big).line_within(4 << 20).unwrap();
    assert!(
        line.capacity() <= line.len() + line.len() / 8,
        "{} of {}",
        line.capacity(),
        line.len()
    );
}

/// `min_json_bytes_within` is always a valid lower bound and `json_bytes_within` matches
/// `to_line().len()` across every message shape, including escapes and floats.
#[test]
fn line_within_matches_to_line_across_escapes_floats_and_errors() {
    let cases = [
        Message::request(
            1,
            "session/prompt",
            json!({"text": "line1\n\"quoted\"\\\t\x01", "pi": 3.5}),
        ),
        Message::notification("session/update", json!({"arr": [true, false, null, -42, 0]})),
        Message::ok(json!("req-1"), json!({"nested": {"a": "b"}})),
        Message::Response { id: json!(2), result: None, error: None },
        Message::err(json!(3), RpcError::new(-32000, "err \"msg\"\n").with_data(json!({"k": 1}))),
        Message::err(json!(4), RpcError::new(-32601, "bare")),
    ];
    for msg in cases {
        let line = msg.to_line();
        assert_eq!(msg.line_within(line.len()).as_deref(), Some(line.as_str()));
        assert_eq!(msg.line_within(line.len().saturating_sub(1)), None);
        if let Some(params) = msg.params() {
            let exact = crate::json_bytes::json_bytes(params);
            assert_eq!(crate::json_bytes::json_bytes_within(params, exact), Some(exact));
            assert_eq!(crate::json_bytes::json_bytes_within(params, exact.saturating_sub(1)), None);
            let lb = crate::json_bytes::min_json_bytes_within(params, exact).unwrap();
            assert!(lb <= exact);
        }
    }
}
