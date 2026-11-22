//! The macOS desktop: one display through ScreenCaptureKit, encoded by VideoToolbox from the
//! captured IOSurface with no CPU copy, and viewer input posted as CGEvents. Design:
//! plans/cmux-next/remote-desktop-mac-host.md. Needs Screen Recording and Accessibility for
//! the host process or the app that launched it.

pub(crate) mod capture;
#[cfg(feature = "bench")]
pub(crate) mod cpu;
#[cfg(feature = "computer-use")]
pub(crate) mod cu_host;
pub(crate) mod cursor;
mod input;
mod keys;
#[cfg(feature = "bench")]
pub(crate) mod observe;
pub(crate) mod pasteboard;
#[cfg(feature = "bench")]
pub(crate) mod synthetic;
mod sys;

use crate::desktop::{Desktop, FrameSource, Halves};
use crate::stream::SessionCfg;
use crate::Res;
use capture::Capture;
use cmux_encode::videotoolbox::{
    ColorTag, SurfaceEncoder, SurfaceFormat, SurfaceFrame, SurfaceRect, VideoToolbox,
};
use cmux_rd_core::flow::Rect;
use cmux_rd_proto::InputEvent;
use input::Injector;
use std::os::fd::RawFd;

/// How long the host waits for the display's first frame before it gives up on a session.
const FIRST_FRAME_TIMEOUT_NS: u64 = 3_000_000_000;
/// How long an early-opened stream has, at Start, to show a frame with the newest exclusion list
/// applied before the session opens a fresh capture instead.
const EARLY_PROOF_TIMEOUT_NS: u64 = 1_000_000_000;
/// H.264 level 5.2's macroblock rate (ITU-T H.264 Table A-1), the most the viewer decodes.
const LEVEL_52_MACROBLOCKS_PER_S: u64 = 2_073_600;

/// The highest frame rate H.264 level 5.2 allows at this size, at most `fps`: VideoToolbox
/// refuses a session above it (-12902), for example a 120 Hz display at 3342x2160.
fn encoder_fps(width: u32, height: u32, fps: u32) -> u32 {
    let macroblocks = u64::from(width.div_ceil(16)) * u64::from(height.div_ceil(16));
    let limit = (LEVEL_52_MACROBLOCKS_PER_S / macroblocks.max(1)).max(1);
    fps.min(limit as u32)
}

/// The loop thread's half: the capture's damage, CGEvent input, and the cursor.
pub struct MacDesktop {
    capture: Capture,
    injector: Injector,
    /// The cursor as metadata (cap `cursor`): the pictures leave it out.
    cursor: Option<cursor::CursorReader>,
}

/// The encode thread's half: picks the newest captured frame and encodes it with VideoToolbox.
pub struct MacFrames {
    frames: capture::Frames,
    size: (u32, u32),
    /// The frame [`FrameSource::capture`] picked and its damage, for the next encode.
    picked: Option<(capture::PixelBuffer, Rect)>,
    /// The picked frame's display and arrival times (measurement only).
    picked_times: Option<(u64, u64)>,
    encoder: VideoToolbox,
    name: String,
    #[cfg(feature = "bench")]
    quality: Option<crate::eval::Quality>,
}

/// Starts the display's capture and opens both halves of the session's desktop.
/// `cursor_metadata`: capture without the cursor and report it through `Desktop::cursor`.
pub fn open(cfg: &SessionCfg, cursor_metadata: bool) -> Res<Halves> {
    let (desktop, frames) = open_halves(cfg, cursor_metadata)?;
    Ok((Box::new(desktop), Box::new(frames)))
}

/// One `open_steps` line in CMUX_RD_TIMING_LOG (when set): how long each step of opening the
/// desktop took, in µs. `content` is the shareable-content request, `stream` the stream's
/// start up to its answer, `encoder` what is left of the encoder session after that (it is made
/// beside them), `first_frame` the wait after it.
fn log_open_steps(begin_ns: u64, content_ns: u64, started_ns: u64, encoder_ns: u64, ready_ns: u64) {
    use std::io::Write;
    let Some(path) = std::env::var_os("CMUX_RD_TIMING_LOG") else { return };
    let us = |from: u64, to: u64| to.saturating_sub(from) / 1000;
    let line = serde_json::json!({ "open_steps": {
        "content_us": us(begin_ns, content_ns),
        "stream_us": us(content_ns, started_ns),
        "encoder_us": us(started_ns, encoder_ns),
        "first_frame_us": us(encoder_ns, ready_ns),
    }});
    if let Ok(mut out) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
        let _ = writeln!(out, "{line}");
    }
}

/// [`open`]'s halves as their own types, which are `Send`: `desktop::open_ahead` opens them
/// on another thread.
pub fn open_halves(cfg: &SessionCfg, cursor_metadata: bool) -> Res<(MacDesktop, MacFrames)> {
    if cfg.codec != "videotoolbox" {
        return Err(format!(
            "codec {} is not available on a macOS host (it encodes captured surfaces with videotoolbox)",
            cfg.codec
        )
        .into());
    }
    let cursor_metadata = cursor_metadata && cursor::available();
    let begin_ns = crate::clock::now_ns();
    let make_encoder = move |(width, height): (u32, u32)| {
        VideoToolbox::new(
            width,
            height,
            encoder_fps(width, height, cfg.max_fps),
            cfg.start_kbps,
            cfg.profile == "baseline",
        )
    };
    // The encoder session (about 100 ms on a fleet Mac) needs only the size, which CoreGraphics
    // knows before ScreenCaptureKit answers, so it is made beside the shareable-content request
    // and the stream start (about 80 ms), not after them.
    let (capture, early) = std::thread::scope(|scope| {
        let early = capture::expected_size(&cfg.display, cfg.max_width)
            .map(|size| (size, scope.spawn(move || make_encoder(size))));
        let capture =
            Capture::start_for_session(&cfg.display, cfg.max_fps, cfg.max_width, !cursor_metadata);
        let early = early.map(|(size, thread)| (size, thread.join()));
        (capture, early)
    });
    let capture = capture?;
    let started_ns = crate::clock::now_ns();
    let (width, height) = capture.size();
    let encoder = match early {
        Some((size, Ok(encoder))) if size == (width, height) => encoder?,
        // A guess that missed (a display change between the two reads) or a panicked thread:
        // make it again at the stream's size.
        _ => make_encoder((width, height))?,
    };
    let encoder_ns = crate::clock::now_ns();
    capture.wait_first_frame(FIRST_FRAME_TIMEOUT_NS)?;
    log_open_steps(begin_ns, capture.content_ns(), started_ns, encoder_ns, crate::clock::now_ns());
    let name =
        format!("{} from screencapturekit iosurface", cmux_encode::H264Encoder::name(&encoder));
    let injector = Injector::new(capture.bounds(), (width, height))?;
    let frames = MacFrames {
        frames: capture.frames(),
        size: (width, height),
        picked: None,
        picked_times: None,
        encoder,
        name,
        #[cfg(feature = "bench")]
        quality: crate::eval::Quality::from_env(),
    };
    let cursor =
        cursor_metadata.then(|| cursor::CursorReader::new(capture.bounds(), (width, height)));
    Ok((MacDesktop { capture, injector, cursor }, frames))
}

impl MacDesktop {
    /// Blocks until the newest frame was captured with the app's newest exclusion list applied,
    /// within [`EARLY_PROOF_TIMEOUT_NS`]: `desktop::Opening::finish` calls it at Start, because the
    /// desktop opened before the app's `exclude_windows` line may have reached the stream. An
    /// error means the early stream cannot prove it (a static screen sends no frame after the
    /// filter change, or a window is not in ScreenCaptureKit's list): the caller opens afresh.
    pub fn wait_exclusions_applied(&self) -> Res<()> {
        self.capture.wait_filtered_frame(EARLY_PROOF_TIMEOUT_NS)
    }
}

impl Desktop for MacDesktop {
    fn size(&self) -> (u32, u32) {
        self.capture.size()
    }

    fn fd(&self) -> RawFd {
        self.capture.fd()
    }

    fn drain(&mut self, out: &mut Vec<Rect>) -> Res<()> {
        self.capture.recover()?;
        self.capture.drain(out);
        Ok(())
    }

    fn inject(&mut self, event: &InputEvent) -> Res<()> {
        self.injector.apply(event);
        Ok(())
    }

    fn release_all(&mut self) -> Res<()> {
        self.injector.release_all();
        Ok(())
    }

    fn cursor(&mut self) -> Option<crate::cursor::CursorSample> {
        self.cursor.as_mut()?.sample()
    }
}

impl FrameSource for MacFrames {
    /// Picks the newest complete frame; ScreenCaptureKit already holds the pixels.
    fn capture(&mut self, damage: Rect) -> Res<()> {
        let (frame, times) = self.frames.newest().ok_or("no captured frame yet")?;
        self.picked = Some((frame, damage));
        self.picked_times = times;
        Ok(())
    }

    fn picked_times(&self) -> Option<(u64, u64)> {
        self.picked_times
    }

    fn encode(&mut self, force_idr: bool, pts_us: i64, out: &mut Vec<u8>) -> Res<bool> {
        let (width, height) = self.size;
        let (frame, damage) = self.picked.take().ok_or("encode before capture")?;
        let surface = frame.io_surface().ok_or("the captured frame has no IOSurface")?;
        // SAFETY: `frame` holds the pixel buffer and with it the IOSurface until this
        // function returns, which is after encode_surface returns.
        let picture = unsafe {
            SurfaceFrame::new(surface, SurfaceFormat::Nv12, width, height, ColorTag::Srgb)
        };
        let hint =
            SurfaceRect { x: damage.x, y: damage.y, width: damage.width, height: damage.height };
        let idr = self.encoder.encode_surface(&picture, hint, force_idr, pts_us, out)?;
        #[cfg(feature = "bench")]
        if let Some(quality) = self.quality.as_mut() {
            if quality.wants_source(pts_us as u64, out) {
                if let Some(pixels) = frame.eval_roi() {
                    quality.source(pts_us as u64, out, &pixels);
                }
            }
        }
        Ok(idr)
    }

    fn set_bitrate(&mut self, kbps: u32) {
        SurfaceEncoder::set_bitrate(&mut self.encoder, kbps);
    }

    fn kbps(&self) -> u32 {
        SurfaceEncoder::kbps(&self.encoder)
    }

    fn encoder_name(&self) -> String {
        self.name.clone()
    }

    fn idr_cause(&self) -> Option<&'static str> {
        cmux_encode::H264Encoder::idr_cause(&self.encoder)
    }
}
