//! The media pump of one viewer (remote-tab-r2.md section 1, step 3):
//! captured frames in, encoded and packetized datagrams out, viewer
//! datagrams (feedback, input) in, rb input events out. Pure: the encoder
//! and the frame type are the caller's (VideoToolbox over a capture lease on
//! macOS, a fake in tests), and every time is the caller's monotonic clock.
//!
//! The pump keeps the latest captured frame (one capture lease of Viz's
//! ten), so a frame that the engine's gate held back (fps cap, one frame in
//! flight) or a recovery keyframe is encoded from it at once, without a
//! capture round trip. It asks the capture for a refresh only when the
//! engine wants a frame and none was captured yet.

use std::collections::BTreeMap;

use cmux_rd_core::flow::Rect;
use cmux_rd_engine::{
    EncodeRequest, Encoded, EngineConfig, EngineStats, MediaEngine, Output, StreamError,
};
use cmux_rd_proto::{DatagramHeader, DatagramKind, InputEvent as RdInput};
use cmux_remote_browser::proto::{Control, InputEvent, ScreenInfo, ViewerCaps};
use cmux_remote_browser::session::ScreenSize;

/// Default frame rate before the viewer reports a display refresh rate or cap.
pub const DEFAULT_FPS: u32 = 60;
/// Upper bound on negotiated remote browser frame rate (120 Hz ProMotion).
pub const MAX_FPS: u32 = 120;

/// Resolves the target frame rate from a viewer's display refresh rate and
/// capability ceiling (`caps.max_fps`). Zero means unspecified; both zero
/// fall back to [`DEFAULT_FPS`]. Clamped to `1..=MAX_FPS`.
pub fn negotiate_fps(screen_hz: u32, caps_max_fps: Option<u32>) -> u32 {
    let cap = caps_max_fps.filter(|&fps| fps > 0).map(|fps| fps.min(MAX_FPS));
    let hz = (screen_hz > 0).then(|| screen_hz.min(MAX_FPS));
    match (hz, cap) {
        (Some(h), Some(c)) => h.min(c).max(1),
        (Some(h), None) => h.max(1),
        (None, Some(c)) => c.max(1),
        (None, None) => DEFAULT_FPS,
    }
}

/// The source's encoder behind a trait (VideoToolbox on macOS).
pub trait FrameEncoder {
    /// One captured frame (it releases its capture lease on drop).
    type Frame;
    /// Encodes `frame` into `out` (Annex-B). Returns true for an IDR.
    fn encode(
        &mut self,
        frame: &Self::Frame,
        damage: Rect,
        force_idr: bool,
        pts_us: i64,
        out: &mut Vec<u8>,
    ) -> Result<bool, String>;
    fn set_kbps(&mut self, kbps: u32);
    fn kbps(&self) -> u32;
    /// Updates the encoder's expected frame rate when the negotiated cadence changes.
    fn set_fps(&mut self, _fps: u32) {}
}

/// What the source does after one pump call.
#[derive(Debug, Default, Clone, PartialEq)]
pub struct PumpOut {
    /// Datagrams to send now, in order.
    pub datagrams: Vec<Vec<u8>>,
    /// rb input events from the viewer, applied exactly once, in order.
    pub input: Vec<InputEvent>,
    /// The rd input sequence number of each `input` event (same index),
    /// when the pump knows it (`rb.key_unhandled` names it).
    pub input_seqs: Vec<Option<u32>>,
    /// Release every key and button the viewer holds (input skipped a gap).
    pub release_all: bool,
    /// Ask the capture for a full frame (the engine wants a frame and the
    /// pump holds none).
    pub refresh: bool,
}

/// Counters of one pump.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct PumpStats {
    pub captured: u64,
    pub encoded: u64,
    pub idr: u64,
    pub encode_errors: u64,
    pub refreshes: u64,
    /// Viewer service events that are not rb input JSON (dropped).
    pub bad_input: u64,
    /// Viewer input events of another kind than service (dropped).
    pub foreign_input: u64,
}

const MIN_AU_CAP: usize = 4 * 1024;
const MAX_AU_CAP: usize = 256 * 1024;

/// One display stream: its encoder and its latest frame.
struct Slot<E: FrameEncoder> {
    encoder: E,
    /// The latest captured frame and its capture time.
    held: Option<(E::Frame, u64)>,
    /// A request that waits for the first captured frame.
    pending: Option<EncodeRequest>,
    /// Capacity hint for the next encoded Annex-B access unit.
    last_au_cap: usize,
}

impl<E: FrameEncoder> Slot<E> {
    fn new(encoder: E) -> Self {
        Self { encoder, held: None, pending: None, last_au_cap: MIN_AU_CAP }
    }
}

/// One viewer's media state: the engine and, per display stream (the page
/// and each popup surface, RP7), an encoder and the latest frame.
pub struct Pump<E: FrameEncoder> {
    engine: MediaEngine,
    /// The page's stream.
    stream: u16,
    main: Slot<E>,
    popups: BTreeMap<u16, Slot<E>>,
    stats: PumpStats,
}

impl<E: FrameEncoder> Pump<E> {
    pub fn new(cfg: EngineConfig, encoder: E, now_us: u64) -> Self {
        Self {
            engine: MediaEngine::new(cfg, now_us),
            stream: cfg.stream,
            main: Slot::new(encoder),
            popups: BTreeMap::new(),
            stats: PumpStats::default(),
        }
    }

    /// The viewer joined: the first frame (the whole surface, an IDR).
    pub fn start(&mut self, now_us: u64) -> PumpOut {
        let mut out = PumpOut::default();
        let req = self.engine.start(now_us);
        self.serve(req, now_us, &mut out);
        out
    }

    /// A captured frame with the region that changed since the previous one
    /// (frame pixels) and its capture time.
    pub fn frame(
        &mut self,
        frame: E::Frame,
        damage: Rect,
        t_capture_us: u64,
        now_us: u64,
    ) -> PumpOut {
        self.frame_on(self.stream, frame, damage, t_capture_us, now_us)
    }

    /// Adds popup stream `stream` (`width` x `height` pixels) with its own
    /// encoder; its first frame is a keyframe of the whole stream.
    pub fn add_stream(
        &mut self,
        stream: u16,
        width: u32,
        height: u32,
        encoder: E,
    ) -> Result<(), StreamError> {
        if stream == self.stream {
            return Err(StreamError::Exists(stream));
        }
        self.engine.add_stream(stream, width, height)?;
        self.popups.insert(stream, Slot::new(encoder));
        Ok(())
    }

    /// Removes popup stream `stream` and gives its held frame back.
    pub fn remove_stream(&mut self, stream: u16) {
        if self.popups.remove(&stream).is_some() {
            self.engine.remove_stream(stream);
        }
    }

    /// A captured frame of `stream` ([`Self::frame`] for another stream).
    /// A frame of an unknown stream is dropped (its lease goes back).
    pub fn frame_on(
        &mut self,
        stream: u16,
        frame: E::Frame,
        damage: Rect,
        t_capture_us: u64,
        now_us: u64,
    ) -> PumpOut {
        let mut out = PumpOut::default();
        let Some(slot) = self.slot(stream) else { return out };
        // The previous frame's lease goes back to Viz here.
        slot.held = Some((frame, t_capture_us));
        let pending = slot.pending.take();
        self.stats.captured += 1;
        let req = match pending {
            Some(req) => Some(req),
            None => self.engine.damage(stream, damage, now_us),
        };
        self.serve(req, now_us, &mut out);
        out
    }

    fn slot(&mut self, stream: u16) -> Option<&mut Slot<E>> {
        if stream == self.stream { Some(&mut self.main) } else { self.popups.get_mut(&stream) }
    }

    /// One datagram from the viewer. `may_inject` is the input gate.
    pub fn datagram(&mut self, datagram: &[u8], may_inject: bool, now_us: u64) -> PumpOut {
        let engine_out = self.engine.on_datagram(datagram, may_inject, now_us);
        self.absorb(engine_out, now_us)
    }

    /// Advances time: a frame held by the fps cap, input held behind a gap.
    pub fn tick(&mut self, may_inject: bool, now_us: u64) -> PumpOut {
        let ticked = self.engine.tick(may_inject, now_us);
        let mut out = self.absorb(ticked, now_us);
        let req = self.engine.poll(now_us);
        self.serve(req, now_us, &mut out);
        out
    }

    /// When [`Self::tick`] must run next; `None` while nothing is pending
    /// (an idle page needs no wakeup).
    pub fn next_deadline_us(&self) -> Option<u64> {
        self.engine.next_deadline_us()
    }

    /// Gives the page's held frame back (capture stopped or the tab closed).
    pub fn release_frame(&mut self) {
        self.main.held = None;
    }

    pub fn holds_frame(&self) -> bool {
        self.main.held.is_some()
    }

    pub fn stats(&self) -> PumpStats {
        self.stats
    }

    pub fn engine_stats(&self) -> EngineStats {
        self.engine.stats()
    }

    /// Current target frame rate applied to the media engine and active encoders.
    pub fn max_fps(&self) -> u32 {
        self.engine.max_fps()
    }

    /// Updates the target frame rate on the media engine and every active stream encoder.
    pub fn set_max_fps(&mut self, max_fps: u32) {
        let clamped = max_fps.clamp(1, MAX_FPS);
        self.engine.set_max_fps(clamped);
        self.main.encoder.set_fps(clamped);
        for slot in self.popups.values_mut() {
            slot.encoder.set_fps(clamped);
        }
    }

    /// Applies viewer `rb.open` / `rb.screen` refresh-rate negotiation to this pump.
    pub fn apply_control_fps(&mut self, msg: &Control, caps_max_fps: &mut Option<u32>) -> u32 {
        let next = match msg {
            Control::Open { screen, caps, .. } => {
                *caps_max_fps = (caps.max_fps > 0).then(|| caps.max_fps.min(MAX_FPS));
                negotiate_fps(screen.refresh_hz, *caps_max_fps)
            }
            Control::Screen { screen, .. } => negotiate_fps(screen.refresh_hz, *caps_max_fps),
            _ => return self.max_fps(),
        };
        if next != self.max_fps() {
            self.set_max_fps(next);
        }
        self.max_fps()
    }

    /// The page stream's encoder.
    pub fn encoder(&self) -> &E {
        &self.main.encoder
    }

    pub fn encoder_mut(&mut self) -> &mut E {
        &mut self.main.encoder
    }

    fn absorb(&mut self, engine_out: Output, now_us: u64) -> PumpOut {
        let mut out = PumpOut {
            datagrams: engine_out.datagrams,
            release_all: engine_out.release_all,
            ..PumpOut::default()
        };
        let count = engine_out.inject.len();
        if count > 0 {
            let applied = (!out.release_all)
                .then(|| out.datagrams.iter().rev().find_map(|d| input_ack(d.as_slice())))
                .flatten();
            out.input.reserve(count);
            out.input_seqs.reserve(count);
            for (i, event) in engine_out.inject.into_iter().enumerate() {
                let seq = applied.and_then(|last| {
                    let back = u32::try_from(count - 1 - i).ok()?;
                    Some(last.wrapping_sub(back))
                });
                match event {
                    RdInput::Service { bytes, .. } => match serde_json::from_slice(&bytes) {
                        Ok(event) => {
                            out.input.push(event);
                            out.input_seqs.push(seq);
                        }
                        Err(_) => self.stats.bad_input += 1,
                    },
                    _ => self.stats.foreign_input += 1,
                }
            }
        }
        if engine_out.halve_bitrate {
            halve(&mut self.main.encoder);
        }
        self.serve(engine_out.encode, now_us, &mut out);
        out
    }

    /// Encodes `req` from its stream's held frame, or waits for a captured
    /// one (only the page asks the capture for a refresh; a popup's first
    /// frame comes with its capture).
    fn serve(&mut self, req: Option<EncodeRequest>, now_us: u64, out: &mut PumpOut) {
        let Some(req) = req else { return };
        let is_main = req.stream == self.stream;
        let Some(slot) = self.slot(req.stream) else { return };
        let Some((frame, t_capture_us)) = slot.held.as_ref() else {
            // A recovery request replaces an older pending one: it asks for more.
            slot.pending = Some(match slot.pending.take() {
                Some(old) => EncodeRequest { force_idr: old.force_idr || req.force_idr, ..req },
                None => req,
            });
            if is_main {
                if !out.refresh {
                    self.stats.refreshes += 1;
                }
                out.refresh = true;
            }
            return;
        };
        let t_capture_us = *t_capture_us;
        if req.target_kbps > 0 && req.target_kbps != slot.encoder.kbps() {
            slot.encoder.set_kbps(req.target_kbps);
        }
        let mut access_unit = Vec::with_capacity(slot.last_au_cap);
        let pts = i64::try_from(t_capture_us).unwrap_or(i64::MAX);
        let result = slot.encoder.encode(frame, req.damage, req.force_idr, pts, &mut access_unit);
        let encoded = match result {
            Ok(idr) => {
                slot.last_au_cap = access_unit.len().clamp(MIN_AU_CAP, MAX_AU_CAP);
                self.stats.encoded += 1;
                self.stats.idr += u64::from(idr);
                Some(Encoded { access_unit, idr, t_capture_us, ltr_token: None })
            }
            Err(_) => {
                // The gate opens again; the next damage tries anew.
                self.stats.encode_errors += 1;
                None
            }
        };
        match self.engine.encoded(&req, encoded, now_us) {
            Ok(engine_out) => {
                if engine_out.halve_bitrate
                    && let Some(slot) = self.slot(req.stream)
                {
                    halve(&mut slot.encoder);
                }
                out.datagrams.extend(engine_out.datagrams);
            }
            Err(_) => self.stats.encode_errors += 1,
        }
    }
}

/// The last frame was too large to send: half the bitrate.
fn halve<E: FrameEncoder>(encoder: &mut E) {
    let kbps = encoder.kbps() / 2;
    encoder.set_kbps(kbps.max(1));
}

/// The applied seq of an input ack datagram.
fn input_ack(datagram: &[u8]) -> Option<u32> {
    let (header, payload) = DatagramHeader::decode(datagram).ok()?;
    if header.kind != DatagramKind::InputAck {
        return None;
    }
    Some(u32::from_le_bytes(payload.get(..4)?.try_into().ok()?))
}

/// Builds the default `rb.open` control used when a stream carrier viewer joins before
/// sending an explicit `rb.open` over the service channel.
pub fn open_control(viewer: &str, screen: ScreenSize) -> Control {
    Control::Open {
        tab: "tab-1".into(),
        profile: "remote".into(),
        viewer: viewer.into(),
        screen: ScreenInfo {
            css_width: screen.css_width,
            css_height: screen.css_height,
            scale: screen.scale,
            refresh_hz: DEFAULT_FPS,
            color_space: "srgb".into(),
        },
        caps: ViewerCaps { codecs: vec!["h264".into()], tile_codecs: vec![], max_fps: DEFAULT_FPS },
    }
}
