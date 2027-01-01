//! The JSON lines `cmux rd serve` and `cmux rd connect` print on stdout for
//! the app that runs them (plans/cmux-next/remote-desktop-mac-host.md
//! section 7). One definition: the host prints [`AppLine`]s and the app reads
//! them back through cmux-rd-ffi's line reader (`CmuxRdLineReader`), so the
//! two sides cannot drift. Golden vectors: tests/vectors/app_lines.json.
//!
//! One line says one or more of: this side's session key, a link candidate,
//! "every candidate is known", "the viewer socket listens", "the link is up",
//! the path in use, the displays (and the current one), and last why the
//! session ended. A line with none of them (a newer cmux's line this build
//! does not know) reads as an empty [`AppLine`].

use serde::{Deserialize, Serialize};

/// The link's path now: `{"path":{"kind":"direct_wan","rtt_ms":3.2}}`.
/// Both fields are printed, `null` when unknown.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct LinePath {
    /// The path kind's wire name (`direct_lan`, `direct_wan`, ...).
    pub kind: Option<String>,
    /// The round trip in milliseconds.
    pub rtt_ms: Option<f64>,
}

/// Carrier whose negotiation failed after the ticket and peer were authenticated.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CarrierKind {
    RdWg,
}

/// A retry destination on the same approved session, never a new authorization.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RetryCarrier {
    WebRtc,
}

/// Only transport failures may permit a retry. Authentication, consent and
/// revocation have no representation here and must end the approved session.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WgFallbackReason {
    Unsupported,
    Timeout,
    Malformed,
    Closed,
    Overloaded,
}

/// Rust's pre-media carrier decision, consumed by the app through its line reader.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CarrierFallback {
    pub carrier: CarrierKind,
    pub reason: WgFallbackReason,
    pub retry: RetryCarrier,
}

/// One stdout line of `cmux rd serve` or `cmux rd connect`.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct AppLine {
    /// This side's session key (64 hex characters); the app signs it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
    /// One link candidate in its wire text.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub candidate: Option<String>,
    /// Every candidate this side will find is known.
    #[serde(default, skip_serializing_if = "is_false")]
    pub candidates_done: bool,
    /// The secure link is up.
    #[serde(default, skip_serializing_if = "is_false")]
    pub connected: bool,
    /// `connect` only: the pane's socket listens.
    #[serde(default, skip_serializing_if = "is_false")]
    pub listening: bool,
    /// Last line: why the session ended.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ended: Option<String>,
    /// The path in use changed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<LinePath>,
    /// `serve` only, first: each display's size in pixels, `[width, height]`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub displays: Option<Vec<(u32, u32)>>,
    /// `serve` only, with `displays`: the windows the viewer may share one of (the setup
    /// line's `window`), `[{"id":..,"title":"..","width":..,"height":..}]`. A reader that
    /// predates it ignores the key.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub windows: Option<Vec<LineWindow>>,
    /// The index in `displays` of the display the session shows first.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current: Option<usize>,
    /// `serve` only, macOS: each display's CGDirectDisplayID, in `displays` order, so a viewer
    /// opened from a run's screen link can tell whether that run's display is still there.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_ids: Option<Vec<u32>>,
    /// Why the displays could not be read (with an empty `displays`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// An eligible carrier failure before streaming; the original approval still applies.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fallback: Option<CarrierFallback>,
    /// Where the capture setup is before the first picture (Linux portal capture), for the app
    /// to show; `{"status":{"state":"waiting_for_consent","message":".."}}`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<LineStatus>,
    /// `serve` only, once the session starts: what this host was told to share and what it
    /// captures and streams, so a check (or the app) can compare the viewer's pick with the
    /// picture that arrives. A reader that predates it ignores the key.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capturing: Option<LineCapturing>,
}

/// What a `serve` session shares: the pick it was given (the setup line's `display`, `window`,
/// `max_width`, `scope`), the source it resolved that pick to, and the picture it streams.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LineCapturing {
    /// `display` or `window`.
    pub source: String,
    /// The setup line's display pick as given (`null`: the default, the whole screen or main).
    #[serde(default)]
    pub display: Option<String>,
    /// The shared window's id (a window share only).
    #[serde(default)]
    pub window: Option<u32>,
    /// The source's rect on the screen, `[x, y, width, height]`, where this host knows it
    /// (Linux X11); `null` elsewhere.
    #[serde(default)]
    pub rect: Option<[u32; 4]>,
    /// The streamed picture's size (the Welcome's), after `max_width`.
    pub width: u32,
    pub height: u32,
    /// The setup line's `max_width` (`null`: none).
    #[serde(default)]
    pub max_width: Option<u32>,
    /// The session's mode as this host applies it: `view` or `control`.
    pub mode: String,
    /// The setup line's `scope`.
    pub scope: String,
}

/// One window a viewer may share: its id (an X window id on Linux, a CGWindowID on macOS),
/// title and size in pixels.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LineWindow {
    pub id: u32,
    pub title: String,
    pub width: u32,
    pub height: u32,
}

/// One capture setup state: a stable `state` code and a sentence for the person.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LineStatus {
    pub state: String,
    pub message: String,
}

// serde's `skip_serializing_if` passes a reference.
fn is_false(value: &bool) -> bool {
    !*value
}

impl AppLine {
    /// The line's JSON text, without the newline.
    pub fn to_json(&self) -> String {
        // Strings, numbers and lists only: serializing cannot fail.
        serde_json::to_string(self).unwrap_or_else(|_| "{}".to_owned())
    }

    /// Reads one line (its bytes without the newline). `None` when it is not a
    /// JSON object of this shape (a field of another type, or not JSON); a
    /// line whose fields are all unknown reads as an empty line.
    pub fn decode(line: &[u8]) -> Option<Self> {
        serde_json::from_slice(line).ok()
    }
}

/// Splits stdout bytes into lines: bytes in, each complete line out (without
/// its `\n`). A line that has not ended stays until its newline arrives.
#[derive(Debug, Default)]
pub struct LineSplitter {
    pending: Vec<u8>,
}

#[inline]
fn find_newline(bytes: &[u8]) -> Option<usize> {
    const LO: u64 = 0x0101_0101_0101_0101;
    const HI: u64 = 0x8080_8080_8080_8080;
    const LF: u64 = 0x0a0a_0a0a_0a0a_0a0a;

    let mut pos = 0usize;
    let mut chunks = bytes.chunks_exact(8);
    for chunk in &mut chunks {
        let [b0, b1, b2, b3, b4, b5, b6, b7] = *chunk else { continue };
        let word = u64::from_le_bytes([b0, b1, b2, b3, b4, b5, b6, b7]);
        let x = word ^ LF;
        let hit = x.wrapping_sub(LO) & !x & HI;
        if hit != 0 {
            return Some(
                pos.saturating_add(usize::try_from(hit.trailing_zeros() >> 3).unwrap_or(0)),
            );
        }
        pos = pos.saturating_add(8);
    }
    for (i, &b) in chunks.remainder().iter().enumerate() {
        if b == b'\n' {
            return Some(pos.saturating_add(i));
        }
    }
    None
}

impl LineSplitter {
    /// Adds `bytes` and returns every line they complete, in order.
    pub fn push(&mut self, bytes: &[u8]) -> Vec<Vec<u8>> {
        let mut lines = Vec::new();
        let mut start = 0usize;
        if !self.pending.is_empty() {
            let Some(offset) = find_newline(bytes) else {
                // `self.pending` is guaranteed to contain no newline; append in O(|bytes|)
                // without re-scanning buffered bytes.
                self.pending.extend_from_slice(bytes);
                return lines;
            };
            if let Some(prefix) = bytes.get(..offset) {
                self.pending.extend_from_slice(prefix);
            }
            lines.push(std::mem::take(&mut self.pending));
            start = offset.saturating_add(1);
        }
        while let Some(rest) = bytes.get(start..) {
            let Some(offset) = find_newline(rest) else {
                if !rest.is_empty() {
                    self.pending.extend_from_slice(rest);
                }
                break;
            };
            lines.push(rest.get(..offset).map(<[u8]>::to_vec).unwrap_or_default());
            start = start.saturating_add(offset).saturating_add(1);
        }
        lines
    }

    /// Bytes of a line that has not ended yet.
    pub fn pending_len(&self) -> usize {
        self.pending.len()
    }
}

#[cfg(test)]
#[path = "app_line_tests.rs"]
mod tests;
