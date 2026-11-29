use super::*;
use crate::media::h264::tests::access_unit;
use crate::media::twcc::Recorder;
use webrtc::rtcp::transport_feedbacks::transport_layer_nack::nack_pairs_from_sequence_numbers;

fn twcc_seq(packet: &Packet) -> u16 {
    let ext = packet.header.get_extension(super::super::DEFAULT_TWCC_EXT_ID).unwrap();
    u16::from_be_bytes([ext[0], ext[1]])
}

fn report(core: &mut SenderCore, seqs: impl IntoIterator<Item = u16>, at_us: i64, now_us: u64) {
    let seqs: Vec<_> = seqs.into_iter().collect();
    let mut recorder = Recorder::new(9);
    for &seq in &seqs {
        recorder.record(core.config.ssrc, seq, at_us);
    }
    let feedback = recorder.build_feedback_packet();
    let reported: Vec<_> = feedback
        .iter()
        .filter_map(|p| p.as_any().downcast_ref::<TransportLayerCc>())
        .flat_map(twcc::results)
        .filter_map(|r| r.arrival_us.map(|_| r.seq))
        .collect();
    assert_eq!(reported, seqs, "fixture must report every supplied arrival");
    core.on_rtcp(&feedback, now_us);
}

#[test]
fn reordered_twcc_chunks_do_not_invent_loss_or_cut_bitrate() {
    let mut core = SenderCore::new(SenderConfig::default(), 1);
    let start = core.state().target_bps;
    for _ in 0..300 {
        core.stamp(&mut Packet::default(), 0);
    }
    report(&mut core, 200..300, 25_000, 50_000);
    report(&mut core, 100..200, 25_000, 75_000);
    report(&mut core, 0..100, 25_000, 100_000);
    for i in 0..12 {
        let now = 125_000 + i * 50_000;
        let seq = core.twcc_seq;
        core.stamp(&mut Packet::default(), now);
        core.stamp(&mut Packet::default(), now);
        report(&mut core, seq..seq + 2, now as i64 + 25_000, now + 50_000);
    }
    assert_eq!(core.state().loss, 0.0);
    assert!(core.state().target_bps >= start);
}

#[test]
fn deferred_loss_uses_settled_packet_weight_not_current_twcc_size() {
    let mut core = SenderCore::new(SenderConfig::default(), 1);
    let start = core.state().target_bps;
    for _ in 0..100 {
        core.stamp(&mut Packet::default(), 0);
    }
    // One of the first four packets is lost; the other96 arrive later.
    // The first tiny settlement must not become a25% congestion sample.
    report(&mut core, [0, 1, 3], 25_000, 50_000);
    report(&mut core, 4..100, 25_000, 100_000);
    core.on_twcc(&TransportLayerCc::default(), 150_000);
    assert!(core.state().loss > 0.0, "the first gap must have settled");
    assert!(core.state().target_bps >= start, "four settled packets are not a congestion window");
    for i in 0..12 {
        let now = 150_000 + i * 50_000;
        let seq = core.twcc_seq;
        core.stamp(&mut Packet::default(), now);
        core.stamp(&mut Packet::default(), now);
        report(&mut core, seq..seq + 2, now as i64 + 25_000, now + 50_000);
    }
    assert!(core.state().target_bps >= start, "a1% loss window must not lower the target");
}

#[test]
fn path_change_discards_pending_loss_before_new_path_feedback() {
    let mut core = SenderCore::new(SenderConfig::default(), 1);
    for _ in 0..100 {
        core.stamp(&mut Packet::default(), 0);
    }
    report(&mut core, 90..100, 25_000, 50_000);
    core.on_path_change(75_000);
    core.stamp(&mut Packet::default(), 100_000);
    core.stamp(&mut Packet::default(), 100_000);
    report(&mut core, 100..102, 125_000, 200_000);
    assert_eq!(core.state().loss, 0.0, "old-path gaps must not reach new-path feedback");
}

#[test]
fn frames_get_consecutive_sequence_numbers_a_marker_and_the_capture_timestamp() {
    let mut core = SenderCore::new(SenderConfig::default(), super::super::DEFAULT_TWCC_EXT_ID);
    let a = core.frame(&OutgoingFrame { access_unit: access_unit(true, 4000, 3), capture_us: 1_000_000 }, 0);
    let b =
        core.frame(&OutgoingFrame { access_unit: access_unit(false, 200, 4), capture_us: 1_016_000 }, 16_000);
    assert!(a.len() > 3 && b.len() == 1);
    let all: Vec<_> = a.iter().chain(&b).collect();
    for pair in all.windows(2) {
        assert_eq!(pair[1].header.sequence_number, pair[0].header.sequence_number.wrapping_add(1));
        assert_eq!(twcc_seq(pair[1]), twcc_seq(pair[0]).wrapping_add(1));
    }
    assert!(a.last().unwrap().header.marker && !a[0].header.marker);
    assert_eq!(a[0].header.timestamp, 90_000);
    assert_eq!(b[0].header.timestamp, 91_440);
    assert!(core.state().in_flight_bytes > 4000);
}

#[test]
fn pli_and_fir_ask_for_a_keyframe_at_most_every_250_ms() {
    let mut core = SenderCore::new(SenderConfig::default(), 1);
    let nack: RtcpPackets = vec![Box::new(TransportLayerNack {
        sender_ssrc: 0,
        media_ssrc: core.config.ssrc,
        nacks: nack_pairs_from_sequence_numbers(&[3, 5]),
    })];
    assert!(!core.on_rtcp(&nack, 30_000).keyframe);
    assert_eq!(core.state().nacks_received, 1);
    let pli: RtcpPackets = vec![Box::new(PictureLossIndication { sender_ssrc: 0, media_ssrc: 1 })];
    assert!(core.on_rtcp(&pli, 40_000).keyframe);
    assert!(!core.on_rtcp(&pli, 100_000).keyframe);
    let fir: RtcpPackets = vec![Box::new(FullIntraRequest { sender_ssrc: 0, media_ssrc: 1, fir: vec![] })];
    assert!(core.on_rtcp(&fir, 300_000).keyframe);
    assert_eq!(core.state().keyframe_requests, 3);
}

/// No feedback (a stalled path): the in-flight window fills and the
/// source is told to skip frames; feedback reopens it.
#[test]
fn a_stalled_path_marks_the_sender_congested_until_feedback_arrives() {
    let mut core = SenderCore::new(SenderConfig::default(), 1);
    let mut sent = Vec::new();
    let mut now = 0;
    while !core.state().congested {
        sent.extend(
            core.frame(&OutgoingFrame { access_unit: access_unit(false, 20_000, 5), capture_us: now }, now),
        );
        now += 16_667;
        assert!(now < 2_000_000);
    }
    let mut recorder = Recorder::new(9);
    for p in &sent {
        recorder.record(1, twcc_seq(p), now as i64);
    }
    core.on_rtcp(&recorder.build_feedback_packet(), now + 5_000);
    assert!(!core.state().congested);
    assert_eq!(core.state().in_flight_bytes, 0);
    assert!(core.state().feedback_delay_us > 0);
}

/// A path that delivers about 1 Mbit/s: the receiver's TWCC feedback
/// keeps the target at the low start instead of probing above capacity.
#[test]
fn twcc_feedback_from_a_slow_path_lowers_the_target() {
    let mut core = SenderCore::new(SenderConfig::default(), 1);
    let mut recorder = Recorder::new(9);
    let path_bps = 1_000_000.0;
    let mut queue_free_us = 0.0f64;
    let mut now = 0u64;
    let mut pending: Vec<(u16, i64)> = Vec::new();
    for frame in 0..300u64 {
        now = frame * 16_667;
        let bytes = (core.state().target_bps / 8 / 60) as usize;
        let packets = core.frame(
            &OutgoingFrame { access_unit: access_unit(frame % 120 == 0, bytes, 5), capture_us: now },
            now,
        );
        for p in &packets {
            let size = (p.payload.len() + 40) as f64 * 8.0;
            queue_free_us = queue_free_us.max(now as f64) + size / path_bps * 1e6;
            pending.push((twcc_seq(p), queue_free_us as i64 + 20_000));
        }
        if frame % 3 == 2 {
            let (arrived, rest): (Vec<_>, Vec<_>) = pending.iter().partition(|(_, at)| *at <= now as i64);
            pending = rest;
            for (seq, at) in arrived {
                recorder.record(1, seq, at);
            }
            core.on_rtcp(&recorder.build_feedback_packet(), now + 10_000);
        }
    }
    let target = core.state().target_bps;
    assert!(target < 1_300_000, "target {target} after {now} us");
}
