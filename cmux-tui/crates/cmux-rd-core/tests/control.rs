//! Flow control, input delivery and congestion control (the resolution ladder's tests are in
//! `resolution.rs`).

use cmux_rd_core::cc::{CcConfig, CongestionController, PathKind, Usage};
use cmux_rd_core::flow::{FlowAction, FrameGate, Rect};
use cmux_rd_core::input::{InputApplier, InputSender, MAX_SENDS};
use cmux_rd_proto::{Arrival, HEADER_LEN, InputEvent, InputPacket, MAX_DATAGRAM_VPC};
use proptest::prelude::*;

const R: Rect = Rect { x: 0, y: 0, width: 10, height: 10 };

#[test]
fn gate_holds_one_frame_in_flight_and_coalesces_damage() {
    let mut g = FrameGate::new(1, 60);
    assert_eq!(g.damage(R, 0), FlowAction::Encode { damage: R, frame: 1 });
    // While frame 1 is unacknowledged, damage accumulates.
    assert_eq!(g.damage(Rect { x: 50, y: 50, width: 5, height: 5 }, 20_000), FlowAction::Wait);
    assert_eq!(g.damage(Rect { x: 5, y: 5, width: 5, height: 5 }, 21_000), FlowAction::Wait);
    assert_eq!(g.next_deadline_us(), None);
    assert_eq!(
        g.ack(1, 30_000),
        FlowAction::Encode { damage: Rect { x: 5, y: 5, width: 50, height: 50 }, frame: 2 }
    );
}

#[test]
fn gate_respects_the_frame_rate_cap_with_a_deadline() {
    let mut g = FrameGate::new(1, 10);
    assert!(matches!(g.damage(R, 0), FlowAction::Encode { .. }));
    assert_eq!(g.ack(1, 1_000), FlowAction::Wait);
    assert_eq!(g.damage(R, 2_000), FlowAction::Wait);
    assert_eq!(g.next_deadline_us(), Some(100_000));
    assert_eq!(g.poll(99_999), FlowAction::Wait);
    assert!(matches!(g.poll(100_000), FlowAction::Encode { frame: 2, .. }));
}

#[test]
fn an_input_lifts_the_frame_rate_cap_for_its_window_only() {
    use cmux_rd_core::flow::{INPUT_FRAME_MIN_INTERVAL_US as FLOOR, INPUT_FRAME_WINDOW_US};
    let mut g = FrameGate::new(1, 10);
    assert!(matches!(g.damage(R, 0), FlowAction::Encode { .. }));
    assert_eq!(g.ack(1, 1_000), FlowAction::Wait);
    // Without an input the next frame waits for the 100 ms interval; after one it goes at once.
    g.input(2_000);
    assert!(matches!(g.damage(R, FLOOR + 1_000), FlowAction::Encode { frame: 2, .. }));
    // The in-flight bound still holds inside the window.
    assert_eq!(g.damage(R, FLOOR + 2_000), FlowAction::Wait);
    assert_eq!(g.next_deadline_us(), None);
    assert!(matches!(g.ack(2, 2 * FLOOR + 1_000), FlowAction::Encode { frame: 3, .. }));
    // Past the window the cap is back.
    assert_eq!(g.ack(3, 2 * FLOOR + 2_000), FlowAction::Wait);
    assert_eq!(g.damage(R, 2_000 + INPUT_FRAME_WINDOW_US), FlowAction::Wait);
    assert_eq!(g.next_deadline_us(), Some(2 * FLOOR + 1_000 + 100_000));
}

#[test]
fn a_pending_frame_after_an_input_is_due_at_once() {
    let mut g = FrameGate::new(1, 10);
    assert!(matches!(g.damage(R, 0), FlowAction::Encode { .. }));
    assert_eq!(g.ack(1, 1_000), FlowAction::Wait);
    assert_eq!(g.damage(R, 5_000), FlowAction::Wait);
    assert_eq!(g.next_deadline_us(), Some(100_000));
    g.input(6_000);
    assert_eq!(g.next_deadline_us(), Some(6_000));
    assert!(matches!(g.poll(6_000), FlowAction::Encode { frame: 2, .. }));
}

#[test]
fn below_10_fps_a_pending_frame_after_an_input_still_wakes_at_once() {
    // At 5 fps the cap's wait (200 ms) outlasts the input's 100 ms window: the deadline is
    // the input's, not the cap's.
    let mut g = FrameGate::new(1, 5);
    assert!(matches!(g.damage(R, 0), FlowAction::Encode { .. }));
    assert_eq!(g.ack(1, 1_000), FlowAction::Wait);
    assert_eq!(g.damage(R, 50_000), FlowAction::Wait);
    assert_eq!(g.next_deadline_us(), Some(200_000));
    g.input(60_000);
    assert_eq!(g.next_deadline_us(), Some(60_000));
    assert!(matches!(g.poll(60_000), FlowAction::Encode { frame: 2, .. }));
}

#[test]
fn inside_an_input_window_frames_keep_the_floor_apart() {
    use cmux_rd_core::flow::INPUT_FRAME_MIN_INTERVAL_US as FLOOR;
    // Four frames may be in flight, so only the floor spaces them (X damage has no display rate).
    let mut g = FrameGate::new(4, 10);
    g.input(0);
    assert!(matches!(g.damage(R, 0), FlowAction::Encode { frame: 1, .. }));
    assert_eq!(g.damage(R, 1_000), FlowAction::Wait);
    assert_eq!(g.next_deadline_us(), Some(FLOOR));
    assert_eq!(g.poll(FLOOR - 1), FlowAction::Wait);
    assert!(matches!(g.poll(FLOOR), FlowAction::Encode { frame: 2, .. }));
}

#[test]
fn above_250_fps_an_input_window_spaces_frames_as_the_cap_does() {
    // At 500 fps the cap's 2 ms is shorter than the 4 ms floor: inside the window frames keep
    // the cap's spacing, never closer than outside the window and never held to 4 ms.
    let mut g = FrameGate::new(4, 500);
    g.input(0);
    assert!(matches!(g.damage(R, 0), FlowAction::Encode { frame: 1, .. }));
    assert_eq!(g.damage(R, 1_000), FlowAction::Wait);
    assert_eq!(g.next_deadline_us(), Some(2_000));
    assert_eq!(g.poll(1_999), FlowAction::Wait);
    assert!(matches!(g.poll(2_000), FlowAction::Encode { frame: 2, .. }));
}

#[test]
fn a_passed_input_window_gives_the_cap_deadline_back() {
    use cmux_rd_core::flow::INPUT_FRAME_WINDOW_US;
    let mut g = FrameGate::new(1, 1);
    assert!(matches!(g.damage(R, 0), FlowAction::Encode { .. }));
    assert_eq!(g.ack(1, 1_000), FlowAction::Wait);
    g.input(2_000);
    // The window passes with no damage; damage after it waits for the 1 s cap again.
    assert_eq!(g.damage(R, 2_000 + INPUT_FRAME_WINDOW_US), FlowAction::Wait);
    assert_eq!(g.next_deadline_us(), Some(1_000_000));
}

#[test]
fn no_damage_means_no_frame() {
    let mut g = FrameGate::new(1, 60);
    assert_eq!(g.poll(1_000_000), FlowAction::Wait);
    assert_eq!(g.next_deadline_us(), None);
}

proptest! {
    /// Under any duplication and loss pattern (each event lost in fewer than
    /// MAX_SENDS packets), the host applies every event exactly once, in order.
    #[test]
    fn input_is_applied_exactly_once_in_order(
        n in 1usize..60,
        losses in proptest::collection::vec(any::<bool>(), 0..400),
        dup in proptest::collection::vec(any::<bool>(), 0..400),
    ) {
        let mut sender = InputSender::new();
        let mut applier = InputApplier::new(1_000_000);
        let mut applied = Vec::new();
        let mut step = 0usize;
        let mut sent_events = 0usize;
        let mut now = 0u64;
        while applied.len() < n && step < 2_000 {
            if sent_events < n {
                sender.push(InputEvent::Key { usage: sent_events as u32, down: true });
                sent_events += 1;
            }
            let Some(packet) = sender.packet() else { break };
            let lose = losses.get(step).copied().unwrap_or(false) && !step.is_multiple_of(usize::from(MAX_SENDS));
            if !lose {
                applied.extend(applier.accept(&packet, now));
                if dup.get(step).copied().unwrap_or(false) {
                    applied.extend(applier.accept(&packet, now));
                }
                sender.ack(applier.applied());
            }
            step += 1;
            now += 1_000;
        }
        let usages: Vec<u32> = applied
            .iter()
            .map(|e| match e { InputEvent::Key { usage, .. } => *usage, _ => u32::MAX })
            .collect();
        let expected: Vec<u32> = (0..usages.len() as u32).collect();
        prop_assert_eq!(usages, expected);
    }
}

#[test]
fn applier_skips_a_gap_after_the_timeout() {
    let mut a = InputApplier::new(200_000);
    let later = InputPacket { first_seq: 3, events: vec![InputEvent::Pointer { x: 1, y: 1 }] };
    assert!(a.accept(&later, 0).is_empty());
    assert!(a.tick(199_999).is_empty());
    assert_eq!(a.tick(200_000), vec![InputEvent::Pointer { x: 1, y: 1 }]);
    assert_eq!(a.applied(), 3);
}

fn feed(
    cc: &mut CongestionController,
    seq: &mut u16,
    now: &mut u64,
    queue_growth_us: u64,
    n: usize,
) {
    for _ in 0..n {
        let mut arrivals = Vec::new();
        for i in 0..10u64 {
            cc.on_sent(*seq, *now + i * 100);
            let delay = 5_000 + queue_growth_us;
            arrivals
                .push(Arrival { transport_seq: *seq, arrival_us: (*now + i * 100 + delay) as u32 });
            *seq = seq.wrapping_add(1);
        }
        *now += 16_667;
        cc.on_feedback(&arrivals, 0.0, *now);
    }
}

#[test]
fn rising_delay_lowers_the_target_and_flat_delay_raises_it() {
    let mut cc = CongestionController::new(CcConfig::default(), PathKind::DirectLan);
    let start = cc.target_bps();
    let (mut seq, mut now) = (0u16, 0u64);
    feed(&mut cc, &mut seq, &mut now, 0, 10);
    assert!(cc.target_bps() > start);
    let high = cc.target_bps();
    // Every feedback, each packet waits 1 ms longer than the one before.
    for k in 0..20u64 {
        let mut arrivals = Vec::new();
        for i in 0..10u64 {
            cc.on_sent(seq, now + i * 100);
            arrivals.push(Arrival {
                transport_seq: seq,
                arrival_us: (now + i * 100 + 5_000 + (k * 10 + i) * 1_000) as u32,
            });
            seq = seq.wrapping_add(1);
        }
        now += 16_667;
        cc.on_feedback(&arrivals, 0.0, now);
    }
    assert_eq!(cc.usage(), Usage::Overuse);
    assert!(cc.target_bps() < high);
}

#[test]
fn light_loss_on_a_flat_path_never_cuts_and_still_grows() {
    // Random loss with no rising delay (a Wi-Fi radio's drops, a lossy last hop) is not a
    // queue: up to the 10% loss line the target never goes down, and a flat delay keeps
    // growing it. Over that line a flat delay with heavy loss is a policer or a short
    // buffer, and `heavy_loss_cuts_the_target` covers that cut.
    for (every, loss) in [(20u64, 0.05), (10, 0.10)] {
        let mut cc = CongestionController::new(CcConfig::default(), PathKind::DirectWan);
        let start = cc.target_bps();
        let (mut seq, mut now) = (0u16, 0u64);
        for _ in 0..60 {
            let mut arrivals = Vec::new();
            for i in 0..10u64 {
                cc.on_sent(seq, now + i * 100);
                if u64::from(seq) % every != 0 {
                    let arrival = now + i * 100 + 5_000;
                    arrivals.push(Arrival { transport_seq: seq, arrival_us: arrival as u32 });
                }
                seq = seq.wrapping_add(1);
            }
            now += 16_667;
            let before = cc.target_bps();
            cc.on_feedback(&arrivals, loss, now);
            assert!(
                cc.target_bps() >= before,
                "{loss} loss on a flat path cut the target at {now} us"
            );
        }
        assert_ne!(cc.usage(), Usage::Overuse);
        assert!(cc.target_bps() > start, "{loss} loss on a flat path stopped growth");
    }
}

#[test]
fn relay_path_caps_the_target_at_once() {
    let mut cc = CongestionController::new(CcConfig::default(), PathKind::DirectWan);
    assert!(cc.target_bps() > 4_000_000);
    cc.on_path_changed(PathKind::DoRelay);
    assert!(cc.target_bps() <= 4_000_000);
}

#[test]
fn heavy_loss_cuts_the_target() {
    let mut cc = CongestionController::new(CcConfig::default(), PathKind::DirectWan);
    let before = cc.target_bps();
    cc.on_feedback(&[], 0.4, 0);
    assert!(cc.target_bps() < before);
}

#[test]
fn feedback_without_arrivals_never_raises_the_target() {
    let mut cc = CongestionController::new(CcConfig::default(), PathKind::DirectLan);
    let start = cc.target_bps();
    for i in 0..1_000u64 {
        cc.on_feedback(&[], 0.0, i * 50_000);
    }
    assert_eq!(cc.target_bps(), start);
}

#[test]
fn growth_is_bounded_by_elapsed_time() {
    let mut cc = CongestionController::new(CcConfig::default(), PathKind::DirectLan);
    let start = cc.target_bps() as f64;
    let (mut seq, mut now) = (0u16, 0u64);
    // 60 feedbacks in about one second: at most doubling (probing an unknown capacity).
    feed(&mut cc, &mut seq, &mut now, 0, 60);
    assert!((cc.target_bps() as f64) < start * 2.2);
}

#[test]
fn send_times_survive_sequence_wrap() {
    let mut cc = CongestionController::new(CcConfig::default(), PathKind::DirectLan);
    // The growing queue below crosses the sequence wrap.
    let (mut seq, mut now) = (u16::MAX - 200, 0u64);
    feed(&mut cc, &mut seq, &mut now, 0, 15);
    let mut overuse = false;
    for k in 0..12u64 {
        let mut arrivals = Vec::new();
        for i in 0..10u64 {
            cc.on_sent(seq, now + i * 100);
            arrivals.push(Arrival {
                transport_seq: seq,
                arrival_us: (now + i * 100 + 5_000 + k * 8_000) as u32,
            });
            seq = seq.wrapping_add(1);
        }
        now += 16_667;
        cc.on_feedback(&arrivals, 0.0, now);
        overuse |= cc.usage() == Usage::Overuse;
    }
    assert!(seq < 1_000, "the sequence wrapped");
    assert!(overuse);
}

#[test]
fn a_skipped_gap_is_reported_once_so_the_host_releases_keys() {
    let mut a = InputApplier::new(10);
    let later =
        InputPacket { first_seq: 2, events: vec![InputEvent::Key { usage: 4, down: true }] };
    a.accept(&later, 0);
    a.tick(10);
    assert!(a.take_skipped_gap());
    assert!(!a.take_skipped_gap());
}

#[test]
fn releases_are_resent_until_acknowledged() {
    let mut s = InputSender::new();
    s.push(InputEvent::Key { usage: 4, down: false });
    for _ in 0..10 {
        let p = s.packet().expect("release stays queued");
        assert_eq!(p.events.len(), 1);
    }
    s.ack(1);
    assert!(s.packet().is_none());
}

#[test]
fn every_input_packet_fits_the_smallest_session_datagram() {
    // 32 long text events would encode to about 8 KB in one packet; the
    // datagram carrier drops anything above max_datagram (1152 on VPC paths).
    let mut s = InputSender::new();
    for _ in 0..32 {
        s.push(InputEvent::Text("x".repeat(256)));
    }
    let mut covered = std::collections::BTreeSet::new();
    while let Some(p) = s.packet() {
        assert!(!p.events.is_empty());
        assert!(HEADER_LEN + p.encode().len() <= MAX_DATAGRAM_VPC);
        covered.extend((0..p.events.len() as u32).map(|i| p.first_seq + i));
    }
    assert_eq!(covered, (1..=32).collect());
}

#[test]
fn new_input_is_not_held_behind_a_full_window_of_repeats() {
    let mut s = InputSender::new();
    for _ in 0..8 {
        s.push(InputEvent::Text("y".repeat(256)));
    }
    let first = s.packet().expect("first window");
    assert_eq!(first.first_seq, 1);
    let second = s.packet().expect("second window");
    assert_eq!(second.first_seq, 1 + first.events.len() as u32);
    // With everything sent once, the next packet repeats from the oldest event.
    while s.has_unsent() {
        s.packet();
    }
    assert_eq!(s.packet().expect("repeat").first_seq, 1);
    s.ack(8);
    assert!(s.is_empty());
}

#[test]
fn a_release_that_is_never_acknowledged_keeps_going_out_without_overflow() {
    let mut s = InputSender::new();
    s.push(InputEvent::Key { usage: 4, down: false });
    for _ in 0..300 {
        assert_eq!(s.packet().expect("release stays queued").first_seq, 1);
    }
}

#[test]
fn a_refused_packet_is_discarded_and_acknowledged() {
    let mut a = InputApplier::new(200_000);
    let refused = InputPacket {
        first_seq: 1,
        events: vec![
            InputEvent::Key { usage: 4, down: true },
            InputEvent::Key { usage: 4, down: false },
        ],
    };
    a.refuse(&refused);
    // The ack covers the refused events, so the viewer stops repeating them.
    assert_eq!(a.applied(), 2);
    // A late repeat of a refused event is never applied.
    assert!(a.accept(&refused, 1_000).is_empty());
    // Input after control is granted applies normally, with no gap.
    let next = InputPacket { first_seq: 3, events: vec![InputEvent::Text("a".into())] };
    assert_eq!(a.accept(&next, 2_000), vec![InputEvent::Text("a".into())]);
    assert!(!a.take_skipped_gap());
}

#[test]
fn sequence_numbers_wrap_after_two_to_the_32_events() {
    let start = u32::MAX - 2;
    let mut s = InputSender::starting_at(start);
    let mut a = InputApplier::starting_at(200_000, start);
    for usage in 0..6 {
        s.push(InputEvent::Key { usage, down: true });
    }
    let p = s.packet().expect("packet");
    assert_eq!(p.first_seq, start);
    assert_eq!(a.accept(&p, 0).len(), 6);
    assert_eq!(a.applied(), 2);
    // The ack across the wrap empties the queue.
    s.ack(a.applied());
    assert!(s.is_empty());
    // A late repeat from before the wrap is not applied again.
    assert!(a.accept(&p, 1_000).is_empty());
}

#[test]
fn held_input_across_the_wrap_applies_in_serial_order() {
    let key = |usage| InputEvent::Key { usage, down: true };
    let mut a = InputApplier::starting_at(200_000, u32::MAX - 1);
    // Sequences 0 and 1 arrive before u32::MAX - 1 and u32::MAX.
    assert!(a.accept(&InputPacket { first_seq: 0, events: vec![key(3), key(4)] }, 0).is_empty());
    let before = InputPacket { first_seq: u32::MAX - 1, events: vec![key(1), key(2)] };
    assert_eq!(a.accept(&before, 10), vec![key(1), key(2), key(3), key(4)]);
    assert_eq!(a.applied(), 1);
}

#[test]
fn a_gap_skip_across_the_wrap_keeps_the_serially_first_event() {
    let key = |usage| InputEvent::Key { usage, down: true };
    let mut a = InputApplier::starting_at(200_000, u32::MAX - 1);
    // u32::MAX - 1 and 0 are lost; u32::MAX and 1 arrive.
    assert!(a.accept(&InputPacket { first_seq: 1, events: vec![key(9)] }, 0).is_empty());
    assert!(a.accept(&InputPacket { first_seq: u32::MAX, events: vec![key(5)] }, 0).is_empty());
    // After the timeout the applier skips to u32::MAX (serially first), not to 1.
    assert_eq!(a.tick(200_000), vec![key(5)]);
    assert_eq!(a.tick(400_000), vec![key(9)]);
}

#[test]
fn a_must_deliver_service_event_repeats_until_acknowledged() {
    let mut s = InputSender::new();
    s.push(InputEvent::Service { must_deliver: true, bytes: vec![1, 2] });
    for _ in 0..10 {
        assert_eq!(s.packet().expect("still queued").first_seq, 1);
    }
    s.ack(1);
    assert!(s.packet().is_none());
}

#[test]
fn a_phased_scroll_end_repeats_until_acknowledged_and_a_change_does_not() {
    use cmux_rd_proto::scroll_phase;
    let phased =
        |phase, momentum| InputEvent::ScrollPhased { dx: 0, dy: 0, precise: true, phase, momentum };
    for end in [phased(scroll_phase::ENDED, 0), phased(0, scroll_phase::ENDED)] {
        let mut s = InputSender::new();
        s.push(end);
        for _ in 0..10 {
            assert_eq!(s.packet().expect("still queued").first_seq, 1);
        }
        s.ack(1);
        assert!(s.packet().is_none());
    }
    let mut s = InputSender::new();
    s.push(phased(scroll_phase::CHANGED, 0));
    for _ in 0..MAX_SENDS {
        assert!(s.packet().is_some());
    }
    assert!(s.packet().is_none());
}

#[test]
fn a_plain_service_event_stops_after_three_sends() {
    let mut s = InputSender::new();
    s.push(InputEvent::Service { must_deliver: false, bytes: vec![1] });
    for _ in 0..MAX_SENDS {
        assert!(s.packet().is_some());
    }
    assert!(s.packet().is_none());
}

#[test]
fn a_keyframe_burst_alone_is_not_overuse() {
    let mut cc = CongestionController::new(CcConfig::default(), PathKind::DirectLan);
    let (mut seq, mut now) = (0u16, 0u64);
    feed(&mut cc, &mut seq, &mut now, 0, 3);
    // 300 packets serialized back to back: each arrives 40 us after the previous one.
    let mut arrivals = Vec::new();
    for i in 0..300u64 {
        cc.on_sent(seq, now);
        arrivals.push(Arrival { transport_seq: seq, arrival_us: (now + 5_000 + i * 40) as u32 });
        seq = seq.wrapping_add(1);
    }
    cc.on_feedback(&arrivals, 0.0, now + 20_000);
    assert_ne!(cc.usage(), Usage::Overuse);
}

#[test]
fn split_burst_feedback_does_not_turn_tail_processing_into_queue_growth() {
    let mut cc = CongestionController::new(CcConfig::default(), PathKind::DirectLan);
    cc.on_sent(0, 0);
    cc.on_feedback(&[Arrival { transport_seq: 0, arrival_us: 25_000 }], 0.0, 50_000);
    let sent = 100_000u64;
    let arrivals: Vec<_> = (1..=300u16)
        .map(|seq| {
            cc.on_sent(seq, sent);
            Arrival {
                transport_seq: seq,
                // Serialization plus decoding the frame before reading its parity tail.
                arrival_us: (sent
                    + 25_000
                    + u64::from(seq - 1) * 40
                    + if seq > 256 { 10_000 } else { 0 }) as u32,
            }
        })
        .collect();
    cc.on_feedback(&arrivals[..128], 0.0, 155_000);
    let target = cc.target_bps();
    cc.on_feedback(&arrivals[128..256], 0.0, 160_000);
    cc.on_feedback(&arrivals[256..], 0.0, 175_000);
    assert_ne!(cc.usage(), Usage::Overuse, "one burst is not new queue-growth evidence");
    assert_eq!(cc.target_bps(), target, "fragments must neither cut nor grow the target");
}

#[test]
fn split_burst_feedback_still_detects_queue_growth_across_distinct_bursts() {
    let mut cc = CongestionController::new(CcConfig::default(), PathKind::DirectWan);
    let initial = cc.target_bps();
    let mut overuse = false;
    // 60 fps bursts of two packets; each burst waits 3 ms longer than the last, and its two
    // receipts come in separate feedbacks.
    for burst in 0..90u16 {
        let sent = u64::from(burst) * 16_667;
        let seq = burst * 2;
        cc.on_sent(seq, sent);
        cc.on_sent(seq + 1, sent);
        let delay = 25_000 + u64::from(burst) * 3_000;
        cc.on_feedback(
            &[Arrival { transport_seq: seq, arrival_us: (sent + delay) as u32 }],
            0.0,
            sent + delay + 25_000,
        );
        let target = cc.target_bps();
        cc.on_feedback(
            &[Arrival { transport_seq: seq + 1, arrival_us: (sent + delay + 10_000) as u32 }],
            0.0,
            sent + delay + 35_000,
        );
        assert_eq!(cc.target_bps(), target, "a burst's second receipt is not another sample");
        overuse |= cc.usage() == Usage::Overuse;
    }
    assert!(overuse);
    assert!(cc.target_bps() < initial, "sustained queue growth must still reduce bitrate");
}

#[test]
fn split_burst_feedback_ignores_old_tails_mixed_with_a_new_burst() {
    let mut cc = CongestionController::new(CcConfig::default(), PathKind::DirectWan);
    let mut overuse = false;
    // Each feedback carries the previous burst's late tail with the new burst's head.
    for burst in 1..90u16 {
        let sent = u64::from(burst) * 16_667;
        let (head, tail) = (burst * 2, burst * 2 + 1);
        cc.on_sent(head, sent);
        cc.on_sent(tail, sent);
        let delay = 25_000 + u64::from(burst) * 3_000;
        let prev_sent = sent - 16_667;
        let prev_tail = Arrival {
            transport_seq: (burst - 1) * 2 + 1,
            arrival_us: (prev_sent + delay - 3_000 + 40_000) as u32,
        };
        let new_head = Arrival { transport_seq: head, arrival_us: (sent + delay) as u32 };
        cc.on_feedback(&[prev_tail, new_head], 0.0, sent + delay + 25_000);
        overuse |= cc.usage() == Usage::Overuse;
    }
    assert!(overuse, "an old tail must not hide new queue growth");
}

#[test]
fn split_burst_feedback_handles_clock_wrap_retransmits_and_path_reset() {
    let mut cc = CongestionController::new(CcConfig::default(), PathKind::DirectWan);
    let start = u64::from(u32::MAX) - 300_000;
    let mut seq = u16::MAX - 20;
    // A flat path across the arrival clock's and the sequence's wrap grows the target.
    for burst in 0..60u64 {
        let sent = start + burst * 16_667;
        cc.on_sent(seq, sent);
        cc.on_feedback(
            &[Arrival { transport_seq: seq, arrival_us: (sent + 25_000) as u32 }],
            0.0,
            sent + 50_000,
        );
        seq = seq.wrapping_add(1);
    }
    assert_eq!(cc.usage(), Usage::Normal);
    let target = cc.target_bps();
    assert!(target > CcConfig::default().start_bps);
    // A repair's very late receipt is not timed.
    let sent = start + 60 * 16_667;
    cc.on_sent(seq, sent);
    cc.on_retransmitted(seq);
    cc.on_feedback(
        &[Arrival { transport_seq: seq, arrival_us: (sent + 400_000) as u32 }],
        0.0,
        sent + 420_000,
    );
    assert_eq!(cc.target_bps(), target);
    assert_eq!(cc.usage(), Usage::Normal);
    // After a path change the new path's longer delay is a baseline, not queue growth.
    cc.on_path_changed(PathKind::DirectLan);
    for burst in 0..60u64 {
        seq = seq.wrapping_add(1);
        let sent = start + 1_000_000 + burst * 16_667;
        cc.on_sent(seq, sent);
        cc.on_feedback(
            &[Arrival { transport_seq: seq, arrival_us: (sent + 80_000) as u32 }],
            0.0,
            sent + 105_000,
        );
        assert_ne!(cc.usage(), Usage::Overuse, "a path change starts a fresh delay baseline");
    }
}

#[test]
fn stale_overuse_does_not_reduce_bitrate_without_new_timing_evidence() {
    let mut cc = CongestionController::new(CcConfig::default(), PathKind::DirectWan);
    let mut now = 0;
    for burst in 0..90u16 {
        let sent = u64::from(burst) * 16_667;
        cc.on_sent(burst, sent);
        let delay = 25_000 + u64::from(burst) * 3_000;
        now = sent + delay + 25_000;
        cc.on_feedback(
            &[Arrival { transport_seq: burst, arrival_us: (sent + delay) as u32 }],
            0.0,
            now,
        );
    }
    let reduced = cc.target_bps();
    assert!(reduced < CcConfig::default().start_bps, "queue growth reduces bitrate");
    for later in [20_000, 40_000, 400_000, 2_000_000] {
        cc.on_feedback(&[], 0.0, now + later);
        assert_eq!(cc.target_bps(), reduced, "an ACK or NACK alone is not more congestion");
    }
}

#[test]
fn one_frame_split_over_wire_feedback_does_not_create_congestion() {
    use cmux_rd_proto::MAX_ARRIVALS;
    let mut cc = CongestionController::new(CcConfig::default(), PathKind::DirectWan);
    let (mut seq, mut now) = (0u16, 0u64);
    feed(&mut cc, &mut seq, &mut now, 0, 3);
    // All shards belong to one send burst. Its 12 ms serialization spans three
    // real feedback packets; splitting the receipt is not a growing path queue.
    let arrivals: Vec<_> = (0..300u64)
        .map(|i| {
            cc.on_sent(seq, now);
            let arrival = Arrival { transport_seq: seq, arrival_us: (now + 5_000 + i * 40) as u32 };
            seq = seq.wrapping_add(1);
            arrival
        })
        .collect();
    let before = cc.target_bps();
    for chunk in arrivals.chunks(MAX_ARRIVALS) {
        cc.on_feedback(chunk, 0.0, now + 50_000);
        assert_ne!(
            cc.usage(),
            Usage::Overuse,
            "another receipt of the same burst is not new queue growth"
        );
        assert!(cc.target_bps() >= before);
    }
}

#[test]
fn an_older_frame_arrival_cannot_replace_a_newer_delay_sample() {
    let mut cc = CongestionController::new(CcConfig::default(), PathKind::DirectWan);
    cc.on_sent(0, 0);
    cc.on_sent(1, 0);
    cc.on_feedback(&[Arrival { transport_seq: 0, arrival_us: 25_000 }], 0.0, 50_000);
    cc.on_sent(2, 100_000);
    cc.on_feedback(&[Arrival { transport_seq: 2, arrival_us: 125_000 }], 0.0, 150_000);
    let before = cc.target_bps();
    cc.on_feedback(&[Arrival { transport_seq: 1, arrival_us: 135_000 }], 0.0, 160_000);
    assert_eq!(cc.target_bps(), before, "a reordered old shard is not a new path sample");
    assert_ne!(cc.usage(), Usage::Overuse);
}
