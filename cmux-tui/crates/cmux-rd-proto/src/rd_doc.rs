//! The cmux.rd/1 offer and answer documents a hub session's signaling carries (the Mac's
//! `MacScreenRdDocument`, the hub host's `rd_doc`), the fingerprint both sides sign, and a
//! session's ICE servers as `cmux-rd serve` and `cmux rd connect` take them.

use serde::{Deserialize, Serialize};
use serde_json::Value;

pub const HEADER: &str = "cmux.rd/1";
pub const KEY_PREFIX: &str = "cmux-rd-key ";

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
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
    /// Offer: the viewer's pane, so a host that owns a virtual display sizes it to the pane
    /// (`a=cmux-rd-view-size:2880x1800@2`); a host that does not fits its picture as before.
    pub view_size: Option<ViewSize>,
}

/// A viewer pane's size in pixels and its backing scale (`2880x1800@2`: 1440 x 900 points).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ViewSize {
    pub width: u32,
    pub height: u32,
    pub scale: u32,
}

impl ViewSize {
    /// `WxH@S`, or `WxH` (scale 1); None for anything else.
    pub fn parse(text: &str) -> Option<ViewSize> {
        let (size, scale) = match text.trim().split_once('@') {
            Some((size, scale)) => (size, scale.parse().ok()?),
            None => (text.trim(), 1),
        };
        let (w, h) = size.split_once('x')?;
        Some(ViewSize { width: w.parse().ok()?, height: h.parse().ok()?, scale })
    }
}

impl std::fmt::Display for ViewSize {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}x{}@{}", self.width, self.height, self.scale)
    }
}

impl RdDocument {
    pub fn text(&self) -> String {
        let mut lines = vec![HEADER.to_owned(), format!("a=fingerprint:{KEY_PREFIX}{}", self.key)];
        lines.extend(self.candidates.iter().map(|c| format!("a=cmux-rd-candidate:{c}")));
        if let Some(d) = self.display {
            lines.push(format!("a=cmux-rd-display:{d}"));
        }
        if let Some(id) = self.display_id {
            lines.push(format!("a=cmux-rd-display-id:{id}"));
        }
        if let Some(w) = self.max_width {
            lines.push(format!("a=cmux-rd-max-width:{w}"));
        }
        if let Some(f) = self.max_fps {
            lines.push(format!("a=cmux-rd-max-fps:{f}"));
        }
        if let Some(k) = self.max_kbps {
            lines.push(format!("a=cmux-rd-max-kbps:{k}"));
        }
        if let Some(c) = self.cursor {
            lines.push(format!("a=cmux-rd-cursor:{}", u8::from(c)));
        }
        if let Some(p) = &self.encode_profile {
            lines.push(format!("a=cmux-rd-encode-profile:{p}"));
        }
        if let Some(v) = self.view_size {
            lines.push(format!("a=cmux-rd-view-size:{v}"));
        }
        if !self.displays.is_empty() {
            let sizes: Vec<String> =
                self.displays.iter().map(|(w, h)| format!("{w}x{h}")).collect();
            lines.push(format!("a=cmux-rd-displays:{}", sizes.join(",")));
        }
        if !self.display_ids.is_empty() {
            let ids: Vec<String> = self.display_ids.iter().map(u32::to_string).collect();
            lines.push(format!("a=cmux-rd-display-ids:{}", ids.join(",")));
        }
        if let Some(c) = self.current_display {
            lines.push(format!("a=cmux-rd-current:{c}"));
        }
        lines.join("\r\n") + "\r\n"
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
                "cmux-rd-view-size" => doc.view_size = ViewSize::parse(value),
                "cmux-rd-current" => doc.current_display = value.parse().ok(),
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
    let values: Vec<&str> = sdp
        .lines()
        .filter_map(|l| l.trim().strip_prefix("a=fingerprint:"))
        .map(str::trim)
        .collect();
    (!values.is_empty()).then(|| values.join(","))
}

/// The bytes an `fpSig` signs: `"<sid>|<role>|<fingerprint>"`, `role` the signer's.
pub fn fingerprint_message(session: &str, role: &str, fingerprint: &str) -> Vec<u8> {
    format!("{session}|{role}|{fingerprint}").into_bytes()
}

/// How a TURN relay is reached: `turn:` over UDP, `turn:..?transport=tcp`, or `turns:` (TLS).
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Default)]
#[serde(rename_all = "lowercase")]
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
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct Turn {
    pub addr: String,
    pub username: String,
    pub password: String,
    #[serde(default, skip_serializing_if = "TurnTransport::is_udp")]
    pub transport: TurnTransport,
}

/// The ticket's ICE servers (`[{urls, username?, credential?}]`) as STUN addresses and
/// TURN relays: every UDP relay first, then the TCP and TLS (`turns:`) ones, which are
/// the only way through a network that blocks UDP. The link reaches all three
/// (cmux-rd-link `TurnTransport`); a caller that speaks UDP TURN alone takes [`udp_only`].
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

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const KEY: &str = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";

    #[test]
    fn documents_round_trip_like_the_mac() {
        let doc = RdDocument {
            key: KEY.into(),
            candidates: vec!["host 10.0.0.2:5000".into()],
            display: Some(1),
            max_width: Some(1920),
            max_fps: Some(60),
            max_kbps: Some(5_000),
            cursor: Some(false),
            encode_profile: Some("ultra".into()),
            displays: vec![(2560, 1440)],
            current_display: Some(0),
            display_id: Some(17),
            display_ids: vec![1, 17],
            view_size: Some(ViewSize { width: 2880, height: 1800, scale: 2 }),
        };
        assert!(doc.text().contains("\r\na=cmux-rd-encode-profile:ultra\r\n"));
        assert!(doc.text().contains("\r\na=cmux-rd-view-size:2880x1800@2\r\n"));
        let plain = Some(ViewSize { width: 1920, height: 1080, scale: 1 });
        assert_eq!(ViewSize::parse("1920x1080"), plain, "no scale: 1x");
        assert_eq!(ViewSize::parse("1920x"), None);
        let text = doc.text();
        assert!(text.contains("a=cmux-rd-display-id:17\r\n"));
        assert!(text.contains("a=cmux-rd-display-ids:1,17\r\n"));
        assert!(text.contains("a=cmux-rd-max-kbps:5000\r\n"));
        assert!(text.contains("a=cmux-rd-cursor:0\r\n"));
        assert!(text.starts_with("cmux.rd/1\r\na=fingerprint:cmux-rd-key 0011"));
        assert_eq!(RdDocument::parse(&text), Some(doc));
        assert_eq!(fingerprint_of(&text).as_deref(), Some(format!("cmux-rd-key {KEY}").as_str()));
    }

    #[test]
    fn customize_wishes_round_trip_and_unset_ones_stay_out() {
        let shown = RdDocument { key: KEY.into(), cursor: Some(true), ..RdDocument::default() };
        assert!(shown.text().contains("a=cmux-rd-cursor:1\r\n"));
        assert_eq!(RdDocument::parse(&shown.text()), Some(shown));
        // Today's offer: no bitrate cap and no cursor line, so an older host reads the same.
        let plain = RdDocument { key: KEY.into(), ..RdDocument::default() }.text();
        assert!(!plain.contains("max-kbps") && !plain.contains("cmux-rd-cursor"));
        // A value this side does not know is no wish, not a wrong one.
        let odd = format!("{plain}a=cmux-rd-cursor:yes\r\na=cmux-rd-max-kbps:-3\r\n");
        let parsed = RdDocument::parse(&odd).unwrap();
        assert_eq!((parsed.cursor, parsed.max_kbps), (None, None));
    }

    #[test]
    fn webrtc_offers_and_bad_keys_are_not_documents() {
        assert!(RdDocument::parse("v=0\r\na=fingerprint:sha-256 AB:CD\r\n").is_none());
        assert!(RdDocument::parse("cmux.rd/1\r\na=fingerprint:cmux-rd-key 1234\r\n").is_none());
        assert!(RdDocument::parse("cmux.rd/1\r\n").is_none());
    }

    #[test]
    fn ice_servers_keep_udp_relays_first_then_tcp_and_tls() {
        let ice = json!([
            {"urls": ["turns:turn.example:443?transport=tcp", "stun:stun.example",
                      "turn:turn.example:443?transport=tcp", "turn:turn.example:3478?transport=udp",
                      "turns:tls.example"],
             "username": "u", "credential": "p"},
            {"urls": "stun:stun.example:3478"},
            {"urls": "turn:nocreds.example"}
        ]);
        let (stun, turn) = servers(&ice);
        assert_eq!(stun, vec!["stun.example:3478"]);
        let relay = |addr: &str, transport| Turn {
            addr: addr.into(),
            username: "u".into(),
            password: "p".into(),
            transport,
        };
        assert_eq!(
            turn,
            vec![
                relay("turn.example:3478", TurnTransport::Udp),
                relay("turn.example:443", TurnTransport::Tcp),
                relay("turn.example:443", TurnTransport::Tls),
                relay("tls.example:5349", TurnTransport::Tls),
            ]
        );
        assert_eq!(udp_only(&turn), vec![relay("turn.example:3478", TurnTransport::Udp)]);
        // A UDP relay serializes exactly as before; the others name their transport.
        assert_eq!(
            serde_json::to_value(&turn[0]).unwrap(),
            json!({"addr": "turn.example:3478", "username": "u", "password": "p"})
        );
        assert_eq!(serde_json::to_value(&turn[2]).unwrap()["transport"], "tls");
    }
}
