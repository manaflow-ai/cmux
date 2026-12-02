use super::*;
use cmux_rd_core::flow::Rect;
use cmux_rd_engine::{Encoded, EngineConfig, MediaEngine};

/// The real rd media engine as the host, the bridge as its viewer and a
/// fixed 1.5 Mbit/s lane target: the host's own controller settles near
/// the lane's target, and every frame reaches the track in order.
#[test]
fn the_hosts_bitrate_follows_the_lanes_target() {
    let mut engine = MediaEngine::new(
        EngineConfig { width: 804, height: 1444, max_fps: 60, max_datagram: 1332, ..EngineConfig::default() },
        0,
    );
    let mut bridge = TrackBridge::new();
    let target_bps = 1_500_000u64;
    let mut now = 0u64;
    let mut request = engine.start(now);
    let mut frames = Vec::new();
    let mut targets = Vec::new();
    let mut idrs = 0;
    for _ in 0..1200 {
        now += 8_333;
        if let Some(req) = request.take() {
            targets.push(req.target_kbps);
            idrs += u32::from(req.force_idr);
            // An encoder that hits the target at 60 fps.
            let size = (u64::from(req.target_kbps) * 1000 / 8 / 60).max(200) as usize;
            let mut au = vec![0, 0, 0, 1, if req.force_idr { 0x65 } else { 0x41 }];
            au.resize(size, 0x5a);
            let out = engine
                .encoded(
                    &req,
                    Some(Encoded { access_unit: au, idr: req.force_idr, t_capture_us: now, ltr_token: None }),
                    now,
                )
                .unwrap();
            for d in &out.datagrams {
                let (header, payload) = DatagramHeader::decode(d).unwrap();
                assert!(TrackBridge::takes(&header));
                frames.extend(bridge.on_datagram(&header, payload, d.len(), target_bps, now));
            }
            request = out.encode;
        }
        let feedback = bridge.feedback(false, now);
        let mut deframer = cmux_rd_proto::StreamDeframer::default();
        deframer.extend(&feedback);
        while let Ok(Some((_, d))) = deframer.next_frame() {
            let out = engine.on_datagram(&d, true, now);
            request = request.or(out.encode);
        }
        let full = Rect { x: 0, y: 0, width: 804, height: 1444 };
        request = request.or(engine.damage(0, full, now));
        request = request.or(engine.poll(now));
    }
    let settled: Vec<u32> = targets[targets.len() - 60..].to_vec();
    let mean = settled.iter().map(|&t| u64::from(t)).sum::<u64>() / settled.len() as u64;
    // Started at 8 Mbit/s; the virtual bottleneck pulls it to the lane.
    assert!(targets[0] >= 7_000, "{}", targets[0]);
    assert!((900..=2_200).contains(&mean), "settled at {mean} kbit/s: {settled:?}");
    assert!(idrs >= 1);
    for w in frames.windows(2) {
        assert!(w[1].frame > w[0].frame);
    }
    assert!(frames.len() > 300, "{}", frames.len());
}

/// A full window holds the ack, so the host encodes no further frame
/// until the lane drains; a keyframe request reaches the host.
#[test]
fn a_full_window_holds_the_hosts_frame_gate_and_pli_forces_an_idr() {
    let mut engine = MediaEngine::new(EngineConfig::default(), 0);
    let mut bridge = TrackBridge::new();
    // The engine's first frame is an IDR anyway.
    bridge.recovery = false;
    let mut now = 0;
    let req = engine.start(now).unwrap();
    assert!(req.force_idr);
    let out = engine
        .encoded(
            &req,
            Some(Encoded {
                access_unit: vec![0, 0, 0, 1, 0x65, 1, 2, 3],
                idr: true,
                t_capture_us: 0,
                ltr_token: None,
            }),
            now,
        )
        .unwrap();
    // On an idle link a one-datagram frame goes out with a parity copy:
    // the first datagram completes the frame and the copy adds nothing.
    let mut delivered = 0;
    for d in &out.datagrams {
        let (header, payload) = DatagramHeader::decode(d).unwrap();
        delivered += bridge.on_datagram(&header, payload, d.len(), 2_000_000, now).len();
    }
    assert_eq!(delivered, 1);
    let deliver = |engine: &mut MediaEngine, bytes: Vec<u8>, now: u64| {
        let mut deframer = cmux_rd_proto::StreamDeframer::default();
        deframer.extend(&bytes);
        let mut encode = None;
        while let Ok(Some((_, d))) = deframer.next_frame() {
            encode = encode.or(engine.on_datagram(&d, true, now).encode);
        }
        encode
    };
    now += 40_000;
    let full = Rect { x: 0, y: 0, width: 1920, height: 1080 };
    assert!(engine.damage(0, full, now).is_none(), "frame 1 is still in flight");
    // Congested: the ack is held, the gate stays shut.
    assert!(deliver(&mut engine, bridge.feedback(true, now), now).is_none());
    assert_eq!(bridge.held_acks, 1);
    now += 20_000;
    assert!(engine.poll(now).is_none());
    // The window drains: the ack goes and the coalesced damage encodes.
    let next = deliver(&mut engine, bridge.feedback(false, now), now).expect("frame 2");
    assert!(!next.force_idr);
    // The phone's PLI.
    bridge.request_keyframe();
    now += 300_000;
    let _ = engine.encoded(&next, None, now);
    let recovery = deliver(&mut engine, bridge.feedback(false, now), now).expect("recovery");
    assert!(recovery.force_idr);
}

/// A tab takes the lane back right after it lost it: the host's newest
/// frame went to the phone on the channel (the bridge now answers for
/// the main stream, so the phone's ack of it never reaches the host),
/// and the IDR the loss asked for is under the host's minimum forced-IDR
/// interval old, so the new bridge's first recovery is refused. The
/// bridge keeps asking until a keyframe is on the track (on a loaded
/// runner `the_shown_tab_takes_the_lane_back_over_webrtc` once waited
/// out its 10 s with no frame at all).
#[test]
fn a_lane_taken_back_right_after_it_was_lost_still_gets_a_keyframe() {
    let mut engine = MediaEngine::new(EngineConfig::default(), 0);
    let encode = |engine: &mut MediaEngine, req: &cmux_rd_engine::EncodeRequest, now: u64| {
        let au = vec![0, 0, 0, 1, if req.force_idr { 0x65 } else { 0x41 }, 1, 2, 3];
        let encoded = Encoded { access_unit: au, idr: req.force_idr, t_capture_us: now, ltr_token: None };
        engine.encoded(req, Some(encoded), now).unwrap()
    };
    let phone_feedback = |acked_frame: u32, need_recovery: bool| {
        let mut datagram = Vec::new();
        DatagramHeader {
            flags: 0,
            kind: DatagramKind::Feedback,
            stream: MAIN_STREAM,
            frame: 0,
            index: 0,
            count: 0,
            fec_count: 0,
            transport_seq: 0,
        }
        .encode_into(&mut datagram);
        datagram.extend_from_slice(&Feedback { acked_frame, need_recovery, ..Feedback::default() }.encode());
        datagram
    };
    let full = Rect { x: 0, y: 0, width: 1920, height: 1080 };
    // Frame 1 goes to the phone on the channel; the phone acks it and,
    // as the lane moves away, asks for an IDR: frame 2, also on the
    // channel, whose ack the phone sends after the lane came back.
    let mut now = 0;
    let first = engine.start(now).unwrap();
    let _ = encode(&mut engine, &first, now);
    now += 50_000;
    let second = engine.on_datagram(&phone_feedback(1, true), true, now).encode.expect("the forced IDR");
    assert!(second.force_idr);
    let _ = encode(&mut engine, &second, now);
    // The tab takes the lane back 20 ms later.
    now += 20_000;
    let mut bridge = TrackBridge::new();
    let mut keyframe_at = None;
    while now < 1_000_000 && keyframe_at.is_none() {
        let mut deframer = cmux_rd_proto::StreamDeframer::default();
        deframer.extend(&bridge.feedback(false, now));
        let mut request = None;
        while let Ok(Some((_, d))) = deframer.next_frame() {
            request = request.or(engine.on_datagram(&d, true, now).encode);
        }
        request = request.or(engine.damage(0, full, now)).or(engine.poll(now));
        if let Some(req) = request {
            for d in &encode(&mut engine, &req, now).datagrams {
                let (header, payload) = DatagramHeader::decode(d).unwrap();
                let frames = bridge.on_datagram(&header, payload, d.len(), 2_000_000, now);
                if frames.iter().any(|f| f.flags & cmux_rd_proto::flags::KEYFRAME != 0) {
                    keyframe_at = Some(now);
                }
            }
        }
        now += 10_000;
    }
    assert!(keyframe_at.is_some(), "no keyframe reached the track in a second");
}

#[test]
fn only_the_main_streams_media_is_the_bridges() {
    let header = |kind, stream| DatagramHeader {
        flags: 0,
        kind,
        stream,
        frame: 1,
        index: 0,
        count: 1,
        fec_count: 0,
        transport_seq: 0,
    };
    assert!(TrackBridge::takes(&header(DatagramKind::Video, 0)));
    assert!(TrackBridge::takes(&header(DatagramKind::Fec, 0)));
    assert!(!TrackBridge::takes(&header(DatagramKind::Video, 3)), "popups stay on the channel");
    assert!(!TrackBridge::takes(&header(DatagramKind::ClockPong, 0)));
    assert!(!TrackBridge::takes(&header(DatagramKind::InputAck, 0)));
    let mut feedback = Vec::new();
    header(DatagramKind::Feedback, 0).encode_into(&mut feedback);
    feedback.extend(Feedback::default().encode());
    assert!(phone_datagram_superseded(&feedback));
}
