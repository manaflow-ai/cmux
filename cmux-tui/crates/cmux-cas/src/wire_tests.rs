use super::*;

fn all() -> Vec<Message> {
    vec![
        Message::Have {
            version: VERSION,
            root: Some(Id([1; 32])),
            ids: vec![Id([2; 32]), Id([3; 32])],
        },
        Message::Have { version: VERSION, root: None, ids: vec![] },
        Message::Want { version: VERSION, ids: vec![Id([4; 32])], priority: 2 },
        Message::Data { version: VERSION, id: Id([5; 32]), bytes: b"chunk".to_vec() },
        Message::Nope {
            version: VERSION,
            ids: vec![Id([6; 32])],
            kind: None,
            reason: String::new(),
        },
        Message::Nope { version: VERSION, ids: vec![], kind: Some(9), reason: "unknown".into() },
    ]
}

#[test]
fn messages_round_trip_through_bytes_and_streams() {
    let mut stream = Vec::new();
    for m in all() {
        assert_eq!(Message::decode(&m.encode().unwrap()).unwrap(), m);
        m.to_frame().write_to(&mut stream).unwrap();
    }
    let mut input = stream.as_slice();
    for m in all() {
        let frame = Frame::read_from(&mut input).unwrap().unwrap();
        assert_eq!(Message::from_frame(&frame).unwrap(), m);
    }
    assert!(Frame::read_from(&mut input).unwrap().is_none());
}

#[test]
fn malformed_frames_are_refused() {
    assert!(Frame::decode_body(&[1]).is_err());
    assert!(Frame::decode_body(&[0, 0, KIND_HAVE]).is_err(), "version 0");
    assert!(Frame::decode_body(&[1, 0, KIND_DATA, tag::ID, 40, 0, 0, 0, 1]).is_err());
    assert!(Frame::decode_body(&[1, 0, KIND_DATA, tag::ID, 1]).is_err());
    // A known kind missing what it needs.
    assert!(Message::decode(&[1, 0, KIND_DATA]).is_err());
    assert!(Message::decode(&[1, 0, KIND_WANT]).is_err());
    // An id list that is not whole ids.
    assert!(Message::decode(&[1, 0, KIND_WANT, tag::IDS, 3, 0, 0, 0, 1, 2, 3]).is_err());
    // A frame over the limit is refused before it is read.
    let mut big = ((MAX_BODY + 1) as u32).to_le_bytes().to_vec();
    big.extend_from_slice(&[1, 0, KIND_HAVE]);
    assert!(Frame::read_from(&mut big.as_slice()).is_err());
}

#[test]
fn direct_encode_decode_matches_frame_codec() {
    let ids = vec![Id([1; 32]), Id([2; 32]), Id([3; 32])];
    let samples = vec![
        Message::Have { version: VERSION, root: Some(Id([9; 32])), ids: ids.clone() },
        Message::Have { version: VERSION, root: None, ids: Vec::new() },
        Message::Want { version: VERSION, ids: ids.clone(), priority: 7 },
        Message::Data { version: VERSION, id: Id([4; 32]), bytes: vec![0xab; 4096] },
        Message::Nope { version: VERSION, ids: ids.clone(), kind: Some(99), reason: "nope".into() },
        Message::Nope { version: VERSION, ids: Vec::new(), kind: None, reason: String::new() },
        Message::Unknown { version: 2, kind: 77 },
    ];
    for msg in &samples {
        let direct = msg.encode().unwrap();
        let via_frame = msg.to_frame().encode_body().unwrap();
        assert_eq!(direct, via_frame);
        let dec_direct = Message::decode(&direct).unwrap();
        let dec_frame = Message::from_frame(&Frame::decode_body(&direct).unwrap()).unwrap();
        assert_eq!(dec_direct, dec_frame);
        assert_eq!(&dec_direct, msg);
    }
    // Duplicate tag + unknown field: first occurrence wins, unknown skipped.
    let frame = Frame {
        version: VERSION,
        kind: KIND_WANT,
        fields: vec![
            (99, vec![1, 2, 3]),
            (tag::IDS, ids[0].0.to_vec()),
            (tag::IDS, ids[1].0.to_vec()),
            (tag::PRIORITY, vec![5]),
            (tag::PRIORITY, vec![9]),
        ],
    };
    let body = frame.encode_body().unwrap();
    assert_eq!(
        Message::decode(&body).unwrap(),
        Message::from_frame(&Frame::decode_body(&body).unwrap()).unwrap()
    );
}
