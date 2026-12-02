use super::*;

#[test]
fn round_trip_and_partial_input() {
    let mut codec = FrameCodec;
    let mut buffer = BytesMut::new();
    let frame = Frame::new(7, FrameType::Data, Bytes::from_static(b"hello"));
    codec.encode(frame.clone(), &mut buffer).unwrap();
    assert_eq!(&buffer[..9], &[0, 0, 0, 10, 0, 0, 0, 7, 1]);
    let mut partial = buffer.split_to(6);
    assert!(codec.decode(&mut partial).unwrap().is_none());
    partial.unsplit(buffer);
    assert_eq!(codec.decode(&mut partial).unwrap(), Some(frame));
    assert!(partial.is_empty());
}

#[test]
fn held_data_round_trips_with_its_original_queue_charge() {
    let plain = Bytes::from("a terminal row / another chat delta\n".repeat(200));
    let mut frame = Frame::new(9, FrameType::Data, plain.clone());
    frame.deflate_if_smaller();
    assert_eq!(frame.kind, FrameType::DeflatedData);
    assert!(frame.payload.len() < plain.len());
    assert_eq!(frame.queue_bytes(), plain.len());
    let mut wire = BytesMut::new();
    FrameCodec.encode(frame.clone(), &mut wire).unwrap();
    assert_eq!(FrameCodec.decode(&mut wire).unwrap().unwrap().into_data().unwrap(), plain);

    let mut trailing = frame.payload.to_vec();
    trailing.push(0);
    assert!(Frame::new(9, frame.kind, trailing).into_data().is_err());
    for size in [0, plain.len() - 1, plain.len() + 1, MAX_PAYLOAD + 1] {
        let mut corrupt = frame.payload.to_vec();
        corrupt[..4].copy_from_slice(&(size as u32).to_be_bytes());
        assert!(Frame::new(9, frame.kind, corrupt).into_data().is_err());
    }
    let end = frame.payload.len() - 1;
    assert!(Frame::new(9, frame.kind, frame.payload.slice(..end)).into_data().is_err());

    let mut small = Frame::new(9, FrameType::Data, Bytes::from_static(b"abcde"));
    small.deflate_if_smaller();
    assert_eq!(small.kind, FrameType::Data);
    assert_eq!(small.payload.as_ref(), b"abcde");
}

#[test]
fn rejects_unknown_type_and_oversize() {
    let mut codec = FrameCodec;
    let mut bad = BytesMut::from(&[0u8, 0, 0, 5, 0, 0, 0, 1, 11][..]);
    assert!(matches!(codec.decode(&mut bad), Err(FrameError::UnknownType(11))));
    let mut huge = BytesMut::from(&[0xffu8, 0xff, 0xff, 0xff][..]);
    assert!(matches!(codec.decode(&mut huge), Err(FrameError::TooLarge(_))));
}

/// Base shipped wire type 5 as the parked link's deflated data and 6 as
/// classes' sequenced chunk, so the reliable link's frames sit above them.
#[test]
fn types_5_and_6_are_base_frames_and_the_reliable_frames_are_7_to_10() {
    let wire = [
        (5u8, FrameType::DeflatedData),
        (6, FrameType::Sequenced),
        (7, FrameType::Seq),
        (8, FrameType::Ack),
        (9, FrameType::Hello),
        (10, FrameType::Bye),
    ];
    for (byte, kind) in wire {
        assert_eq!(FrameType::from_u8(byte), Some(kind), "type {byte}");
        assert_eq!(kind as u8, byte, "{kind:?}");
        let mut buffer = BytesMut::from(&[0u8, 0, 0, 5, 0, 0, 0, 1, byte][..]);
        let frame = FrameCodec.decode(&mut buffer).unwrap().expect("a whole frame");
        assert_eq!(frame.kind, kind, "type {byte} decodes as {kind:?}");
    }
    assert_ne!(FrameType::from_u8(5), Some(FrameType::Seq));
    assert_ne!(FrameType::from_u8(6), Some(FrameType::Seq));
}
