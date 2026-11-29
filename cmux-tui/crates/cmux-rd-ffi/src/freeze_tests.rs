//! The freeze meter on a fake clock.

use crate::freeze::{FREEZE_SLACK_US, FreezeMeter};

const FRAME: u64 = 16_667;

/// `n` frames at 60 fps from `from`; returns the time of the last.
fn motion(m: &mut FreezeMeter, from: u64, n: u64) -> u64 {
    let mut t = from;
    for i in 0..n {
        t = from + i * FRAME;
        m.note_datagram(t, false);
        m.note_shown(t, i == 0 && from == 0, false);
    }
    t
}

#[test]
fn smooth_motion_has_no_freeze() {
    let mut m = FreezeMeter::new();
    motion(&mut m, 0, 600);
    let s = m.stats();
    assert_eq!(s.freeze_count, 0);
    assert_eq!(s.frozen_us, 0);
    assert_eq!(s.frames_shown, 600);
    assert_eq!(s.keyframes_shown, 1);
    assert_eq!(s.frozen_ms_per_minute(), 0.0);
}

#[test]
fn a_still_screen_is_not_a_freeze() {
    let mut m = FreezeMeter::new();
    let t = motion(&mut m, 0, 60);
    // Five seconds with nothing to send, then motion again: nothing was lost.
    m.note_datagram(t + 5_000_000, false);
    m.note_shown(t + 5_000_000, false, false);
    assert_eq!(m.stats().freeze_count, 0);
}

#[test]
fn an_impaired_gap_past_the_threshold_is_one_freeze() {
    let mut m = FreezeMeter::new();
    let t = motion(&mut m, 0, 120);
    // At 60 fps the W3C threshold is avg + 150 ms.
    assert!(m.threshold_us() >= FREEZE_SLACK_US && m.threshold_us() < FREEZE_SLACK_US + 20_000);
    m.note_impaired();
    // Frames after the loss are dropped (chain broken); the recovery keyframe
    // lands 400 ms after the last frame shown.
    let back = t + 400_000;
    m.note_datagram(back, false);
    m.note_shown(back, true, false);
    let s = m.stats();
    assert_eq!(s.freeze_count, 1);
    assert_eq!(s.frozen_us, 400_000);
    assert_eq!(s.longest_freeze_us, 400_000);
    assert_eq!(s.keyframes_shown, 2);
    // The freeze's gap does not move the average: the next one has the same line.
    let line = m.threshold_us();
    motion(&mut m, back + FRAME, 10);
    assert!(m.threshold_us() <= line + 1_000);
}

#[test]
fn a_short_impaired_gap_is_not_a_freeze() {
    let mut m = FreezeMeter::new();
    let t = motion(&mut m, 0, 120);
    m.note_impaired();
    // A NACK repaired in 60 ms: late, not frozen.
    m.note_shown(t + 60_000, false, false);
    assert_eq!(m.stats().freeze_count, 0);
}

#[test]
fn impairment_holds_while_recovery_is_still_needed() {
    let mut m = FreezeMeter::new();
    let t = motion(&mut m, 0, 120);
    m.note_impaired();
    // A tile still lands while the video stream waits for its keyframe.
    m.note_shown(t + 10_000, false, true);
    m.note_shown(t + 400_000, true, false);
    assert_eq!(m.stats().freeze_count, 1);
}

#[test]
fn first_frame_and_resume_times() {
    let mut m = FreezeMeter::new();
    m.note_datagram(1_000_000, false);
    m.note_datagram(1_050_000, false);
    m.note_shown(1_120_000, true, false);
    assert_eq!(m.stats().first_frame_us, 120_000);
    // An outage: the first datagram after it, then the frame 80 ms later.
    m.note_datagram(9_000_000, true);
    m.note_shown(9_080_000, true, false);
    let s = m.stats();
    assert_eq!(s.resumes, 1);
    assert_eq!(s.last_resume_to_frame_us, 80_000);
    assert_eq!(s.max_resume_to_frame_us, 80_000);
    // The gap across the outage was impaired: it is a freeze.
    assert_eq!(s.freeze_count, 1);
    assert_eq!(s.observed_us, 8_080_000);
    assert!((s.keyframes_per_minute() - 2.0 / (8.08 / 60.0)).abs() < 1e-6);
}

mod receiver {
    use crate::{Carrier, Receiver};
    use cmux_rd_core::packetize::Packetizer;
    use cmux_rd_proto::{FrameBody, MAX_DATAGRAM_VPC, REF_NONE, flags};

    fn packets(p: &mut Packetizer, frame: u32, flags: u8, ref_frame: u32) -> Vec<Vec<u8>> {
        let body = FrameBody {
            t_capture_us: u64::from(frame) * 16_667,
            ref_frame,
            ltr_token: None,
            access_unit: vec![frame as u8; 3000],
        };
        p.packetize(frame, flags, &body, 0).expect("packetize").datagrams
    }

    fn deliver(r: &mut Receiver, datagrams: &[Vec<u8>], now: u64) {
        for d in datagrams {
            r.push_datagram(d, now).expect("push");
        }
    }

    #[test]
    fn a_lost_frame_until_the_recovery_keyframe_is_one_freeze() {
        let mut p = Packetizer::new(0, MAX_DATAGRAM_VPC);
        let mut r = Receiver::new(Carrier::Datagram, 200_000, 5_000);
        r.set_path_rtt_us(Some(20_000));
        let mut t = 0;
        deliver(&mut r, &packets(&mut p, 1, flags::KEYFRAME, REF_NONE), t);
        for f in 2..=60 {
            t += 16_667;
            deliver(&mut r, &packets(&mut p, f, 0, f - 1), t);
            while r.pop_frame().is_some() {}
        }
        let last_shown = t;
        // Frame 61 loses its first shard and is never repaired; the frames after
        // it predict from it and cannot be shown.
        let lost = packets(&mut p, 61, 0, 60);
        t += 16_667;
        deliver(&mut r, &lost[1..], t);
        for f in 62..=80 {
            t += 16_667;
            deliver(&mut r, &packets(&mut p, f, 0, f - 1), t);
            r.tick(t);
            while r.pop_frame().is_some() {}
        }
        assert!(r.need_recovery());
        t += 16_667;
        deliver(&mut r, &packets(&mut p, 81, flags::KEYFRAME, REF_NONE), t);
        let s = r.freeze_stats();
        assert_eq!(s.freeze_count, 1, "{s:?}");
        assert_eq!(s.frozen_us, t - last_shown);
        assert_eq!(s.keyframes_shown, 2);
        assert!(s.first_frame_us > 0);
    }

    #[test]
    fn steady_frames_have_no_freeze() {
        let mut p = Packetizer::new(0, MAX_DATAGRAM_VPC);
        let mut r = Receiver::new(Carrier::Datagram, 200_000, 5_000);
        let mut t = 0;
        deliver(&mut r, &packets(&mut p, 1, flags::KEYFRAME, REF_NONE), t);
        for f in 2..=300 {
            t += 16_667;
            deliver(&mut r, &packets(&mut p, f, 0, f - 1), t);
            while r.pop_frame().is_some() {}
        }
        let s = r.freeze_stats();
        assert_eq!(s.freeze_count, 0);
        assert_eq!(s.frames_shown, 300);
        assert_eq!(s.keyframes_shown, 1);
    }
}
