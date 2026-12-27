//! Public configuration, request, output, and error types for [`crate::MediaEngine`].

use cmux_rd_core::cc::{CcConfig, OutageEnd, PathKind};
use cmux_rd_core::flow::Rect;
use cmux_rd_core::profile::EncodeProfile;
use cmux_rd_core::reassembly::CompleteFrame;
use cmux_rd_core::resolution::{LadderConfig, Picture};
use cmux_rd_proto::{InputEvent, MAX_DATAGRAM_VPC};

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
    /// datagram, doubling, capped at [`crate::TAIL_PROBE_US`] (design D6); the final keyframe stays at
    /// `(TAIL_PROBES + 1) x TAIL_PROBE_US`. Off: early probes add resends.
    pub rtt_tail_probe: bool,
    /// Main-stream resolution ladder (design D5): under the bits-per-pixel floor, shrink not blur.
    /// `None`: full stream.
    pub resolution_ladder: Option<LadderConfig>,
}

/// The lowest target of a page stream: the floor of the phone's media lane
/// (`cmux-mobile-link` `SenderConfig`), which is the slowest path a page is
/// streamed over.
pub const PAGE_MIN_BPS: u64 = 250_000;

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
