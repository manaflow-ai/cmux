//! Media engine shared by `cmux.rd/1` sources (rd C7 step 2; plans/cmux-next/remote-desktop-c7.md):
//! cmux-rd-host and cmux-remote-browser feed damage, frames, datagrams; it returns encode
//! requests, datagrams, input. Owns frame gate, congestion control, FEC packetizer, NACKs, loss,
//! keyframes, exactly-once input. No I/O, threads, capture or codec; times in monotonic µs.

mod outage;

use std::collections::{BTreeMap, VecDeque};

use cmux_rd_core::cc::{CcConfig, CongestionController, OutageEnd, PathKind, UltraConfig};
use cmux_rd_core::flow::{FlowAction, FrameGate, Rect};
use cmux_rd_core::input::InputApplier;
use cmux_rd_core::packetize::{PacketizeError, Packetizer, parity_for};
use cmux_rd_core::probe::{ProbeConfig, ProbePlanner, ProbeReason};
pub use cmux_rd_core::profile::EncodeProfile;
use cmux_rd_core::profile::refine_after_us;
use cmux_rd_core::reassembly::{CompleteFrame, Reassembler};
use cmux_rd_core::resolution::{LadderConfig, Picture, ResolutionLadder};
use cmux_rd_proto::{
    Arrival, ClockEstimate, ClockPing, ClockPong, DatagramHeader, DatagramKind, Feedback,
    FrameBody, HEADER_LEN, InputEvent, InputPacket, MAX_ARRIVALS, MAX_DATAGRAM_VPC, REF_NONE,
    flags,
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
const AUTO_ULTRA_THRESHOLD_BPS: u64 = 100_000_000;
/// A quarter of the viewer's reassembly queue; the rest absorbs loss and reordering. At
/// <=512 KiB frames that is <=8 MiB; MAX_PENDING_BYTES caps bigger keyframes.
const MAX_FRAMES_IN_FLIGHT: u32 = (cmux_rd_core::reassembly::MAX_PENDING_FRAMES / 4) as u32;

/// Limits of one media session.
#[derive(Debug, Clone, Copy)]
pub struct EngineConfig {
    /// The streamed size; the first frame and recovery frames cover all of it.
    pub width: u32,
    pub height: u32,
    pub max_fps: u32,
    pub start_bps: u64,
    pub max_bps: u64,
    /// Target floor; equal to `max_bps` pins the target.
    pub min_bps: u64,
    /// The link's datagram size for this session (1152 or 1332).
    pub max_datagram: usize,
    /// The path class until the link reports path events.
    pub path: PathKind,
    /// How long a missing input event may block later ones.
    pub input_gap_timeout_us: u64,
    /// The main display stream (0 by convention); more with `add_stream`.
    pub stream: u16,
    /// Unacked frames per stream (>=1): one is lowest latency; long RTTs need more
    /// (`frames_in_flight_for`).
    pub frames_in_flight: u32,
    /// After input, skip the fps cap for `cmux_rd_core::flow::INPUT_FRAME_WINDOW_US` so its
    /// effect ships at once.
    pub input_frame_now: bool,
    /// Negotiated VideoToolbox LTR recovery.
    pub ltr_enabled: bool,
    /// Tail probes wait `max(2 x ack SRTT + 4 x RTTVAR, TAIL_PROBE_MIN_US)` after the last
    /// datagram, doubling, capped at [`TAIL_PROBE_US`] (design D6); the final keyframe stays at
    /// `(TAIL_PROBES + 1) x TAIL_PROBE_US`. Off: early probes add resends.
    pub rtt_tail_probe: bool,
    /// Main-stream resolution ladder (design D5): under the bits-per-pixel floor, shrink not blur.
    /// `None`: full stream.
    pub resolution_ladder: Option<LadderConfig>,
}

impl Default for EngineConfig {
    fn default() -> Self {
        let cc = CcConfig::default();
        Self {
            width: 1920,
            height: 1080,
            max_fps: 60,
            start_bps: cc.start_bps,
            max_bps: cc.max_bps,
            min_bps: cc.min_bps,
            max_datagram: MAX_DATAGRAM_VPC,
            path: PathKind::ViaCloudRegion,
            input_gap_timeout_us: 200_000,
            stream: 0,
            frames_in_flight: 1,
            input_frame_now: false,
            ltr_enabled: false,
            rtt_tail_probe: false,
            resolution_ladder: None,
        }
    }
}

/// Capture and encode this frame now.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EncodeRequest {
    /// The display stream (0 the main surface; popups and tiles have their own).
    pub stream: u16,
    pub frame: u32,
    /// The region that changed (the source may encode more).
    pub damage: Rect,
    /// Encode an IDR (first frame, recovery, or after a dropped frame).
    pub force_idr: bool,
    /// Ask the encoder for a refresh P-frame from an acknowledged LTR.
    pub force_ltr_refresh: bool,
    /// Tokens the viewer has confirmed as fully received.
    pub acknowledged_ltr_tokens: Vec<u64>,
    /// Why `force_idr` is set, for the source's timing log.
    pub idr_reason: Option<IdrReason>,
    /// The congestion controller's target for this frame.
    pub target_kbps: u32,
    /// Ladder picture: scaled size and QP ceiling; `None`: full stream.
    pub picture: Option<Picture>,
    /// From `MediaEngine::set_profile`.
    pub profile: EncodeProfile,
    /// Ultra: still screen; re-encode it at low QP, no new damage.
    pub refine: bool,
}

/// Why the engine asks for a keyframe.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IdrReason {
    /// A stream's first frame.
    Start,
    /// The viewer's feedback asked for recovery (a lost or unreferenced frame).
    Recovery,
    /// The newest frame stayed unacknowledged through every tail probe.
    TailProbe,
    /// The last frame was too large to packetize and was dropped.
    TooLarge,
    /// Pacer frames dropped by outage (D12).
    Outage,
    /// The resolution ladder changed the encoded size.
    Resize,
}

impl IdrReason {
    pub fn as_str(self) -> &'static str {
        match self {
            IdrReason::Start => "start",
            IdrReason::Recovery => "recovery",
            IdrReason::TailProbe => "tail_probe",
            IdrReason::TooLarge => "too_large",
            IdrReason::Outage => "outage",
            IdrReason::Resize => "resize",
        }
    }
}

/// One encoded frame from the source.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Encoded {
    /// The access unit (Annex-B).
    pub access_unit: Vec<u8>,
    /// The encoder produced an IDR.
    pub idr: bool,
    /// Source monotonic time of the pixels.
    pub t_capture_us: u64,
    /// VideoToolbox's token for this frame when it became an LTR reference.
    pub ltr_token: Option<u64>,
}

/// What the source does after one engine call.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Output {
    /// Datagrams to send now, in order (frame shards, resends, input acks).
    pub datagrams: Vec<Vec<u8>>,
    /// Input to inject, in order, already applied exactly once.
    pub inject: Vec<InputEvent>,
    /// Release every key and button the viewer holds (input skipped a gap).
    pub release_all: bool,
    /// Encode this frame next.
    pub encode: Option<EncodeRequest>,
    /// The last frame was too large to send: halve the encoder's bitrate.
    pub halve_bitrate: bool,
    /// Outage over (D12): rate held, gates reset; the host may drop stale pacer datagrams.
    pub outage_ended: Option<OutageEnd>,
    /// Viewer upstream frames (rd change C4).
    pub upstream: Vec<(u16, CompleteFrame)>,
}

/// Why a stream cannot be added.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StreamError {
    /// The stream id is in use.
    Exists(u16),
    /// The session already has the most streams a viewer accepts.
    TooMany,
    /// A tile stream names a surface stream that does not exist.
    NoSurface(u16),
}

impl StreamError {
    /// The `stream_refused` reason for this error.
    pub fn reason(self) -> &'static str {
        match self {
            Self::Exists(_) => "in_use",
            Self::TooMany => "too_many",
            Self::NoSurface(_) => "no_surface",
        }
    }
}

/// Counters for the stats control message.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct EngineStats {
    pub frames: u64,
    pub keyframes: u64,
    /// Smoothed loss fraction, 0 to 1.
    pub loss: f64,
    pub target_bps: u64,
}

/// Upstream feedback interval while upstream media flows.
const UPSTREAM_FEEDBACK_US: u64 = 50_000;
/// How long an upstream frame may wait for missing shards.
const UPSTREAM_DEADLINE_US: u64 = 200_000;
/// How long before an upstream frame's gaps are NACKed.
const UPSTREAM_NACK_AFTER_US: u64 = 5_000;

/// One upstream media stream (rd change C4): the host's receiver.
#[derive(Debug)]
struct Upstream {
    reassembler: Reassembler,
    arrivals: VecDeque<Arrival>,
    released_since_feedback: bool,
    last_feedback_us: Option<u64>,
}

impl Upstream {
    fn new() -> Self {
        Self {
            reassembler: Reassembler::with_nack_after(UPSTREAM_DEADLINE_US, UPSTREAM_NACK_AFTER_US),
            arrivals: VecDeque::new(),
            released_since_feedback: false,
            last_feedback_us: None,
        }
    }

    fn push(&mut self, header: &DatagramHeader, payload: &[u8], now_us: u64) -> Vec<CompleteFrame> {
        if self.arrivals.len() >= 8 * MAX_ARRIVALS {
            self.arrivals.pop_front();
        }
        self.arrivals
            .push_back(Arrival { transport_seq: header.transport_seq, arrival_us: now_us as u32 });
        let released = self.reassembler.push(header, payload, now_us);
        self.released_since_feedback |= !released.is_empty();
        released
    }

    fn due(&self, now_us: u64) -> bool {
        let interval_passed = self
            .last_feedback_us
            .is_none_or(|last| now_us.saturating_sub(last) >= UPSTREAM_FEEDBACK_US);
        self.released_since_feedback
            || self
                .reassembler
                .next_nack_us(UPSTREAM_NACK_AFTER_US, UPSTREAM_FEEDBACK_US)
                .is_some_and(|deadline| now_us >= deadline)
            || (interval_passed && (!self.arrivals.is_empty() || self.reassembler.need_recovery()))
    }

    fn feedback(&mut self, stream: u16, now_us: u64) -> Option<Vec<u8>> {
        if !self.due(now_us) {
            return None;
        }
        self.released_since_feedback = false;
        self.last_feedback_us = Some(now_us);
        let take = self.arrivals.len().min(MAX_ARRIVALS);
        let nacks =
            self.reassembler.take_nacks(now_us, UPSTREAM_NACK_AFTER_US, UPSTREAM_FEEDBACK_US);
        let fb = Feedback {
            acked_frame: self.reassembler.last_released(),
            decode_us: 0,
            need_recovery: self.reassembler.need_recovery(),
            acked_ltr_tokens: Vec::new(),
            arrivals: self.arrivals.drain(..take).collect(),
            nacks,
        };
        let mut d = Vec::with_capacity(HEADER_LEN + 256);
        DatagramHeader {
            flags: 0,
            kind: DatagramKind::Feedback,
            stream,
            frame: 0,
            index: 0,
            count: 0,
            fec_count: 0,
            transport_seq: 0,
        }
        .encode_into(&mut d);
        d.extend_from_slice(&fb.encode());
        Some(d)
    }

    fn next_deadline_us(&self) -> Option<u64> {
        if self.released_since_feedback {
            return Some(0);
        }
        let feedback = (!self.arrivals.is_empty() || self.reassembler.need_recovery())
            .then(|| self.last_feedback_us.map_or(0, |l| l.saturating_add(UPSTREAM_FEEDBACK_US)));
        [
            feedback,
            self.reassembler.next_expiry_us(),
            self.reassembler.next_nack_us(UPSTREAM_NACK_AFTER_US, UPSTREAM_FEEDBACK_US),
        ]
        .into_iter()
        .flatten()
        .min()
    }
}

/// One display stream: its own frame gate, NACK history and keyframe state.
#[derive(Debug)]
struct StreamState {
    width: u32,
    height: u32,
    gate: FrameGate,
    history: BTreeMap<u32, Vec<Vec<u8>>>,
    last_frame: u32,
    /// The next frame is a keyframe, and why.
    force_idr: Option<IdrReason>,
    /// Next: P-frame from a viewer-acked LTR.
    force_ltr_refresh: bool,
    /// Unacked LTR refresh (frame, time); a recovery ask after it means keyframe.
    refresh_sent: Option<(u32, u64)>,
    last_acked_frame: u32,
    acknowledged_ltr_tokens: Vec<u64>,
    last_forced_idr_us: Option<u64>,
    /// The first damage covers the whole stream.
    started: bool,
    /// A tile stream's surface stream (rd change C3).
    tile_of: Option<u16>,
    /// Unacked newest frame's send or probe.
    probe_from_us: Option<u64>,
    /// Tail-loss probes sent for the newest frame.
    probes: u32,
    /// Newest unacked frame's encode time: the probe keyframe's base.
    unacked_since_us: Option<u64>,
    /// The newest frame's last datagram: its departure starts the probe wait.
    last_seq: Option<u16>,
    /// Last-datagram departures for RTT; probed frames dropped (ambiguous).
    departed_at_us: BTreeMap<u32, u64>,
    /// Send times, for ack RTT on carriers without a path probe (dev socket/proxy).
    sent_at_us: BTreeMap<u32, u64>,
    /// Bytes of the stream's last keyframe: what starting over costs (D12).
    last_keyframe_bytes: usize,
    /// The resolution ladder (main stream only, when the session asks for one).
    ladder: Option<ResolutionLadder>,
    /// Ultra: refinement due time, one interval after the last send.
    refine_due_us: Option<u64>,
    /// The gate's pending damage is a refinement (no new damage joined it).
    refine_pending: bool,
}

impl StreamState {
    fn new(width: u32, height: u32, max_fps: u32, frames_in_flight: u32) -> Self {
        Self {
            width,
            height,
            gate: FrameGate::new(frames_in_flight.max(1), max_fps.max(1)),
            history: BTreeMap::new(),
            last_frame: 0,
            force_idr: Some(IdrReason::Start),
            force_ltr_refresh: false,
            refresh_sent: None,
            last_acked_frame: 0,
            acknowledged_ltr_tokens: Vec::new(),
            last_forced_idr_us: None,
            started: false,
            tile_of: None,
            probe_from_us: None,
            probes: 0,
            unacked_since_us: None,
            last_seq: None,
            departed_at_us: BTreeMap::new(),
            sent_at_us: BTreeMap::new(),
            last_keyframe_bytes: 0,
            refine_due_us: None,
            refine_pending: false,
            ladder: None,
        }
    }

    /// Sets the fps cap; a size change forces a keyframe (new encoder session).
    fn apply_picture(&mut self, before: Picture, after: Picture) {
        self.gate.set_max_fps(after.fps);
        if (after.width, after.height) != (before.width, before.height) {
            self.force_idr.get_or_insert(IdrReason::Resize);
        }
    }

    /// LTR refresh instead of keyframe: LTR on, a viewer-acked ref, self-predicting stream,
    /// no refresh pending.
    fn can_refresh(&self, ltr_enabled: bool) -> bool {
        ltr_enabled
            && self.tile_of.is_none()
            && self.force_idr.is_none()
            && self.last_acked_frame > 0
            && !self.acknowledged_ltr_tokens.is_empty()
            && self.refresh_sent.is_none()
    }

    /// LTR refresh if `refresh`, else keyframe.
    fn restart(&mut self, refresh: bool, reason: IdrReason) {
        if refresh {
            self.force_ltr_refresh = true;
        } else {
            self.force_idr.get_or_insert(reason);
            self.force_ltr_refresh = false;
            self.refresh_sent = None;
        }
    }

    fn full(&self) -> Rect {
        Rect { x: 0, y: 0, width: self.width, height: self.height }
    }
}

#[derive(Debug)]
struct AutoUltra {
    max_wire_bps: u64,
    direct: bool,
}

/// One viewer of one source: streams share controller, sequences and input.
#[derive(Debug)]
pub struct MediaEngine {
    cfg: EngineConfig,
    streams: BTreeMap<u16, StreamState>,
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
    upstreams: BTreeMap<u16, Upstream>,
    /// The encoder profile every request carries.
    profile: EncodeProfile,
    /// Capacity probes share media sequences and departures.
    probe_planner: ProbePlanner,
    auto_ultra: Option<AutoUltra>,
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
        let mut streams = BTreeMap::new();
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
            upstreams: BTreeMap::new(),
            profile: EncodeProfile::Standard,
            probe_planner: ProbePlanner::new(ProbeConfig::for_datagram(
                cfg.stream,
                cfg.max_datagram,
            )),
            auto_ultra: None,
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
            max_wire_bps: self.auto_ultra.as_ref().map_or_else(
                || {
                    u64::from(cmux_rd_core::profile::max_kbps(
                        profile,
                        Some(self.cfg.max_bps.saturating_div(1000) as u32),
                        cmux_rd_core::profile::ULTRA_MAX_KBPS,
                    )) * 1000
                },
                |auto| auto.max_wire_bps,
            ),
            ..UltraConfig::default()
        });
        self.cc.set_profile(profile);
        self.profile = profile;
        for state in self.streams.values_mut() {
            if self.auto_ultra.is_some() {
                let fps = state.ladder.as_ref().map_or(self.cfg.max_fps, |l| l.picture().fps);
                state.gate.set_max_fps(profile.stream_fps(fps));
            }
            if !profile.is_ultra() {
                state.refine_due_us = None;
                state.refine_pending = false;
            }
        }
    }

    pub fn profile(&self) -> EncodeProfile {
        self.profile
    }

    /// Allows a session without a profile preference to measure its direct path.
    pub fn enable_auto_ultra(&mut self, max_wire_bps: u64) {
        self.auto_ultra = Some(AutoUltra { max_wire_bps, direct: false });
    }

    /// Every route replacement invalidates the current train and any automatic
    /// promotion, even when both routes are direct.
    pub fn auto_ultra_path_changed(&mut self, direct: bool) {
        let Some(auto) = self.auto_ultra.as_mut() else { return };
        auto.direct = direct;
        self.probe_planner.cancel();
        self.probe_generation = None;
        self.last_probe_start_us = None;
        if self.profile.is_ultra() {
            self.set_profile(EncodeProfile::Standard);
        } else {
            self.cc.on_path_changed(self.cc.path());
        }
    }

    fn auto_ultra_direct(&self) -> bool {
        self.auto_ultra.as_ref().is_some_and(|auto| auto.direct)
    }

    fn auto_ultra_ready(&self) -> bool {
        self.auto_ultra_direct() && self.streams[&self.cfg.stream].last_acked_frame > 0
    }

    fn stream_fps(&self) -> u32 {
        self.profile.stream_fps(self.cfg.max_fps)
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
            StreamState::new(width, height, self.stream_fps(), self.cfg.frames_in_flight),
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
        self.set_frames_in_flight(frames_in_flight_for(window_rtt_us, self.stream_fps()).max(2));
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
                    state.departed_at_us.entry(header.frame).or_insert(now_us);
                }
            }
        }
    }

    /// The tail-probe wait before probe number `probes + 1` (`rtt_tail_probe`).
    fn rtt_probe_wait_us(&self, probes: u32) -> u64 {
        let first = self.ack_srtt_us.map_or(TAIL_PROBE_US, |srtt| {
            srtt.saturating_mul(2)
                .saturating_add(self.ack_rttvar_us.saturating_mul(4))
                .clamp(TAIL_PROBE_MIN_US, TAIL_PROBE_US)
        });
        first.saturating_mul(1 << probes.min(16)).min(TAIL_PROBE_US)
    }

    /// Due time of the next tail probe or final keyframe.
    fn tail_probe_due_us(&self, s: &StreamState) -> Option<u64> {
        let from = s.probe_from_us.filter(|_| s.gate.in_flight() > 0)?;
        if !self.cfg.rtt_tail_probe {
            return Some(from.saturating_add(TAIL_PROBE_US));
        }
        let probe = from.saturating_add(self.rtt_probe_wait_us(s.probes));
        Some(match s.unacked_since_us {
            Some(since) => probe.min(since.saturating_add(Self::probe_give_up_us())),
            None => probe,
        })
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
        let total = u32::try_from(self.cc.target_bps() / 1000).unwrap_or(u32::MAX);
        let popups = u32::try_from(self.streams.len().saturating_sub(1)).unwrap_or(u32::MAX);
        if popups == 0 {
            return total;
        }
        let share = u32::try_from(u64::from(total) * POPUP_SHARE_PERCENT / 100).unwrap_or(u32::MAX);
        let each = (share / popups).max(MIN_POPUP_KBPS).min(total / (popups + 1));
        if stream == self.cfg.stream { total.saturating_sub(each * popups) } else { each }
    }

    fn request(&mut self, stream: u16, action: FlowAction) -> Option<EncodeRequest> {
        let target_kbps = self.target_kbps(stream);
        let profile = self.cc.profile();
        let state = self.streams.get_mut(&stream)?;
        match action {
            FlowAction::Encode { damage, frame } => {
                // No refining over new damage or a keyframe.
                let refine = std::mem::take(&mut state.refine_pending)
                    && profile.is_ultra()
                    && state.force_idr.is_none();
                Some(EncodeRequest {
                    stream,
                    frame,
                    damage,
                    force_idr: state.force_idr.is_some(),
                    idr_reason: state.force_idr,
                    force_ltr_refresh: state.force_ltr_refresh,
                    acknowledged_ltr_tokens: state.acknowledged_ltr_tokens.clone(),
                    target_kbps,
                    picture: state.ladder.as_ref().map(ResolutionLadder::picture),
                    profile,
                    refine,
                })
            }
            FlowAction::Wait => None,
        }
    }

    /// Ultra: a due refinement sends the whole surface as damage, gated as any frame.
    fn gate_poll(&mut self, stream: u16, now_us: u64) -> Option<FlowAction> {
        let ultra = self.profile.is_ultra();
        let state = self.streams.get_mut(&stream)?;
        let due = state.refine_due_us.is_some_and(|due| now_us >= due);
        if ultra && due && state.tile_of.is_none() {
            state.refine_due_us = None;
            // Pending damage first; its `encoded` reschedules refinement.
            if state.gate.has_pending() {
                return Some(state.gate.poll(now_us));
            }
            state.refine_pending = true;
            let full = state.full();
            return Some(state.gate.damage(full, now_us));
        }
        Some(state.gate.poll(now_us))
    }

    /// The main stream's first frame: the whole surface, an IDR.
    pub fn start(&mut self, now_us: u64) -> Option<EncodeRequest> {
        self.start_probe(ProbeReason::Startup, now_us);
        let main = self.cfg.stream;
        self.damage(main, Rect { x: 0, y: 0, width: 0, height: 0 }, now_us)
    }

    /// New damage from the source on `stream` (`None` for an unknown stream).
    pub fn damage(&mut self, stream: u16, rect: Rect, now_us: u64) -> Option<EncodeRequest> {
        self.follow_target(stream, now_us);
        let state = self.streams.get_mut(&stream)?;
        let rect = if state.started { rect } else { state.full() };
        state.started = true;
        // New damage cancels refinement.
        state.refine_pending = false;
        state.refine_due_us = None;
        let action = state.gate.damage(rect, now_us);
        self.request(stream, action)
    }

    /// Due fps-capped frame or (ultra) refinement, if any.
    pub fn poll(&mut self, now_us: u64) -> Option<EncodeRequest> {
        let ids: Vec<u16> = self.streams.keys().copied().collect();
        for stream in ids {
            self.follow_target(stream, now_us);
            let action = self.gate_poll(stream, now_us)?;
            if let Some(req) = self.request(stream, action) {
                return Some(req);
            }
        }
        None
    }

    /// Moves `stream`'s resolution ladder to the controller's current target.
    fn follow_target(&mut self, stream: u16, now_us: u64) {
        let bps = u64::from(self.target_kbps(stream)) * 1000;
        let Some(state) = self.streams.get_mut(&stream) else { return };
        let Some(ladder) = state.ladder.as_mut() else { return };
        let before = ladder.picture();
        if let Some(after) = ladder.update(bps, now_us) {
            state.apply_picture(before, after);
        }
    }

    /// The picture `stream` encodes now (`None` without a resolution ladder).
    pub fn picture(&self, stream: u16) -> Option<Picture> {
        self.streams.get(&stream)?.ladder.as_ref().map(ResolutionLadder::picture)
    }

    /// Next `poll`/`tick` time (capped frame, gapped input); `None` when idle.
    pub fn next_deadline_us(&self) -> Option<u64> {
        self.streams
            .values()
            .filter_map(|s| s.gate.next_deadline_us())
            .chain(self.applier.next_deadline_us())
            .chain(self.upstreams.values().filter_map(Upstream::next_deadline_us))
            .chain(self.streams.values().filter_map(|s| self.tail_probe_due_us(s)))
            .chain(
                self.streams
                    .values()
                    .filter(|_| self.profile.is_ultra())
                    .filter_map(|s| s.refine_due_us),
            )
            // Startup probe goes on next tick; a scheduled refinement's deadline wins.
            .chain(self.probe_due_us().filter(|_| {
                self.profile.is_ultra()
                    && self.frames == 0
                    && !self.streams.values().any(|state| state.refine_due_us.is_some())
            }))
            .chain(
                (self.profile.is_ultra() && self.frames == 0)
                    .then(|| {
                        self.last_probe_start_us.map(|t| t.saturating_add(IDLE_PROBE_INTERVAL_US))
                    })
                    .flatten(),
            )
            .chain(
                self.auto_ultra_ready()
                    .then(|| {
                        if let Some(train) = self.probe_planner.active() {
                            Some(train.expires_us)
                        } else if self.idle(0) {
                            self.last_probe_start_us
                                .map(|t| t.saturating_add(IDLE_PROBE_INTERVAL_US))
                        } else {
                            None
                        }
                    })
                    .flatten(),
            )
            .min()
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
        let surface_frame = self
            .streams
            .get(&req.stream)
            .and_then(|s| s.tile_of)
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
            state.last_keyframe_bytes = packets.datagrams.iter().map(Vec::len).sum();
        }
        state.history.insert(req.frame, packets.datagrams.clone());
        state.sent_at_us.insert(req.frame, now_us);
        while state.sent_at_us.len() > HISTORY_FRAMES {
            state.sent_at_us.pop_first();
        }
        while state.departed_at_us.len() > HISTORY_FRAMES {
            state.departed_at_us.pop_first();
        }
        state.last_seq = packets
            .datagrams
            .last()
            .and_then(|d| DatagramHeader::decode(d).ok())
            .map(|(h, _)| h.transport_seq);
        state.unacked_since_us = Some(now_us);
        while state.history.len() > HISTORY_FRAMES {
            state.history.pop_first();
        }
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
        state.refine_due_us = (self.profile.is_ultra() && !req.refine && !tile).then(|| {
            now_us.saturating_add(refine_after_us(self.profile.stream_fps(self.cfg.max_fps)))
        });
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
            && self.accept_probe_capacity(estimate.capacity_bps)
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
            && let Some(sent_at_us) = state.sent_at_us.remove(&fb.acked_frame)
        {
            let sample = now_us.saturating_sub(sent_at_us);
            // Probe RTT counts from last departure; probed frames have no entry.
            let probed = state.probes > 0 && fb.acked_frame == state.last_frame;
            let probe_sample = match state.departed_at_us.get(&fb.acked_frame) {
                Some(&departed) => Some(now_us.saturating_sub(departed)),
                None if !probed => Some(sample),
                None => None,
            };
            // Sample each cumulative ACK once; repeats must not add RTT.
            state.sent_at_us.retain(|frame, _| *frame > fb.acked_frame);
            state.departed_at_us.retain(|frame, _| *frame > fb.acked_frame);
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
            self.ack_rtts.retain(|(at, _)| now_us.saturating_sub(*at) <= ACK_RTT_WINDOW_US);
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
            let Some(datagrams) = state.history.get(&nack.frame) else { continue };
            for &i in &nack.indexes {
                if budget == 0 {
                    break;
                }
                if let Some(d) = datagrams.get(usize::from(i)) {
                    if let Ok((header, _)) = DatagramHeader::decode(d) {
                        self.cc.on_retransmitted(header.transport_seq);
                        // Count the original as loss unless its receipt shows up.
                        self.loss_meter.on_resent(header.transport_seq, now_us, repair_rtt_us);
                    }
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
        let ids: Vec<u16> = self.streams.keys().copied().collect();
        let rtt_probe = self.cfg.rtt_tail_probe;
        for stream in ids {
            let due = self.streams.get(&stream).and_then(|s| self.tail_probe_due_us(s));
            let Some(state) = self.streams.get_mut(&stream) else { continue };
            if state.gate.in_flight() == 0 {
                state.probe_from_us = None;
                state.unacked_since_us = None;
                continue;
            }
            let Some(due) = due else { continue };
            if now_us < due {
                continue;
            }
            if self.cc.frozen() {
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
                state.departed_at_us.remove(&state.last_frame);
                if let Some(datagrams) = state.history.get(&state.last_frame) {
                    for d in datagrams.iter().take(MAX_RESENDS_PER_FEEDBACK) {
                        if let Ok((header, _)) = DatagramHeader::decode(d) {
                            self.cc.on_retransmitted(header.transport_seq);
                        }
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
            let refresh = state.can_refresh(self.cfg.ltr_enabled);
            state.restart(refresh, IdrReason::TailProbe);
            state.gate.clear_in_flight();
            let full = state.full();
            let action = state.gate.damage(full, now_us);
            out.encode = self.request(stream, action);
        }
    }

    /// Advances time for input: a missing event is skipped after its timeout.
    pub fn tick(&mut self, may_inject: bool, now_us: u64) -> Output {
        let mut out = Output::default();
        for (&stream, u) in &mut self.upstreams {
            let released = u.reassembler.tick(now_us);
            u.released_since_feedback |= !released.is_empty();
            out.upstream.extend(released.into_iter().map(|f| (stream, f)));
        }
        self.probe_planner.expire(now_us);
        self.emit_probe(now_us, &mut out);
        let auto_ready = self.auto_ultra_ready();
        let first_on_route = auto_ready && self.last_probe_start_us.is_none();
        if (self.profile.is_ultra() || auto_ready)
            && self.probe_planner.active().is_none()
            && (first_on_route || self.idle(now_us))
        {
            let due = self
                .last_probe_start_us
                .is_none_or(|started| now_us.saturating_sub(started) >= IDLE_PROBE_INTERVAL_US);
            if due {
                let reason = if first_on_route { ProbeReason::Startup } else { ProbeReason::Idle };
                self.start_probe(reason, now_us);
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
        if !self.profile.is_ultra() && !self.auto_ultra_ready() {
            return;
        }
        if self.probe_planner.start(reason, now_us).is_some() {
            self.probe_generation = Some(self.cc.probe_generation());
            self.last_probe_start_us = Some(now_us);
        }
    }

    fn accept_probe_capacity(&mut self, capacity_bps: u64) -> bool {
        if self.probe_generation.take() != Some(self.cc.probe_generation()) {
            return false;
        }
        if !self.profile.is_ultra() {
            if !self.auto_ultra_direct() || capacity_bps <= AUTO_ULTRA_THRESHOLD_BPS {
                return false;
            }
            self.set_profile(EncodeProfile::Ultra);
        }
        // set_profile advances the generation after the old one was validated above.
        self.cc.on_probe_capacity(self.cc.probe_generation(), capacity_bps)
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
        let mut rtts: Vec<u64> = self.ack_rtts.iter().map(|(_, rtt)| *rtt).collect();
        if rtts.is_empty() {
            return None;
        }
        rtts.sort_unstable();
        let rank = (rtts.len() * ACK_RTT_WINDOW_PERCENTILE).div_ceil(100);
        Some(rtts[rank.clamp(1, rtts.len()) - 1])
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

/// Frames to cover the RTT plus one encoding (frame-space BDP), capped by the
/// viewer's reassembly queue with headroom for loss and reordering.
pub fn frames_in_flight_for(rtt_us: u64, max_fps: u32) -> u32 {
    let interval_us = 1_000_000 / u64::from(max_fps.max(1));
    let covering = rtt_us.div_ceil(interval_us.max(1));
    covering.saturating_add(1).min(u64::from(MAX_FRAMES_IN_FLIGHT)) as u32
}
