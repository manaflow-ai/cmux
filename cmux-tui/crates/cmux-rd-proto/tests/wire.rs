use cmux_rd_proto::{
    Arrival, DatagramHeader, DatagramKind, DecodeError, Feedback, FrameBody, HEADER_LEN,
    INPUT_PACKET_PREFIX_LEN, InputEvent, InputPacket, MAX_ARRIVALS, Nack, REF_NONE, flags,
};
use proptest::prelude::*;

#[test]
fn header_golden_vector() {
    let header = DatagramHeader {
        flags: flags::KEYFRAME,
        kind: DatagramKind::Video,
        stream: 2,
        frame: 0x0102_0304,
        index: 1,
        count: 3,
        fec_count: 1,
        transport_seq: 0xbeef,
    };
    let bytes = header.encode();
    assert_eq!(bytes.len(), HEADER_LEN);
    assert_eq!(
        bytes,
        [
            0x11, 0x01, 0x02, 0x00, 0x04, 0x03, 0x02, 0x01, 0x01, 0x00, 0x03, 0x00, 0x01, 0x00,
            0xef, 0xbe
        ]
    );
    let mut datagram = bytes.to_vec();
    datagram.extend_from_slice(b"payload");
    let (decoded, payload) = DatagramHeader::decode(&datagram).expect("decode");
    assert_eq!(decoded, header);
    assert_eq!(payload, b"payload");
}

#[test]
fn header_rejects_bad_input() {
    assert!(matches!(DatagramHeader::decode(&[0x11, 0x01]), Err(DecodeError::Truncated { .. })));
    let mut bytes = DatagramHeader {
        flags: 0,
        kind: DatagramKind::Video,
        stream: 0,
        frame: 1,
        index: 0,
        count: 1,
        fec_count: 0,
        transport_seq: 0,
    }
    .encode();
    bytes[0] = 0x20;
    assert_eq!(DatagramHeader::decode(&bytes), Err(DecodeError::Version(2)));
    bytes[0] = 0x10;
    bytes[1] = 99;
    assert_eq!(DatagramHeader::decode(&bytes), Err(DecodeError::Kind(99)));
    // A parity index on a video datagram is refused.
    bytes[1] = DatagramKind::Video as u8;
    bytes[8] = 1;
    assert!(DatagramHeader::decode(&bytes).is_err());
}

#[test]
fn frame_body_ignores_padding() {
    let body = FrameBody {
        t_capture_us: 42,
        ref_frame: REF_NONE,
        ltr_token: None,
        access_unit: vec![0, 0, 0, 1, 0x65],
    };
    let mut bytes = body.encode();
    bytes.resize(bytes.len() + 100, 0);
    assert_eq!(FrameBody::decode(&bytes).expect("decode"), body);
}

#[test]
fn a_tokenless_frame_whose_access_unit_starts_with_a_short_nal_keeps_every_byte() {
    // A 4-byte PPS then a slice: bytes 8..12 of the access unit are a start code, which
    // the old decoder took for a token's end and so stripped the PPS. With LTR off.
    let access_unit = vec![0, 0, 0, 1, 0x68, 0xce, 0x3c, 0x80, 0, 0, 0, 1, 0x65, 0x88, 0x84, 0x00];
    let body = FrameBody { t_capture_us: 7, ref_frame: 3, ltr_token: None, access_unit };
    let mut bytes = body.encode();
    assert_eq!(bytes.len(), cmux_rd_proto::FRAME_PREFIX_LEN + 16, "version-1 layout");
    bytes.resize(bytes.len() + 64, 0);
    assert_eq!(FrameBody::decode(&bytes).expect("decode"), body);
}

#[test]
fn a_frame_with_an_ltr_token_round_trips_padded() {
    let body = FrameBody {
        t_capture_us: 9,
        ref_frame: 2,
        ltr_token: Some(0x0102_0304_0506_0708),
        access_unit: vec![0, 0, 0, 1, 0x68, 0xce, 0x3c, 0x80, 0, 0, 0, 1, 0x41, 0x9a],
    };
    let mut bytes = body.encode();
    assert_eq!(bytes.len(), body.encoded_len());
    bytes.resize(bytes.len() + 64, 0);
    assert_eq!(FrameBody::decode(&bytes).expect("decode"), body);
}

#[test]
fn text_is_truncated_on_a_char_boundary() {
    let long = "é".repeat(200);
    let packet = InputPacket { first_seq: 1, events: vec![InputEvent::Text(long)] };
    let decoded = InputPacket::decode(&packet.encode()).expect("decode");
    let InputEvent::Text(text) = &decoded.events[0] else { panic!("text") };
    assert!(text.len() <= cmux_rd_proto::MAX_TEXT_BYTES);
    assert!(text.chars().all(|c| c == 'é'));
}

fn event() -> impl Strategy<Value = InputEvent> {
    prop_oneof![
        (any::<u32>(), any::<bool>()).prop_map(|(usage, down)| InputEvent::Key { usage, down }),
        (any::<i32>(), any::<i32>()).prop_map(|(x, y)| InputEvent::Pointer { x, y }),
        (any::<u8>(), any::<bool>()).prop_map(|(button, down)| InputEvent::Button { button, down }),
        (any::<i32>(), any::<i32>(), any::<bool>())
            .prop_map(|(dx, dy, precise)| InputEvent::Scroll { dx, dy, precise }),
        (any::<i32>(), any::<i32>(), any::<bool>(), 0u8..=0x3f, 0u8..=0x3f).prop_map(
            |(dx, dy, precise, phase, momentum)| InputEvent::ScrollPhased {
                dx,
                dy,
                precise,
                phase,
                momentum
            }
        ),
        "[a-zA-Z0-9 é]{0,300}".prop_map(InputEvent::Text),
        (any::<bool>(), proptest::collection::vec(any::<u8>(), 0..64))
            .prop_map(|(must_deliver, bytes)| InputEvent::Service { must_deliver, bytes }),
    ]
}

proptest! {
    #[test]
    fn input_round_trips(first_seq in any::<u32>(), events in proptest::collection::vec(event(), 0..20)) {
        let packet = InputPacket { first_seq, events };
        let encoded = packet.encode();
        let expected_len: usize =
            INPUT_PACKET_PREFIX_LEN + packet.events.iter().map(InputEvent::encoded_len).sum::<usize>();
        prop_assert_eq!(encoded.len(), expected_len);
        let decoded = InputPacket::decode(&encoded).expect("decode");
        // Text longer than MAX_TEXT_BYTES arrives cut on a character boundary.
        let truncated: Vec<InputEvent> = packet
            .events
            .iter()
            .map(|e| match e {
                InputEvent::Text(t) => {
                    let mut end = t.len().min(cmux_rd_proto::MAX_TEXT_BYTES);
                    while !t.is_char_boundary(end) {
                        end -= 1;
                    }
                    InputEvent::Text(t[..end].to_owned())
                }
                other => other.clone(),
            })
            .collect();
        prop_assert_eq!(decoded, InputPacket { first_seq, events: truncated });
    }

    #[test]
    fn feedback_round_trips(
        acked in any::<u32>(),
        decode_us in any::<u32>(),
        need in any::<bool>(),
        arrivals in proptest::collection::vec((any::<u16>(), any::<u32>()), 0..=MAX_ARRIVALS),
        tokens in proptest::collection::vec(any::<u64>(), 0..=16),
        nacks in proptest::collection::vec((any::<u32>(), proptest::collection::vec(any::<u16>(), 0..10)), 0..4),
    ) {
        let feedback = Feedback {
            acked_frame: acked,
            decode_us,
            need_recovery: need,
            acked_ltr_tokens: tokens,
            arrivals: arrivals.into_iter().map(|(transport_seq, arrival_us)| Arrival { transport_seq, arrival_us }).collect(),
            nacks: nacks.into_iter().map(|(frame, indexes)| Nack { frame, indexes }).collect(),
        };
        prop_assert_eq!(Feedback::decode(&feedback.encode()).expect("decode"), feedback);
    }

    #[test]
    fn decoders_never_panic(bytes in proptest::collection::vec(any::<u8>(), 0..300)) {
        let _ = DatagramHeader::decode(&bytes);
        let _ = InputPacket::decode(&bytes);
        let _ = Feedback::decode(&bytes);
        let _ = FrameBody::decode(&bytes);
    }
}

#[test]
fn feedback_with_128_arrivals_keeps_its_version_1_layout_and_round_trips_with_ltr_tokens() {
    // 128 arrivals encode their count as 0x80 0x00. A decoder that read a high-bit first byte
    // as an LTR marker lost every arrival of a full chunk (cmux#44354).
    let arrivals: Vec<Arrival> = (0..MAX_ARRIVALS as u16)
        .map(|seq| Arrival { transport_seq: seq, arrival_us: u32::from(seq) * 10 })
        .collect();
    let legacy = Feedback { acked_frame: 7, arrivals, ..Feedback::default() };
    let bytes = legacy.encode();
    assert_eq!(&bytes[9..11], &[0x80, 0x00], "the arrival count stays where version 1 put it");
    assert_eq!(Feedback::decode(&bytes).expect("decode"), legacy);

    let with_tokens = Feedback { acked_ltr_tokens: vec![1, u64::MAX], ..legacy };
    assert_eq!(Feedback::decode(&with_tokens.encode()).expect("decode"), with_tokens);
}

#[test]
fn large_frames_without_parity_are_accepted_and_large_fec_blocks_refused() {
    let header = |count: u16, fec_count: u16, index: u16, kind: DatagramKind| {
        DatagramHeader {
            flags: 0,
            kind,
            stream: 0,
            frame: 1,
            index,
            count,
            fec_count,
            transport_seq: 0,
        }
        .encode()
    };
    assert!(DatagramHeader::decode(&header(300, 0, 299, DatagramKind::Video)).is_ok());
    // Parity past one block is split across interleaved blocks (`fec_blocks`): valid while
    // every block fits 255 shards and there is no more parity than data.
    assert!(DatagramHeader::decode(&header(300, 1, 300, DatagramKind::Fec)).is_ok());
    assert!(DatagramHeader::decode(&header(300, 30, 329, DatagramKind::Fec)).is_ok());
    assert!(DatagramHeader::decode(&header(300, 301, 300, DatagramKind::Fec)).is_err());
    assert!(DatagramHeader::decode(&header(300, 30, 330, DatagramKind::Fec)).is_err());
    assert!(DatagramHeader::decode(&header(254, 1, 254, DatagramKind::Fec)).is_ok());
    assert!(DatagramHeader::decode(&header(4097, 0, 0, DatagramKind::Video)).is_err());
}

#[test]
fn stream_frames_split_at_any_chunk_boundary() {
    use cmux_rd_proto::{STREAM_CONTROL, STREAM_DATAGRAM, StreamDeframer, encode_stream_frame};
    let mut bytes = Vec::new();
    encode_stream_frame(STREAM_CONTROL, br#"{"t":"stop"}"#, &mut bytes).expect("control");
    encode_stream_frame(STREAM_DATAGRAM, &[7u8; 40], &mut bytes).expect("datagram");
    assert_eq!(&bytes[..5], &[1, 12, 0, 0, 0]);
    for chunk in 1..bytes.len() {
        let mut d = StreamDeframer::default();
        let mut frames = Vec::new();
        for part in bytes.chunks(chunk) {
            d.extend(part);
            while let Some(f) = d.next_frame().expect("frame") {
                frames.push(f);
            }
        }
        assert_eq!(frames.len(), 2);
        assert_eq!(frames[0], (STREAM_CONTROL, br#"{"t":"stop"}"#.to_vec()));
        assert_eq!(frames[1], (STREAM_DATAGRAM, vec![7u8; 40]));
        assert_eq!(d.buffered(), 0);
    }
}

#[test]
fn stream_refuses_unknown_types_and_oversized_lengths() {
    use cmux_rd_proto::{MAX_STREAM_FRAME, StreamDeframer, encode_stream_frame};
    assert!(encode_stream_frame(9, b"x", &mut Vec::new()).is_err());
    let mut d = StreamDeframer::default();
    d.extend(&[9, 1, 0, 0, 0, 0]);
    assert!(d.next_frame().is_err());
    // The failure is sticky.
    d.extend(&[1, 0, 0, 0, 0]);
    assert!(d.next_frame().is_err());
    let mut d = StreamDeframer::default();
    d.extend(&[2]);
    d.extend(&((MAX_STREAM_FRAME as u32) + 1).to_le_bytes());
    assert!(d.next_frame().is_err());
}

#[test]
fn many_small_frames_in_one_chunk_are_all_read() {
    use cmux_rd_proto::{STREAM_CONTROL, StreamDeframer, encode_stream_frame};
    let mut bytes = Vec::new();
    for _ in 0..100_000 {
        encode_stream_frame(STREAM_CONTROL, b"", &mut bytes).expect("control");
    }
    bytes.extend_from_slice(&[STREAM_CONTROL, 3, 0]);
    let mut d = StreamDeframer::default();
    d.extend(&bytes);
    let mut n = 0;
    while let Some((kind, payload)) = d.next_frame().expect("frame") {
        assert_eq!((kind, payload.len()), (STREAM_CONTROL, 0));
        n += 1;
    }
    assert_eq!(n, 100_000);
    // Only the partial frame stays, and it completes with the next chunk.
    assert_eq!(d.buffered(), 3);
    d.extend(&[0, 0, b'a', b'b', b'c']);
    assert_eq!(d.next_frame().expect("frame"), Some((STREAM_CONTROL, b"abc".to_vec())));
    assert_eq!(d.buffered(), 0);
}

/// The stream carrier bytes of `{"t":"stop"}` then a 3-byte datagram. The
/// same vector is pinned in cmux-rd-host's src/wire.rs tests (which also
/// round-trip it through the host's writer and reader).
#[test]
fn stream_framing_matches_the_golden_vector() {
    use cmux_rd_proto::{STREAM_CONTROL, STREAM_DATAGRAM, StreamDeframer, encode_stream_frame};
    const GOLDEN: &[u8] = &[
        1, 12, 0, 0, 0, b'{', b'"', b't', b'"', b':', b'"', b's', b't', b'o', b'p', b'"', b'}', 2,
        3, 0, 0, 0, 7, 7, 7,
    ];
    let mut bytes = Vec::new();
    encode_stream_frame(STREAM_CONTROL, br#"{"t":"stop"}"#, &mut bytes).expect("control");
    encode_stream_frame(STREAM_DATAGRAM, &[7, 7, 7], &mut bytes).expect("datagram");
    assert_eq!(bytes, GOLDEN);
    let mut d = StreamDeframer::default();
    d.extend(GOLDEN);
    assert_eq!(d.next_frame().expect("frame"), Some((STREAM_CONTROL, br#"{"t":"stop"}"#.to_vec())));
    assert_eq!(d.next_frame().expect("frame"), Some((STREAM_DATAGRAM, vec![7, 7, 7])));
}

#[test]
fn service_events_have_tag_0x80_and_refuse_unknown_flag_bits() {
    let packet = InputPacket {
        first_seq: 5,
        events: vec![InputEvent::Service { must_deliver: true, bytes: vec![9, 8] }],
    };
    let bytes = packet.encode();
    // u32 first_seq, u8 n, then tag, flags, u16 len, payload.
    assert_eq!(bytes, vec![5, 0, 0, 0, 1, 0x80, 0x01, 2, 0, 9, 8]);
    assert_eq!(InputPacket::decode(&bytes).expect("decode"), packet);
    let mut unknown = bytes;
    unknown[6] = 0x03;
    assert!(InputPacket::decode(&unknown).is_err());
    let mut too_long = vec![5, 0, 0, 0, 1, 0x80, 0x00];
    too_long.extend_from_slice(&(cmux_rd_proto::MAX_SERVICE_BYTES as u16 + 1).to_le_bytes());
    too_long.extend(std::iter::repeat_n(0u8, cmux_rd_proto::MAX_SERVICE_BYTES + 1));
    assert!(InputPacket::decode(&too_long).is_err());
}

#[test]
fn phased_scroll_events_have_tag_6_and_refuse_unknown_phase_bits() {
    use cmux_rd_proto::scroll_phase;
    let packet = InputPacket {
        first_seq: 5,
        events: vec![InputEvent::ScrollPhased {
            dx: -150,
            dy: 300,
            precise: true,
            phase: scroll_phase::BEGAN,
            momentum: 0,
        }],
    };
    let bytes = packet.encode();
    // u32 first_seq, u8 n, then tag, i32 dx, i32 dy, u8 precise, u8 phase, u8 momentum.
    assert_eq!(bytes, vec![5, 0, 0, 0, 1, 6, 0x6a, 0xff, 0xff, 0xff, 0x2c, 0x01, 0, 0, 1, 1, 0]);
    assert_eq!(packet.events[0].encoded_len(), 12);
    assert_eq!(InputPacket::decode(&bytes).expect("decode"), packet);
    // Every AppKit bit decodes, in both bytes; a bit AppKit does not define is refused.
    let mut all = bytes.clone();
    all[15] = scroll_phase::ALL;
    all[16] = scroll_phase::ALL;
    assert!(InputPacket::decode(&all).is_ok());
    for (at, value) in [(15, 0x40), (16, 0x80), (14, 2)] {
        let mut bad = bytes.clone();
        bad[at] = value;
        assert!(InputPacket::decode(&bad).is_err(), "byte {at} = {value:#x}");
    }
    assert!(InputPacket::decode(&bytes[..bytes.len() - 1]).is_err(), "short event");
}

/// Bulk chunks (rd change C5): stream frame type 3, `u64 transfer`, `u64
/// offset`, bytes, at most 64 KiB per frame.
#[test]
fn bulk_frames_ride_the_stream_carrier_and_round_trip() {
    use cmux_rd_proto::{
        BulkFrame, MAX_BULK_CHUNK, STREAM_BULK, StreamDeframer, encode_stream_frame,
    };
    let frame = BulkFrame { transfer: 7, offset: 65_520, bytes: vec![9; 300] };
    let payload = frame.encode();
    assert_eq!(&payload[..16], &[7, 0, 0, 0, 0, 0, 0, 0, 0xf0, 0xff, 0, 0, 0, 0, 0, 0]);
    let mut bytes = Vec::new();
    encode_stream_frame(STREAM_BULK, &payload, &mut bytes).expect("bulk is a stream frame type");
    let mut d = StreamDeframer::default();
    d.extend(&bytes);
    let (kind, got) = d.next_frame().expect("frame").expect("whole");
    assert_eq!(kind, STREAM_BULK);
    assert_eq!(BulkFrame::decode(&got).expect("decode"), frame);
    let too_big = BulkFrame { transfer: 1, offset: 0, bytes: vec![0; MAX_BULK_CHUNK + 1] }.encode();
    assert!(BulkFrame::decode(&too_big).is_err());
    assert!(BulkFrame::decode(&[1, 2, 3]).is_err());
}
