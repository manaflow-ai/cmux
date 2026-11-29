use super::*;

#[test]
fn rtp_and_rtcp_are_told_apart_by_the_payload_type_byte() {
    let pli = rtcp::payload_feedbacks::picture_loss_indication::PictureLossIndication {
        sender_ssrc: 1,
        media_ssrc: 2,
    };
    let packets: RtcpPackets = vec![Box::new(pli)];
    assert!(is_rtcp(&rtcp::packet::marshal(&packets).unwrap()));
    for marker in [false, true] {
        let rtp = rtp::packet::Packet {
            header: rtp::header::Header {
                version: 2,
                marker,
                payload_type: super::super::DEFAULT_PAYLOAD_TYPE,
                ..Default::default()
            },
            payload: Bytes::from_static(&[1, 2, 3]),
        };
        assert!(!is_rtcp(&rtp.marshal().unwrap()));
    }
}

/// The largest packet the sender makes fits the 1280-byte tunnel's
/// datagram service (1232 bytes) with room for more extensions.
#[test]
fn a_full_rtp_packet_fits_one_tunnel_datagram() {
    let max_datagram = 1280 - 48;
    let payload = max_payload(max_datagram);
    assert!(payload >= 1100, "{payload}");
    let mut packet = rtp::packet::Packet {
        header: rtp::header::Header {
            version: 2,
            payload_type: super::super::DEFAULT_PAYLOAD_TYPE,
            ..Default::default()
        },
        payload: Bytes::from(vec![7u8; payload]),
    };
    packet.header.set_extension(1, Bytes::from_static(&[0, 1])).unwrap();
    packet.header.set_extension(2, Bytes::from_static(&[0, 1, 2])).unwrap();
    packet.header.set_extension(3, Bytes::from_static(&[0])).unwrap();
    assert!(packet.marshal().unwrap().len() <= max_datagram);
}

#[test]
fn the_bottleneck_paces_and_drops_past_its_queue() {
    let mut shaper = Shaper::new(Impairment { cap_bps: 1_000_000, ..Impairment::default() });
    let now = shaper.next_free;
    // 1000 + 60 bytes at 1 Mbit/s: about 8.5 ms each.
    let first = shaper.depart(0, 1000, now).unwrap();
    let second = shaper.depart(0, 1000, now).unwrap();
    let gap = second.duration_since(first);
    assert!((8_000..9_000).contains(&gap.as_micros()), "{gap:?}");
    let mut dropped = 0;
    for _ in 0..100 {
        if shaper.depart(0, 1000, now).is_none() {
            dropped += 1;
        }
    }
    // About 250 ms of queue: 29 packets; the rest are dropped.
    assert!((60..=75).contains(&dropped), "{dropped}");
}

#[test]
fn a_blackout_drops_its_window_and_the_resends_of_it() {
    let mut shaper = Shaper::new(Impairment {
        blackout: Some((Duration::from_millis(100), Duration::from_millis(50))),
        ..Impairment::default()
    });
    let t0 = Instant::now();
    let ms = |n| t0 + Duration::from_millis(n);
    // The clock starts at the first packet.
    assert!(shaper.depart(0, 100, ms(0)).is_some());
    assert!(shaper.depart(1, 100, ms(99)).is_some());
    assert!(shaper.depart(2, 100, ms(100)).is_none());
    assert!(shaper.depart(3, 100, ms(149)).is_none());
    assert!(shaper.depart(4, 100, ms(150)).is_some());
    // NACKed later: still lost. Packet 1 resent: goes.
    assert!(shaper.depart(2, 100, ms(300)).is_none());
    assert!(shaper.depart(3, 100, ms(300)).is_none());
    assert!(shaper.depart(1, 100, ms(300)).is_some());
}
