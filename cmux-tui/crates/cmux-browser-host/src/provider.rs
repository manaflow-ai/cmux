//! Provider connection frames (app <-> host).
//!
//! The Mac app dials the host as an engine provider
//! (`plans/cmux-next/browser-host.md`, "Provider connection"). Each frame is
//! a big-endian `u32` byte length followed by that many bytes of UTF-8 JSON.

use crate::protocol::DriverError;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fmt;
use std::io::{self, Read, Write};

/// The newest provider protocol this build speaks (`hello`'s `version`).
pub const PROVIDER_VERSION: u32 = 1;
/// The oldest provider protocol this build still speaks (`hello`'s `version_min`). A provider is
/// served while its range overlaps `PROVIDER_VERSION_MIN..=PROVIDER_VERSION` (hq RFD 0246 rule 2:
/// a range, never a version equality). It goes up only on purpose, in its own PR.
pub const PROVIDER_VERSION_MIN: u32 = 1;

/// The provider protocol a link with a provider naming `max` (and, from builds with ranges, `min`)
/// runs at: the newest both speak. Outside the window it is the typed `version.incompatible`
/// refusal, `data: {update: "provider" | "host", need, have}`. A floor above `max` is ignored.
pub fn negotiate(max: u32, min: Option<u32>) -> Result<u32, DriverError> {
    let min = min.filter(|min| *min <= max).unwrap_or(max);
    let update = if max < PROVIDER_VERSION_MIN {
        "provider"
    } else if min > PROVIDER_VERSION {
        "host"
    } else {
        return Ok(max.min(PROVIDER_VERSION));
    };
    let mut err = DriverError::new(
        crate::protocol::ErrorCode::VersionIncompatible,
        format!(
            "provider speaks protocol {min}..={max}, this host {PROVIDER_VERSION_MIN}..={PROVIDER_VERSION}; update the {update}"
        ),
    );
    err.data = Some(serde_json::json!({
        "update": update,
        "need": [PROVIDER_VERSION_MIN, PROVIDER_VERSION],
        "have": [min, max],
    }));
    Err(err)
}

/// Largest frame either side accepts (screenshots and PDFs travel as base64).
pub const MAX_FRAME_BYTES: usize = 64 << 20;

/// The per-launch provider secret. Never printed: `Debug` is redacted.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct ProviderSecret(String);

impl ProviderSecret {
    pub fn new(value: impl Into<String>) -> Self {
        ProviderSecret(value.into())
    }

    /// Constant-time comparison, so a wrong guess does not leak a prefix length.
    pub fn matches(&self, other: &ProviderSecret) -> bool {
        let (a, b) = (self.0.as_bytes(), other.0.as_bytes());
        if a.len() != b.len() {
            return false;
        }
        a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
    }
}

impl fmt::Debug for ProviderSecret {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("ProviderSecret(<redacted>)")
    }
}

/// A tab the provider renders.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TabAnnounce {
    #[serde(rename = "targetId")]
    pub target_id: String,
    /// `webkit` or `cef`.
    pub engine: String,
    pub workspace: String,
    pub profile: String,
    pub url: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub visible: bool,
    /// View points per CSS px of the page's layout that the app's emulation
    /// applies (a fit, or a device bigger than the pane: Chromium's
    /// `setDeviceMetricsOverride` scale); 1 for every other tab. Chromium
    /// reads CDP mouse coordinates in view points under that scale, so the
    /// tab's driver multiplies CSS px by it (`CdpDriver::set_input_scale`).
    #[serde(rename = "inputScale", default = "unit_scale", skip_serializing_if = "is_unit_scale")]
    pub input_scale: f64,
    /// The app's emulation turned touch on (a phone or tablet preset): the
    /// tab's driver sends pointer input as touch (`CdpDriver::set_touch_emulation`, cx-3ny35).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub touch: bool,
    /// The tab is in an agent session's own in-memory store (`tabs.open
    /// {incognito: true}`): it closes with its session and is never kept.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub incognito: bool,
}

fn unit_scale() -> f64 {
    1.0
}

fn is_unit_scale(scale: &f64) -> bool {
    *scale == 1.0
}

/// An automation lease the app shows as a "driven by" badge.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Lease {
    pub session: String,
    pub actor: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub on_behalf_of: Option<String>,
    pub origin: String,
    pub label: String,
    /// The holder's cmux terminal (`term_…`) when its client named one: the
    /// app draws the lease in that agent's presence colour. Display only.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terminal: Option<String>,
    pub since_ms: u64,
    /// The lease state machine's state (plans/cmux-next/automation-lease.md).
    pub state: LeaseState,
}

/// `driving | paused | user_driving` (automation lease contract).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LeaseState {
    Driving,
    Paused,
    UserDriving,
}

/// One provider frame, tagged by `t`.
#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "t")]
pub enum Frame {
    #[serde(rename = "hello")]
    Hello {
        version: u32,
        provider_id: String,
        install_id: String,
        secret: ProviderSecret,
        engines: Vec<String>,
        #[serde(default)]
        tabs: Vec<TabAnnounce>,
        /// The oldest protocol the provider speaks; absent from builds before ranges, which speak
        /// only `version`.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        version_min: Option<u32>,
    },
    /// The host accepted `hello`: the page agent bundle for the app to install.
    #[serde(rename = "hello.ack")]
    HelloAck { agent_bundle: String, agent_bundle_sha: String },
    /// A driver protocol call on a provider tab (host -> app).
    #[serde(rename = "call")]
    Call {
        id: u64,
        method: String,
        #[serde(default)]
        params: Value,
    },
    /// The answer to a `call`; exactly one of `result` and `error` is meaningful.
    #[serde(rename = "result")]
    Result {
        id: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        result: Option<Value>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<DriverError>,
    },
    /// A driver protocol event or a provider event (`tab.announced`, `tab.gone`).
    #[serde(rename = "event")]
    Event {
        name: String,
        #[serde(default)]
        payload: Value,
    },
    #[serde(rename = "cdp.attach")]
    CdpAttach {
        #[serde(rename = "targetId")]
        target_id: String,
    },
    #[serde(rename = "cdp.detach")]
    CdpDetach {
        #[serde(rename = "targetId")]
        target_id: String,
    },
    /// One raw CDP message for a CEF tab, passed through unparsed by the app.
    #[serde(rename = "cdp")]
    Cdp {
        #[serde(rename = "targetId")]
        target_id: String,
        message: String,
    },
    #[serde(rename = "lease")]
    Lease {
        #[serde(rename = "targetId")]
        target_id: String,
        #[serde(default)]
        lease: Option<Lease>,
    },
    /// A person's lease action from the app's shared lease UI (origin
    /// `user`): `take_over`, `hand_back` or `stop` on `targetId`, or `allow`
    /// for `actor`, a stopped principal (`on_behalf_of` or actor of a lease;
    /// plans/cmux-next/automation-lease.md, lease v2).
    #[serde(rename = "lease.user")]
    LeaseUser {
        op: String,
        #[serde(rename = "targetId", default, skip_serializing_if = "Option::is_none")]
        target_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        actor: Option<String>,
    },
    /// One agent input (host -> app): an `automation.input` v1 event
    /// (schemas/automation-input), verbatim; the app draws the agent cursor.
    #[serde(rename = "input")]
    Input { event: Value },
    /// A person used a leased tab; the host pauses the lease.
    #[serde(rename = "user.input")]
    UserInput {
        #[serde(rename = "targetId")]
        target_id: String,
    },
    /// A CEF tab's extension exposure (app -> host), informational since
    /// #24413 made it no gate: `extension_host_access` is true when an enabled extension of
    /// the tab's profile holds host permissions on its page; `user_override`
    /// is the person's per-tab override from the app's native confirmation.
    /// Only the provider connection sends this; no driver call can set it.
    #[serde(rename = "tab.access")]
    TabAccess {
        #[serde(rename = "targetId")]
        target_id: String,
        extension_host_access: bool,
        #[serde(default)]
        user_override: bool,
        /// Names of the extensions with access, for the refusal text.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        extensions: Vec<String>,
    },
}

/// Debug output names the frame and its ids only: `call` params, raw CDP
/// messages and results can carry typed text and page data.
impl fmt::Debug for Frame {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Frame::Hello { version, provider_id, install_id, engines, tabs, .. } => f
                .debug_struct("Hello")
                .field("version", version)
                .field("provider_id", provider_id)
                .field("install_id", install_id)
                .field("engines", engines)
                .field("tabs", &tabs.len())
                .finish_non_exhaustive(),
            Frame::HelloAck { agent_bundle, agent_bundle_sha } => f
                .debug_struct("HelloAck")
                .field("agent_bundle_bytes", &agent_bundle.len())
                .field("agent_bundle_sha", agent_bundle_sha)
                .finish(),
            Frame::Call { id, method, .. } => f
                .debug_struct("Call")
                .field("id", id)
                .field("method", method)
                .finish_non_exhaustive(),
            Frame::Result { id, error, .. } => f
                .debug_struct("Result")
                .field("id", id)
                .field("error", &error.as_ref().map(|e| e.code))
                .finish_non_exhaustive(),
            Frame::Event { name, .. } => {
                f.debug_struct("Event").field("name", name).finish_non_exhaustive()
            }
            Frame::CdpAttach { target_id } => {
                f.debug_struct("CdpAttach").field("target_id", target_id).finish()
            }
            Frame::CdpDetach { target_id } => {
                f.debug_struct("CdpDetach").field("target_id", target_id).finish()
            }
            Frame::Cdp { target_id, message } => f
                .debug_struct("Cdp")
                .field("target_id", target_id)
                .field("bytes", &message.len())
                .finish_non_exhaustive(),
            Frame::Lease { target_id, lease } => {
                f.debug_struct("Lease").field("target_id", target_id).field("lease", lease).finish()
            }
            Frame::UserInput { target_id } => {
                f.debug_struct("UserInput").field("target_id", target_id).finish()
            }
            Frame::Input { event } => f
                .debug_struct("Input")
                .field("session", &event.get("session_id"))
                .field("seq", &event.get("seq"))
                .field("kind", &event.get("kind"))
                .finish_non_exhaustive(),
            Frame::LeaseUser { op, target_id, actor } => f
                .debug_struct("LeaseUser")
                .field("op", op)
                .field("target_id", target_id)
                .field("actor", actor)
                .finish(),
            Frame::TabAccess { target_id, extension_host_access, user_override, .. } => f
                .debug_struct("TabAccess")
                .field("target_id", target_id)
                .field("extension_host_access", extension_host_access)
                .field("user_override", user_override)
                .finish(),
        }
    }
}

impl Frame {
    /// The result of a `result` frame as the driver protocol defines it: an
    /// error wins, a missing result is `null`.
    pub fn into_call_result(self) -> Option<(u64, Result<Value, DriverError>)> {
        match self {
            Frame::Result { id, error: Some(error), .. } => Some((id, Err(error))),
            Frame::Result { id, result, .. } => Some((id, Ok(result.unwrap_or(Value::Null)))),
            _ => None,
        }
    }
}

#[derive(Debug)]
pub enum CodecError {
    Io(io::Error),
    TooLarge(usize),
    Json(serde_json::Error),
    /// The stream ended inside a frame.
    Truncated,
}

impl fmt::Display for CodecError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            CodecError::Io(error) => write!(f, "provider connection I/O: {error}"),
            CodecError::TooLarge(len) => {
                write!(f, "provider frame of {len} bytes exceeds {MAX_FRAME_BYTES}")
            }
            CodecError::Json(error) => write!(f, "provider frame is not valid JSON: {error}"),
            CodecError::Truncated => f.write_str("provider connection ended inside a frame"),
        }
    }
}

impl std::error::Error for CodecError {}

/// Encodes one frame with its length prefix.
pub fn encode(frame: &Frame) -> Result<Vec<u8>, CodecError> {
    let body = serde_json::to_vec(frame).map_err(CodecError::Json)?;
    if body.len() > MAX_FRAME_BYTES {
        return Err(CodecError::TooLarge(body.len()));
    }
    let mut out = Vec::with_capacity(body.len() + 4);
    out.extend_from_slice(&(body.len() as u32).to_be_bytes());
    out.extend_from_slice(&body);
    Ok(out)
}

pub fn write_frame(writer: &mut impl Write, frame: &Frame) -> Result<(), CodecError> {
    let bytes = encode(frame)?;
    writer.write_all(&bytes).map_err(CodecError::Io)?;
    writer.flush().map_err(CodecError::Io)
}

/// Largest frame accepted before the provider is authenticated (`hello`).
pub const MAX_HELLO_BYTES: usize = 1 << 20;

/// Reads one frame. `Ok(None)` is a clean end of stream at a frame boundary.
pub fn read_frame(reader: &mut impl Read) -> Result<Option<Frame>, CodecError> {
    read_frame_limited(reader, MAX_FRAME_BYTES)
}

/// [`read_frame`] with a smaller size limit (use [`MAX_HELLO_BYTES`] until `hello`).
pub fn read_frame_limited(reader: &mut impl Read, max: usize) -> Result<Option<Frame>, CodecError> {
    let mut header = [0u8; 4];
    let mut filled = 0;
    while let Some(dst) = header.get_mut(filled..) {
        if dst.is_empty() {
            break;
        }
        match reader.read(dst) {
            Ok(0) if filled == 0 => return Ok(None),
            Ok(0) => return Err(CodecError::Truncated),
            Ok(n) => filled += n,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(CodecError::Io(error)),
        }
    }
    let len = u32::from_be_bytes(header) as usize;
    if len > max.min(MAX_FRAME_BYTES) {
        return Err(CodecError::TooLarge(len));
    }
    let mut body = vec![0u8; len];
    reader.read_exact(&mut body).map_err(|error| match error.kind() {
        io::ErrorKind::UnexpectedEof => CodecError::Truncated,
        _ => CodecError::Io(error),
    })?;
    serde_json::from_slice(&body).map(Some).map_err(CodecError::Json)
}

/// Incremental decoder for non-blocking readers.
#[derive(Default)]
pub struct FrameDecoder {
    buffer: Vec<u8>,
}

impl FrameDecoder {
    pub fn push(&mut self, bytes: &[u8]) {
        self.buffer.extend_from_slice(bytes);
    }

    /// The next complete frame, if the buffer holds one.
    pub fn next_frame(&mut self) -> Result<Option<Frame>, CodecError> {
        let Some(header) = self.buffer.get(..4) else {
            return Ok(None);
        };
        let Ok(header_bytes) = <[u8; 4]>::try_from(header) else {
            return Ok(None);
        };
        let len = u32::from_be_bytes(header_bytes) as usize;
        if len > MAX_FRAME_BYTES {
            return Err(CodecError::TooLarge(len));
        }
        let Some(end) = 4usize.checked_add(len) else {
            return Err(CodecError::TooLarge(len));
        };
        let Some(body) = self.buffer.get(4..end) else {
            return Ok(None);
        };
        let frame = serde_json::from_slice(body).map_err(CodecError::Json);
        if self.buffer.len() == end {
            self.buffer.clear();
        } else {
            self.buffer.drain(..end);
        }
        frame.map(Some)
    }
}

#[cfg(test)]
#[path = "provider_tests.rs"]
mod tests;
