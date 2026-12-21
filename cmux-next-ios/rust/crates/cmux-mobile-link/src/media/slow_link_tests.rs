//! The browser mirror on a cellular-like link (cmuxterm-hq
//! reports/latency-20261211/verify/M2): the real [`SenderCore`] and resend
//! guard ([`Sends`]) send a page through a simulated bottleneck to a model of
//! the phone (TWCC every 25 ms, NACKs every 20 ms for what is missing, PLI
//! while its decoder waits for a keyframe).
//!
//! The source is the host as the lane steers it: its encoder aims at the
//! lane's target, it skips a frame while the lane says `congested` (the held
//! ack closes the host's frame gate) and it answers a keyframe request with
//! a keyframe.
//!
//! With `real_host` the source is also the host as it is on the pair (the rd
//! page host behind hostd's `TrackBridge`, pair check M4 on B8): the bridge
//! acks a frame as it hands it to the lane, before the lane's state says what
//! the frame cost, so one more frame follows every frame the lane took while
//! it was not congested; and a host whose newest frame stays unacked for
//! [`HOST_TAIL_KEYFRAME_US`] answers with a keyframe (its tail probe).

use std::cmp::Reverse;
use std::collections::{BTreeMap, BinaryHeap, VecDeque};
use std::time::{Duration, Instant};

use webrtc::rtcp::payload_feedbacks::picture_loss_indication::PictureLossIndication;
use webrtc::rtcp::transport_feedbacks::transport_layer_nack::{
    TransportLayerNack, nack_pairs_from_sequence_numbers,
};

use super::*;
use crate::media::h264::tests::access_unit;
use crate::media::resend::Sends;
use crate::media::twcc::Recorder;

const FRAME_US: u64 = 16_667;
/// The phone gives a missing packet this long before it gives the frame up.
const GIVE_UP_US: u64 = 400_000;
const KEYFRAME_BYTES: usize = 80_000;
const SSRC: u32 = 7;
/// The rd host's tail probe: a frame unacked this long is answered with a
/// keyframe (`cmux_rd_engine`: `TAIL_PROBES` + 1 times `TAIL_PROBE_US`).
const HOST_TAIL_KEYFRAME_US: u64 = 1_000_000;
/// How long hostd's bridge holds one ack while the lane says `congested`.
const BRIDGE_HOLD_MAX_US: u64 = ACK_HOLD_MAX_US;

/// One direction of the link: a rate, a delay and a tail-drop queue counted
/// in packets (dummynet's `queue 100`).
struct Bottleneck {
    rate_bps: f64,
    delay_us: u64,
    queue_packets: usize,
    loss_permille: u64,
    free_us: f64,
    queued: VecDeque<u64>,
    offered_bytes: u64,
    offered_packets: u64,
    dropped_packets: u64,
    rng: u64,
}

impl Bottleneck {
    fn fast() -> Self {
        Self {
            rate_bps: 100e6,
            delay_us: 5_000,
            queue_packets: 100,
            loss_permille: 0,
            free_us: 0.0,
            queued: VecDeque::new(),
            offered_bytes: 0,
            offered_packets: 0,
            dropped_packets: 0,
            rng: 0x9e37_79b9_7f4a_7c15,
        }
    }

    fn turn_slow(&mut self) {
        self.rate_bps = 1.5e6;
        self.delay_us = 150_000;
    }

    /// How long a packet offered now waits in the queue.
    fn wait_us(&self, now_us: u64) -> u64 {
        (self.free_us - now_us as f64).max(0.0) as u64
    }

    /// The arrival time of a packet offered now, or `None` when it is lost.
    fn offer(&mut self, bytes: usize, now_us: u64) -> Option<u64> {
        self.offered_bytes += bytes as u64;
        self.offered_packets += 1;
        while self.queued.front().is_some_and(|&leaves| leaves <= now_us) {
            self.queued.pop_front();
        }
        if self.queued.len() >= self.queue_packets {
            self.dropped_packets += 1;
            return None;
        }
        self.free_us = self.free_us.max(now_us as f64) + bytes as f64 * 8e6 / self.rate_bps;
        self.queued.push_back(self.free_us as u64);
        self.rng = self.rng.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
        if (self.rng >> 33) % 1000 < self.loss_permille {
            self.dropped_packets += 1;
            return None;
        }
        Some(self.free_us as u64 + self.delay_us)
    }
}

#[derive(Clone, Copy)]
struct Sent {
    rtp_seq: u16,
    twcc_seq: u16,
    bytes: usize,
    frame: u64,
    arrived: bool,
}

#[derive(Default)]
struct FrameState {
    packets: usize,
    arrived: usize,
    keyframe: bool,
    /// Its last packet left the Mac.
    closed: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Event {
    /// Packet `index` reaches the phone.
    Arrive(usize),
    /// RTCP compound `index` reaches the Mac.
    Rtcp(usize),
}

/// What one run measured, from `from_us` to `to_us`.
#[derive(Debug)]
struct Measured {
    /// Bytes the Mac put on the link (originals and resends).
    offered_bytes: u64,
    offered_packets: u64,
    dropped_packets: u64,
    /// The mean and the longest wait in the bottleneck's queue, sampled every 10 ms.
    mean_wait_us: u64,
    max_wait_us: u64,
    /// Frames the phone could show (complete, decoder not waiting for a keyframe).
    shown_frames: u64,
    /// Frames the source skipped because the lane said `congested`.
    skipped_frames: u64,
    /// Frames the lane itself refused.
    refused_frames: u64,
    target_bps_at_from: u64,
    max_target_bps: u64,
    min_target_bps: u64,
    /// Packets the resend guard let out again, and keyframes sent.
    resent_packets: u64,
    keyframes: u64,
    /// From when the link turned slow: how long until the first second in
    /// which the phone showed 30 frames or more (`None`: never), and the
    /// longest run of seconds in which it showed 2 or fewer.
    recovered_after_us: Option<u64>,
    longest_stall_us: u64,
}

struct Scenario {
    /// What the page's encoder would use on an unlimited link.
    page_bps: u64,
    /// Whether the encoder aims at the lane's target. On the pair it did
    /// not come down with it (6.6 Mbit/s of new packets at a target of 10,
    /// 1 Mbit/s at a target of 0.28): `false` is an encoder that keeps the
    /// page's rate and only skips frames when the lane says `congested`.
    encoder_follows: bool,
    /// Whether what a skipped frame would have shown goes into the next one
    /// sent (the host's frame gate holds and the page's damage coalesces): on
    /// a page that changes all over, the frame after a long hold is as large
    /// as a keyframe.
    coalesces: bool,
    /// From when every frame is as large as a keyframe (never: `u64::MAX`):
    /// the page changes all over and the encoder cannot make it smaller.
    full_frames_from_us: u64,
    /// How large the page's keyframes are.
    keyframe_bytes: usize,
    /// When the link turns slow (never: `u64::MAX`).
    slow_at_us: u64,
    loss_permille: u64,
    /// The host as it is on the pair (see the module's head).
    real_host: bool,
    from_us: u64,
    to_us: u64,
}

fn run(scenario: &Scenario) -> Measured {
    let mut core = SenderCore::new(
        SenderConfig { ssrc: SSRC, ..SenderConfig::default() },
        crate::media::DEFAULT_TWCC_EXT_ID,
    );
    let mut guard = Sends::default();
    let epoch = Instant::now();
    let at = |us: u64| epoch + Duration::from_micros(us);
    let mut link = Bottleneck::fast();
    let mut recorder = Recorder::new(9);
    let mut events: BinaryHeap<Reverse<(u64, u64, Event)>> = BinaryHeap::new();
    let mut order = 0u64;
    let mut sent: Vec<Sent> = Vec::new();
    let mut first_seq: Option<u16> = None;
    let mut rtcp: Vec<Option<RtcpPackets>> = Vec::new();
    let mut frames: BTreeMap<u64, FrameState> = BTreeMap::new();
    // The phone.
    let mut newest: Option<usize> = None;
    let mut missing: BTreeMap<usize, u64> = BTreeMap::new();
    let mut waits_for_keyframe = false;
    let mut broke_at_frame = 0u64;
    let mut last_pli_us: Option<u64> = None;
    // The source.
    let mut want_keyframe = true;
    let mut frame_no = 0u64;
    let mut next_frame_us = 0u64;
    let mut held_frames = 0usize;
    // The bridge acked the last frame (the lane was not congested when it
    // took it), and since when it has held an ack.
    let mut acked_last = false;
    let mut held_since_us: Option<u64> = None;
    // Frames the phone showed, by second.
    let mut shown_by_second: Vec<u64> = vec![0; (scenario.to_us / 1_000_000 + 2) as usize];
    // Frames whose packets have not all left the lane yet, oldest first.
    let mut leaving: VecDeque<u64> = VecDeque::new();

    let mut measured = Measured {
        offered_bytes: 0,
        offered_packets: 0,
        dropped_packets: 0,
        mean_wait_us: 0,
        max_wait_us: 0,
        shown_frames: 0,
        skipped_frames: 0,
        refused_frames: 0,
        target_bps_at_from: 0,
        max_target_bps: 0,
        min_target_bps: u64::MAX,
        resent_packets: 0,
        keyframes: 0,
        recovered_after_us: None,
        longest_stall_us: 0,
    };
    let (mut waits, mut wait_sum) = (0u64, 0u64);
    let mut start = (0u64, 0u64, 0u64);
    let mut second = (0u64, 0u64, 0u64);

    let mut now = 0u64;
    while now <= scenario.to_us {
        if now == scenario.slow_at_us {
            link.turn_slow();
            link.loss_permille = scenario.loss_permille;
        }
        if now == scenario.from_us {
            start = (link.offered_bytes, link.offered_packets, link.dropped_packets);
            measured.target_bps_at_from = core.state().target_bps;
        }
        let measuring = now >= scenario.from_us;
        // What arrives now, at the phone and at the Mac.
        while events.peek().is_some_and(|Reverse((due, _, _))| *due <= now) {
            let Some(Reverse((due, _, event))) = events.pop() else { break };
            match event {
                Event::Arrive(index) => {
                    let packet = sent[index];
                    recorder.record(SSRC, packet.twcc_seq, due as i64);
                    missing.remove(&index);
                    if newest.is_none_or(|n| index > n) {
                        let first = newest.map_or(0, |n| n + 1);
                        for (gap, earlier) in sent.iter().enumerate().take(index).skip(first) {
                            if !earlier.arrived {
                                missing.insert(gap, due);
                            }
                        }
                        newest = Some(index);
                    }
                    if !packet.arrived {
                        sent[index].arrived = true;
                        let frame = frames.entry(packet.frame).or_default();
                        frame.arrived += 1;
                        if frame.closed && frame.arrived == frame.packets {
                            if frame.keyframe && packet.frame >= broke_at_frame {
                                waits_for_keyframe = false;
                            }
                            if !waits_for_keyframe {
                                shown_by_second[(due / 1_000_000) as usize] += 1;
                                if measuring {
                                    measured.shown_frames += 1;
                                }
                            }
                        }
                    }
                }
                Event::Rtcp(index) => {
                    let Some(compound) = rtcp[index].take() else { continue };
                    if core.on_rtcp(&compound, now).keyframe {
                        want_keyframe = true;
                    }
                    // The NACK responder resends through the resend guard.
                    for packet in &compound {
                        let Some(nack) = packet.as_any().downcast_ref::<TransportLayerNack>() else {
                            continue;
                        };
                        for seq in nack.nacks.iter().flat_map(|pair| pair.packet_list()) {
                            let index = usize::from(seq.wrapping_sub(first_seq.unwrap_or(seq)));
                            let Some(packet) = sent.get(index).copied() else { continue };
                            if !guard.allow(packet.rtp_seq, packet.bytes, at(now)) {
                                continue;
                            }
                            if measuring {
                                measured.resent_packets += 1;
                            }
                            if let Some(arrives) = link.offer(packet.bytes, now) {
                                order += 1;
                                events.push(Reverse((arrives, order, Event::Arrive(index))));
                            }
                        }
                    }
                }
            }
        }
        // The Mac's 10 ms tick: a keyframe request the lane held back.
        if now.is_multiple_of(10_000) {
            if core.on_rtcp(&Vec::new(), now).keyframe {
                want_keyframe = true;
            }
            if measuring {
                let wait = link.wait_us(now);
                waits += 1;
                wait_sum += wait;
                measured.max_wait_us = measured.max_wait_us.max(wait);
                let target = core.state().target_bps;
                measured.max_target_bps = measured.max_target_bps.max(target);
                measured.min_target_bps = measured.min_target_bps.min(target);
            }
        }
        // The phone's NACK generator.
        if now.is_multiple_of(20_000) && !missing.is_empty() {
            let oldest = newest.unwrap_or(0).saturating_sub(512);
            let gave_up: Vec<usize> = missing
                .iter()
                .filter(|&(&index, &since)| index < oldest || now.saturating_sub(since) >= GIVE_UP_US)
                .map(|(&index, _)| index)
                .collect();
            for index in gave_up {
                missing.remove(&index);
                waits_for_keyframe = true;
                broke_at_frame = broke_at_frame.max(sent[index].frame + 1);
            }
            let seqs: Vec<u16> = missing.keys().map(|&index| sent[index].rtp_seq).collect();
            if !seqs.is_empty() {
                let nack: RtcpPackets = vec![Box::new(TransportLayerNack {
                    sender_ssrc: 0,
                    media_ssrc: SSRC,
                    nacks: nack_pairs_from_sequence_numbers(&seqs),
                })];
                rtcp.push(Some(nack));
                order += 1;
                events.push(Reverse((now + link.delay_us, order, Event::Rtcp(rtcp.len() - 1))));
            }
        }
        // The phone's TWCC feedback and its keyframe requests.
        if now.is_multiple_of(25_000) {
            let feedback = recorder.build_feedback_packet();
            if !feedback.is_empty() {
                rtcp.push(Some(feedback));
                order += 1;
                events.push(Reverse((now + link.delay_us, order, Event::Rtcp(rtcp.len() - 1))));
            }
            if waits_for_keyframe && last_pli_us.is_none_or(|last| now.saturating_sub(last) >= 250_000) {
                last_pli_us = Some(now);
                let pli: RtcpPackets =
                    vec![Box::new(PictureLossIndication { sender_ssrc: 0, media_ssrc: SSRC })];
                rtcp.push(Some(pli));
                order += 1;
                events.push(Reverse((now + link.delay_us, order, Event::Rtcp(rtcp.len() - 1))));
            }
        }
        // The source's next frame.
        let mut departing = Vec::new();
        if now >= next_frame_us {
            next_frame_us += FRAME_US;
            core.expire(now);
            let state = core.state();
            // What the pair's host does with a held ack.
            let mut forced_keyframe = false;
            let mut released = false;
            if scenario.real_host && !want_keyframe && state.congested {
                if acked_last {
                    released = true;
                } else {
                    let since = *held_since_us.get_or_insert(now);
                    if now - since >= BRIDGE_HOLD_MAX_US {
                        released = true;
                    } else if now - since >= HOST_TAIL_KEYFRAME_US {
                        forced_keyframe = true;
                    }
                }
            }
            if !want_keyframe && state.congested && !released && !forced_keyframe {
                held_frames += 1;
                if measuring {
                    measured.skipped_frames += 1;
                }
            } else {
                acked_last = !state.congested;
                held_since_us = state.congested.then_some(now);
                let keyframe = want_keyframe || forced_keyframe;
                let rate = if scenario.encoder_follows {
                    state.target_bps.min(scenario.page_bps)
                } else {
                    scenario.page_bps
                };
                let one = (rate / 8 / 60) as usize;
                let bytes = if keyframe {
                    scenario.keyframe_bytes
                } else if now >= scenario.full_frames_from_us {
                    KEYFRAME_BYTES
                } else if scenario.coalesces {
                    (one * (1 + held_frames)).min(KEYFRAME_BYTES)
                } else {
                    one
                };
                let refused = core.state().frames_refused;
                let packets = core.frame(
                    &OutgoingFrame { access_unit: access_unit(keyframe, bytes, 5), capture_us: now },
                    now,
                );
                if core.state().frames_refused > refused {
                    held_frames += 1;
                    if measuring {
                        measured.refused_frames += 1;
                    }
                } else {
                    frame_no += 1;
                    held_frames = 0;
                    if keyframe {
                        want_keyframe = false;
                        if measuring {
                            measured.keyframes += 1;
                        }
                    }
                    frames.insert(frame_no, FrameState { keyframe, ..FrameState::default() });
                    leaving.push_back(frame_no);
                }
                departing = packets;
            }
        }
        // What leaves the lane now: the frame's first packets at once, the
        // rest as the lane paces them.
        departing.extend(core.take_due(now));
        for packet in &departing {
            let ext = packet.header.get_extension(crate::media::DEFAULT_TWCC_EXT_ID).unwrap();
            let twcc_seq = u16::from_be_bytes([ext[0], ext[1]]);
            let rtp_seq = packet.header.sequence_number;
            first_seq.get_or_insert(rtp_seq);
            let bytes = packet.payload.len() + 40;
            let index = sent.len();
            let frame = *leaving.front().expect("a packet belongs to a frame");
            let state = frames.get_mut(&frame).expect("the frame is known");
            state.packets += 1;
            if packet.header.marker {
                state.closed = true;
                leaving.pop_front();
            }
            sent.push(Sent { rtp_seq, twcc_seq, bytes, frame, arrived: false });
            assert!(guard.allow(rtp_seq, bytes, at(now)), "an original always goes");
            if let Some(arrives) = link.offer(bytes, now) {
                order += 1;
                events.push(Reverse((arrives, order, Event::Arrive(index))));
            }
        }
        if now.is_multiple_of(1_000_000) {
            let state = core.state();
            eprintln!(
                "t={:>2}s shown={:>2} refused={:>4} target_kbps={:>5} congested={} offered_kbps={:>5} packets={:>4} dropped={:>4} wait_ms={:>3} loss={:.2} delay_ms={}",
                now / 1_000_000,
                shown_by_second[(now / 1_000_000).saturating_sub(1) as usize],
                state.frames_refused,
                state.target_bps / 1000,
                state.congested,
                (link.offered_bytes - second.0) * 8 / 1000,
                link.offered_packets - second.1,
                link.dropped_packets - second.2,
                link.wait_us(now) / 1000,
                state.loss,
                state.feedback_delay_us / 1000,
            );
            second = (link.offered_bytes, link.offered_packets, link.dropped_packets);
        }
        now += 1_000;
    }
    measured.offered_bytes = link.offered_bytes - start.0;
    measured.offered_packets = link.offered_packets - start.1;
    measured.dropped_packets = link.dropped_packets - start.2;
    measured.mean_wait_us = wait_sum / waits.max(1);
    if scenario.slow_at_us != u64::MAX {
        let first = (scenario.slow_at_us / 1_000_000) as usize;
        let last = (scenario.to_us / 1_000_000) as usize;
        let mut stalled = 0u64;
        for (second, &shown) in shown_by_second.iter().enumerate().take(last).skip(first) {
            if shown >= 30 && measured.recovered_after_us.is_none() {
                measured.recovered_after_us = Some((second + 1 - first) as u64 * 1_000_000);
            }
            stalled = if shown <= 2 { stalled + 1_000_000 } else { 0 };
            measured.longest_stall_us = measured.longest_stall_us.max(stalled);
        }
    }
    eprintln!("{measured:?}");
    measured
}

const LINK_BPS: u64 = 1_500_000;

/// A full-motion page (6.5 Mbit/s on a fast link) when the link turns into
/// 1.5 Mbit/s with 300 ms round trip (verify/M2 line 2: the Mac offered
/// 14 Mbit/s for 30 s, 83 % of packets were dropped and the phone's whole
/// link timed out). From 3 s after the change, for 10 s:
#[test]
fn a_heavy_page_fits_a_link_that_turned_slow() {
    let slow_at = 6_000_000;
    let m = run(&Scenario {
        page_bps: 6_500_000,
        encoder_follows: true,
        coalesces: false,
        full_frames_from_us: u64::MAX,
        keyframe_bytes: KEYFRAME_BYTES,
        slow_at_us: slow_at,
        loss_permille: 0,
        real_host: false,
        from_us: slow_at + 3_000_000,
        to_us: slow_at + 13_000_000,
    });
    // What the Mac puts on the link, resends and keyframes included, is what
    // the link carries (1.2 times at most).
    let carried = LINK_BPS * 10 / 8;
    assert!(
        m.offered_bytes <= carried * 12 / 10,
        "the Mac offered {} kbit/s to a {} kbit/s link",
        m.offered_bytes * 8 / 10_000,
        LINK_BPS / 1000
    );
    // The link's queue is the terminal's and the list's too: it is not kept
    // full (a full one is 590 ms) and it drops next to nothing.
    assert!(
        m.dropped_packets * 20 <= m.offered_packets,
        "{} of {} packets were dropped at the bottleneck",
        m.dropped_packets,
        m.offered_packets
    );
    assert!(m.mean_wait_us <= 250_000, "the link's queue held {} ms on average", m.mean_wait_us / 1000);
    assert!(m.target_bps_at_from <= 2_000_000, "target {} 3 s after the change", m.target_bps_at_from);
    // And the picture keeps moving: at a lower frame rate, not frozen.
    assert!(m.shown_frames >= 50, "the phone showed {} frames in 10 s", m.shown_frames);
}

/// The same with 2 % random loss on the slow link (verify/M2 line 4).
#[test]
fn a_heavy_page_fits_a_slow_link_that_also_loses_packets() {
    let slow_at = 6_000_000;
    let m = run(&Scenario {
        page_bps: 6_500_000,
        encoder_follows: true,
        coalesces: false,
        full_frames_from_us: u64::MAX,
        keyframe_bytes: KEYFRAME_BYTES,
        slow_at_us: slow_at,
        loss_permille: 20,
        real_host: false,
        from_us: slow_at + 3_000_000,
        to_us: slow_at + 13_000_000,
    });
    let carried = LINK_BPS * 10 / 8;
    assert!(
        m.offered_bytes <= carried * 12 / 10,
        "the Mac offered {} kbit/s to a {} kbit/s link",
        m.offered_bytes * 8 / 10_000,
        LINK_BPS / 1000
    );
    assert!(
        m.dropped_packets * 10 <= m.offered_packets,
        "{} of {} packets were dropped at the bottleneck",
        m.dropped_packets,
        m.offered_packets
    );
    assert!(m.mean_wait_us <= 250_000, "the link's queue held {} ms on average", m.mean_wait_us / 1000);
}

/// A fast link is untouched: the full-motion page keeps every frame, the
/// lane never tells the source to skip one and refuses none.
#[test]
fn a_heavy_page_on_a_fast_link_keeps_every_frame() {
    let m = run(&Scenario {
        page_bps: 6_500_000,
        encoder_follows: true,
        coalesces: false,
        full_frames_from_us: u64::MAX,
        keyframe_bytes: KEYFRAME_BYTES,
        slow_at_us: u64::MAX,
        loss_permille: 0,
        real_host: false,
        from_us: 3_000_000,
        to_us: 13_000_000,
    });
    assert_eq!((m.skipped_frames, m.refused_frames, m.dropped_packets), (0, 0, 0));
    assert!(m.shown_frames >= 598, "the phone showed {} frames in 10 s", m.shown_frames);
}

/// A light page (0.7 Mbit/s) fits the slow link: with 2 % random loss the
/// lane still sends every frame and does not read the loss as congestion.
#[test]
fn a_light_page_on_a_slow_lossy_link_is_not_held_back() {
    let slow_at = 6_000_000;
    let m = run(&Scenario {
        page_bps: 700_000,
        encoder_follows: true,
        coalesces: false,
        full_frames_from_us: u64::MAX,
        keyframe_bytes: KEYFRAME_BYTES,
        slow_at_us: slow_at,
        loss_permille: 20,
        real_host: false,
        from_us: slow_at + 3_000_000,
        to_us: slow_at + 13_000_000,
    });
    assert_eq!(m.refused_frames, 0);
    assert!(m.skipped_frames <= 30, "the source skipped {} of 600 frames", m.skipped_frames);
}

/// The pair's case: the encoder does not come down with the target. The
/// lane's own budget then holds the bytes to the target (the source skips
/// frames while the lane is in debt), so the picture drops frames instead
/// of the link dropping packets.
#[test]
fn a_heavy_page_whose_encoder_keeps_its_rate_still_fits_the_slow_link() {
    let slow_at = 6_000_000;
    let m = run(&Scenario {
        page_bps: 6_500_000,
        encoder_follows: false,
        coalesces: false,
        full_frames_from_us: u64::MAX,
        keyframe_bytes: KEYFRAME_BYTES,
        slow_at_us: slow_at,
        loss_permille: 0,
        real_host: false,
        from_us: slow_at + 3_000_000,
        to_us: slow_at + 13_000_000,
    });
    let carried = LINK_BPS * 10 / 8;
    assert!(
        m.offered_bytes <= carried * 12 / 10,
        "the Mac offered {} kbit/s to a {} kbit/s link",
        m.offered_bytes * 8 / 10_000,
        LINK_BPS / 1000
    );
    // The lane is a second later at the link's rate than with an encoder
    // that follows (the cap, not the controller, brings it there): what is
    // dropped here is dropped in the fourth second after the step.
    assert!(
        m.dropped_packets * 10 <= m.offered_packets,
        "{} of {} packets were dropped at the bottleneck",
        m.dropped_packets,
        m.offered_packets
    );
    assert!(m.mean_wait_us <= 250_000, "the link's queue held {} ms on average", m.mean_wait_us / 1000);
    assert!(m.shown_frames >= 50, "the phone showed {} frames in 10 s", m.shown_frames);
}

/// Pair check M4, rep 3 (cmuxterm-hq reports/latency-20261211/verify/B4): the
/// lane's target stood at 371 kbit/s for 55 s on a 1.5 Mbit/s link that lost
/// nothing, with two thirds of it unused, and the phone showed 1 fps. The
/// page changed all over, so every frame was as large as a keyframe, about
/// one a second. Such a frame takes the link half a second to carry: the
/// newest packet's delay then reads 300 ms of path plus up to 450 ms of the
/// frame's own tail, and nothing comes back between two frames to bring the
/// reading down.
///
/// Here the delivery cap holds the target (the controller's own is above
/// it). The cap learned the path's delay while small frames flowed, 6 s
/// later the frames turn large, and the cap read their tails as a queue in
/// every window: 885 kbit/s for as long as the run lasted. It is raised all
/// the same: within 10 s the target is over 1 Mbit/s.
#[test]
fn a_capped_lane_whose_frames_turn_as_large_as_keyframes_is_still_raised() {
    let slow_at = 6_000_000;
    let m = run(&Scenario {
        page_bps: 6_500_000,
        encoder_follows: false,
        coalesces: false,
        full_frames_from_us: slow_at + 6_000_000,
        keyframe_bytes: KEYFRAME_BYTES,
        slow_at_us: slow_at,
        loss_permille: 0,
        real_host: false,
        from_us: slow_at + 6_000_000,
        to_us: slow_at + 16_000_000,
    });
    assert!(
        m.max_target_bps >= 1_000_000,
        "the target stayed between {} and {} kbit/s on a {} kbit/s link that dropped {} of {} packets",
        m.min_target_bps / 1000,
        m.max_target_bps / 1000,
        LINK_BPS / 1000,
        m.dropped_packets,
        m.offered_packets
    );
}

/// The same stall where the controller, not the cap, holds the target (a
/// lighter page: the step loses less, and the cap goes once the controller
/// is under it). The frames are what the host's frame gate makes of a page
/// that keeps changing while the lane is in debt: one large frame a second.
/// To the controller each was an outage (its first feedback comes a round
/// trip after it left, 300 ms, and the rule was four round trips of the fast
/// path it had measured, at least 100 ms), so it stayed frozen at the target
/// it had: 645 kbit/s from 15 s after the change for as long as the run
/// lasted, with nothing lost and nothing queued. It moves again: from 19 s
/// after the change, within 15 s, the target is over 1 Mbit/s.
#[test]
fn sparse_large_frames_on_a_slow_link_do_not_freeze_the_controller() {
    let slow_at = 6_000_000;
    let m = run(&Scenario {
        page_bps: 2_200_000,
        encoder_follows: false,
        coalesces: true,
        full_frames_from_us: u64::MAX,
        keyframe_bytes: KEYFRAME_BYTES,
        slow_at_us: slow_at,
        loss_permille: 0,
        real_host: false,
        from_us: slow_at + 19_000_000,
        to_us: slow_at + 34_000_000,
    });
    assert!(
        m.max_target_bps >= 1_000_000,
        "the target stayed between {} and {} kbit/s on a {} kbit/s link that dropped {} of {} packets",
        m.min_target_bps / 1000,
        m.max_target_bps / 1000,
        LINK_BPS / 1000,
        m.dropped_packets,
        m.offered_packets
    );
}

/// Pair check M4 on B7 (cmuxterm-hq reports/latency-20261211/verify/B7): the
/// page's keyframes were about 190 KB, 160 packets, and the link's queue
/// holds 100. Each keyframe lost its tail, the phone asked for another, and
/// for two minutes the lane sat at its 250 kbit/s floor with a fifth of its
/// packets dropped on a link it used a third of, the phone at 1 fps or
/// frozen. From 5 s after the change, for 20 s: next to nothing is dropped
/// at the bottleneck, the target leaves the floor and the picture moves.
#[test]
fn a_keyframe_larger_than_the_links_queue_arrives_whole() {
    let slow_at = 6_000_000;
    let m = run(&Scenario {
        page_bps: 6_500_000,
        encoder_follows: true,
        coalesces: false,
        full_frames_from_us: u64::MAX,
        keyframe_bytes: 190_000,
        slow_at_us: slow_at,
        loss_permille: 0,
        real_host: false,
        from_us: slow_at + 5_000_000,
        to_us: slow_at + 25_000_000,
    });
    assert!(
        m.dropped_packets * 20 <= m.offered_packets,
        "{} of {} packets were dropped at the bottleneck ({} keyframes, target {} to {} kbit/s)",
        m.dropped_packets,
        m.offered_packets,
        m.keyframes,
        m.min_target_bps / 1000,
        m.max_target_bps / 1000
    );
    assert!(
        m.max_target_bps >= 1_000_000,
        "the target stayed between {} and {} kbit/s",
        m.min_target_bps / 1000,
        m.max_target_bps / 1000
    );
    assert!(m.shown_frames >= 200, "the phone showed {} frames in 20 s", m.shown_frames);
}

/// The pair's page and host (pair check M4 on B8, cmuxterm-hq
/// reports/latency-20261211/verify/B8): a page that uses `page_bps` on a
/// fast link, keyframes of 190 KB, the host as it is on the pair. The link
/// turns slow 6 s in; measured from then for `secs`.
fn pair(page_bps: u64, from_s: u64, secs: u64) -> Measured {
    let slow_at = 6_000_000;
    run(&Scenario {
        page_bps,
        encoder_follows: true,
        coalesces: false,
        full_frames_from_us: u64::MAX,
        keyframe_bytes: 190_000,
        slow_at_us: slow_at,
        loss_permille: 0,
        real_host: true,
        from_us: slow_at + from_s * 1_000_000,
        to_us: slow_at + (from_s + secs) * 1_000_000,
    })
}

/// B8, the first stall: after the link turned slow the phone was frozen or at
/// 1 to 3 fps for 14 to 21 s in five runs, 30 s and 63 s in two. The bar: 30
/// fps again within 30 s, and never 10 s in a row at 2 fps or under.
#[test]
fn the_first_stall_after_the_link_turns_slow_is_short() {
    let m = pair(3_000_000, 0, 60);
    assert!(
        m.recovered_after_us.is_some_and(|after| after <= 30_000_000),
        "30 fps came back after {:?} s ({} keyframes, {} frames refused)",
        m.recovered_after_us.map(|us| us / 1_000_000),
        m.keyframes,
        m.refused_frames
    );
    assert!(
        m.longest_stall_us <= 10_000_000,
        "the phone showed 2 fps or less for {} s in a row ({} keyframes, {} frames refused)",
        m.longest_stall_us / 1_000_000,
        m.keyframes,
        m.refused_frames
    );
}

/// B8, the steady state: with the picture back at 60 fps the lane's target
/// stood at 4.1 to 4.9 Mbit/s, not congested, on the 1.5 Mbit/s link, and
/// every later dip started from there. The page used less than the link
/// carries, so no queue formed and nothing told the controller: it probed up
/// to its bound for a quiet screen (twice what arrives plus 2 Mbit/s). From
/// 30 s after the change, for 30 s, the target stays near what the link was
/// shown to carry.
#[test]
fn a_page_lighter_than_the_slow_link_does_not_raise_the_target_far_over_it() {
    let m = pair(1_300_000, 30, 30);
    assert!(
        m.max_target_bps <= LINK_BPS * 5 / 4,
        "the target reached {} kbit/s on a {} kbit/s link",
        m.max_target_bps / 1000,
        LINK_BPS / 1000
    );
    assert!(m.shown_frames >= 1500, "the phone showed {} frames in 30 s", m.shown_frames);
}

/// B8, run 6: 50 s at 1 fps with nothing lost. Every frame the phone got was a
/// keyframe: at a target under about 1.2 Mbit/s a 190 KB keyframe leaves the
/// lane more than a second of its target in debt, so the frame behind it was
/// refused, and so was the keyframe the host forced a second later; the
/// stream could then only start again at another keyframe, which cost the
/// same. From 20 s after the change, for 40 s: the lane refuses next to
/// nothing and keyframes are the exception.
#[test]
fn a_keyframe_on_a_low_target_is_not_followed_by_another() {
    let m = pair(3_000_000, 20, 40);
    assert!(
        m.refused_frames <= 4 && m.keyframes <= 4,
        "{} frames refused and {} keyframes sent in 40 s (the phone showed {} frames)",
        m.refused_frames,
        m.keyframes,
        m.shown_frames
    );
}
