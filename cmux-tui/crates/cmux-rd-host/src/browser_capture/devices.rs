//! Pages' cameras and microphones in `__browser-capture` (slice 3 of
//! plans/cmux-next/browser-permissions-shared-helper.md): the helper opens the device the page was
//! allowed, under its own Camera or Microphone grant (src/mac/devices.rs), and hands the app camera
//! frames on the frame port, as for screens, and microphone audio on the audio port, one 10 ms
//! quantum per message (src/mac/frame_port.rs). Each start runs on its own thread: finding the
//! device, asking macOS for access when it never asked, opening it and streaming, until `stop`, the
//! app's EOF or the device going away.
//!
//! The device is the one the page was allowed and no other: a named device that is not connected
//! fails its start (`capture_failed`, "<kind> <id> is no longer connected"); `microphone:default`
//! is the system's default input when the start runs.

use super::{send_frame, stopped, uptime_us, Out, HELD_FRAMES};
use crate::mac::devices::{access, request_access, Access, Device, Frame, Media, Session};
use crate::mac::frame_port::{AudioInfo, FrameInfo, FramePort, SendError};
use serde_json::json;
use std::collections::VecDeque;
use std::os::fd::{AsRawFd, OwnedFd};
use std::sync::Arc;

/// The largest camera side a page may ask for.
pub(super) const MAX_SIDE: u32 = 4096;
/// A microphone start's rate when the line names none.
pub(super) const DEFAULT_RATE: u32 = 48_000;
/// One quantum: 10 ms.
const QUANTUM_US: i64 = 10_000;

/// Whether a microphone stream of `rate` Hz in `channels` channels is one this worker delivers:
/// a rate of whole 10 ms quanta (a multiple of 100 Hz) that fits one audio message, mono or stereo.
pub(super) fn stream_ok(rate: u32, channels: u32) -> bool {
    (8_000..=192_000).contains(&rate) && rate.is_multiple_of(100) && matches!(channels, 1 | 2)
}

/// Which device a start opens.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Which {
    /// Chromium's id of it: its AVCaptureDevice uniqueID (a microphone's CoreAudio UID).
    Named(String),
    /// The system's default input when the start runs (`microphone:default`).
    Default,
    /// Bench builds: a generated picture with the frame marker, or a ramp of samples (tests; no
    /// device or grant needed).
    #[cfg(feature = "bench")]
    Synthetic,
}

impl Which {
    /// `<kind>:<device id>` for `media`.
    pub(super) fn parse(media: Media, source: &str) -> Option<Self> {
        let (kind, id) = source.split_once(':')?;
        if kind != media.word() || id.is_empty() {
            return None;
        }
        #[cfg(feature = "bench")]
        if id == "synthetic" {
            return Some(Self::Synthetic);
        }
        Some(match (media, id) {
            (Media::Microphone, "default") => Self::Default,
            _ => Self::Named(id.to_owned()),
        })
    }
}

/// What a device start streams.
pub(super) enum Shape {
    /// Frames of exactly `size` (even sides), at most `fps` a second.
    Camera { size: (u32, u32), fps: u32 },
    /// Quanta of `rate / 100` frames in `channels` channels, on `port`.
    Microphone { rate: u32, channels: u32, port: Arc<FramePort> },
}

impl Shape {
    fn media(&self) -> Media {
        match self {
            Self::Camera { .. } => Media::Camera,
            Self::Microphone { .. } => Media::Microphone,
        }
    }
}

/// One camera or microphone start, on its own thread.
pub(super) struct DeviceJob {
    pub(super) id: u64,
    pub(super) which: Which,
    pub(super) shape: Shape,
    pub(super) out: Arc<Out>,
    pub(super) frames: Arc<FramePort>,
}

impl DeviceJob {
    pub(super) fn run(self, stop: &OwnedFd) {
        if let Some(reason) = self.stream(stop) {
            self.out.line(&json!({ "ended": { "id": self.id, "reason": reason } }));
        }
    }

    /// Streams until stopped; Some(reason) when it ended by itself.
    fn stream(&self, stop: &OwnedFd) -> Option<String> {
        #[cfg(feature = "bench")]
        if self.which == Which::Synthetic {
            return match &self.shape {
                Shape::Camera { size, fps } => self.synthetic_camera(*size, *fps, stop),
                Shape::Microphone { rate, channels, port } => {
                    self.synthetic_microphone(*rate, *channels, port, stop)
                }
            };
        }
        self.device(stop)
    }

    /// A start that failed: its error, answering the start.
    fn refuse(&self, code: &str, message: &str) -> Option<String> {
        self.out.answer_error("start", Some(self.id), code, message);
        None
    }

    /// The device the page was allowed, opened once macOS lets the helper, streamed until stopped.
    fn device(&self, stop: &OwnedFd) -> Option<String> {
        let media = self.shape.media();
        let (named, label) = match &self.which {
            Which::Named(id) => (Some(id.as_str()), format!("{} {id}", media.word())),
            _ => (None, format!("the default {}", media.word())),
        };
        let device = match Device::find(media, named) {
            Ok(Some(device)) => device,
            Ok(None) => {
                let message = match named {
                    Some(_) => format!("{label} is no longer connected"),
                    None => format!("no {} is connected", media.word()),
                };
                return self.refuse("capture_failed", &message);
            }
            Err(e) => return self.refuse("capture_failed", &e),
        };
        match self.allowed(media, stop) {
            Ok(true) => {}
            Ok(false) => {
                let noun = media.noun();
                let message = format!(
                    "the helper has no {noun} access (System Settings > Privacy & Security > \
                     {noun})"
                );
                return self.refuse("needs_grant", &message);
            }
            // Stopped while macOS asked: the app already had its `stopped`.
            Err(None) => return None,
            Err(Some(e)) => return self.refuse("capture_failed", &e),
        }
        let session = match &self.shape {
            Shape::Camera { size, fps } => Session::camera(&device, *size, *fps, &label),
            Shape::Microphone { rate, channels, .. } => {
                Session::microphone(&device, *rate, *channels, &label)
            }
        };
        let session = match session {
            Ok(session) => session,
            Err(e) => {
                // Access taken away between the check and the open reads as the grant it is.
                let denied = access(media).is_ok_and(|access| access == Access::Denied);
                return self.refuse(if denied { "needs_grant" } else { "capture_failed" }, &e);
            }
        };
        match &self.shape {
            Shape::Camera { size, fps } => {
                let (width, height) = *size;
                let started = json!({ "id": self.id, "width": width, "height": height });
                self.out.line(&json!({ "started": started }));
                self.camera(&session, *fps, stop)
            }
            Shape::Microphone { rate, channels, port } => {
                let started = json!({ "id": self.id, "rate": rate, "channels": channels });
                self.out.line(&json!({ "started": started }));
                self.microphone(&session, (*rate, *channels), port, stop)
            }
        }
    }

    /// Whether macOS lets the helper use `media`, asking the person when it never asked (the
    /// answer comes on AVFoundation's queue; this thread waits on it or the stop pipe). Err(None)
    /// when stopped meanwhile.
    fn allowed(&self, media: Media, stop: &OwnedFd) -> Result<bool, Option<String>> {
        match access(media).map_err(Some)? {
            Access::Granted => return Ok(true),
            Access::Denied => return Ok(false),
            Access::NotDetermined => {}
        }
        let (answer, answer_write) = super::pipe().map_err(|e| Some(e.to_string()))?;
        let answered = Box::new(move |granted: bool| {
            let byte = [u8::from(granted)];
            // SAFETY: one byte from a local to the pipe's write end, which this closure owns
            // and closes as it returns.
            unsafe { libc::write(answer_write.as_raw_fd(), byte.as_ptr().cast(), 1) };
        });
        request_access(media, answered).map_err(Some)?;
        let wait = crate::fdwait::wait_readable(&[answer.as_raw_fd(), stop.as_raw_fd()], None);
        wait.map_err(|e| Some(e.to_string()))?;
        if stopped(stop) {
            return Err(None);
        }
        let mut byte = [0u8; 1];
        // SAFETY: reads into a local from our own descriptor.
        let read = unsafe { libc::read(answer.as_raw_fd(), byte.as_mut_ptr().cast(), 1) };
        Ok(read == 1 && byte == [1])
    }

    /// Sends the camera's newest frames, at most `fps` a second, until stopped.
    fn camera(&self, session: &Session, fps: u32, stop: &OwnedFd) -> Option<String> {
        // A little under the frame interval, so a camera running at 29.97 for 30 is not halved.
        let gap_us = 900_000 / i64::from(fps.max(1));
        let mut last_us: Option<i64> = None;
        let mut sequence = 0u64;
        // The last frames sent, retained so AVFoundation's pool never reuses their surfaces while
        // a message naming one is on its way (the frame port's receiver contract).
        let mut held: VecDeque<Frame> = VecDeque::with_capacity(HELD_FRAMES + 1);
        loop {
            if let Err(e) = crate::fdwait::wait_readable(&[session.fd(), stop.as_raw_fd()], None) {
                return Some(format!("the camera's wait failed: {e}"));
            }
            if stopped(stop) {
                return None;
            }
            let news = session.take();
            if let Some(reason) = news.ended {
                return Some(reason);
            }
            let Some(frame) = news.frame else { continue };
            let timestamp_us = frame.timestamp_us.unwrap_or_else(uptime_us);
            if last_us.is_some_and(|last| timestamp_us - last < gap_us) {
                continue;
            }
            let Some(surface) = frame.surface() else { continue };
            let (width, height) = frame.size();
            sequence += 1;
            let content = [0.0, 0.0, f64::from(width), f64::from(height)];
            let info = FrameInfo { stream: self.id, sequence, timestamp_us, content, scale: 1.0 };
            match send_frame(&self.frames, surface, &info) {
                Ok(true) => {
                    last_us = Some(timestamp_us);
                    held.push_back(frame);
                    if held.len() > HELD_FRAMES {
                        held.pop_front();
                    }
                }
                Ok(false) => {}
                Err(e) => return Some(e),
            }
        }
    }

    /// Sends the microphone's samples as 10 ms quanta, until stopped.
    fn microphone(
        &self,
        session: &Session,
        (rate, channels): (u32, u32),
        port: &FramePort,
        stop: &OwnedFd,
    ) -> Option<String> {
        let mut quanta = Quanta::new(self.id, rate, channels);
        loop {
            if let Err(e) = crate::fdwait::wait_readable(&[session.fd(), stop.as_raw_fd()], None) {
                return Some(format!("the microphone's wait failed: {e}"));
            }
            if stopped(stop) {
                return quanta.end(None);
            }
            let news = session.take();
            if news.lost_frames > 0 {
                quanta.lost(news.lost_frames);
            }
            for chunk in news.audio {
                let timestamp_us = chunk.timestamp_us.unwrap_or_else(uptime_us);
                if let Err(e) = quanta.push(&chunk.samples, timestamp_us, port) {
                    return quanta.end(Some(e));
                }
            }
            if let Some(reason) = news.ended {
                return quanta.end(Some(reason));
            }
        }
    }

    /// Bench builds: the synthetic screen's picture as a camera of `size` (at least the marker's
    /// 640x96), its marker counting the frames.
    #[cfg(feature = "bench")]
    fn synthetic_camera(&self, size: (u32, u32), fps: u32, stop: &OwnedFd) -> Option<String> {
        let size = (size.0.max(640), size.1.max(96));
        super::synthetic(self.id, size, fps, &self.out, &self.frames, stop)
    }

    /// Bench builds: a microphone whose quantum `n` holds a ramp from (n mod 4096) / 4096 in every
    /// channel, captured every 10 ms from its start (deadlines on CLOCK_UPTIME_RAW, waited on the
    /// stop pipe).
    #[cfg(feature = "bench")]
    fn synthetic_microphone(
        &self,
        rate: u32,
        channels: u32,
        port: &FramePort,
        stop: &OwnedFd,
    ) -> Option<String> {
        let started = json!({ "id": self.id, "rate": rate, "channels": channels });
        self.out.line(&json!({ "started": started }));
        let mut quanta = Quanta::new(self.id, rate, channels);
        let frames = quanta.frames;
        let base_us = uptime_us();
        let step = 1.0 / (4096.0 * frames as f32);
        let mut samples = Vec::with_capacity(frames * channels as usize);
        let mut due_us = base_us;
        loop {
            let wait_ns = u64::try_from(due_us - uptime_us()).unwrap_or(0) * 1000;
            if wait_ns > 0 {
                if let Err(e) = crate::fdwait::wait_readable(&[stop.as_raw_fd()], Some(wait_ns)) {
                    return quanta.end(Some(e.to_string()));
                }
            }
            if stopped(stop) {
                return quanta.end(None);
            }
            let first = (quanta.sequence % 4096) as f32 / 4096.0;
            samples.clear();
            for frame in 0..frames {
                let value = first + frame as f32 * step;
                samples.extend(std::iter::repeat_n(value, channels as usize));
            }
            if let Err(e) = quanta.push(&samples, due_us, port) {
                return quanta.end(Some(e));
            }
            due_us += QUANTUM_US;
        }
    }
}

/// The microphone's samples cut into 10 ms quanta, each sent as one audio message.
struct Quanta {
    stream: u64,
    rate: u32,
    channels: u32,
    /// Frames in one quantum.
    frames: usize,
    /// The next quantum's number (from 1; a dropped or lost quantum's number is skipped).
    sequence: u64,
    /// Samples not yet a whole quantum, and the capture time of their first frame.
    pending: Vec<f32>,
    pending_us: i64,
    /// Quanta dropped because the app's queue was full.
    dropped: u64,
}

impl Quanta {
    fn new(stream: u64, rate: u32, channels: u32) -> Self {
        let frames = (rate / 100) as usize;
        Self {
            stream,
            rate,
            channels,
            frames,
            sequence: 1,
            pending: Vec::with_capacity(2 * frames * channels as usize),
            pending_us: 0,
            dropped: 0,
        }
    }

    /// Takes samples captured from `timestamp_us` on and sends every whole quantum.
    fn push(&mut self, samples: &[f32], timestamp_us: i64, port: &FramePort) -> Result<(), String> {
        if self.pending.is_empty() {
            self.pending_us = timestamp_us;
        }
        self.pending.extend_from_slice(samples);
        let size = self.frames * self.channels as usize;
        while self.pending.len() >= size {
            let info = AudioInfo {
                stream: self.stream,
                sequence: self.sequence,
                rate: self.rate,
                channels: self.channels,
                timestamp_us: self.pending_us,
            };
            match port.send_audio(&info, &self.pending[..size]) {
                Ok(()) => {}
                // Never waits on the app: the quantum is dropped and its number skipped.
                Err(SendError::Full) => self.dropped += 1,
                Err(SendError::Gone) => return Err("the app's audio port is gone".into()),
                Err(SendError::Failed(e)) => return Err(e),
            }
            self.sequence += 1;
            self.pending_us += QUANTUM_US;
            self.pending.drain(..size);
        }
        Ok(())
    }

    /// `frames` frames never reached this thread (it fell behind): the partial quantum goes with
    /// them, and the numbers of the quanta they spanned are skipped, so the app's silence fills
    /// that time.
    fn lost(&mut self, frames: u64) {
        let pending = (self.pending.len() / self.channels.max(1) as usize) as u64;
        let spanned = (pending + frames).div_ceil(self.frames.max(1) as u64);
        self.sequence += spanned.max(1);
        self.pending.clear();
    }

    /// The stream's end: what it dropped, said once; `reason` passed on.
    fn end(&self, reason: Option<String>) -> Option<String> {
        if self.dropped > 0 {
            eprintln!(
                "cmux-screen-sharing {}: microphone stream {}: {} quanta dropped while the app's \
                 queue was full",
                super::MODE,
                self.stream,
                self.dropped
            );
        }
        reason
    }
}
