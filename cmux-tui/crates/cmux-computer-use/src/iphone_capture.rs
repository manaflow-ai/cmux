//! A wired iPhone's live screen for iPhone Use, the way QuickTime's New Movie Recording shows it:
//! CoreMediaIO's screen capture devices (`kCMIOHardwarePropertyAllowScreenCaptureDevices`) make
//! each wired, trusted phone a muxed `AVCaptureDevice`, about 40 frames a second at the screen's
//! full size. It runs in the Computer Use worker so the Camera grant is the worker's (the Screen
//! Sharing helper's, whose Info.plist carries `NSCameraUsageDescription`). Capturing never asks
//! for it: only `camera_request`, which the app sends when the person presses Allow Camera in its
//! iPhone Use setup, does ([`camera`]).
//!
//! The requests arrive on the `iphone-bluetooth` control line (crate::iphone_bluetooth), as more
//! ops of `computer_use.iphone_bluetooth`, so the app's Bluetooth and Cable drivers and its phone
//! pane reach them the same way. Ops ([`Request`]):
//!
//! - `capture {udid, device_name, path, points?, wait_ms?}`: writes the newest frame of the
//!   phone's capture device to `path` as PNG; `{"path", "width", "height", "age_ms"}`. Starts the
//!   phone's session when none runs and waits up to `wait_ms` ([`DEFAULT_WAIT`], at most
//!   [`MAX_WAIT`]) for a first frame.
//! - `capture_watch {udid, device_name, points?}`: `{"port", "secret"}` at once; the session
//!   starts. The app connects to `127.0.0.1:port`, writes the secret's hex and a newline, and reads
//!   frames ([`FrameHeader`], then the rows) until the session ends (EOF). A reader slower than the
//!   phone gets only the newest frame.
//! - `camera_status` and `camera_request`: the Camera grant, read or asked for ([`camera`]).
//!
//! Which capture device is the phone ([`pick_device`]): a capture device carries no UDID (its
//! `uniqueID` is a UUID of its own and CoreMediaIO names no serial), but its name is the phone's
//! lockdown `DeviceName` ("iPhone (2)" included), which the app reads for the UDID over lockdown.
//! Exactly one capture device must carry that name, no other phone of this worker may hold it, and
//! the first frame must have the shape of that UDID's screen (`points`, devicectl's read: the same
//! aspect at a whole scale, [`shape_matches`]); otherwise the request is refused and the app uses
//! its stills.
//!
//! One session per phone. It runs while a frame connection is open or a still was asked within
//! [`LINGER`]; then it stops (the pane hid, no agent is taking screenshots). The reaper waits on
//! the hub's condition variable until the next phone's deadline, never on a poll.
//!
//! Refusal codes: `capture_no_device`, `capture_ambiguous`, `capture_mismatch`,
//! `capture_no_frame`, `permission` (Camera), `capture_unavailable`, `bad_request`, `failed`.
//! The platform part (AVFoundation) is `platform/macos/iphone_capture.rs`.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use serde_json::{Value, json};

/// The ops this module answers on the `iphone-bluetooth` control line.
pub const OPS: [&str; 4] = ["capture", "capture_watch", camera::OPS[0], camera::OPS[1]];
/// How long a still waits for the first frame when the request does not say: the device appears
/// 0.4-0.9 s after allowing and the first frame 0.9-2 s after starting (iPhone 16 Plus, iOS 27.2),
/// but a cold first still through the real worker once took longer than 2.5 s (2026-12-19:
/// `capture_no_frame` at 2,509 ms, a later one 2,095 ms), so 5 s, under [`MAX_WAIT`].
pub const DEFAULT_WAIT: Duration = Duration::from_secs(5);
/// The longest wait a request may ask for (the daemon gives one call 20 s).
pub const MAX_WAIT: Duration = Duration::from_secs(8);
/// How long a phone's session outlives its last request with no frame connection open.
pub const LINGER: Duration = Duration::from_secs(20);
/// How long the platform waits for the phone's capture device to appear.
pub const DEVICE_WAIT: Duration = Duration::from_secs(3);
/// How long one frame write may block: a reader that stays open but stops reading ends its
/// connection then, so its writer thread ends and the session can stop.
pub const WRITE_WAIT: Duration = Duration::from_secs(2);
/// How long a frame connection has to send its secret.
pub const SECRET_WAIT: Duration = Duration::from_secs(5);
/// The model id of an iPhone's screen capture device.
pub const MODEL: &str = "iOS Device";
/// The frame header's magic.
pub const MAGIC: [u8; 4] = *b"CXF1";
/// CoreVideo's `kCVPixelFormatType_32BGRA`.
pub const BGRA: u32 = u32::from_be_bytes(*b"BGRA");
/// The largest side a frame may have (a foldable's inner screen is under 2,900 px).
pub const MAX_SIDE: u32 = 8_192;
/// Most capture requests answered at once (each holds a thread while it waits for a frame).
pub const MAX_IN_FLIGHT: usize = 8;

/// Why a request was refused; [`Failure::code`] is the wire code.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Failure {
    /// No capture device carries the phone's name (not wired, not trusted, or asleep since boot).
    NoDevice(String),
    /// Several capture devices, or another phone of this worker, carry the name.
    Ambiguous(String),
    /// The frames are not the shape of the phone's screen: another phone's.
    Mismatch,
    NoFrame,
    /// Camera is not granted to this process (capturing never asks; `camera_request` does).
    Permission,
    Unavailable,
    BadRequest(String),
    Failed(String),
}

impl Failure {
    pub fn code(&self) -> &'static str {
        match self {
            Failure::NoDevice(_) => "capture_no_device",
            Failure::Ambiguous(_) => "capture_ambiguous",
            Failure::Mismatch => "capture_mismatch",
            Failure::NoFrame => "capture_no_frame",
            Failure::Permission => "permission",
            Failure::Unavailable => "capture_unavailable",
            Failure::BadRequest(_) => "bad_request",
            Failure::Failed(_) => "failed",
        }
    }

    pub fn message(&self) -> String {
        match self {
            Failure::NoDevice(name) => format!("no screen capture device is named {name}"),
            Failure::Ambiguous(name) => {
                format!(
                    "more than one iPhone is named {name}, so its screen capture device is not known"
                )
            }
            Failure::Mismatch => {
                "the screen capture device shows another screen than this iPhone's".into()
            }
            Failure::NoFrame => "the iPhone's capture device gave no frame".into(),
            Failure::Permission => "Camera permission is not granted to cmux Computer Use".into(),
            Failure::Unavailable => "this Mac has no iPhone screen capture".into(),
            Failure::BadRequest(why) | Failure::Failed(why) => why.clone(),
        }
    }

    pub fn to_json(&self) -> Value {
        json!({"code": self.code(), "message": self.message()})
    }
}

/// The phone a request is for.
#[derive(Clone, Debug, PartialEq)]
pub struct Want {
    pub udid: String,
    /// The phone's lockdown `DeviceName`: its capture device's name.
    pub device_name: String,
    /// The phone's screen in points, as devicectl reads it (either orientation).
    pub points: Option<(f64, f64)>,
}

/// One request, parsed.
#[derive(Clone, Debug, PartialEq)]
pub enum Request {
    Still { want: Want, path: PathBuf, wait: Duration },
    Watch { want: Want },
}

/// Whether `request` is one of this module's ops (the rest go to the Bluetooth queue).
pub fn is_capture_op(request: &Value) -> bool {
    request.get("op").and_then(Value::as_str).is_some_and(|op| OPS.contains(&op))
}

impl Request {
    pub fn parse(request: &Value) -> Result<Request, Failure> {
        let text = |key: &str| {
            request
                .get(key)
                .and_then(Value::as_str)
                .filter(|value| !value.is_empty() && !value.chars().any(char::is_control))
        };
        let (Some(udid), Some(device_name)) = (text("udid"), text("device_name")) else {
            return Err(Failure::BadRequest("capture needs udid and device_name".into()));
        };
        let points = match request.get("points") {
            None | Some(Value::Null) => None,
            Some(value) => Some(points(value).ok_or_else(|| {
                Failure::BadRequest("points is [width, height], both positive".into())
            })?),
        };
        let want = Want { udid: udid.to_owned(), device_name: device_name.to_owned(), points };
        match request.get("op").and_then(Value::as_str) {
            Some("capture") => {
                let path = text("path")
                    .filter(|path| path.starts_with('/'))
                    .ok_or_else(|| Failure::BadRequest("capture needs an absolute path".into()))?;
                let wait = match request.get("wait_ms") {
                    None | Some(Value::Null) => DEFAULT_WAIT,
                    Some(value) => value
                        .as_u64()
                        .map(Duration::from_millis)
                        .filter(|wait| *wait <= MAX_WAIT)
                        .ok_or_else(|| {
                            Failure::BadRequest(format!(
                                "wait_ms is at most {}",
                                MAX_WAIT.as_millis()
                            ))
                        })?,
                };
                Ok(Request::Still { want, path: PathBuf::from(path), wait })
            }
            Some("capture_watch") => Ok(Request::Watch { want }),
            other => {
                Err(Failure::BadRequest(format!("unknown capture op {}", other.unwrap_or("nil"))))
            }
        }
    }
}

fn points(value: &Value) -> Option<(f64, f64)> {
    let [width, height] = value.as_array()?.as_slice() else { return None };
    let (width, height) = (width.as_f64()?, height.as_f64()?);
    (width.is_finite() && height.is_finite() && width > 0.0 && height > 0.0)
        .then_some((width, height))
}

/// One capture device as the platform lists it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DeviceInfo {
    /// AVCaptureDevice `uniqueID`.
    pub unique_id: String,
    /// AVCaptureDevice `localizedName`: the phone's lockdown name.
    pub name: String,
    /// AVCaptureDevice `modelID`: [`MODEL`] for an iPhone's screen.
    pub model: String,
}

/// The one iPhone screen capture device named `name`, if exactly one is.
pub fn pick_device<'a>(devices: &'a [DeviceInfo], name: &str) -> Result<&'a DeviceInfo, Failure> {
    let mut named = devices.iter().filter(|device| device.model == MODEL && device.name == name);
    match (named.next(), named.next()) {
        (Some(device), None) => Ok(device),
        (None, _) => Err(Failure::NoDevice(name.to_owned())),
        (Some(_), Some(_)) => Err(Failure::Ambiguous(name.to_owned())),
    }
}

/// Whether a `width` x `height` frame is a screen of `points` (either orientation): the same
/// aspect within 1% and a whole scale from 1 to 4 within 2%. Two phones of one model and one name
/// pass alike; [`pick_device`] refuses those before.
pub fn shape_matches(width: u32, height: u32, points: (f64, f64)) -> bool {
    let (long, short) = (f64::from(width.max(height)), f64::from(width.min(height)));
    let (plong, pshort) = (points.0.max(points.1), points.0.min(points.1));
    if short <= 0.0 || pshort <= 0.0 {
        return false;
    }
    let scale = long / plong;
    let whole = scale.round();
    (1.0..=4.0).contains(&whole)
        && (scale - whole).abs() <= 0.02 * whole
        && ((long / short) - (plong / pshort)).abs() <= 0.01 * (plong / pshort)
}

/// A frame's pixels: the platform's own buffer (no copy), or bytes.
pub trait Pixels: Send + Sync {
    /// `bytes_per_row * height` bytes of BGRA rows.
    fn bytes(&self) -> &[u8];
}

impl Pixels for Vec<u8> {
    fn bytes(&self) -> &[u8] {
        self
    }
}

/// One frame of a phone's screen.
#[derive(Clone)]
pub struct Frame {
    pub width: u32,
    pub height: u32,
    pub bytes_per_row: u32,
    /// The frame's presentation time on the host clock, in ns.
    pub host_time_ns: u64,
    pub pixels: Arc<dyn Pixels>,
}

impl std::fmt::Debug for Frame {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Frame({}x{}, {} per row)", self.width, self.height, self.bytes_per_row)
    }
}

impl Frame {
    /// Whether the frame is one this module can send and encode: BGRA rows that fit.
    pub fn valid(&self) -> bool {
        self.width > 0
            && self.height > 0
            && self.width <= MAX_SIDE
            && self.height <= MAX_SIDE
            && u64::from(self.bytes_per_row) >= u64::from(self.width) * 4
            && self.pixels.bytes().len() as u64
                >= u64::from(self.bytes_per_row) * u64::from(self.height)
    }

    /// The frame as packed RGBA, opaque.
    pub fn rgba(&self) -> Vec<u8> {
        let (width, height, stride) =
            (self.width as usize, self.height as usize, self.bytes_per_row as usize);
        let bytes = self.pixels.bytes();
        let mut out = Vec::with_capacity(width * height * 4);
        for row in bytes.chunks(stride.max(1)).take(height) {
            for pixel in row.get(..width * 4).unwrap_or_default().chunks_exact(4) {
                if let [blue, green, red, _] = *pixel {
                    out.extend_from_slice(&[red, green, blue, 255]);
                }
            }
        }
        out
    }

    /// The frame as a PNG (the still an agent's screenshot reads).
    pub fn png(&self) -> Result<Vec<u8>, String> {
        if !self.valid() {
            return Err("the frame is not BGRA rows of its size".into());
        }
        crate::frame::encode_png(self.width, self.height, &self.rgba())
    }
}

/// The 40-byte header before each frame on a frame connection, little-endian.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FrameHeader {
    pub width: u32,
    pub height: u32,
    pub pixel_format: u32,
    pub bytes_per_row: u32,
    pub payload_len: u32,
    pub seq: u64,
    pub host_time_ns: u64,
}

impl FrameHeader {
    pub const LEN: usize = 40;

    pub fn of(frame: &Frame, seq: u64) -> FrameHeader {
        FrameHeader {
            width: frame.width,
            height: frame.height,
            pixel_format: BGRA,
            bytes_per_row: frame.bytes_per_row,
            payload_len: frame.bytes_per_row.saturating_mul(frame.height),
            seq,
            host_time_ns: frame.host_time_ns,
        }
    }

    pub fn encode(&self) -> [u8; FrameHeader::LEN] {
        let mut out = [0u8; FrameHeader::LEN];
        let fields = [
            MAGIC.as_slice(),
            &self.width.to_le_bytes(),
            &self.height.to_le_bytes(),
            &self.pixel_format.to_le_bytes(),
            &self.bytes_per_row.to_le_bytes(),
            &self.payload_len.to_le_bytes(),
            &self.seq.to_le_bytes(),
            &self.host_time_ns.to_le_bytes(),
        ];
        for (slot, byte) in out.iter_mut().zip(fields.into_iter().flatten()) {
            *slot = *byte;
        }
        out
    }

    /// A header as a reader checks it: the magic, BGRA, sides within [`MAX_SIDE`] and a payload
    /// of exactly its rows.
    pub fn decode(bytes: &[u8; FrameHeader::LEN]) -> Option<FrameHeader> {
        let u32_at = |at: usize| bytes.get(at..at + 4)?.try_into().ok().map(u32::from_le_bytes);
        let u64_at = |at: usize| bytes.get(at..at + 8)?.try_into().ok().map(u64::from_le_bytes);
        let header = FrameHeader {
            width: u32_at(4)?,
            height: u32_at(8)?,
            pixel_format: u32_at(12)?,
            bytes_per_row: u32_at(16)?,
            payload_len: u32_at(20)?,
            seq: u64_at(24)?,
            host_time_ns: u64_at(32)?,
        };
        let fits = bytes.get(0..4) == Some(MAGIC.as_slice())
            && header.pixel_format == BGRA
            && (1..=MAX_SIDE).contains(&header.width)
            && (1..=MAX_SIDE).contains(&header.height)
            && u64::from(header.bytes_per_row) >= u64::from(header.width) * 4
            && u64::from(header.payload_len)
                == u64::from(header.bytes_per_row) * u64::from(header.height);
        fits.then_some(header)
    }
}

/// Where the platform delivers a session's frames, from any thread.
pub trait FrameSink: Send + Sync {
    fn frame(&self, frame: Frame);
    /// The session ended on its own (the phone was unplugged, the capture failed).
    fn ended(&self);
}

/// A running capture session; dropping it stops it.
pub trait Stream: Send {}

/// What the hub needs from the platform: AVFoundation's screen capture devices.
pub trait Backend: Send + Sync {
    /// This process's Camera grant now. Never asks.
    fn camera(&self) -> Camera;
    /// Asks macOS for the Camera grant (its one dialog) and waits up to `wait` for the person's
    /// answer: the grant then, or None while the dialog is still open. Only `camera_request` calls
    /// this, and only while the grant is [`Camera::NotDetermined`].
    fn request_camera(&self, wait: Duration) -> Option<Camera>;
    /// This process's id. macOS shows a background process's Camera dialog only once that process
    /// is the active app (tccd "Delaying prompt" until then; 2026-12-22, the helper's ask waited
    /// unseen), so the app yields activation to this pid before `camera_request`.
    fn pid(&self) -> u32 {
        std::process::id()
    }
    /// Gives activation back to `pid` (the app that yielded it) once the person answered the
    /// dialog, if this process is still the active one.
    fn hand_back(&self, pid: i32);
    /// The capture devices, once one named `name` appears or `wait` passes.
    fn devices(&self, name: &str, wait: Duration) -> Vec<DeviceInfo>;
    /// Starts the capture device `unique_id`, delivering to `sink`.
    fn open(&self, unique_id: &str, sink: Arc<dyn FrameSink>) -> Result<Box<dyn Stream>, Failure>;
}

pub mod camera;
mod hub;
pub use camera::Camera;
pub use hub::{Hub, stop_at};

#[cfg(test)]
#[path = "iphone_capture_tests.rs"]
mod tests;
