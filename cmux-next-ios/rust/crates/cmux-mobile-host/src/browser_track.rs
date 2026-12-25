//! `browser` over the media lane (cmux-next-ios/verify/browser-video-track.md).
//!
//! When the phone asks for `video: "track"` and the link has a media lane (a
//! WebRTC video track, or RTP inside the WireGuard tunnel), hostd becomes the rd viewer of the page's main stream on
//! loopback: it reassembles the host's frames and writes each access unit
//! to the lane, with the capture time as its RTP timestamp. Everything
//! else (rb control, input, clock probes, popup streams) still rides the
//! `browser` channel, unchanged.
//!
//! hostd answers the host's media engine with the feedback a viewer at the
//! end of the real path would send, so the host's own controls (frame gate,
//! congestion controller, recovery) follow the lane's path:
//!
//! - Arrivals: each host datagram is timed through a virtual bottleneck at
//!   the media lane's target bitrate (TWCC-fed). Sending above the target
//!   builds virtual queueing delay, which the host's delay-based controller
//!   reads as overuse, so its VideoToolbox bitrate follows the path without
//!   any change to the host.
//! - Acks: a frame is acknowledged once it is on the track, unless the
//!   lane's in-flight window is full. Then the ack waits, the host's frame
//!   gate holds, and the page's damage coalesces into the next frame: a
//!   congested path skips frames at the source instead of queueing them.
//!   One ack waits at most `ACK_HOLD_MAX_US`: the host takes a frame that
//!   stays unacked for a second for lost and answers with a keyframe.
//! - Keyframes: the phone's PLI (or FIR) becomes `need_recovery`, which the
//!   host answers with an IDR. It is asked again until a keyframe is on the
//!   track: the host refuses one that comes too soon after its last forced
//!   IDR, and a lane taken back right after it was lost may wait on the ack
//!   of a frame that went to the phone on the channel.

use std::collections::VecDeque;

use cmux_mobile_link::media::sender::ACK_HOLD_MAX_US;
use cmux_rd_core::reassembly::{CompleteFrame, Reassembler};
use cmux_rd_proto::{
    Arrival, DatagramHeader, DatagramKind, Feedback, HEADER_LEN, MAX_ARRIVALS, STREAM_DATAGRAM,
    encode_stream_frame, flags,
};

/// The page's main display stream (rb `main_stream`).
pub const MAIN_STREAM: u16 = 0;
/// How long a frame may wait for shards on loopback.
const FRAME_DEADLINE_US: u64 = 250_000;
/// Feedback goes out at least this often while frames flow.
pub const FEEDBACK_INTERVAL_US: u64 = 30_000;
/// A recovery the host has not answered with a keyframe is asked again this
/// much later (the host's minimum forced-IDR interval, `cmux_rd_engine`'s
/// `MIN_FORCED_IDR_INTERVAL_US`).
const RECOVERY_RETRY_US: u64 = 250_000;

/// The rd viewer side of one track-mode splice. Pure; clocked by the caller.
#[derive(Debug)]
pub struct TrackBridge {
    reassembler: Reassembler,
    arrivals: VecDeque<Arrival>,
    /// When the virtual bottleneck is next free (microseconds).
    queue_free_us: f64,
    /// The newest frame on the track.
    released: u32,
    /// The newest frame acknowledged to the host.
    acked: u32,
    /// When the newest frame came off the host (the host's tail probe counts
    /// from its newest frame).
    released_us: u64,
    /// A keyframe is wanted on the track; asked for until one is there.
    recovery: bool,
    /// When the host was last asked for it.
    recovery_asked_us: Option<u64>,
    last_feedback_us: u64,
    pub frames: u64,
    pub held_acks: u64,
    /// Acks that went while the lane was still congested (held as long as
    /// one may be).
    pub late_acks: u64,
    /// Host datagrams the bridge took.
    pub datagrams: u64,
}

impl Default for TrackBridge {
    fn default() -> Self {
        Self::new()
    }
}

impl TrackBridge {
    pub fn new() -> Self {
        Self {
            reassembler: Reassembler::new(FRAME_DEADLINE_US),
            arrivals: VecDeque::new(),
            queue_free_us: 0.0,
            released: 0,
            acked: 0,
            released_us: 0,
            // Start the phone's decoder at a keyframe.
            recovery: true,
            recovery_asked_us: None,
            last_feedback_us: 0,
            frames: 0,
            held_acks: 0,
            late_acks: 0,
            datagrams: 0,
        }
    }

    /// Whether this datagram is the bridge's (the main stream's media);
    /// everything else goes to the phone on the channel.
    pub fn takes(header: &DatagramHeader) -> bool {
        header.stream == MAIN_STREAM
            && matches!(header.kind, DatagramKind::Video | DatagramKind::Fec | DatagramKind::Probe)
    }

    /// One host datagram of the main stream, received at `now_us`, with the
    /// lane's target. Returns the frames that became complete.
    pub fn on_datagram(
        &mut self,
        header: &DatagramHeader,
        payload: &[u8],
        size: usize,
        target_bps: u64,
        now_us: u64,
    ) -> Vec<CompleteFrame> {
        self.datagrams += 1;
        let now = now_us as f64;
        self.queue_free_us = self.queue_free_us.max(now) + size as f64 * 8e6 / target_bps.max(1) as f64;
        if self.arrivals.len() >= 8 * MAX_ARRIVALS {
            self.arrivals.pop_front();
        }
        self.arrivals.push_back(Arrival {
            transport_seq: header.transport_seq,
            arrival_us: self.queue_free_us as u64 as u32,
        });
        if header.kind == DatagramKind::Probe {
            return Vec::new();
        }
        let frames = self.reassembler.push(header, payload, now_us);
        self.note(&frames, now_us);
        frames
    }

    /// Advances time: frames past their deadline are dropped.
    pub fn tick(&mut self, now_us: u64) -> Vec<CompleteFrame> {
        let frames = self.reassembler.tick(now_us);
        self.note(&frames, now_us);
        frames
    }

    fn note(&mut self, frames: &[CompleteFrame], now_us: u64) {
        if let Some(last) = frames.last() {
            self.released = last.frame;
            self.released_us = now_us;
            self.frames += frames.len() as u64;
        }
        if frames.iter().any(|frame| frame.flags & flags::KEYFRAME != 0) {
            self.recovery = false;
            self.recovery_asked_us = None;
        }
    }

    /// The phone asked for a keyframe (PLI or FIR), or this splice took the
    /// track over: the next feedback asks the host to recover.
    pub fn request_keyframe(&mut self) {
        self.recovery = true;
        self.recovery_asked_us = None;
    }

    /// Whether to ask the host for the wanted keyframe now.
    fn recovery_due(&self, now_us: u64) -> bool {
        self.recovery
            && self.recovery_asked_us.is_none_or(|at| now_us.saturating_sub(at) >= RECOVERY_RETRY_US)
    }

    /// Whether the newest frame's ack waits: the lane is congested and the
    /// ack has not waited as long as one may.
    fn holds(&self, congested: bool, now_us: u64) -> bool {
        congested && now_us.saturating_sub(self.released_us) < ACK_HOLD_MAX_US
    }

    /// Whether feedback should go now: a frame waits for its ack, recovery
    /// is wanted, or the interval passed with arrivals to report.
    pub fn due(&self, congested: bool, now_us: u64) -> bool {
        (self.released > self.acked && !self.holds(congested, now_us))
            || self.recovery_due(now_us)
            || self.reassembler.need_recovery()
            || (!self.arrivals.is_empty()
                && now_us.saturating_sub(self.last_feedback_us) >= FEEDBACK_INTERVAL_US)
    }

    /// The feedback datagrams for the host, as rd stream frames. `congested`:
    /// the lane's window is full, so the newest frame's ack waits.
    pub fn feedback(&mut self, congested: bool, now_us: u64) -> Vec<u8> {
        let mut out = Vec::new();
        if !self.due(congested, now_us) {
            return out;
        }
        if self.released > self.acked {
            if self.holds(congested, now_us) {
                self.held_acks += 1;
            } else {
                self.late_acks += u64::from(congested);
                self.acked = self.released;
            }
        }
        let asked = self.recovery_due(now_us);
        if asked {
            self.recovery_asked_us = Some(now_us);
        }
        let need_recovery = asked || self.reassembler.need_recovery();
        let mut first = true;
        while first || !self.arrivals.is_empty() {
            let take = self.arrivals.len().min(MAX_ARRIVALS);
            let feedback = Feedback {
                acked_frame: self.acked,
                decode_us: 0,
                need_recovery: need_recovery && first,
                acked_ltr_tokens: Vec::new(),
                arrivals: self.arrivals.drain(..take).collect(),
                nacks: Vec::new(),
            };
            let mut datagram = Vec::with_capacity(HEADER_LEN + 1024);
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
            datagram.extend_from_slice(&feedback.encode());
            let _ = encode_stream_frame(STREAM_DATAGRAM, &datagram, &mut out);
            first = false;
        }
        self.last_feedback_us = now_us;
        out
    }

    /// When the caller should come back: the reassembly deadline, the
    /// feedback interval or a recovery to ask for again.
    pub fn next_deadline_us(&self, now_us: u64) -> u64 {
        let feedback = if self.arrivals.is_empty() {
            now_us + 100_000
        } else {
            self.last_feedback_us + FEEDBACK_INTERVAL_US
        };
        let recovery = match self.recovery_asked_us {
            Some(at) if self.recovery => at + RECOVERY_RETRY_US,
            _ => u64::MAX,
        };
        // A held ack goes when it has waited as long as one may.
        let held = if self.released > self.acked { self.released_us + ACK_HOLD_MAX_US } else { u64::MAX };
        self.reassembler
            .next_expiry_us()
            .unwrap_or(u64::MAX)
            .min(feedback)
            .min(recovery)
            .min(held)
            .max(now_us)
    }
}

/// Whether a phone datagram belongs to the bridge in track mode (the
/// phone's own feedback for the main stream, which saw no shards).
pub fn phone_datagram_superseded(payload: &[u8]) -> bool {
    DatagramHeader::decode(payload)
        .is_ok_and(|(header, _)| header.kind == DatagramKind::Feedback && header.stream == MAIN_STREAM)
}

#[cfg(test)]
mod tests {
    use super::*;
    use cmux_rd_core::flow::Rect;
    use cmux_rd_engine::{Encoded, EngineConfig, MediaEngine};

    /// The real rd media engine as the host, the bridge as its viewer and a
    /// fixed 1.5 Mbit/s lane target: the host's own controller settles near
    /// the lane's target, and every frame reaches the track in order.
    #[test]
    fn the_hosts_bitrate_follows_the_lanes_target() {
        let mut engine = MediaEngine::new(
            EngineConfig {
                width: 804,
                height: 1444,
                max_fps: 60,
                max_datagram: 1332,
                ..EngineConfig::default()
            },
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
                        Some(Encoded {
                            access_unit: au,
                            idr: req.force_idr,
                            t_capture_us: now,
                            ltr_token: None,
                        }),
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

    /// A lane at its lowest target (a 1.5 Mbit/s link under a heavy page,
    /// verify M3 2026-12-14: target 250 kbit/s while the Mac sent 1.2
    /// Mbit/s): the page host's own controller must be able to follow it
    /// down. With a higher floor of its own it keeps sending at that floor,
    /// the path's queue never drains and the lane never leaves its floor.
    #[test]
    fn the_hosts_bitrate_follows_a_lane_at_its_lowest_target() {
        let lane_floor_bps = cmux_mobile_link::media::SenderConfig::default().cc.min_bps;
        let mut engine = MediaEngine::new(EngineConfig::page(804, 1444, 60, 1332), 0);
        let mut bridge = TrackBridge::new();
        let mut now = 0u64;
        let mut request = engine.start(now);
        let mut targets = Vec::new();
        let mut frames = 0usize;
        for _ in 0..2400 {
            now += 8_333;
            if let Some(req) = request.take() {
                targets.push(req.target_kbps);
                // An encoder that hits the target at 60 fps.
                let size = (u64::from(req.target_kbps) * 1000 / 8 / 60).max(200) as usize;
                let mut au = vec![0, 0, 0, 1, if req.force_idr { 0x65 } else { 0x41 }];
                au.resize(size, 0x5a);
                let out = engine
                    .encoded(
                        &req,
                        Some(Encoded {
                            access_unit: au,
                            idr: req.force_idr,
                            t_capture_us: now,
                            ltr_token: None,
                        }),
                        now,
                    )
                    .unwrap();
                for d in &out.datagrams {
                    let (header, payload) = DatagramHeader::decode(d).unwrap();
                    frames += bridge.on_datagram(&header, payload, d.len(), lane_floor_bps, now).len();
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
        let lane_kbps = lane_floor_bps / 1000;
        assert!(
            mean <= lane_kbps * 3 / 2,
            "the host settled at {mean} kbit/s under a lane at {lane_kbps} kbit/s: {settled:?}"
        );
        assert!(frames > 300, "{frames}");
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

    /// A lane that stays congested (in debt after a keyframe that costs it
    /// more than a second of its target, pair check M4 on B8, run 6): the
    /// held ack is flow control, not loss. The host cannot tell: its tail
    /// probe resends the unacked frame three times and then, a second after
    /// the frame, answers with a keyframe, the largest frame there is, on a
    /// lane that is waiting to pay for the last one. The bridge lets the
    /// ack go before that: the host's gate still holds most of the time, and
    /// what it encodes next is the page's coalesced damage, not a keyframe.
    #[test]
    fn a_held_ack_never_makes_the_host_force_a_keyframe() {
        let mut engine = MediaEngine::new(EngineConfig::page(804, 1444, 60, 1332), 0);
        let mut bridge = TrackBridge::new();
        // The engine's first frame is an IDR anyway.
        bridge.recovery = false;
        let full = Rect { x: 0, y: 0, width: 804, height: 1444 };
        let mut now = 0u64;
        let mut request = engine.start(now);
        let (mut frames, mut idrs) = (0u32, 0u32);
        // 4 s of a page that changes all the time under a lane that is congested
        // from its first frame on.
        while now < 4_000_000 {
            now += 8_333;
            if let Some(req) = request.take() {
                frames += 1;
                idrs += u32::from(req.force_idr);
                let mut au = vec![0, 0, 0, 1, if req.force_idr { 0x65 } else { 0x41 }];
                au.resize(2_000, 0x5a);
                let encoded =
                    Encoded { access_unit: au, idr: req.force_idr, t_capture_us: now, ltr_token: None };
                let out = engine.encoded(&req, Some(encoded), now).unwrap();
                for d in &out.datagrams {
                    let (header, payload) = DatagramHeader::decode(d).unwrap();
                    bridge.on_datagram(&header, payload, d.len(), 1_000_000, now);
                }
                request = out.encode;
            }
            let mut deframer = cmux_rd_proto::StreamDeframer::default();
            deframer.extend(&bridge.feedback(true, now));
            while let Ok(Some((_, d))) = deframer.next_frame() {
                request = request.or(engine.on_datagram(&d, true, now).encode);
            }
            let out = engine.tick(true, now);
            for d in &out.datagrams {
                let (header, payload) = DatagramHeader::decode(d).unwrap();
                if TrackBridge::takes(&header) {
                    bridge.on_datagram(&header, payload, d.len(), 1_000_000, now);
                }
            }
            request = request.or(out.encode);
            request = request.or(engine.damage(0, full, now));
            request = request.or(engine.poll(now));
        }
        assert_eq!(idrs, 1, "the host forced {} keyframes on a held ack", idrs - 1);
        // The gate holds: a few frames in 4 s, not 240.
        assert!((2..=12).contains(&frames), "the host encoded {frames} frames in 4 s");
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
            datagram
                .extend_from_slice(&Feedback { acked_frame, need_recovery, ..Feedback::default() }.encode());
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
}
