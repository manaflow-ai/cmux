//! The desktop a session streams, in two halves for one OS, so the media session (stream.rs)
//! and the shared engine (cmux-rd-engine) are the same on every host: [`Desktop`] (damage and
//! input injection, on the session's loop thread) and [`FrameSource`] (capture and encode, on
//! the session's encode thread, encode_thread.rs), so viewer input never waits behind an
//! encode. Linux: X11 damage, XShm and XTest (`x11.rs`). macOS: ScreenCaptureKit, VideoToolbox
//! from the captured IOSurface, and CGEvent (`mac/`).

use crate::stream::SessionCfg;
use crate::Res;
use cmux_rd_core::flow::Rect;
use cmux_rd_proto::InputEvent;
use std::os::fd::RawFd;

/// The capture and encode half: runs on the session's encode thread. It owns its own capture
/// connection, or a handle to the capture's shared newest picture, never the input side.
pub trait FrameSource: Send {
    /// Captures `damage` (the source may capture more) into the picture the next
    /// [`FrameSource::encode`] encodes.
    fn capture(&mut self, damage: Rect) -> Res<()>;
    /// For the picked picture: when the display showed it and when the capture handed it over, on
    /// the protocol clock in µs, where the source knows them (measurement only: `CMUX_RD_TIMING_LOG`).
    fn picked_times(&self) -> Option<(u64, u64)> {
        None
    }
    /// Encodes the captured picture into `out` as Annex-B. Returns true for an IDR.
    fn encode(&mut self, force_idr: bool, pts_us: i64, out: &mut Vec<u8>) -> Res<bool>;
    fn set_bitrate(&mut self, kbps: u32);
    fn kbps(&self) -> u32;
    fn encoder_name(&self) -> String;
    /// Why the last [`FrameSource::encode`] made an IDR it was not asked for (the encoder's
    /// [`cmux_encode::VideoEncoder::idr_cause`]).
    fn idr_cause(&self) -> Option<&'static str> {
        None
    }
}

/// Both halves of one opened desktop.
pub type Halves = (Box<dyn Desktop>, Box<dyn FrameSource>);

/// The loop thread's half: what changed on screen, and the viewer's input.
pub trait Desktop {
    /// The streamed size in pixels (even).
    fn size(&self) -> (u32, u32);
    /// Readable when [`Desktop::drain`] has damage to report.
    fn fd(&self) -> RawFd;
    /// Takes every damage report queued since the last call, without blocking.
    fn drain(&mut self, out: &mut Vec<Rect>) -> Res<()>;
    /// Injects one viewer event as local input.
    fn inject(&mut self, event: &InputEvent) -> Res<()>;
    /// Releases every key and button the viewer holds.
    fn release_all(&mut self) -> Res<()>;
    /// Timed input work (Linux: a press waiting behind the agent's held button, removing
    /// the person master once idle). Returns when the session loop should call again.
    fn pump(&mut self) -> Res<Option<std::time::Duration>> {
        Ok(None)
    }
    /// Reads the cursor, for a desktop opened with cursor metadata (cap `cursor`): it left
    /// the cursor out of its pictures. `None`: this desktop draws the cursor in the picture.
    fn cursor(&mut self) -> Option<crate::cursor::CursorSample> {
        None
    }
}

/// Whether this OS's desktop can report the cursor as metadata (`Desktop::cursor`), so a
/// host offers the `cursor` cap: macOS reads the system cursor; Linux does not yet (X11
/// and the portal keep their own cursor handling).
pub fn reports_cursor() -> bool {
    #[cfg(target_os = "macos")]
    {
        synthetic_size().is_none() && crate::mac::cursor::available()
    }
    #[cfg(not(target_os = "macos"))]
    {
        false
    }
}

/// Receives capture setup states (`state` code, sentence) while a desktop opens: `cmux-rd serve`
/// prints them as `{"status":..}` lines for the app. Unset, the portal logs them on stderr.
/// Only the portal backend (feature `portal`, Linux) has setup states.
#[cfg(all(feature = "portal", target_os = "linux"))]
pub type StatusSink = Box<dyn Fn(&str, &str) + Send + Sync>;

#[cfg(all(feature = "portal", target_os = "linux"))]
static STATUS_SINK: std::sync::OnceLock<StatusSink> = std::sync::OnceLock::new();

/// Sets the process's status sink (once; later calls are ignored).
#[cfg(all(feature = "portal", target_os = "linux", feature = "link"))]
pub fn set_status_sink(sink: StatusSink) {
    let _ = STATUS_SINK.set(sink);
}

/// The stable status code and sentence of one portal handshake state.
#[cfg(all(feature = "portal", target_os = "linux"))]
pub(crate) fn portal_status(state: &crate::portal::PortalState) -> (&'static str, String) {
    use crate::portal::PortalState;
    let code = match state {
        PortalState::Connecting => "connecting",
        PortalState::CreatingSession => "creating_session",
        PortalState::Restoring => "restoring",
        PortalState::WaitingForConsent => "waiting_for_consent",
        PortalState::Streaming { .. } => "streaming",
    };
    (code, state.message())
}

#[cfg(all(test, feature = "portal", target_os = "linux"))]
mod tests {
    use crate::portal::PortalState;

    #[test]
    fn waiting_for_consent_reaches_the_app_as_a_status() {
        let (code, message) = super::portal_status(&PortalState::WaitingForConsent);
        assert_eq!(code, "waiting_for_consent");
        assert!(message.contains("allow sharing"), "{message}");
        assert_eq!(
            super::portal_status(&PortalState::Streaming { width: 4, height: 2 }).0,
            "streaming"
        );
    }
}

/// The desktop of this OS. `cursor_metadata`: the viewer draws the cursor (cap `cursor`), so
/// a desktop that [`reports_cursor`] leaves it out of its pictures.
pub fn open(cfg: &SessionCfg, cursor_metadata: bool) -> Res<Halves> {
    #[cfg(not(target_os = "macos"))]
    let _ = cursor_metadata;
    #[cfg(target_os = "linux")]
    return match cfg.capture {
        crate::capture_backend::CaptureBackend::X11 => crate::x11::open(cfg),
        // Wayland: xdg-desktop-portal ScreenCast and PipeWire (view-only). Its handshake
        // states (the person at the screen still has to allow sharing) go to the status sink.
        #[cfg(feature = "portal")]
        crate::capture_backend::CaptureBackend::Portal => {
            let mut opts = crate::portal::PortalOpts::default();
            if let Some(sink) = STATUS_SINK.get() {
                opts.on_state = Some(Box::new(move |state: crate::portal::PortalState| {
                    let (code, message) = portal_status(&state);
                    sink(code, &message);
                }));
            }
            crate::portal::open_desktop(cfg, opts)
        }
        // A build without the portal backend ends the session with a clear reason.
        #[cfg(not(feature = "portal"))]
        backend @ crate::capture_backend::CaptureBackend::Portal => match backend.available() {
            Ok(()) => Err("portal capture has no desktop yet".into()),
            Err(reason) => Err(reason.into()),
        },
    };
    #[cfg(all(target_os = "macos", feature = "bench"))]
    if let Some(source) = crate::synthetic::selected() {
        return crate::mac::synthetic::open(cfg, source);
    }
    #[cfg(target_os = "macos")]
    return crate::mac::open(cfg, cursor_metadata);
}

/// A Mac desktop opening on its own thread before the viewer's Start: ScreenCaptureKit's start
/// and first frame (about 1 s, measured from Start before this) run while the link connects,
/// so the session captures as soon as the viewer starts it. Nothing is sent before Start.
#[cfg_attr(not(feature = "link"), allow(dead_code))]
#[cfg(target_os = "macos")]
pub struct Opening {
    /// The opened halves, and when the open finished (protocol clock, µs).
    thread: std::thread::JoinHandle<(Res<(crate::mac::MacDesktop, crate::mac::MacFrames)>, u64)>,
    cursor_metadata: bool,
    /// When the open started (protocol clock, µs).
    started_us: u64,
}

/// Starts opening the display's desktop for `cfg` (as [`open`] would) on its own thread, or
/// None for a synthetic source, which opens at once at Start.
#[cfg_attr(not(feature = "link"), allow(dead_code))]
#[cfg(target_os = "macos")]
pub fn open_ahead(cfg: &SessionCfg, cursor_metadata: bool) -> Option<Opening> {
    if synthetic_size().is_some() {
        return None;
    }
    let cfg = cfg.clone();
    let started_us = crate::clock::now_ns() / 1000;
    let thread = std::thread::Builder::new()
        .name("cmux-rd-open".into())
        .spawn(move || {
            let opened = crate::mac::open_halves(&cfg, cursor_metadata);
            (opened, crate::clock::now_ns() / 1000)
        })
        .ok()?;
    Some(Opening { thread, cursor_metadata, started_us })
}

#[cfg_attr(not(feature = "link"), allow(dead_code))]
#[cfg(target_os = "macos")]
impl Opening {
    /// The opened desktop at the session's Start, set to the session's start bitrate (the
    /// link's path picks it after the desktop opened), with when its open started and finished
    /// (µs). None when the session negotiated the other cursor choice: the open is left to
    /// finish and drop itself (its capture stops) and the caller opens one with [`open`]; also None
    /// when the early capture could not prove a frame with the newest exclusion list (below).
    pub fn finish(
        self,
        cursor_metadata: bool,
        start_kbps: u32,
    ) -> Option<Res<(Halves, (u64, u64))>> {
        if cursor_metadata != self.cursor_metadata {
            return None;
        }
        let (opened, ready_us) =
            self.thread.join().unwrap_or_else(|_| (Err("opening the desktop panicked".into()), 0));
        let (mut desktop, mut frames) = match opened {
            Ok(halves) => halves,
            Err(e) => return Some(Err(e)),
        };
        // SECURITY: the open ran before the app's list of windows to leave out may have arrived
        // (`serve_session`), so a frame captured before it was applied must not be the first one
        // sent. When this stream cannot prove a frame at the newest list within the bound (a static
        // screen sends none after the filter change; a window missing from ScreenCaptureKit's
        // list is never applied), it is dropped and the caller opens afresh, whose filter is built
        // from the current list as before the early open.
        if let Err(e) = desktop.wait_exclusions_applied() {
            eprintln!("cmux-rd host: early capture dropped, opening afresh: {e}");
            drop((desktop, frames));
            return None;
        }
        frames.set_bitrate(start_kbps);
        // What changed before Start: the session's first frame covers the whole screen.
        let _ = desktop.drain(&mut Vec::new());
        let halves =
            (Box::new(desktop) as Box<dyn Desktop>, Box::new(frames) as Box<dyn FrameSource>);
        Some(Ok((halves, (self.started_us, ready_us))))
    }
}

/// The size of the generated picture `--source synthetic` picked instead of the display (macOS
/// bench builds; src/synthetic.rs), else None.
#[cfg(target_os = "macos")]
fn synthetic_size() -> Option<(u32, u32)> {
    #[cfg(feature = "bench")]
    return crate::synthetic::selected().map(|source| source.size);
    #[cfg(not(feature = "bench"))]
    None
}

/// The displays a viewer may pick, and the current one (macOS). A synthetic source is one
/// display of its own size, listed without asking ScreenCaptureKit (which needs the grant).
#[cfg_attr(not(feature = "link"), allow(dead_code))]
#[cfg(target_os = "macos")]
pub fn displays() -> Res<(Vec<(u32, u32)>, usize)> {
    match synthetic_size() {
        Some(size) => Ok((vec![size], 0)),
        None => crate::mac::capture::displays(),
    }
}

/// The frame rate cap when neither `--max-fps` nor the viewer names one: macOS, the captured
/// display's refresh rate (120 on a 120 Hz panel), or 60 when it reads 0 or cannot be read; Linux,
/// 60 for the virtual X display.
pub fn default_max_fps(display: &str) -> u32 {
    #[cfg(target_os = "linux")]
    {
        let _ = display;
        60
    }
    #[cfg(target_os = "macos")]
    return match synthetic_size() {
        Some(_) => crate::mac::capture::FALLBACK_FPS,
        None => crate::mac::capture::refresh_fps(display),
    };
}
