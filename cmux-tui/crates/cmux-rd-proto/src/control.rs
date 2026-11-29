//! Typed `cmux.rd/1` control messages (JSON on the stream carrier's type-1
//! frames; rd change C7). One definition for every Rust host and viewer;
//! the Swift viewer's copy (`RemoteRdControl`) is pinned by the same golden
//! vectors (tests/vectors/control.json).

use serde::{Deserialize, Serialize};

use crate::SERVICE_DESKTOP;

fn default_service() -> String {
    SERVICE_DESKTOP.to_owned()
}

/// Control messages (JSON) on the stream.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum Control {
    /// Client to host, first message. Phase 1: the claims are trusted because the host
    /// listens only on the private VPC or overlay address; the link `hello` token replaces them.
    Hello {
        user: String,
        install: String,
        class: String,
        interactive: bool,
        udp_port: Option<u16>,
        max_datagram: usize,
        /// The per-launch session token (64 hex characters); see `token.rs`.
        #[serde(default)]
        token: Option<SecretHex>,
        /// The service this session is for (C1): `desktop` unless named.
        #[serde(default = "default_service")]
        service: String,
        /// Optional rd features the viewer supports (C1).
        #[serde(default)]
        caps: Vec<String>,
    },
    Start {
        key: String,
        mode: String,
    },
    Stop,
    Welcome {
        encoder: String,
        width: u32,
        height: u32,
        max_datagram: usize,
        carrier: String,
        /// The service the host routed this session to.
        service: String,
        /// The offered caps the host also supports.
        caps: Vec<String>,
    },
    Started {
        session: u64,
    },
    Refused {
        reason: String,
    },
    Ended {
        reason: String,
    },
    /// A message of the session's service (for example an `rb/1` message of
    /// the remote browser), carried on the rd control stream. rd never
    /// parses `body`; the source's carrier loop hands it to the service
    /// unchanged and refuses a `service` that is not the session's.
    Service {
        service: String,
        body: serde_json::Value,
    },
    /// Bulk flow control (rd change C5): the receiver of transfer
    /// `transfer` allows bytes before `offset`.
    BulkCredit {
        transfer: u64,
        offset: u64,
    },
    /// Opens stream `stream` (rd changes C3, C4, C6); sent only when welcome
    /// lists the `stream.open` cap. The viewer opens upstream media streams
    /// (`up_audio`, `up_video`, also with `up_media`) after the user's consent
    /// for that kind; the host answers `stream_opened` or `stream_refused`
    /// and sends nothing for a stream it did not open.
    StreamOpen {
        stream: u16,
        kind: StreamKind,
        /// `opus` for audio, `h264` for video.
        codec: String,
        /// A tile stream's surface stream (C3).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        of: Option<u16>,
    },
    /// The peer accepted `stream_open` for `stream`.
    StreamOpened {
        stream: u16,
    },
    /// The peer refused `stream_open` for `stream` (`caps`, `kind`, `codec`,
    /// `unsupported`, `in_use`, `too_many`).
    StreamRefused {
        stream: u16,
        reason: String,
    },
    /// Closes an opened stream (the viewer revoked the kind's consent, or the
    /// peer stops it); no answer.
    StreamClose {
        stream: u16,
    },
    /// Viewer to host, after `welcome` lists `link.udp`: a UDP media link
    /// (cmux-rd-link, Noise_XX) next to the stream. The offer rides the stream,
    /// which the carrier already authenticated, so the stream vouches for both
    /// keys. `session` is the link's Noise prologue; `key` is the viewer's link
    /// key (64 hex characters); `candidates` are `"<kind> <addr>"`.
    LinkOffer {
        session: String,
        key: String,
        #[serde(default)]
        candidates: Vec<String>,
    },
    /// Host to viewer: the host's link key; its candidates follow as `link_candidate`.
    LinkAnswer {
        key: String,
    },
    /// Either side: one more link candidate, `"<kind> <addr>"`.
    LinkCandidate {
        candidate: String,
    },
    /// Host to viewer: media datagrams now ride the link (`up`), or went back
    /// to the stream (`reason` says why). Control always stays on the stream.
    LinkState {
        up: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reason: Option<String>,
    },
    /// Host to viewer, with the `cursor` cap: one cursor shape, sent once before the first
    /// `CursorPos` that names it (`crate::cursor`). `rgba` is base64 of `width * height`
    /// premultiplied RGBA8 pixels, rows top first; the hotspot and size are stream pixels
    /// (the shape is as large as the remote screen shows it in the stream).
    CursorShape {
        shape: u32,
        width: u32,
        height: u32,
        hot_x: u32,
        hot_y: u32,
        rgba: String,
    },
    /// Either side, with the `clipboard.text` cap: the sender's clipboard text changed
    /// (`crate::clipboard`). `seq` grows per sender. A text whose JSON would not fit one
    /// control record travels in parts of one `seq`: `offset` is the UTF-8 byte offset of
    /// this part's `text` in the whole and `total` the whole text's UTF-8 length (at most
    /// [`crate::clipboard::MAX_CLIPBOARD_TEXT`]). Without them the message is the whole text.
    /// The host applies it only in a control session and sends its own only to one.
    Clipboard {
        seq: u64,
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        offset: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        total: Option<u64>,
        /// With the `clipboard.media` cap: `image/png` or `files`, and `text` is a slice of
        /// the base64 of the item ([`crate::clipboard::ClipboardItem::encode`]); absent for a text.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        kind: Option<String>,
    },
    /// Viewer to host, with the `view.resize` cap: the viewer's pane changed size while the
    /// session runs (sent once the person stops dragging, about 300 ms after the last change).
    /// `width` and `height` are the pane's pixels and `scale` its backing scale, as the offer's
    /// `a=cmux-rd-view-size` names them. A host that owns its desktop (a Linux host's virtual
    /// display) resizes it to the pane and answers `resized`; any other host ignores it.
    ViewSize {
        width: u32,
        height: u32,
        scale: u32,
    },
    /// Host to viewer, with the `view.resize` cap: the stream is now `width` x `height` stream
    /// pixels (it was the welcome's size, or the last `resized`); the next frame is a keyframe
    /// at that size. The viewer maps input and draws the picture at the new size.
    Resized {
        width: u32,
        height: u32,
    },
    Stats {
        kbps: u32,
        frames: u64,
        keyframes: u64,
        cpu_pct: f64,
        encode_ms_p50: f64,
        loss_pct: f64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        queue_frames: Option<usize>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        queue_datagrams: Option<usize>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        queue_dropped_frames: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        queue_dropped_datagrams: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        queue_dropped_replaced_frames: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        queue_dropped_replaced_datagrams: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        queue_dropped_evicted_for_protected_frames: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        queue_dropped_evicted_for_protected_datagrams: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        queue_dropped_rejected_protected_frames: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        queue_dropped_rejected_protected_datagrams: Option<u64>,
        /// Media datagrams the socket accepted (departure receipts) since the session began.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        departed_datagrams: Option<u64>,
        /// Their accepted socket payload bytes.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        departed_bytes: Option<u64>,
        /// Departure receipts lost to the bounded buffer: lost observations, not lost media.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        departure_overflows: Option<u64>,
        /// The encoder profile the last frame was encoded with (`standard` or `ultra`), as the
        /// encoder applied it, so a viewer labels the stream from it and never from what it
        /// asked for. Left out by a host too old to send it and by an encoder without an ultra
        /// mode (it cannot confirm one).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        encode_profile: Option<String>,
    },
}

/// What a stream carries (`stream_open`). A kind this build does not know
/// parses as `Unknown`, so a newer peer's message does not end the session.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StreamKind {
    Video,
    Audio,
    Tiles,
    Popup,
    /// Viewer to host: microphone (rd change C4).
    UpAudio,
    /// Viewer to host: camera or screen share (rd change C4).
    UpVideo,
    #[serde(other)]
    Unknown,
}

impl StreamKind {
    /// Media the viewer sends to the host.
    pub fn is_upstream(self) -> bool {
        matches!(self, Self::UpAudio | Self::UpVideo)
    }

    /// The codec a stream of this kind carries, if fixed.
    pub fn codec(self) -> Option<&'static str> {
        match self {
            Self::Audio | Self::UpAudio => Some("opus"),
            Self::Video | Self::Popup | Self::UpVideo => Some("h264"),
            Self::Tiles | Self::Unknown => None,
        }
    }
}

impl From<crate::clipboard::ClipboardPart> for Control {
    fn from(part: crate::clipboard::ClipboardPart) -> Self {
        let crate::clipboard::ClipboardPart { seq, text, offset, total, kind } = part;
        Self::Clipboard { seq, text, offset, total, kind }
    }
}

impl Control {
    /// The clipboard part this message carries, if it is a `clipboard` message.
    pub fn into_clipboard_part(self) -> Option<crate::clipboard::ClipboardPart> {
        match self {
            Self::Clipboard { seq, text, offset, total, kind } => {
                Some(crate::clipboard::ClipboardPart { seq, text, offset, total, kind })
            }
            _ => None,
        }
    }
}

/// A secret in a message; Debug never prints it.
#[derive(Clone, Serialize, Deserialize)]
#[serde(transparent)]
pub struct SecretHex(pub String);

impl std::fmt::Debug for SecretHex {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("<redacted>")
    }
}
