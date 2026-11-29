use super::*;

#[test]
fn hello_ack_and_seq_round_trip() {
    let hello =
        Hello { kind: HelloKind::Resume, token: [7; 16], max_peer_opened: 9, cursors: vec![(1, 4), (2, 0)] };
    assert_eq!(Hello::decode(hello.encode()), Some(hello));
    assert_eq!(open_ack(ack_payload(&[(3, 99)])), Some(vec![(3, 99)]));
    let (sequence, kind, payload) = open_seq(seq_payload(5, FrameType::Data, b"hi")).unwrap();
    assert_eq!((sequence, kind, &payload[..]), (5, FrameType::Data, &b"hi"[..]));
    assert!(open_seq(seq_payload(5, FrameType::Ping, b"")).is_none());
}
