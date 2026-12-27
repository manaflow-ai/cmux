//! Media engine shared by `cmux.rd/1` sources (rd C7 step 2; plans/cmux-next/remote-desktop-c7.md):
//! cmux-rd-host and cmux-remote-browser feed damage, frames, datagrams; it returns encode
//! requests, datagrams, input. Owns frame gate, congestion control, FEC packetizer, NACKs, loss,
//! keyframes, exactly-once input. No I/O, threads, capture or codec; times in monotonic µs.

mod fps;
mod outage;
mod state;
mod types;

pub use types::{
    EncodeRequest, Encoded, EngineConfig, EngineStats, IdrReason, Output, PAGE_MIN_BPS, StreamError,
};

use std::collections::VecDeque;

use cmux_rd_core::cc::{CcConfig, CongestionController, UltraConfig};
use cmux_rd_core::flow::{FlowAction, Rect};
use cmux_rd_core::input::InputApplier;
use cmux_rd_core::packetize::{PacketizeError, Packetizer, parity_for};
use cmux_rd_core::probe::{ProbeConfig, ProbePlanner, ProbeReason};
pub use cmux_rd_core::profile::EncodeProfile;
use cmux_rd_core::profile::refine_after_us;
use cmux_rd_core::resolution::{Picture, ResolutionLadder};
use cmux_rd_proto::{
    ClockEstimate, ClockPing, ClockPong, DatagramHeader, DatagramKind, Feedback, FrameBody,
    HEADER_LEN, InputPacket, REF_NONE, flags,
};
use state::{
    StreamMap, StreamState, Upstream, build_request, compute_target_kbps, tail_probe_due_us_for,
};

pub use cmux_rd_core::loss::LossMeter;

/// Frames kept for NACK resends.
pub const HISTORY_FRAMES: usize = 16;
/// Bounded so spikes and old faster routes don't pin the window.
const ACK_RTT_WINDOW_US: u64 = 1_000_000;
const ACK_RTT_SAMPLES: usize = 64;
/// The ACK round trip the send window covers, as a percentile of that history.
const ACK_RTT_WINDOW_PERCENTILE: usize = 90;
/// Datagrams resent per feedback, so a hostile feedback cannot amplify.
pub const MAX_RESENDS_PER_FEEDBACK: usize = 64;
/// Shortest time between two forced keyframes.
pub const MIN_FORCED_IDR_INTERVAL_US: u64 = 250_000;
/// Wait before resending an unacked newest frame (tail-loss probe): a fully lost frame leaves
/// nothing to NACK. The viewer drops duplicate resends.
pub const TAIL_PROBE_US: u64 = 250_000;
/// Probes before the host stops resending and starts over from a keyframe.
pub const TAIL_PROBES: u32 = 3;
/// Minimum `rtt_tail_probe` wait.
pub const TAIL_PROBE_MIN_US: u64 = 5_000;
/// Idle-copy send window; one second to compare with target bps.
pub const IDLE_COPY_WINDOW_US: u64 = 1_000_000;
/// Single-shard frames get a parity copy while recent frame bytes stay under this % of
/// target: no tail-probe wait on loss, under 1 % cost.
pub const IDLE_COPY_PERCENT: u64 = 1;
/// Frames the idle-link copy remembers (more than a second at any frame rate).
const IDLE_COPY_FRAMES: usize = 512;
/// Max streams per peer (CMUX_RD_SESSION_MAX_STREAMS); each popup runs a host encoder
/// (`pump.rs` `add_stream`). 16 x 300 kbps floor = 4.8 Mbps, the 20 % share of 24 Mbps.
pub const MAX_STREAMS: usize = 16;
/// Share of the target that popup streams may take together, in percent.
pub const POPUP_SHARE_PERCENT: u64 = 20;
/// Floor of one popup stream's bitrate.
pub const MIN_POPUP_KBPS: u32 = 300;
/// Keep idle capacity fresh without making probes a background stream.
const IDLE_PROBE_INTERVAL_US: u64 = 1_000_000;
/// A quarter of the viewer's reassembly queue; the rest absorbs loss and reordering. At
/// <=512 KiB frames that is <=8 MiB; MAX_PENDING_BYTES caps bigger keyframes.
const MAX_FRAMES_IN_FLIGHT: u32 = (cmux_rd_core::reassembly::MAX_PENDING_FRAMES / 4) as u32;

/// One viewer of one source: streams share controller, sequences and input.
#[derive(Debug)]
pub struct MediaEngine {
    cfg: EngineConfig,
    streams: StreamMap<StreamState>,
    cc: CongestionController,
    packetizer: Packetizer,
    applier: InputApplier,
    loss_meter: LossMeter,
    loss: f64,
    last_feedback_us: u64,
    frames: u64,
    keyframes: u64,
    clock: Option<ClockEstimate>,
    /// Recent cumulative frame-ack round trips: (observation time, round trip).
    ack_rtts: VecDeque<(u64, u64)>,
    /// The carrier's last path round trip, when it measures one.
    path_rtt_us: Option<u64>,
    /// Ack SRTT/RTTVAR from last departure (`datagram_sent`), else encode.
    ack_srtt_us: Option<u64>,
    ack_rttvar_us: u64,
    /// Recent frames' send time and bytes (every stream), for the idle-link copy.
    recent_sends: VecDeque<(u64, u64)>,
    /// The bytes in `recent_sends`.
    recent_bytes: u64,
    upstreams: StreamMap<Upstream>,
    /// The encoder profile every request carries.
    profile: EncodeProfile,
    /// Capacity probes share media sequences and departures.
    probe_planner: ProbePlanner,
    probe_generation: Option<u64>,
    last_probe_start_us: Option<u64>,
}

impl MediaEngine {
    pub fn new(cfg: EngineConfig, now_us: u64) -> Self {
        let cc_cfg = CcConfig {
            start_bps: cfg.start_bps,
            max_bps: cfg.max_bps,
            min_bps: cfg.min_bps,
            ..CcConfig::default()
        };
        let mut streams = StreamMap::default();
        let mut main = StreamState::new(cfg.width, cfg.height, cfg.max_fps, cfg.frames_in_flight);
        main.ladder = cfg
            .resolution_ladder
            .map(|l| ResolutionLadder::new(l, cfg.width, cfg.height, cfg.max_fps));
        streams.insert(cfg.stream, main);
        Self {
            streams,
            cc: CongestionController::new(cc_cfg, cfg.path),
            packetizer: Packetizer::new(cfg.stream, cfg.max_datagram),
            applier: InputApplier::new(cfg.input_gap_timeout_us),
            loss_meter: LossMeter::default(),
            loss: 0.0,
            last_feedback_us: now_us,
            frames: 0,
            keyframes: 0,
            clock: None,
            ack_rtts: VecDeque::new(),
            path_rtt_us: None,
            ack_srtt_us: None,
            ack_rttvar_us: 0,
            recent_sends: VecDeque::new(),
            recent_bytes: 0,
            upstreams: StreamMap::default(),
            profile: EncodeProfile::Standard,
            probe_planner: ProbePlanner::new(ProbeConfig::for_datagram(
                cfg.stream,
                cfg.max_datagram,
            )),
            probe_generation: None,
            last_probe_start_us: None,
            cfg,
        }
    }

    /// Cap `fec.blocks` (D6): big frames' parity in interleaved blocks; off: old viewers refuse it.
    pub fn set_fec_blocks(&mut self, on: bool) {
        self.packetizer.set_fec_blocks(on);
    }

    /// Leaving ultra drops a due refinement.
    pub fn set_profile(&mut self, profile: EncodeProfile) {
        self.cc.configure_ultra(UltraConfig {
            max_wire_bps: u64::from(cmux_rd_core::profile::max_kbps(
                profile,
                Some(self.cfg.max_bps.saturating_div(1000) as u32),
                cmux_rd_core::profile::ULTRA_MAX_KBPS,
            )) * 1000,
            ..UltraConfig::default()
        });
        self.cc.set_profile(profile);
        self.profile = profile;
        if !profile.is_ultra() {
            for state in self.streams.values_mut() {
                state.refine_due_us = None;
            }
        }
    }

    pub fn profile(&self) -> EncodeProfile {
        self.profile
    }

    /// Popup stream; its first damage is a full IDR.
    pub fn add_stream(&mut self, stream: u16, width: u32, height: u32) -> Result<(), StreamError> {
        if self.streams.contains_key(&stream) || self.upstreams.contains_key(&stream) {
            return Err(StreamError::Exists(stream));
        }
        if self.streams.len() >= MAX_STREAMS {
            return Err(StreamError::TooMany);
        }
        self.streams.insert(
            stream,
            StreamState::new(width, height, self.cfg.max_fps, self.cfg.frames_in_flight),
        );
        Ok(())
    }

    /// New streams share the bound too.
    pub fn set_frames_in_flight(&mut self, frames_in_flight: u32) {
        let frames_in_flight = frames_in_flight.max(1);
        self.cfg.frames_in_flight = frames_in_flight;
        for state in self.streams.values_mut() {
            state.gate.set_max_in_flight(frames_in_flight);
        }
    }

    /// Sizes the send window from carrier RTT (None: socket fallback), else frame ACKs. It covers
    /// long round trips: one sized from the jittery floor makes frames wait for ACKs. The
    /// controller still gets the floor.
    pub fn update_frames_in_flight_from_rtt(&mut self, path_rtt_us: Option<u64>) {
        self.path_rtt_us = path_rtt_us;
        let Some(floor_us) = path_rtt_us.or_else(|| self.ack_rtt_us()) else { return };
        let window_rtt_us = floor_us.max(self.ack_rtt_high_us().unwrap_or(0));
        self.set_frames_in_flight(frames_in_flight_for(window_rtt_us, self.cfg.max_fps).max(2));
        // A measured LAN round trip starts the target high (until the first overuse).
        self.cc.on_rtt(floor_us);
    }

    /// Pacer release time of an `encoded` datagram, so pacing isn't path delay.
    pub fn datagram_sent(&mut self, datagram: &[u8], now_us: u64) {
        if let Ok((header, _)) = DatagramHeader::decode(datagram) {
            self.datagram_departed(&header, now_us);
        }
    }

    /// Departure by header (`DatagramDeparture`), stamped at transport write.
    pub fn datagram_departed(&mut self, header: &DatagramHeader, now_us: u64) {
        if header.kind == DatagramKind::Probe {
            self.probe_planner.record_departure(header.transport_seq, now_us);
        }
        if matches!(header.kind, DatagramKind::Video | DatagramKind::Fec | DatagramKind::Probe) {
            self.cc.on_departed(header.transport_seq, now_us);
        }
        if matches!(header.kind, DatagramKind::Video | DatagramKind::Fec) {
            let rtt_probe = self.cfg.rtt_tail_probe;
            if let Some(state) = self.streams.get_mut(&header.stream)
                && header.frame == state.last_frame
                && state.last_seq == Some(header.transport_seq)
            {
                // Newest frame's last datagram left: probe waits from now.
                if rtt_probe && state.probe_from_us.is_some() {
                    state.probe_from_us = Some(now_us);
                }
                if state.probes == 0 {
                    state.history.record_departed(header.frame, now_us);
                }
            }
        }
    }

    /// Due time of the next tail probe or final keyframe.
    fn tail_probe_due_us(&self, s: &StreamState) -> Option<u64> {
        tail_probe_due_us_for(self.cfg.rtt_tail_probe, self.ack_srtt_us, self.ack_rttvar_us, s)
    }

    /// Wait before probes end in a keyframe: `TAIL_PROBES` probes plus one.
    fn probe_give_up_us() -> u64 {
        TAIL_PROBE_US.saturating_mul(u64::from(TAIL_PROBES) + 1)
    }

    /// The controller's target now (all display streams together).
    pub fn target_bps(&self) -> u64 {
        // Pacer rate; Ultra's encoder target excludes repairs and probes.
        self.cc.wire_budget_bps()
    }

    /// Ultra pacer rate (probed capacity). Standard: [`Self::target_bps`].
    pub fn pacing_bps(&self) -> u64 {
        self.cc.pacing_bps()
    }

    /// Lossless tile stream (rd C3) over surface `of`: static-region top-offs,
    /// `flags::TILE`, `ref_frame` = its latest frame. Needs the `tile` cap.
    pub fn add_tile_stream(
        &mut self,
        stream: u16,
        of: u16,
        width: u32,
        height: u32,
    ) -> Result<(), StreamError> {
        if !self.streams.contains_key(&of) {
            return Err(StreamError::NoSurface(of));
        }
        self.add_stream(stream, width, height)?;
        if let Some(state) = self.streams.get_mut(&stream) {
            state.tile_of = Some(of);
        }
        Ok(())
    }

    /// Viewer upstream (mic, camera, share; rd C4) on `stream`, released
    /// without control: permission is the service's check.
    pub fn add_upstream(&mut self, stream: u16) -> Result<(), StreamError> {
        // Ids are shared both ways: viewer routes feedback by id.
        if self.upstreams.contains_key(&stream) || self.streams.contains_key(&stream) {
            return Err(StreamError::Exists(stream));
        }
        // No cap: UPSTREAM_DEADLINE_US bounds.
        self.upstreams.insert(stream, Upstream::new());
        Ok(())
    }

    /// Stops accepting upstream media on `stream`.
    pub fn remove_upstream(&mut self, stream: u16) {
        self.upstreams.remove(&stream);
    }

    /// Next upstream feedback datagram (ack, NACKs, arrivals); loop until `None`.
    pub fn upstream_feedback(&mut self, now_us: u64) -> Option<Vec<u8>> {
        self.upstreams.iter_mut().find_map(|(&stream, u)| u.feedback(stream, now_us))
    }

    /// Removes a display stream and its frame state.
    pub fn remove_stream(&mut self, stream: u16) {
        self.streams.remove(&stream);
    }

    /// Popups share ≤ [`POPUP_SHARE_PERCENT`] (each ≥ [`MIN_POPUP_KBPS`]);
    /// main gets the rest.
    fn target_kbps(&self, stream: u16) -> u32 {
        compute_target_kbps(self.cc.target_bps(), self.streams.len(), self.cfg.stream, stream)
    }

    fn request(&mut self, stream: u16, action: FlowAction) -> Option<EncodeRequest> {
        let target_kbps = self.target_kbps(stream);
        let profile = self.cc.profile();
        let state = self.streams.get_mut(&stream)?;
        build_request(stream, state, action, target_kbps, profile)
    }

    /// The main stream's first frame: the whole surface, an IDR.
    pub fn start(&mut self, now_us: u64) -> Option<EncodeRequest> {
        self.start_probe(ProbeReason::Startup, now_us);
        let main = self.cfg.stream;
        self.damage(main, Rect { x: 0, y: 0, width: 0, height: 0 }, now_us)
    }

    /// New damage from the source on `stream` (`None` for an unknown stream).
    pub fn damage(&mut self, stream: u16, rect: Rect, now_us: u64) -> Option<EncodeRequest> {
        let target_kbps = self.target_kbps(stream);
        let profile = self.cc.profile();
        let state = self.streams.get_mut(&stream)?;
        state.follow_ladder(u64::from(target_kbps) * 1000, now_us);
        let rect = if state.started { rect } else { state.full() };
        state.started = true;
        // New damage cancels refinement.
        state.refine_pending = false;
        state.refine_due_us = None;
        let action = state.gate.damage(rect, now_us);
        build_request(stream, state, action, target_kbps, profile)
    }

    /// Due fps-capped frame or (ultra) refinement, if any.
    pub fn poll(&mut self, now_us: u64) -> Option<EncodeRequest> {
        let total_bps = self.cc.target_bps();
        let stream_count = self.streams.len();
        let main_stream = self.cfg.stream;
        let ultra = self.profile.is_ultra();
        let profile = self.cc.profile();
        for (&stream, state) in self.streams.iter_mut() {
            let target_kbps = compute_target_kbps(total_bps, stream_count, main_stream, stream);
            state.follow_ladder(u64::from(target_kbps) * 1000, now_us);
            let action = state.gate_poll(ultra, now_us);
            if let Some(req) = build_request(stream, state, action, target_kbps, profile) {
                return Some(req);
            }
        }
        None
    }

    /// The picture `stream` encodes now (`None` without a resolution ladder).
    pub fn picture(&self, stream: u16) -> Option<Picture> {
        self.streams.get(&stream)?.ladder.as_ref().map(ResolutionLadder::picture)
    }

    /// Next `poll`/`tick` time (capped frame, gapped input); `None` when idle.
    pub fn next_deadline_us(&self) -> Option<u64> {
        let ultra = self.profile.is_ultra();
        let mut min_due = self.applier.next_deadline_us();
        let mut any_refine = false;
        for state in self.streams.values() {
            if let Some(d) = state.gate.next_deadline_us() {
                min_due = Some(min_due.map_or(d, |cur| cur.min(d)));
            }
            if let Some(d) = self.tail_probe_due_us(state) {
                min_due = Some(min_due.map_or(d, |cur| cur.min(d)));
            }
            if let Some(d) = state.refine_due_us {
                any_refine = true;
                if ultra {
                    min_due = Some(min_due.map_or(d, |cur| cur.min(d)));
                }
            }
        }
        for u in self.upstreams.values() {
            if let Some(d) = u.next_deadline_us() {
                min_due = Some(min_due.map_or(d, |cur| cur.min(d)));
            }
        }
        if ultra && self.frames == 0 {
            // Startup probe goes on next tick; a scheduled refinement's deadline wins.
            if !any_refine && let Some(d) = self.probe_due_us() {
                min_due = Some(min_due.map_or(d, |cur| cur.min(d)));
            }
            if let Some(d) =
                self.last_probe_start_us.map(|t| t.saturating_add(IDLE_PROBE_INTERVAL_US))
            {
                min_due = Some(min_due.map_or(d, |cur| cur.min(d)));
            }
        }
        min_due
    }

    /// `req` encoded; `None`/empty reopens the gate. Returns datagrams.
    pub fn encoded(
        &mut self,
        req: &EncodeRequest,
        encoded: Option<Encoded>,
        now_us: u64,
    ) -> Result<Output, PacketizeError> {
        let loss = self.loss;
        let idle_link = self.idle_link(now_us);
        let tile_of = match self.streams.get(&req.stream) {
            Some(s) => s.tile_of,
            None => return Ok(Output::default()),
        };
        let surface_frame = tile_of
            .and_then(|of| self.streams.get(&of))
            .map(|s| if s.last_frame == 0 { REF_NONE } else { s.last_frame });
        let target_bps = u64::from(self.target_kbps(req.stream)) * 1000;
        let Some(state) = self.streams.get_mut(&req.stream) else { return Ok(Output::default()) };
        let Some(enc) = encoded.filter(|e| !e.access_unit.is_empty()) else {
            // Encoder drop: requeue; no rate cut or keyframe. A ladder steps down (D3, D5).
            state.gate.clear_in_flight();
            state.gate.requeue(req.damage);
            if let Some(ladder) = state.ladder.as_mut() {
                let before = ladder.picture();
                if let Some(after) = ladder.encoder_dropped(target_bps, now_us) {
                    state.apply_picture(before, after);
                }
            }
            return Ok(Output::default());
        };
        let tile = state.tile_of.is_some();
        let body = FrameBody {
            t_capture_us: enc.t_capture_us,
            ref_frame: match surface_frame {
                Some(video_frame) => video_frame,
                None if enc.idr => REF_NONE,
                None if req.force_ltr_refresh && state.last_acked_frame != 0 => {
                    state.last_acked_frame
                }
                None => state.last_frame,
            },
            // VideoToolbox emits LTR tokens; keep only if negotiated.
            ltr_token: enc.ltr_token.filter(|_| self.cfg.ltr_enabled),
            access_unit: enc.access_unit,
        };
        let data_shards = body.encoded_len().div_ceil(self.packetizer.shard_len());
        // Standalone tiles get keyframe parity; frozen (outage): none, it only bloats the burst.
        let parity = if self.cc.frozen() {
            0
        } else {
            let parity = parity_for(data_shards, loss, enc.idr || tile);
            // One-datagram frame, idle link: a copy beats a tail probe.
            if data_shards == 1 && idle_link { parity.max(1) } else { parity }
        };
        let flags = if tile {
            flags::TILE
        } else if enc.idr {
            flags::KEYFRAME
        } else if req.force_ltr_refresh {
            flags::RECOVERY
        } else {
            0
        };
        self.packetizer.set_stream(req.stream);
        let packets = match self.packetizer.packetize(req.frame, flags, &body, parity) {
            Ok(p) => p,
            Err(PacketizeError::FrameTooLarge) => {
                // Restart at half rate, keyframe; don't fail.
                state.force_idr = Some(IdrReason::TooLarge);
                state.gate.clear_in_flight();
                return Ok(Output { halve_bitrate: true, ..Output::default() });
            }
            Err(e) => return Err(e),
        };
        let mut frame_bytes: u64 = 0;
        for (i, d) in packets.datagrams.iter().enumerate() {
            let seq = packets.first_transport_seq.wrapping_add(i as u16);
            self.cc.on_sent_bytes(seq, now_us, d.len());
            self.loss_meter.on_sent(seq);
            frame_bytes = frame_bytes.saturating_add(d.len() as u64);
        }
        self.recent_sends.push_back((now_us, frame_bytes));
        self.recent_bytes = self.recent_bytes.saturating_add(frame_bytes);
        while self.recent_sends.len() > IDLE_COPY_FRAMES {
            if let Some((_, bytes)) = self.recent_sends.pop_front() {
                self.recent_bytes = self.recent_bytes.saturating_sub(bytes);
            }
        }
        if enc.idr && !tile {
            state.last_keyframe_bytes = usize::try_from(frame_bytes).unwrap_or(usize::MAX);
        }
        state.history.push_frame(
            req.frame,
            packets.first_transport_seq,
            &packets.datagrams,
            now_us,
        );
        state.last_seq = packets
            .datagrams
            .len()
            .checked_sub(1)
            .map(|last| packets.first_transport_seq.wrapping_add(last as u16));
        state.unacked_since_us = Some(now_us);
        // Only a keyframe (or independent frame) answers a pending keyframe. One asked
        // while an older P-frame was encoding stays pending: clearing it lost the recovery.
        if req.force_idr || enc.idr || tile {
            state.force_idr = None;
        }
        // The same holds for an LTR refresh; a keyframe answers one too.
        if req.force_ltr_refresh || enc.idr || tile {
            state.force_ltr_refresh = false;
        }
        if enc.idr || tile {
            state.refresh_sent = None;
        } else if req.force_ltr_refresh {
            state.refresh_sent = Some((req.frame, now_us));
        }
        state.last_frame = req.frame;
        // Ultra: refine damaged frames after one still interval, once.
        state.refine_due_us = (self.profile.is_ultra() && !req.refine && !tile)
            .then(|| now_us.saturating_add(refine_after_us(self.cfg.max_fps)));
        state.probe_from_us = Some(now_us);
        state.probes = 0;
        self.frames += 1;
        self.keyframes += u64::from(enc.idr && !tile);
        Ok(Output { datagrams: packets.datagrams, ..Output::default() })
    }

    /// A viewer datagram; `may_inject` is its input gate.
    pub fn on_datagram(&mut self, datagram: &[u8], may_inject: bool, now_us: u64) -> Output {
        let mut out = Output::default();
        let Ok((header, payload)) = DatagramHeader::decode(datagram) else { return out };
        match header.kind {
            DatagramKind::Input => {
                let Ok(packet) = InputPacket::decode(payload) else { return out };
                if may_inject {
                    out.inject = self.applier.accept(&packet, now_us);
                    out.release_all = self.applier.take_skipped_gap();
                    self.note_input(&out, now_us);
                } else {
                    // Ack so the viewer stops; a late repeat never applies.
                    self.applier.refuse(&packet);
                }
                out.datagrams.push(self.input_ack());
            }
            DatagramKind::Feedback => {
                let Ok(fb) = Feedback::decode(payload) else { return out };
                self.on_feedback(header.stream, &fb, now_us, &mut out);
            }
            DatagramKind::UpMedia => {
                let rtt = self.rtt_us();
                if let Some(u) = self.upstreams.get_mut(&header.stream) {
                    let stream = header.stream;
                    // The viewer's repairs cross the same path: size the wait from it too.
                    u.reassembler.set_path_rtt_us(rtt);
                    out.upstream =
                        u.push(&header, payload, now_us).into_iter().map(|f| (stream, f)).collect();
                }
            }
            DatagramKind::ClockPing => {
                let Ok(ping) = ClockPing::decode(payload) else { return out };
                if ping.estimate.is_some() {
                    self.clock = ping.estimate;
                }
                out.datagrams.push(self.clock_pong(&ping, now_us));
            }
            _ => {}
        }
        out
    }

    /// Arrivals/loss: shared controller; NACKs/acks: this stream.
    fn on_feedback(&mut self, stream: u16, fb: &Feedback, now_us: u64, out: &mut Output) {
        let settled =
            self.loss_meter.on_arrivals(fb.arrivals.iter().map(|a| a.transport_seq), now_us);
        if let Some(lost) = settled {
            self.loss = 0.8 * self.loss + 0.2 * lost;
        }
        let congestion_loss = self.loss_meter.take_congestion_loss(now_us).unwrap_or(0.0);
        self.cc.on_feedback(&fb.arrivals, congestion_loss, now_us);
        if let Some(end) = self.cc.take_outage_end() {
            for state in self.streams.values_mut() {
                state.gate.clear_in_flight();
            }
            out.outage_ended = Some(end);
        }
        if let Some(estimate) = self.probe_planner.on_feedback(now_us, &fb.arrivals)
            && self.probe_generation.is_some_and(|generation| {
                self.cc.on_probe_capacity(generation, estimate.capacity_bps)
            })
        {
            self.last_probe_start_us = Some(now_us);
        }
        self.last_feedback_us = now_us;
        // Read before the stream borrow; the copy's receipt wait needs only a bound.
        let repair_rtt_us = self.rtt_us();
        let ltr_enabled = self.cfg.ltr_enabled;
        let rtt_us = self.ack_rtt_us().unwrap_or(0);
        let Some(state) = self.streams.get_mut(&stream) else { return };
        state.last_acked_frame = state.last_acked_frame.max(fb.acked_frame);
        // The viewer decoded the refresh (or a frame after it): it is answered.
        if state.refresh_sent.is_some_and(|(frame, _)| fb.acked_frame >= frame) {
            state.refresh_sent = None;
        }
        // The viewer sends its newest 16 acked tokens each time, cleared on reset:
        // replace, don't merge.
        state.acknowledged_ltr_tokens.clone_from(&fb.acked_ltr_tokens);
        if fb.acked_frame > 0
            && let Some((sent_at_us, departed_at_us)) =
                state.history.take_ack_timing(fb.acked_frame)
        {
            let sample = now_us.saturating_sub(sent_at_us);
            // Probe RTT counts from last departure; probed frames have no entry.
            let probed = state.probes > 0 && fb.acked_frame == state.last_frame;
            let probe_sample = match departed_at_us {
                Some(departed) => Some(now_us.saturating_sub(departed)),
                None if !probed => Some(sample),
                None => None,
            };
            if let Some(s) = probe_sample {
                match self.ack_srtt_us {
                    None => {
                        self.ack_srtt_us = Some(s);
                        self.ack_rttvar_us = s / 2;
                    }
                    Some(srtt) => {
                        self.ack_rttvar_us = (3 * self.ack_rttvar_us + srtt.abs_diff(s)) / 4;
                        self.ack_srtt_us = Some((7 * srtt + s) / 8);
                    }
                }
            }
            while let Some(&(at, _)) = self.ack_rtts.front() {
                if now_us.saturating_sub(at) > ACK_RTT_WINDOW_US {
                    self.ack_rtts.pop_front();
                } else {
                    break;
                }
            }
            self.ack_rtts.push_back((now_us, sample));
            while self.ack_rtts.len() > ACK_RTT_SAMPLES {
                self.ack_rtts.pop_front();
            }
        }
        // Away (D12): repair only the newest frame, the one the viewer waits on;
        // older resends would sit behind it in the hold's burst.
        let away = self.cc.frozen();
        let mut budget = MAX_RESENDS_PER_FEEDBACK;
        for nack in &fb.nacks {
            if away && nack.frame != state.last_frame {
                continue;
            }
            let Some(record) = state.history.get(nack.frame) else { continue };
            for &i in &nack.indexes {
                if budget == 0 {
                    break;
                }
                if let Some(d) = record.datagrams.get(usize::from(i)) {
                    let seq = record.first_transport_seq.wrapping_add(i);
                    self.cc.on_retransmitted(seq);
                    // Count the original as loss unless its receipt shows up.
                    self.loss_meter.on_resent(seq, now_us, repair_rtt_us);
                    out.datagrams.push(d.clone());
                    budget -= 1;
                }
            }
        }
        let idr_allowed = state
            .last_forced_idr_us
            .is_none_or(|t| now_us.saturating_sub(t) >= MIN_FORCED_IDR_INTERVAL_US);
        // Away (D12): a keyframe would join the hold; the viewer keeps asking.
        if fb.need_recovery && idr_allowed && !self.cc.frozen() {
            // Set the keyframe before the single poll: two polls (ack, damage) numbered a
            // frame then answered Wait; it never encoded.
            //
            // LTR with an acked reference: refresh P-frame (RFI), avoiding an IDR storm.
            // A refresh encoding or under an RTT old is in flight; a later ask: keyframe.
            // A reset viewer (frame 0, no tokens) can't refresh.
            let usable = fb.acked_frame > 0 && !state.acknowledged_ltr_tokens.is_empty();
            let answering = usable
                && (state.force_ltr_refresh
                    || state
                        .refresh_sent
                        .is_some_and(|(_, sent)| now_us.saturating_sub(sent) < rtt_us));
            if !answering {
                let refresh = fb.acked_frame > 0 && state.can_refresh(ltr_enabled);
                state.last_forced_idr_us = Some(now_us);
                state.restart(refresh, IdrReason::Recovery);
                state.gate.clear_in_flight();
                let full = state.full();
                state.gate.requeue(full);
            }
        }
        let action = state.gate.ack(fb.acked_frame, now_us);
        out.encode = self.request(stream, action);
    }

    /// Tail loss: resend an unacked newest frame after [`TAIL_PROBE_US`],
    /// up to [`TAIL_PROBES`] times, then a keyframe. `rtt_tail_probe`: RTT-spaced
    /// backoff, same keyframe time. An ack ends it.
    fn probe_tails(&mut self, now_us: u64, out: &mut Output) {
        let rtt_probe = self.cfg.rtt_tail_probe;
        let ltr_enabled = self.cfg.ltr_enabled;
        let frozen = self.cc.frozen();
        let ack_srtt_us = self.ack_srtt_us;
        let ack_rttvar_us = self.ack_rttvar_us;
        let total_bps = self.cc.target_bps();
        let stream_count = self.streams.len();
        let main_stream = self.cfg.stream;
        let profile = self.cc.profile();
        for (&stream, state) in self.streams.iter_mut() {
            if state.gate.in_flight() == 0 {
                state.probe_from_us = None;
                state.unacked_since_us = None;
                continue;
            }
            let Some(due) = tail_probe_due_us_for(rtt_probe, ack_srtt_us, ack_rttvar_us, state)
            else {
                continue;
            };
            if now_us < due {
                continue;
            }
            if frozen {
                // Away (D12): no probes; the wait restarts once back.
                state.probe_from_us = Some(now_us);
                if rtt_probe {
                    state.unacked_since_us = Some(now_us);
                }
                continue;
            }
            let probe = if rtt_probe {
                state
                    .unacked_since_us
                    .is_none_or(|since| now_us.saturating_sub(since) < Self::probe_give_up_us())
            } else {
                state.probes < TAIL_PROBES
            };
            if probe {
                state.probes = state.probes.saturating_add(1);
                state.probe_from_us = Some(now_us);
                // The ack of a probed frame may answer either copy: no RTT sample.
                state.history.clear_departed(state.last_frame);
                if let Some(record) = state.history.get(state.last_frame) {
                    for (idx, d) in
                        record.datagrams.iter().take(MAX_RESENDS_PER_FEEDBACK).enumerate()
                    {
                        let seq = record.first_transport_seq.wrapping_add(idx as u16);
                        self.cc.on_retransmitted(seq);
                        out.datagrams.push(d.clone());
                    }
                }
                continue;
            }
            // One encode per tick: a second stream's keyframe waits for the next.
            if out.encode.is_some() {
                continue;
            }
            state.probe_from_us = None;
            state.unacked_since_us = None;
            state.last_forced_idr_us = Some(now_us);
            // Refresh from an acked LTR, no keyframe; a lost refresh falls back.
            let refresh = state.can_refresh(ltr_enabled);
            state.restart(refresh, IdrReason::TailProbe);
            state.gate.clear_in_flight();
            let full = state.full();
            let action = state.gate.damage(full, now_us);
            let target_kbps = compute_target_kbps(total_bps, stream_count, main_stream, stream);
            out.encode = build_request(stream, state, action, target_kbps, profile);
        }
    }

    /// Advances time for input: a missing event is skipped after its timeout.
    pub fn tick(&mut self, may_inject: bool, now_us: u64) -> Output {
        let mut out = Output::default();
        for (&stream, u) in self.upstreams.iter_mut() {
            let released = u.reassembler.tick(now_us);
            u.released_since_feedback |= !released.is_empty();
            out.upstream.extend(released.into_iter().map(|f| (stream, f)));
        }
        self.emit_probe(now_us, &mut out);
        if self.profile.is_ultra() && self.probe_planner.active().is_none() && self.idle(now_us) {
            let due = self
                .last_probe_start_us
                .is_none_or(|started| now_us.saturating_sub(started) >= IDLE_PROBE_INTERVAL_US);
            if due {
                self.start_probe(ProbeReason::Idle, now_us);
                self.emit_probe(now_us, &mut out);
            }
        }
        self.probe_tails(now_us, &mut out);
        let events = self.applier.tick(now_us);
        if may_inject {
            out.inject = events;
            out.release_all = self.applier.take_skipped_gap();
            self.note_input(&out, now_us);
        }
        out
    }

    fn idle(&self, _now_us: u64) -> bool {
        self.streams.values().all(|state| state.gate.in_flight() == 0)
    }

    fn start_probe(&mut self, reason: ProbeReason, now_us: u64) {
        if !self.profile.is_ultra() || self.probe_planner.active().is_some() {
            return;
        }
        if self.probe_planner.start(reason, now_us).is_some() {
            self.probe_generation = Some(self.cc.probe_generation());
            self.last_probe_start_us = Some(now_us);
        }
    }

    /// Next train datagram's send time; `None` once sent or none.
    fn probe_due_us(&self) -> Option<u64> {
        self.probe_planner
            .active()
            .filter(|train| train.emitted_packets < train.packet_count)
            .and_then(|_| self.probe_planner.next_deadline_us())
    }

    /// Emits the whole due train back to back (≤ `MAX_PROBE_BYTES`); ms wakeups
    /// would measure wakeup rate. Capacity: arrival dispersion vs `datagram_sent`
    /// departures.
    fn emit_probe(&mut self, now_us: u64, out: &mut Output) {
        let Some(first) = self.probe_due_us() else { return };
        if now_us < first {
            return;
        }
        while let Some(due) = self.probe_due_us() {
            let seq = self.packetizer.reserve_transport_seq(1);
            let Some(probe) = self.probe_planner.next_packet(due.max(now_us), seq) else { return };
            self.cc.on_sent_bytes(probe.transport_seq, now_us, probe.bytes.len());
            out.datagrams.push(probe.bytes);
        }
    }

    /// With `input_frame_now`, input opens all gates.
    fn note_input(&mut self, out: &Output, now_us: u64) {
        if self.cfg.input_frame_now && !out.inject.is_empty() {
            for state in self.streams.values_mut() {
                state.gate.input(now_us);
            }
        }
    }

    /// Control ended: source releases all held input.
    pub fn reset_input(&mut self) {
        self.applier.reset();
    }

    /// Viewer clock offset (host = viewer + offset; rd C8).
    pub fn clock(&self) -> Option<ClockEstimate> {
        self.clock
    }

    /// How long the viewer has sent no feedback.
    pub fn silent_for_us(&self, now_us: u64) -> u64 {
        now_us.saturating_sub(self.last_feedback_us)
    }

    /// D12 feedback path Away: keep bitrate; the media queue goes newest-wins.
    pub fn outage_frozen(&self) -> bool {
        self.cc.frozen()
    }

    pub fn stats(&self) -> EngineStats {
        EngineStats {
            frames: self.frames,
            keyframes: self.keyframes,
            loss: self.loss,
            target_bps: self.cc.target_bps(),
        }
    }

    /// Whether frames sent over [`IDLE_COPY_WINDOW_US`] stay under
    /// [`IDLE_COPY_PERCENT`] of target, so a small frame may get a copy. Prunes old ones.
    fn idle_link(&mut self, now_us: u64) -> bool {
        while let Some(&(at, bytes)) = self.recent_sends.front() {
            if now_us.saturating_sub(at) < IDLE_COPY_WINDOW_US {
                break;
            }
            self.recent_sends.pop_front();
            self.recent_bytes = self.recent_bytes.saturating_sub(bytes);
        }
        // A full history may have dropped frames still inside the window: not idle.
        if self.recent_sends.len() >= IDLE_COPY_FRAMES {
            return false;
        }
        let window_bits = self.recent_bytes.saturating_mul(8).saturating_mul(100);
        // The window is one second, so the target's bits per second are its bits.
        window_bits < self.cc.target_bps().saturating_mul(IDLE_COPY_PERCENT)
    }

    pub fn ack_rtt_us(&self) -> Option<u64> {
        self.ack_rtts.iter().map(|(_, rtt)| *rtt).min()
    }

    /// [`ACK_RTT_WINDOW_PERCENTILE`] (nearest rank) of recent ack RTTs.
    pub fn ack_rtt_high_us(&self) -> Option<u64> {
        let len = self.ack_rtts.len().min(ACK_RTT_SAMPLES);
        if len == 0 {
            return None;
        }
        let mut buf = [0_u64; ACK_RTT_SAMPLES];
        for (dst, &(_, rtt)) in buf.iter_mut().zip(self.ack_rtts.iter()) {
            *dst = rtt;
        }
        let rank = (len * ACK_RTT_WINDOW_PERCENTILE).div_ceil(100);
        let idx = rank.clamp(1, len).saturating_sub(1);
        let slice = buf.get_mut(..len)?;
        slice.sort_unstable();
        slice.get(idx).copied()
    }

    /// Upstream NACK RTT: max(path RTT, `ack_srtt_us` + 4 var). [`TAIL_PROBE_US`]
    /// and [`MIN_FORCED_IDR_INTERVAL_US`] stay fixed: RTT-sized, they fired in
    /// 50-100 ms Wi-Fi holds and burst after (+50 ms slow presses).
    pub fn rtt_us(&self) -> Option<u64> {
        let acks = self.ack_srtt_us.map(|s| s.saturating_add(self.ack_rttvar_us.saturating_mul(4)));
        match (self.path_rtt_us, acks) {
            (Some(a), Some(b)) => Some(a.max(b)),
            (a, b) => a.or(b),
        }
    }

    /// Answers a clock ping at once (receive and send time are the same call).
    fn clock_pong(&mut self, ping: &ClockPing, now_us: u64) -> Vec<u8> {
        let pong = ClockPong {
            seq: ping.seq,
            t_viewer_us: ping.t_viewer_us,
            t_host_rx_us: now_us,
            t_host_tx_us: now_us,
        };
        let header = DatagramHeader {
            flags: 0,
            kind: DatagramKind::ClockPong,
            stream: 0,
            frame: 0,
            index: 0,
            count: 0,
            fec_count: 0,
            transport_seq: 0,
        };
        let mut d = Vec::with_capacity(HEADER_LEN + 28);
        header.encode_into(&mut d);
        d.extend_from_slice(&pong.encode());
        d
    }

    fn input_ack(&mut self) -> Vec<u8> {
        let header = DatagramHeader {
            flags: 0,
            kind: DatagramKind::InputAck,
            stream: 0,
            frame: 0,
            index: 0,
            count: 0,
            fec_count: 0,
            transport_seq: self.packetizer.reserve_transport_seq(1),
        };
        let mut d = Vec::with_capacity(HEADER_LEN + 4);
        header.encode_into(&mut d);
        d.extend_from_slice(&self.applier.applied().to_le_bytes());
        d
    }
}

pub use fps::frames_in_flight_for;
