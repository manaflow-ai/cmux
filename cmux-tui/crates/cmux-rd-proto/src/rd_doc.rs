//! The cmux.rd/1 offer and answer documents a hub session's signaling carries (the Mac's
//! `MacScreenRdDocument`, the hub host's `rd_doc`), the fingerprint both sides sign, and a
//! session's ICE servers as `cmux-rd serve` and `cmux rd connect` take them.

use std::fmt::Write as _;

#[cfg(feature = "serde")]
use serde::{Deserialize, Serialize};
#[cfg(feature = "serde")]
use serde_json::Value;

pub const HEADER: &str = "cmux.rd/1";
pub const KEY_PREFIX: &str = "cmux-rd-key ";

#[derive(Debug, Clone, Default, PartialEq)]
#[cfg_attr(feature = "serde", derive(Serialize, Deserialize))]
#[cfg_attr(feature = "serde", serde(default))]
pub struct RdDocument {
    /// The sender's session key (64 lowercase hex).
    pub key: String,
    pub candidates: Vec<String>,
    pub display: Option<i64>,
    /// Offer: the display to show by CGDirectDisplayID (a run's screen link); wins over `display`.
    pub display_id: Option<u32>,
    pub max_width: Option<u32>,
    pub max_fps: Option<u32>,
    /// Offer: the highest bitrate the stream may use, in kbit/s (nil: the host's own cap).
    pub max_kbps: Option<u32>,
    /// Offer: whether the stream shows the cursor (nil: it does, as it always has).
    pub cursor: Option<bool>,
    /// The screen-share profile the viewer asks for (`standard` or `ultra`, the person's
    /// choice); the host runs standard when it is absent or unknown.
    pub encode_profile: Option<String>,
    pub displays: Vec<(u32, u32)>,
    pub current_display: Option<usize>,
    /// Answer: each display's CGDirectDisplayID, in `displays` order (macOS hosts).
    pub display_ids: Vec<u32>,
    /// Offer: one window to show instead of a display (a CGWindowID on macOS, an X window id on
    /// Linux): the app pane. The host streams that window alone and drives its app in the
    /// background (cmux-rd-host `mac/input.rs` `Route::Window`). A host that predates it shows
    /// the display.
    pub window: Option<u32>,
    /// Answer: the windows the viewer may pick one of (the serve line's `windows`), one
    /// `a=cmux-rd-window-offer:` line each. An older viewer ignores them.
    pub windows: Vec<DocWindow>,
}

/// One window a viewer may pick: its id, its size in pixels and its title.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
#[cfg_attr(feature = "serde", derive(Serialize, Deserialize))]
pub struct DocWindow {
    pub id: u32,
    pub width: u32,
    pub height: u32,
    pub title: String,
}

#[inline]
fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b.wrapping_sub(b'0')),
        b'a'..=b'f' => Some(b.wrapping_sub(b'a').wrapping_add(10)),
        b'A'..=b'F' => Some(b.wrapping_sub(b'A').wrapping_add(10)),
        _ => None,
    }
}

fn push_doc_window(out: &mut String, win: &DocWindow) {
    let _ = write!(out, "{} {}x{} ", win.id, win.width, win.height);
    let title = win.title.as_str();
    let bytes = title.as_bytes();
    let mut start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        let esc = match b {
            b'%' => "%25",
            b'\r' => "%0D",
            b'\n' => "%0A",
            _ => continue,
        };
        if let Some(seg) = title.get(start..i) {
            out.push_str(seg);
        }
        out.push_str(esc);
        start = i.saturating_add(1);
    }
    if let Some(tail) = title.get(start..) {
        out.push_str(tail);
    }
}

impl DocWindow {
    /// `ID WxH TITLE`, the title percent-encoded (a line holds no CR, LF or `%` unescaped).
    pub fn text(&self) -> String {
        let mut out = String::with_capacity(self.title.len().saturating_add(24));
        push_doc_window(&mut out, self);
        out
    }

    pub fn parse(text: &str) -> Option<Self> {
        let mut parts = text.splitn(3, ' ');
        let id = parts.next()?.parse().ok()?;
        let (w, h) = parts.next()?.split_once('x')?;
        let raw = parts.next().unwrap_or("");
        let title = if let Some(first_pct) = raw.as_bytes().iter().position(|&b| b == b'%') {
            let raw_bytes = raw.as_bytes();
            let mut bytes = Vec::with_capacity(raw_bytes.len());
            if let Some(prefix) = raw_bytes.get(..first_pct) {
                bytes.extend_from_slice(prefix);
            }
            let mut i = first_pct;
            while let Some(&b) = raw_bytes.get(i) {
                if b == b'%' {
                    let hi = hex_nibble(*raw_bytes.get(i.saturating_add(1))?)?;
                    let lo = hex_nibble(*raw_bytes.get(i.saturating_add(2))?)?;
                    bytes.push((hi << 4) | lo);
                    i = i.saturating_add(3);
                } else {
                    let next = raw_bytes
                        .get(i..)
                        .and_then(|s| s.iter().position(|&c| c == b'%'))
                        .map_or(raw_bytes.len(), |off| i.saturating_add(off));
                    if let Some(seg) = raw_bytes.get(i..next) {
                        bytes.extend_from_slice(seg);
                    }
                    i = next;
                }
            }
            String::from_utf8(bytes).ok()?
        } else {
            raw.to_owned()
        };
        Some(Self { id, width: w.parse().ok()?, height: h.parse().ok()?, title })
    }
}

impl RdDocument {
    pub fn text(&self) -> String {
        let cap = 128usize
            .saturating_add(self.candidates.len().saturating_mul(64))
            .saturating_add(self.windows.len().saturating_mul(64));
        let mut out = String::with_capacity(cap);
        let _ = write!(out, "{HEADER}\r\na=fingerprint:{KEY_PREFIX}{}\r\n", self.key);
        for c in &self.candidates {
            out.push_str("a=cmux-rd-candidate:");
            out.push_str(c);
            out.push_str("\r\n");
        }
        if let Some(d) = self.display {
            let _ = write!(out, "a=cmux-rd-display:{d}\r\n");
        }
        if let Some(id) = self.display_id {
            let _ = write!(out, "a=cmux-rd-display-id:{id}\r\n");
        }
        if let Some(w) = self.max_width {
            let _ = write!(out, "a=cmux-rd-max-width:{w}\r\n");
        }
        if let Some(f) = self.max_fps {
            let _ = write!(out, "a=cmux-rd-max-fps:{f}\r\n");
        }
        if let Some(k) = self.max_kbps {
            let _ = write!(out, "a=cmux-rd-max-kbps:{k}\r\n");
        }
        if let Some(c) = self.cursor {
            let _ = write!(out, "a=cmux-rd-cursor:{}\r\n", u8::from(c));
        }
        if let Some(p) = &self.encode_profile {
            out.push_str("a=cmux-rd-encode-profile:");
            out.push_str(p);
            out.push_str("\r\n");
        }
        if !self.displays.is_empty() {
            out.push_str("a=cmux-rd-displays:");
            for (i, (w, h)) in self.displays.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                let _ = write!(out, "{w}x{h}");
            }
            out.push_str("\r\n");
        }
        if !self.display_ids.is_empty() {
            out.push_str("a=cmux-rd-display-ids:");
            for (i, id) in self.display_ids.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                let _ = write!(out, "{id}");
            }
            out.push_str("\r\n");
        }
        if let Some(c) = self.current_display {
            let _ = write!(out, "a=cmux-rd-current:{c}\r\n");
        }
        if let Some(w) = self.window {
            let _ = write!(out, "a=cmux-rd-window:{w}\r\n");
        }
        for w in &self.windows {
            out.push_str("a=cmux-rd-window-offer:");
            push_doc_window(&mut out, w);
            out.push_str("\r\n");
        }
        out
    }

    /// A cmux.rd/1 document, or None (a WebRTC SDP, or a malformed key).
    pub fn parse(text: &str) -> Option<Self> {
        let mut lines = text.lines().map(str::trim);
        if lines.next()? != HEADER {
            return None;
        }
        let mut doc = RdDocument::default();
        let mut key = None;
        for line in lines {
            let Some(rest) = line.strip_prefix("a=") else { continue };
            let Some((name, value)) = rest.split_once(':') else { continue };
            match name {
                "fingerprint" => key = value.strip_prefix(KEY_PREFIX).map(str::to_owned),
                "cmux-rd-candidate" => doc.candidates.push(value.to_owned()),
                "cmux-rd-display" => doc.display = value.parse().ok(),
                "cmux-rd-display-id" => doc.display_id = value.parse().ok(),
                "cmux-rd-display-ids" => {
                    doc.display_ids = value.split(',').filter_map(|s| s.parse().ok()).collect();
                }
                "cmux-rd-max-width" => doc.max_width = value.parse().ok(),
                "cmux-rd-max-fps" => doc.max_fps = value.parse().ok(),
                "cmux-rd-max-kbps" => doc.max_kbps = value.parse().ok(),
                "cmux-rd-cursor" => {
                    doc.cursor = match value {
                        "0" => Some(false),
                        "1" => Some(true),
                        _ => None,
                    };
                }
                "cmux-rd-encode-profile" => doc.encode_profile = Some(value.to_owned()),
                "cmux-rd-current" => doc.current_display = value.parse().ok(),
                "cmux-rd-window" => doc.window = value.parse().ok().filter(|&id: &u32| id != 0),
                "cmux-rd-window-offer" => doc.windows.extend(DocWindow::parse(value)),
                "cmux-rd-displays" => {
                    doc.displays = value
                        .split(',')
                        .filter_map(|s| {
                            let (w, h) = s.split_once('x')?;
                            Some((w.parse().ok()?, h.parse().ok()?))
                        })
                        .collect();
                }
                _ => {}
            }
        }
        let key = key?;
        if key.len() != 64 || !key.bytes().all(|b| b.is_ascii_hexdigit()) {
            return None;
        }
        doc.key = key.to_ascii_lowercase();
        Some(doc)
    }
}

/// The values of an SDP's `a=fingerprint:` lines, in order, joined with `,`.
pub fn fingerprint_of(sdp: &str) -> Option<String> {
    let mut out = String::new();
    let mut count = 0usize;
    for line in sdp.lines() {
        if let Some(val) = line.trim().strip_prefix("a=fingerprint:") {
            if count > 0 {
                out.push(',');
            }
            out.push_str(val.trim());
            count = count.saturating_add(1);
        }
    }
    (count > 0).then_some(out)
}

/// The bytes an `fpSig` signs: `"<sid>|<role>|<fingerprint>"`, `role` the signer's.
pub fn fingerprint_message(session: &str, role: &str, fingerprint: &str) -> Vec<u8> {
    let cap = session
        .len()
        .saturating_add(role.len())
        .saturating_add(fingerprint.len())
        .saturating_add(2);
    let mut out = Vec::with_capacity(cap);
    out.extend_from_slice(session.as_bytes());
    out.push(b'|');
    out.extend_from_slice(role.as_bytes());
    out.push(b'|');
    out.extend_from_slice(fingerprint.as_bytes());
    out
}

/// How a TURN relay is reached: `turn:` over UDP, `turn:..?transport=tcp`, or `turns:` (TLS).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[cfg_attr(feature = "serde", derive(Serialize, Deserialize))]
#[cfg_attr(feature = "serde", serde(rename_all = "lowercase"))]
pub enum TurnTransport {
    #[default]
    Udp,
    Tcp,
    Tls,
}

impl TurnTransport {
    pub fn is_udp(&self) -> bool {
        *self == TurnTransport::Udp
    }
}

/// One TURN relay as `cmux-rd serve` takes it. `transport` is left out for UDP, so a
/// UDP relay reads as it always has.
#[derive(Debug, Clone, PartialEq)]
#[cfg_attr(feature = "serde", derive(Serialize, Deserialize))]
pub struct Turn {
    pub addr: String,
    pub username: String,
    pub password: String,
    #[cfg_attr(feature = "serde", serde(default, skip_serializing_if = "TurnTransport::is_udp"))]
    pub transport: TurnTransport,
}

/// The ticket's ICE servers (`[{urls, username?, credential?}]`) as STUN addresses and
/// TURN relays: every UDP relay first, then the TCP and TLS (`turns:`) ones, which are
/// the only way through a network that blocks UDP. The link reaches all three
/// (cmux-rd-link `TurnTransport`); a caller that speaks UDP TURN alone takes [`udp_only`].
#[cfg(feature = "serde")]
pub fn servers(ice: &Value) -> (Vec<String>, Vec<Turn>) {
    let (mut stun, mut turn) = (Vec::new(), Vec::new());
    let address = |s: &str| {
        if s.is_empty() {
            String::new()
        } else if s.contains(':') {
            s.to_owned()
        } else {
            format!("{s}:3478")
        }
    };
    for server in ice.as_array().into_iter().flatten() {
        let urls: Vec<&str> = match &server["urls"] {
            Value::String(s) => vec![s.as_str()],
            Value::Array(a) => a.iter().filter_map(Value::as_str).collect(),
            _ => Vec::new(),
        };
        for url in urls {
            let (base, query) = url.split_once('?').unwrap_or((url, ""));
            if let Some(host) = base.strip_prefix("stun:") {
                let a = address(host);
                if !a.is_empty() && !stun.contains(&a) {
                    stun.push(a);
                }
            } else if let Some((host, transport)) = base
                .strip_prefix("turns:")
                .map(|h| (h, TurnTransport::Tls))
                .or_else(|| base.strip_prefix("turn:").map(|h| (h, TurnTransport::Udp)))
            {
                let (Some(user), Some(pass)) =
                    (server["username"].as_str(), server["credential"].as_str())
                else {
                    continue;
                };
                let tcp = query.split('&').any(|q| q.eq_ignore_ascii_case("transport=tcp"));
                let transport = match transport {
                    TurnTransport::Udp if tcp => TurnTransport::Tcp,
                    t => t,
                };
                let addr = match transport {
                    TurnTransport::Tls if !host.contains(':') => format!("{host}:5349"),
                    _ => address(host),
                };
                let relay = Turn { addr, username: user.into(), password: pass.into(), transport };
                if !host.is_empty() && !turn.contains(&relay) {
                    turn.push(relay);
                }
            }
        }
    }
    // UDP first, then TCP, then TLS; the ticket's order within each.
    turn.sort_by_key(|t| t.transport as u8);
    (stun, turn)
}

/// The UDP relays of [`servers`], the ones the link can allocate on today.
pub fn udp_only(turn: &[Turn]) -> Vec<Turn> {
    turn.iter().filter(|t| t.transport.is_udp()).cloned().collect()
}

/// Whether a link path kind goes through a relay (the hub's `path` report).
pub fn is_relayed(kind: &str) -> bool {
    matches!(kind, "turn_relay" | "do_relay" | "via_cloud_region")
}

#[cfg(all(test, feature = "serde"))]
#[path = "rd_doc_tests.rs"]
mod tests;
