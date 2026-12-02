use super::*;
use crate::media::OutgoingFrame;
use crate::media::h264::tests::access_unit;
use crate::media::sender::{SenderConfig, SenderCore};

fn frames(sender: &mut SenderCore, n: usize, start: u64) -> Vec<Vec<Packet>> {
    (0..n as u64)
        .map(|i| {
            let t = start + i;
            sender.frame(
                &OutgoingFrame {
                    access_unit: access_unit(t == 0, 2500 + (t as usize % 7) * 100, (t % 200) as u8 + 2),
                    capture_us: t * 16_667,
                },
                t * 16_667,
            )
        })
        .collect()
}

fn has_pli(rtcp: &RtcpPackets) -> bool {
    rtcp.iter().any(|p| p.as_any().downcast_ref::<PictureLossIndication>().is_some())
}

#[test]
fn frames_round_trip_in_order_with_no_buffering() {
    let mut sender = SenderCore::new(SenderConfig::default(), 1);
    let mut receiver = ReceiverCore::new(ReceiverConfig::default());
    let sent = frames(&mut sender, 10, 0);
    let mut got = Vec::new();
    for (i, frame) in sent.iter().enumerate() {
        for p in frame {
            receiver.push(p.clone(), i as u64 * 16_667);
        }
        // The frame is out on the same poll its last packet arrived.
        let (out, _) = receiver.poll(i as u64 * 16_667);
        assert_eq!(out.len(), 1, "frame {i}");
        got.extend(out);
    }
    assert!(got[0].keyframe && !got[1].keyframe);
    assert_eq!(got[3].access_unit, access_unit(false, 2800, 5).to_vec());
    assert_eq!(got[1].rtp_timestamp, crate::media::rtp_timestamp(16_667));
    assert_eq!(receiver.stats().frames_dropped, 0);
}

#[test]
fn a_resent_packet_completes_its_frame_and_the_held_frames_follow_in_order() {
    let mut sender = SenderCore::new(SenderConfig::default(), 1);
    let mut receiver = ReceiverCore::new(ReceiverConfig::default());
    receiver.set_rtt(20_000);
    let sent = frames(&mut sender, 3, 0);
    let lost = sent[1][1].clone();
    let mut now = 0;
    for frame in &sent {
        for p in frame {
            if p.header.sequence_number != lost.header.sequence_number {
                receiver.push(p.clone(), now);
            }
        }
        now += 1_000;
    }
    let (out, _) = receiver.poll(now);
    // Frame 0 is out; frame 2 is complete but waits behind frame 1.
    assert_eq!(out.len(), 1);
    now += 30_000;
    assert!(receiver.poll(now).0.is_empty());
    // The NACK's resend arrives inside the deadline (2 x (20 + 20) + 20 ms).
    receiver.push(lost, now);
    let (out, rtcp) = receiver.poll(now);
    assert_eq!(out.len(), 2);
    assert!(out[0].recovered && !out[1].recovered);
    assert!(!has_pli(&rtcp));
    assert_eq!(receiver.stats().packets_recovered, 1);
    assert_eq!(receiver.stats().frames_dropped, 0);
}

#[test]
fn reordered_packets_inside_a_frame_need_no_resend() {
    let mut sender = SenderCore::new(SenderConfig::default(), 1);
    let mut receiver = ReceiverCore::new(ReceiverConfig::default());
    let mut sent = frames(&mut sender, 2, 0);
    sent[0].reverse();
    for p in sent.iter().flatten() {
        receiver.push(p.clone(), 0);
    }
    let (out, _) = receiver.poll(0);
    assert_eq!(out.len(), 2);
    assert!(out[0].keyframe);
}

#[test]
fn an_unrecoverable_gap_is_dropped_with_a_pli_and_the_next_keyframe_resumes() {
    let mut sender = SenderCore::new(SenderConfig::default(), 1);
    let mut receiver = ReceiverCore::new(ReceiverConfig::default());
    let mut sent = frames(&mut sender, 4, 0);
    let mut now = 0;
    for (i, frame) in sent.iter().enumerate() {
        for (j, p) in frame.iter().enumerate() {
            if !(i == 1 && j == 0) {
                receiver.push(p.clone(), now);
            }
        }
    }
    let (out, _) = receiver.poll(now);
    assert_eq!(out.len(), 1);
    // NACKs go unanswered past the deadline.
    let mut pli = false;
    for _ in 0..40 {
        now += 20_000;
        let (out, rtcp) = receiver.poll(now);
        assert!(out.is_empty(), "no P-frame after a lost reference");
        pli |= has_pli(&rtcp);
    }
    assert!(pli);
    assert!(receiver.stats().frames_dropped >= 1);
    // The Mac's answer: a keyframe; later P-frames follow it.
    sent.clear();
    let key = sender.frame(&OutgoingFrame { access_unit: access_unit(true, 9000, 11), capture_us: now }, now);
    let next = sender
        .frame(&OutgoingFrame { access_unit: access_unit(false, 900, 12), capture_us: now + 16_667 }, now);
    for p in key.iter().chain(&next) {
        receiver.push(p.clone(), now);
    }
    let (out, _) = receiver.poll(now);
    assert_eq!(out.len(), 2);
    assert!(out[0].keyframe && !out[1].keyframe);
}

/// A 100 kB keyframe on a 2.5 Mbit/s path takes about 320 ms to arrive,
/// longer than the give-up deadline: with no packet missing it is not a
/// loss, and the frame is released whole when its marker arrives.
#[test]
fn a_frame_still_arriving_is_not_given_up() {
    let mut sender = SenderCore::new(SenderConfig::default(), 1);
    let mut receiver = ReceiverCore::new(ReceiverConfig::default());
    receiver.set_rtt(10_000);
    // A running stream: a keyframe and a P-frame are out.
    for p in frames(&mut sender, 2, 0).iter().flatten() {
        receiver.push(p.clone(), 0);
    }
    assert_eq!(receiver.poll(0).0.len(), 2);
    let start = 33_334;
    let key =
        sender.frame(&OutgoingFrame { access_unit: access_unit(true, 100_000, 9), capture_us: start }, start);
    assert!(key.len() > 80);
    let spacing = 330_000 / key.len() as u64;
    let mut now = start;
    for p in &key {
        receiver.push(p.clone(), now);
        let (out, rtcp) = receiver.poll(now);
        if !p.header.marker {
            assert!(out.is_empty());
            assert!(!has_pli(&rtcp), "a PLI at {now} us while the frame was still arriving");
        } else {
            assert_eq!(out.len(), 1);
            assert!(out[0].keyframe);
        }
        now += spacing;
    }
    assert!(now - start > receiver.deadline_us());
    assert_eq!(receiver.stats().frames_dropped, 0);
}

/// The last packet of a frame (its marker) is lost and nothing follows
/// (a still page): no NACK can notice, so the frame is given up after
/// the deadline from the newest arrival and a PLI asks for a keyframe.
#[test]
fn a_lost_tail_with_nothing_after_it_is_given_up() {
    let mut sender = SenderCore::new(SenderConfig::default(), 1);
    let mut receiver = ReceiverCore::new(ReceiverConfig::default());
    receiver.set_rtt(10_000);
    let sent = frames(&mut sender, 3, 0);
    for p in sent[0].iter().chain(&sent[1]) {
        receiver.push(p.clone(), 0);
    }
    assert_eq!(receiver.poll(0).0.len(), 2);
    let tail = &sent[2];
    assert!(tail.len() > 1);
    for p in &tail[..tail.len() - 1] {
        receiver.push(p.clone(), 20_000);
    }
    let (out, rtcp) = receiver.poll(20_000 + receiver.deadline_us() - 1);
    assert!(out.is_empty() && !has_pli(&rtcp));
    assert_eq!(receiver.next_deadline_us(30_000), 20_000 + receiver.deadline_us());
    let (out, rtcp) = receiver.poll(20_000 + receiver.deadline_us());
    assert!(out.is_empty());
    assert!(has_pli(&rtcp));
    assert_eq!(receiver.stats().frames_dropped, 1);
}

/// One roam can be announced twice (host endpoints, then the reflexive
/// ones): the receiver asks for one keyframe, not one per announcement.
#[test]
fn path_changes_send_one_pli_per_interval() {
    let mut sender = SenderCore::new(SenderConfig::default(), 1);
    let mut receiver = ReceiverCore::new(ReceiverConfig::default());
    for (i, frame) in frames(&mut sender, 2, 0).iter().enumerate() {
        for p in frame {
            receiver.push(p.clone(), i as u64 * 16_667);
        }
    }
    assert_eq!(receiver.poll(20_000).0.len(), 2);
    receiver.path_changed();
    let (out, rtcp) = receiver.poll(500_000);
    assert!(out.is_empty() && has_pli(&rtcp));
    receiver.path_changed();
    assert!(!has_pli(&receiver.poll(510_000).1), "a second PLI within the interval");
    receiver.path_changed();
    assert!(has_pli(&receiver.poll(900_000).1));
    assert_eq!(receiver.stats().frames_dropped, 0);
}

#[test]
fn a_p_frame_before_the_first_keyframe_is_not_released() {
    let mut sender = SenderCore::new(SenderConfig::default(), 1);
    let mut receiver = ReceiverCore::new(ReceiverConfig::default());
    let sent = frames(&mut sender, 3, 0);
    // Joined late: frame 0 (the keyframe) never arrives.
    for p in sent[1].iter().chain(&sent[2]) {
        receiver.push(p.clone(), 0);
    }
    let (out, rtcp) = receiver.poll(0);
    assert!(out.is_empty());
    assert!(has_pli(&rtcp));
}
