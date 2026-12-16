//! The signaling WebSocket (PROTOCOL.md "Signaling WebSocket"): JSON text
//! frames for hello, presence, signal and error. (The binary WireGuard relay
//! frames are retired: a tunnel without a UDP path uses TURN over TLS.)
//! One task owns the socket; envelopes are routed to the dial or
//! answer that owns their `sessionId`. The first signal of a new session
//! (`webrtc-offer`, `wg-init`) opens that session's subscription atomically
//! and is handed to [`SignalingClient::next_session`] (a Mac answering
//! dials), so trickled signals that follow it are never lost. Other signals
//! for unknown sessions are dropped.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};

use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use tokio::sync::{broadcast, mpsc};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

use crate::send_queue::{SendQueue, Signal};

/// A Mac as the backend reports it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MacPresence {
    pub device_id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub online: bool,
    #[serde(default)]
    pub last_seen_at: Option<serde_json::Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner_user_id: Option<String>,
}

/// `payload` of a `signal` message, tagged by `kind`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind")]
pub enum SignalPayload {
    #[serde(rename = "webrtc-offer")]
    WebrtcOffer {
        sdp: String,
        /// Link lanes this side supports beyond the main stream (PROTOCOL.md
        /// "Lanes"); absent from older peers.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        lanes: Vec<String>,
        /// A media session for the WireGuard link with this session id
        /// (PROTOCOL.md "Media session"): a peer connection that carries
        /// only the media lane, beside that link. Absent: the offer starts a
        /// link of its own.
        #[serde(rename = "mediaFor", default, skip_serializing_if = "Option::is_none")]
        media_for: Option<String>,
    },
    #[serde(rename = "webrtc-answer")]
    WebrtcAnswer {
        sdp: String,
        /// Link lanes this side supports beyond the main stream (PROTOCOL.md
        /// "Lanes"); absent from older peers.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        lanes: Vec<String>,
    },
    #[serde(rename = "webrtc-ice")]
    WebrtcIce {
        candidate: String,
        #[serde(rename = "sdpMid", default)]
        sdp_mid: Option<String>,
        #[serde(rename = "sdpMLineIndex", default)]
        sdp_m_line_index: Option<u16>,
    },
    #[serde(rename = "wg-init")]
    WgInit {
        #[serde(rename = "publicKey")]
        public_key: String,
        endpoints: Vec<String>,
        #[serde(rename = "overlayIP")]
        overlay_ip: String,
        /// Link lanes this side supports beyond the main stream (PROTOCOL.md
        /// "Lanes"); absent from older peers.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        lanes: Vec<String>,
        /// Which of `endpoints` are the dialer's TURN relayed addresses. The
        /// Mac sends plain UDP to them like any endpoint, so only this tells
        /// it that such a route is TURN, not direct (its path label); absent
        /// from older phones.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        relayed: Vec<String>,
        /// Which of `relayed` reach their TURN server over TCP or TLS (the
        /// path label `turn-tls`); absent from older phones.
        #[serde(rename = "relayedTls", default, skip_serializing_if = "Vec::is_empty")]
        relayed_tls: Vec<String>,
        /// The WireGuard protocol version ([`WG_VERSION`]); absent (0) from
        /// older peers, which still send relay frames and their marker.
        #[serde(default, skip_serializing_if = "is_zero")]
        version: u32,
        /// cmux's WebSocket relay (PROTOCOL.md "WebSocket relay"):
        /// [`RELAY_READY`] when this side can join it, [`RELAY_NOW`] when it
        /// joins at once (it has no other path); absent from older peers,
        /// which never join.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        relay: Option<String>,
    },
    #[serde(rename = "wg-resp")]
    WgResp {
        #[serde(rename = "publicKey")]
        public_key: String,
        endpoints: Vec<String>,
        #[serde(rename = "overlayIP")]
        overlay_ip: String,
        /// Link lanes this side supports beyond the main stream (PROTOCOL.md
        /// "Lanes"); absent from older peers.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        lanes: Vec<String>,
        /// Which of `endpoints` are the Mac's own TURN relayed addresses (a
        /// Mac whose network blocks UDP allocates one); absent otherwise.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        relayed: Vec<String>,
        /// Which of `relayed` reach their TURN server over TCP or TLS.
        #[serde(rename = "relayedTls", default, skip_serializing_if = "Vec::is_empty")]
        relayed_tls: Vec<String>,
        /// The WireGuard protocol version ([`WG_VERSION`]); absent (0) from
        /// older Macs.
        #[serde(default, skip_serializing_if = "is_zero")]
        version: u32,
        /// As in `wg-init`: [`RELAY_READY`] or [`RELAY_NOW`]; absent from
        /// older Macs.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        relay: Option<String>,
    },
    /// A WireGuard side's new endpoints after a roam (or a new TURN
    /// allocation), the same announcement it sends inside the tunnel
    /// (PROTOCOL.md "WireGuard roaming"), so it arrives even when the peer
    /// cannot receive from the new address yet (a NAT that filters by
    /// address). Older peers ignore it.
    #[serde(rename = "wg-endpoints")]
    WgEndpoints {
        generation: u64,
        endpoints: Vec<String>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        relayed: Vec<String>,
        #[serde(rename = "relayedTls", default, skip_serializing_if = "Vec::is_empty")]
        relayed_tls: Vec<String>,
    },
    /// A Tailscale-only dial (PROTOCOL.md "Tailscale-only links"): the
    /// phone's one-session token (32 bytes, hex) that the Mac checks on the
    /// TCP connection's hello. Older Macs ignore it (an unknown kind).
    #[serde(rename = "tailnet-init")]
    TailnetInit {
        token: String,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        lanes: Vec<String>,
    },
    /// The Mac's answer to `tailnet-init`: `ip:port` of the one-session TCP
    /// listener on each of its tailnet addresses.
    #[serde(rename = "tailnet-resp")]
    TailnetResp {
        endpoints: Vec<String>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        lanes: Vec<String>,
    },
    /// This side joined cmux's WebSocket relay for the session (PROTOCOL.md
    /// "WebSocket relay"): its datagrams no longer reach the peer any other
    /// way, so the peer joins too. Sent only to a peer that offered the
    /// relay (`relay` in its `wg-init` / `wg-resp`).
    #[serde(rename = "wg-relay")]
    WgRelay {},
    #[serde(rename = "bye")]
    Bye {
        #[serde(default)]
        reason: String,
    },
}

/// One `signal` message.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SignalEnvelope {
    pub to: String,
    pub from: String,
    pub session_id: String,
    pub payload: SignalPayload,
    /// Stamped by the backend on forwarded signals: the Stack user id of the
    /// sender. Clients never set it (the backend overwrites it).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_user_id: Option<String>,
    /// Stamped by the backend on forwarded `wg-*` signals (API 0.17.0): this
    /// device's own ticket for the session's WebSocket relay, which a relay
    /// join presents (PROTOCOL.md "WebSocket relay"). Clients never set it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub relay_ticket: Option<String>,
}

/// One sealed reply the backend held for this Mac (PROTOCOL.md "Reply
/// mailbox"). `from` is the phone the backend verified as the sender.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MailboxItem {
    pub id: String,
    pub from: String,
    pub sealed: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<u64>,
}

/// The Mac's answer for one mailbox item.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MailboxResult {
    pub id: String,
    pub applied: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// The Mac's identity signature over the outcome (`cmux-mobile-mailbox-ack-v1
    /// \0 mac \0 id \0 1|0 \0 reason`), so the phone can tell the backend did not
    /// make it up (API 0.14.0).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sig: Option<String>,
}

/// Every JSON message on the socket.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum SignalMessage {
    Hello {
        you: String,
        #[serde(default)]
        macs: Vec<MacPresence>,
    },
    Presence {
        mac: MacPresence,
    },
    Signal(SignalEnvelope),
    /// Backend → Mac: sealed replies held for it (API 0.13.0).
    Mailbox {
        items: Vec<MailboxItem>,
    },
    /// Mac → backend: what became of each mailbox item.
    #[serde(rename = "mailbox_ack")]
    MailboxAck {
        results: Vec<MailboxResult>,
    },
    /// Mac → backend: why this Mac is about to let go (PROTOCOL.md "Why a Mac is offline"):
    /// one of [`OFFLINE_REASONS`].
    #[serde(rename = "going_offline")]
    GoingOffline {
        reason: String,
    },
    /// Backend → Mac: the backend kept `reason` for this Mac (null: a word it does not know, so
    /// nothing was kept). The answer to `going_offline`.
    #[serde(rename = "offline_noted")]
    OfflineNoted {
        #[serde(default)]
        reason: Option<String>,
    },
    Error {
        code: String,
        #[serde(default)]
        message: String,
        #[serde(default, rename = "sessionId")]
        session_id: Option<String>,
    },
    /// Backend → Mac (capability [`CHIEF_PHONE_CAPABILITY`]): the owner is calling their Chief's
    /// phone number; join the call room at `roomUrl?ticket=<ticket>` (PROTOCOL.md "Chief phone").
    #[serde(rename = "chief_call")]
    ChiefCall(ChiefCall),
    /// Backend → Mac: voicemails left while this Mac was offline wait for it (sent after `hello`).
    #[serde(rename = "chief_voicemail")]
    ChiefVoicemail {
        #[serde(default)]
        waiting: u32,
    },
}

/// The capability a Mac lists when it registers (`POST /v1/devices` `capabilities`) to take calls
/// to its owner's Chief phone number; a Mac without it counts as offline for calls.
pub const CHIEF_PHONE_CAPABILITY: &str = "chief-phone-v1";

/// One `chief_call` frame.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChiefCall {
    pub call_id: String,
    pub ticket: String,
    pub room_url: String,
    /// The caller's number, masked (`+1•••••1234`).
    #[serde(default)]
    pub from_masked: String,
    /// When the carrier rang, as the backend sends it (Unix milliseconds or RFC 3339).
    #[serde(default)]
    pub started_at: Option<serde_json::Value>,
}

/// A Chief phone frame for the Mac ([`SignalingClient::next_chief_phone`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChiefPhoneSignal {
    Call(ChiefCall),
    Voicemail { waiting: u32 },
}

/// `relay` in `wg-init` / `wg-resp`: this side can join cmux's WebSocket
/// relay (PROTOCOL.md "WebSocket relay") when nothing else reaches the peer.
pub const RELAY_READY: &str = "ready";
/// `relay`: this side joins the relay at once, since it has no other path
/// (no plain UDP and no TURN allocation); the peer joins too, without
/// waiting for its own paths to fail.
pub const RELAY_NOW: &str = "now";

/// The WireGuard protocol version this side speaks (`version` in `wg-init`
/// and `wg-resp`, PROTOCOL.md):
///
/// - 0 (absent): sends WireGuard datagrams through the backend relay frames
///   until the peer's relay marker confirms a direct route;
/// - 2: never sends relay frames; confirms routes with an in-tunnel `reach`
///   message, and may offer TURN relayed addresses reached over TCP or TLS.
///
/// A side treats a version-0 peer's authenticated datagrams as the
/// confirmation, since that peer's marker can no longer arrive.
pub const WG_VERSION: u32 = 2;

fn is_zero(value: &u32) -> bool {
    *value == 0
}

/// A session a peer started: its first signal and the subscription that
/// receives everything after it.
#[derive(Debug)]
pub struct IncomingSession {
    pub first: SignalEnvelope,
    pub events: mpsc::UnboundedReceiver<SessionEvent>,
}

/// What a session subscription receives.
#[derive(Debug, Clone)]
#[allow(clippy::large_enum_variant)] // rare events; boxing buys nothing
pub enum SessionEvent {
    Signal(SignalEnvelope),
    /// The signaling socket closed.
    Disconnected,
}

/// Events not owned by any session: hello, presence, errors, and signals of
/// sessions nobody subscribed to.
#[derive(Debug, Clone)]
pub enum SignalingEvent {
    Hello {
        you: String,
        macs: Vec<MacPresence>,
    },
    Presence(MacPresence),
    /// Sealed replies the backend held for this device (a Mac).
    Mailbox(Vec<MailboxItem>),
    /// A backend refusal; `session_id` names the session it concerns, when
    /// the backend says.
    Error {
        code: String,
        message: String,
        session_id: Option<String>,
    },
    /// The backend's answer to [`SignalingClient::going_offline`]: `Some(reason)` kept, `None`
    /// not (a word it does not know, or a Worker that predates the frame).
    OfflineNoted(Option<String>),
    Disconnected(String),
}

/// Why a Mac lets go (PROTOCOL.md "Why a Mac is offline"): cmux quit, the Mac goes to sleep,
/// iPhone connections turned off, the account signed out. The backend keeps only these.
pub const OFFLINE_REASONS: [&str; 4] = ["quit", "sleep", "connections_off", "signed_out"];

/// What became of a [`SignalingClient::going_offline`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OfflineNote {
    /// The backend kept the reason: phones see it once this socket closes (at once for `sleep`).
    Noted(String),
    /// The backend answered but kept nothing: a word it does not know, or a Worker that predates
    /// `going_offline` (it refused the frame type).
    NotKept,
    /// No answer within the wait.
    TimedOut,
    /// The socket was closed, or closed before an answer came.
    Closed,
}

#[derive(Debug, thiserror::Error)]
pub enum SignalingError {
    #[error("bad signaling URL: {0}")]
    BadUrl(String),
    #[error("signaling connect failed: {0}")]
    Connect(String),
    /// The service refused the access token (HTTP 401 on the upgrade): an
    /// expired token, or, when the token was just minted, a revoked session.
    /// Its own variant so callers branch on it, not on the message.
    #[error("signaling connect failed: 401 Unauthorized")]
    Unauthorized,
    #[error("signaling socket is closed")]
    Closed,
}

/// How often an idle socket is pinged, and how long it may stay silent
/// (no frame at all, pongs included) before it counts as dead. A socket
/// kept warm across dials must not be a half-open TCP connection (a phone
/// that slept, a NAT that forgot it), or the next dial would wait out its
/// whole timeout.
pub const KEEPALIVE_INTERVAL: std::time::Duration = std::time::Duration::from_secs(15);
pub const KEEPALIVE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(40);
/// How long a keepalive ping may go unanswered (no frame at all after it, its pong included)
/// before the socket counts as dead. [`KEEPALIVE_TIMEOUT`] alone finds a socket that died right
/// after a pong only at the third tick after it, 40 to 45 s later, and for all of that time the
/// device is online to the service and deaf to every offer sent to it (2026-12-10: the service
/// stopped answering three Macs' sockets within 35 s of each other; each stayed deaf for its
/// 40 s, and a phone's redial reached its Mac 160 ms after the Mac's new socket came up). TCP
/// repeats what a slow network loses, so a pong 10 s late means the path is gone, not slow. A dead
/// socket is found at most one keepalive interval plus this after its last frame.
pub const PONG_WAIT: std::time::Duration = std::time::Duration::from_secs(10);
/// A socket that heard nothing for this long missed the pong to its last keepalive: one
/// [`KEEPALIVE_INTERVAL`] plus room for a slow network's round trip. A live socket always hears
/// within it; one that did not was half open through a suspension or a sleep, or its path died.
pub const FRESH_WITHIN: std::time::Duration = std::time::Duration::from_secs(18);

/// The application ping sent beside each WebSocket ping (PROTOCOL.md "Signaling WebSocket"). The
/// service answers it with `pong` without waking the device's hub, and keeps its time: a Mac that
/// sleeps leaves its socket half open (still "online"), and these pings stopping is how the
/// service tells it is asleep (connectivity alerts never page the team for a sleeping Mac). A
/// WebSocket ping is answered by the runtime and seen by nobody, so it cannot do that.
pub const APP_PING: &str = "ping";
/// The service's answer to [`APP_PING`] (0.15.0 and later).
pub const APP_PONG: &str = "pong";

/// What one keepalive tick sends: the WebSocket ping (its pong proves the path) and the
/// application ping (its time proves the device awake to the service). A `quiet` socket (its Mac
/// said it is going to sleep) sends only the WebSocket ping: nothing it sends may say it is awake.
pub(crate) fn keepalive_signals(quiet: bool) -> Vec<Signal> {
    if quiet { vec![Signal::Ping] } else { vec![Signal::Ping, Signal::Text(APP_PING.to_owned())] }
}

/// The keepalive tick after `now` (a tick, or the socket's opening): one
/// interval later, or with Align Keepalives on the next 10 s beat
/// ([`crate::keepalive`]). The setting is read at every tick, so
/// a socket kept warm across dials follows the setting from its next tick.
/// Aligned, the socket pings every 10 s beat (15 s unaligned): never less
/// often, so [`KEEPALIVE_TIMEOUT`] still sees at least as many pongs.
pub(crate) fn next_keepalive(now: tokio::time::Instant) -> tokio::time::Instant {
    if crate::keepalive::aligned() {
        crate::keepalive::next_beat(now, crate::keepalive::BEAT)
    } else {
        now + KEEPALIVE_INTERVAL
    }
}

/// How long an overdue pong's socket gets to hand over a frame it already holds.
const PONG_LATE_READ: std::time::Duration = std::time::Duration::from_millis(250);

/// Resolves when a keepalive ping has gone unanswered until `due`; never while none is out.
async fn pong_overdue(due: Option<tokio::time::Instant>) {
    match due {
        Some(due) => tokio::time::sleep_until(due).await,
        None => std::future::pending().await,
    }
}

struct Shared {
    device_id: String,
    /// Counts inbound frames (any kind); `probe` waits for it to move.
    inbound: tokio::sync::watch::Sender<u64>,
    opened: std::time::Instant,
    /// The last inbound frame, on both clocks: the monotonic one stops while the phone sleeps,
    /// the wall clock does not ([`SignalingClient::quiet_for`]).
    last_inbound: Mutex<(std::time::Instant, std::time::SystemTime)>,
    /// The WebSocket ping awaiting its pong, and the last pong's round trip ([`SignalingClient::rtt`]).
    ping: Mutex<(Option<std::time::Instant>, Option<std::time::Duration>)>,
    out: Arc<SendQueue>,
    sessions: Mutex<HashMap<String, mpsc::UnboundedSender<SessionEvent>>>,
    events: broadcast::Sender<SignalingEvent>,
    /// Mailbox frames, queued until read (`next_mailbox`): the backend sends
    /// them right after `hello`, before a caller could subscribe to `events`.
    mailbox: mpsc::UnboundedSender<Vec<MailboxItem>>,
    /// Chief phone frames, queued until read (`next_chief_phone`): `chief_voicemail` comes right
    /// after `hello`, before a caller could subscribe to `events`.
    chief_phone: mpsc::UnboundedSender<ChiefPhoneSignal>,
    closed: Mutex<Option<String>>,
    /// Application pings sent and not yet answered. A Worker older than 0.15.0 answers each with a
    /// session-less `bad_request` error frame instead of `pong`: that answer is the ping's, never a
    /// refusal of a dial in flight, so the reader swallows one such error per ping it sent.
    pings_unanswered: std::sync::atomic::AtomicU32,
    /// When the last `link_stat` went out ([`SignalingClient::send_link_stat`]). A Worker older
    /// than the frame answers it with a session-less `bad_request "unknown frame type"`, which
    /// would fail every dial in flight on this socket: the reader swallows that answer within
    /// [`LINK_STAT_ANSWER_WITHIN`] of a stat and stops sending stats on this socket.
    link_stat_sent: Mutex<Option<std::time::Instant>>,
    /// An older Worker refused `link_stat`: none is sent on this socket again.
    link_stat_refused: std::sync::atomic::AtomicBool,
    /// When this socket said `going_offline` ([`SignalingClient::going_offline`]): an older
    /// Worker's session-less `bad_request "unknown frame type"` within
    /// [`LINK_STAT_ANSWER_WITHIN`] of it is that frame's answer, never a dial's refusal.
    going_offline_sent: Mutex<Option<std::time::Instant>>,
    /// The Mac said it is going to sleep on this socket: its keepalives stop sending the
    /// application ping ([`keepalive_signals`]), so the service never hears it awake again on
    /// this half-open socket (a dark wake included); the wake opens a new one. Any other reason
    /// keeps the ping: a quit that waits on the person must not look asleep meanwhile, and the
    /// service hides a reason other than sleep while the socket is open. The WebSocket ping
    /// still goes, so the socket itself stays checked.
    quiet: std::sync::atomic::AtomicBool,
}

/// How long after a `link_stat` an older Worker's refusal of it is taken for its answer.
pub const LINK_STAT_ANSWER_WITHIN: std::time::Duration = std::time::Duration::from_secs(30);
/// The message an older Worker refuses a frame type it does not know with.
const UNKNOWN_FRAME_TYPE: &str = "unknown frame type";

/// A connected signaling socket. Clone to share.
#[derive(Clone)]
pub struct SignalingClient {
    shared: Arc<Shared>,
    incoming: Arc<tokio::sync::Mutex<mpsc::UnboundedReceiver<IncomingSession>>>,
    mailbox: Arc<tokio::sync::Mutex<mpsc::UnboundedReceiver<Vec<MailboxItem>>>>,
    chief_phone: Arc<tokio::sync::Mutex<mpsc::UnboundedReceiver<ChiefPhoneSignal>>>,
}

impl std::fmt::Debug for SignalingClient {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SignalingClient").field("device_id", &self.shared.device_id).finish_non_exhaustive()
    }
}

/// `https://host` → `wss://host/v1/teams/<team>/signal?deviceId=<id>`.
pub fn signal_url(base_url: &str, team_id: &str, device_id: &str) -> Result<String, SignalingError> {
    let base = base_url.trim_end_matches('/');
    let ws = if let Some(rest) = base.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if let Some(rest) = base.strip_prefix("http://") {
        format!("ws://{rest}")
    } else if base.starts_with("ws://") || base.starts_with("wss://") {
        base.to_owned()
    } else {
        return Err(SignalingError::BadUrl(base_url.to_owned()));
    };
    Ok(format!("{ws}/v1/teams/{}/signal?deviceId={}", encode_segment(team_id), encode_segment(device_id)))
}

fn encode_segment(value: &str) -> String {
    value
        .bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => (b as char).to_string(),
            _ => format!("%{b:02X}"),
        })
        .collect()
}

/// A failed upgrade as a [`SignalingError`]: a 401 is [`SignalingError::Unauthorized`].
fn connect_error(error: tokio_tungstenite::tungstenite::Error) -> SignalingError {
    match &error {
        tokio_tungstenite::tungstenite::Error::Http(response)
            if response.status() == tokio_tungstenite::tungstenite::http::StatusCode::UNAUTHORIZED =>
        {
            SignalingError::Unauthorized
        }
        _ => SignalingError::Connect(error.to_string()),
    }
}

/// The upgrade, on a TCP stream that left through the system's proxy for the
/// service when the settings name one (`CONNECT`, PAC included), with TLS
/// verified against the OS trust store ([`crate::egress`]): a network whose
/// only way out is its proxy, or that inspects TLS with a company root,
/// reaches the service as URLSession does.
type Socket = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn open_socket(
    request: tokio_tungstenite::tungstenite::handshake::client::Request,
    egress: crate::egress::Egress,
) -> Result<Socket, SignalingError> {
    // Through the egress gate (docs/privacy.md) before any dial, proxy or direct.
    let request = cmux_egress::ws::checked(request, "cmux_mobile_link::signaling").map_err(connect_error)?;
    if let Some(captured) = crate::egress::capture_stream(&request).await {
        let (tcp, connector) = captured.map_err(|error| SignalingError::Connect(error.to_string()))?;
        let (socket, _) =
            tokio_tungstenite::client_async_tls_with_config(request, tcp, None, Some(connector))
                .await
                .map_err(connect_error)?;
        return Ok(socket);
    }
    let uri = request.uri().clone();
    let secure = uri.scheme_str() == Some("wss");
    let host = uri.host().ok_or_else(|| SignalingError::BadUrl(uri.to_string()))?;
    let host = host.trim_start_matches('[').trim_end_matches(']').to_owned();
    let port = uri.port_u16().unwrap_or(if secure { 443 } else { 80 });
    // Direct, or through a proxy: `CONNECT` or SOCKS5 to the proxy.
    let (tcp, via) = crate::egress::connect_tcp(&host, port, secure, &egress)
        .await
        .map_err(|error| SignalingError::Connect(error.to_string()))?;
    if let crate::egress::Via::Proxy(ref hop) = via {
        tracing::info!(%hop, host, "signaling through the proxy");
    }
    // Nagle off: offers, answers and candidates are small messages sent in
    // bursts, and each one behind an unacknowledged one waited for its ACK,
    // which stretches the dial.
    let _ = tcp.set_nodelay(true);
    let connector = if secure {
        let config = crate::egress::tls::client_config(&egress.trust).map_err(SignalingError::Connect)?;
        tokio_tungstenite::Connector::Rustls(config)
    } else {
        tokio_tungstenite::Connector::Plain
    };
    let (socket, _) = tokio_tungstenite::client_async_tls_with_config(request, tcp, None, Some(connector))
        .await
        .map_err(connect_error)?;
    // After the handshake: the verifier has marked a TLS-inspected host by now.
    crate::egress::note(&host, crate::egress::PathKind::of(&via, &host));
    Ok(socket)
}

/// The Mac helper's standby socket (PROTOCOL.md "Starting cmux from a phone"):
/// `GET /v1/standby?deviceId=<id>` with `X-Cmux-Standby: <header>` and no Stack token,
/// through the same egress gate, proxy and trust store as the signaling socket.
pub async fn connect_standby(
    base_url: &str,
    device_id: &str,
    header: &str,
    build_space: Option<&str>,
) -> Result<
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>,
    SignalingError,
> {
    crate::install_crypto_provider();
    let base = base_url.trim_end_matches('/');
    let ws = if let Some(rest) = base.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if let Some(rest) = base.strip_prefix("http://") {
        format!("ws://{rest}")
    } else {
        return Err(SignalingError::BadUrl(base_url.to_owned()));
    };
    let url = format!("{ws}/v1/standby?deviceId={}", encode_segment(device_id));
    let mut request = url.into_client_request().map_err(|e| SignalingError::BadUrl(e.to_string()))?;
    request.headers_mut().insert(
        "x-cmux-standby",
        header.parse().map_err(|_| SignalingError::BadUrl("standby header is not a header value".into()))?,
    );
    if let Some(space) = build_space {
        request.headers_mut().insert(
            crate::build_space::HEADER,
            space.parse().map_err(|_| SignalingError::BadUrl("build space is not a header value".into()))?,
        );
    }
    open_socket(request, crate::egress::Egress::default()).await
}

impl SignalingClient {
    /// Connect with `Authorization: Bearer <token>` and no build space.
    pub async fn connect(
        base_url: &str,
        token: &str,
        team_id: &str,
        device_id: &str,
    ) -> Result<Self, SignalingError> {
        Self::connect_in(base_url, token, team_id, device_id, None).await
    }

    /// [`Self::connect`] whose upgrade also carries `build_space` (a dev
    /// build's `x-cmux-build-space: dev:<slug>`); `None` sends no header.
    pub async fn connect_in(
        base_url: &str,
        token: &str,
        team_id: &str,
        device_id: &str,
        build_space: Option<&crate::build_space::BuildSpace>,
    ) -> Result<Self, SignalingError> {
        Self::connect_via(base_url, token, team_id, device_id, build_space, &crate::egress::Egress::default())
            .await
    }

    /// [`Self::connect_in`] leaving this device as `egress` says (tests: a
    /// given proxy, given roots); the others follow the system's settings.
    pub async fn connect_via(
        base_url: &str,
        token: &str,
        team_id: &str,
        device_id: &str,
        build_space: Option<&crate::build_space::BuildSpace>,
        egress: &crate::egress::Egress,
    ) -> Result<Self, SignalingError> {
        crate::install_crypto_provider();
        let url = signal_url(base_url, team_id, device_id)?;
        let egress = egress.clone();
        let mut request = url.into_client_request().map_err(|e| SignalingError::BadUrl(e.to_string()))?;
        request.headers_mut().insert(
            "authorization",
            format!("Bearer {token}")
                .parse()
                .map_err(|_| SignalingError::BadUrl("token is not a header value".into()))?,
        );
        if let Some(space) = build_space {
            request.headers_mut().insert(
                crate::build_space::HEADER,
                space
                    .as_str()
                    .parse()
                    .map_err(|_| SignalingError::BadUrl("build space is not a header value".into()))?,
            );
        }
        // Through the egress gate (docs/privacy.md), then the system's proxy and trust store.
        let socket = open_socket(request, egress).await?;
        let (sink, mut source) = socket.split();
        let out = Arc::new(SendQueue::default());
        let (incoming_tx, incoming_rx) = mpsc::unbounded_channel();
        let (mailbox_tx, mailbox_rx) = mpsc::unbounded_channel();
        let (chief_phone_tx, chief_phone_rx) = mpsc::unbounded_channel();
        let shared = Arc::new(Shared {
            device_id: device_id.to_owned(),
            inbound: tokio::sync::watch::channel(0).0,
            opened: std::time::Instant::now(),
            last_inbound: Mutex::new((std::time::Instant::now(), std::time::SystemTime::now())),
            ping: Mutex::new((None, None)),
            out: Arc::clone(&out),
            sessions: Mutex::new(HashMap::new()),
            events: broadcast::channel(256).0,
            mailbox: mailbox_tx,
            chief_phone: chief_phone_tx,
            closed: Mutex::new(None),
            pings_unanswered: std::sync::atomic::AtomicU32::new(0),
            link_stat_sent: Mutex::new(None),
            link_stat_refused: std::sync::atomic::AtomicBool::new(false),
            going_offline_sent: Mutex::new(None),
            quiet: std::sync::atomic::AtomicBool::new(false),
        });
        let pinger = Arc::clone(&out);
        tokio::spawn(async move { out.write_out(sink).await });
        let reader_shared = Arc::clone(&shared);
        tokio::spawn(async move {
            let shared = reader_shared;
            let mut keepalive = next_keepalive(tokio::time::Instant::now());
            let mut last_inbound = tokio::time::Instant::now();
            // When the oldest keepalive ping still unanswered counts the socket dead
            // ([`PONG_WAIT`]); any frame from the service clears it.
            let mut pong_due: Option<tokio::time::Instant> = None;
            let reason = loop {
                let next = tokio::select! {
                    next = source.next() => next,
                    () = pong_overdue(pong_due) => {
                        // A timer that fires late (the process was suspended with the pong
                        // already in the socket's buffer) must not close a live socket: a
                        // frame that is there to read is read first.
                        match tokio::time::timeout(PONG_LATE_READ, source.next()).await {
                            Ok(next) => next,
                            Err(_) => {
                                pinger.close();
                                break "signaling keepalive timed out (a ping went unanswered)".to_owned();
                            }
                        }
                    }
                    () = tokio::time::sleep_until(keepalive) => {
                        let now = tokio::time::Instant::now();
                        keepalive = next_keepalive(now);
                        if last_inbound.elapsed() >= KEEPALIVE_TIMEOUT {
                            pinger.close();
                            break "signaling keepalive timed out".to_owned();
                        }
                        pong_due.get_or_insert(now + PONG_WAIT);
                        let quiet = shared.quiet.load(std::sync::atomic::Ordering::Relaxed);
                        for signal in keepalive_signals(quiet) {
                            let is_app_ping = matches!(&signal, Signal::Text(text) if text == APP_PING);
                            let is_ping = signal == Signal::Ping;
                            if pinger.push_signal(signal).is_ok() {
                                if is_app_ping {
                                    shared.pings_unanswered.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                                } else if is_ping {
                                    shared.ping_sent();
                                }
                            }
                        }
                        continue;
                    }
                };
                let message = match next {
                    Some(Ok(message)) => message,
                    Some(Err(error)) => break format!("signaling read failed: {error}"),
                    None => break "signaling socket closed".to_owned(),
                };
                last_inbound = tokio::time::Instant::now();
                pong_due = None;
                *shared.last_inbound.lock().unwrap_or_else(PoisonError::into_inner) =
                    (std::time::Instant::now(), std::time::SystemTime::now());
                shared.inbound.send_modify(|count| *count += 1);
                match message {
                    Message::Text(text) => shared.dispatch_text(&text, &incoming_tx),
                    // Relay frames are retired; a peer never sends one here.
                    Message::Binary(bytes) => {
                        tracing::debug!(len = bytes.len(), "ignoring a binary signaling frame");
                    }
                    Message::Pong(_) => shared.pong_received(),
                    Message::Close(frame) => {
                        break format!(
                            "signaling closed by server{}",
                            frame.map(|f| format!(": {} {}", f.code, f.reason)).unwrap_or_default()
                        );
                    }
                    _ => {}
                }
            };
            // The writer waits on the queue, not on the socket: stop it, so
            // it releases the socket's write half.
            pinger.close();
            // Hold `sessions` while marking the socket closed so a concurrent
            // `subscribe()` cannot check an open socket and insert afterward.
            let sessions: Vec<_> = {
                let mut sessions = shared.sessions.lock().unwrap_or_else(PoisonError::into_inner);
                *shared.closed.lock().unwrap_or_else(PoisonError::into_inner) = Some(reason.clone());
                sessions.drain().map(|(_, tx)| tx).collect()
            };
            for tx in sessions {
                let _ = tx.send(SessionEvent::Disconnected);
            }
            let _ = shared.events.send(SignalingEvent::Disconnected(reason));
        });
        // One ping at open: its pong gives the socket a round trip ([`Self::rtt`]) before the
        // first keepalive, which a network change in the next 15 s waits on.
        if shared.out.push_signal(Signal::Ping).is_ok() {
            shared.ping_sent();
        }
        Ok(Self {
            shared,
            incoming: Arc::new(tokio::sync::Mutex::new(incoming_rx)),
            mailbox: Arc::new(tokio::sync::Mutex::new(mailbox_rx)),
            chief_phone: Arc::new(tokio::sync::Mutex::new(chief_phone_rx)),
        })
    }

    pub fn device_id(&self) -> &str {
        &self.shared.device_id
    }

    /// Whether `other` is a handle of this same socket.
    pub fn same_socket(&self, other: &SignalingClient) -> bool {
        Arc::ptr_eq(&self.shared, &other.shared)
    }

    /// When the socket opened.
    pub fn opened_at(&self) -> std::time::Instant {
        self.shared.opened
    }

    /// How long since the socket last heard from the service: the longer of the monotonic and
    /// the wall clock's count, so a phone that slept (monotonic time stopped) still counts it.
    pub fn quiet_for(&self) -> std::time::Duration {
        let (instant, wall) = *self.shared.last_inbound.lock().unwrap_or_else(PoisonError::into_inner);
        instant.elapsed().max(wall.elapsed().unwrap_or_default())
    }

    /// The round trip of the last WebSocket ping this socket's pong answered (keepalives and
    /// probes), if any came back yet.
    pub fn rtt(&self) -> Option<std::time::Duration> {
        self.shared.ping.lock().unwrap_or_else(PoisonError::into_inner).1
    }

    /// Open, and heard from within [`FRESH_WITHIN`]: worth a dial without waiting on a probe.
    pub fn is_fresh(&self) -> bool {
        self.closed_reason().is_none() && self.quiet_for() < FRESH_WITHIN
    }

    /// Whether the socket still answers: sends a WebSocket ping and waits
    /// up to `timeout` for any inbound frame. A socket that already closed
    /// is `false` at once.
    pub async fn probe(&self, timeout: std::time::Duration) -> bool {
        if self.closed_reason().is_some() {
            return false;
        }
        let mut inbound = self.shared.inbound.subscribe();
        inbound.borrow_and_update();
        if self.shared.out.push_signal(Signal::Ping).is_err() {
            return false;
        }
        self.shared.ping_sent();
        matches!(tokio::time::timeout(timeout, inbound.changed()).await, Ok(Ok(())))
            && self.closed_reason().is_none()
    }

    /// `Some(reason)` once the socket closed.
    pub fn closed_reason(&self) -> Option<String> {
        self.shared.closed.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }

    /// Hello, presence, error and disconnect events.
    pub fn events(&self) -> broadcast::Receiver<SignalingEvent> {
        self.shared.events.subscribe()
    }

    /// The next mailbox frame the backend sent (never lost to a late
    /// subscriber); `None` once the socket is closed and the queue is empty.
    pub async fn next_mailbox(&self) -> Option<Vec<MailboxItem>> {
        let mut queue = self.mailbox.lock().await;
        if self.closed_reason().is_some() {
            return queue.try_recv().ok();
        }
        queue.recv().await
    }

    /// The next Chief phone frame the backend sent (never lost to a late subscriber); `None` once
    /// the socket is closed and the queue is empty.
    pub async fn next_chief_phone(&self) -> Option<ChiefPhoneSignal> {
        let mut queue = self.chief_phone.lock().await;
        if self.closed_reason().is_some() {
            return queue.try_recv().ok();
        }
        queue.recv().await
    }

    /// The next session a peer started (a Mac answering dials), already
    /// subscribed; `None` once the socket is closed. Drop or
    /// [`unsubscribe`](Self::unsubscribe) a session you refuse.
    pub async fn next_session(&self) -> Option<IncomingSession> {
        self.incoming.lock().await.recv().await
    }

    /// Route every later signal and relay frame of `session_id` to the
    /// returned receiver.
    pub fn subscribe(&self, session_id: &str) -> mpsc::UnboundedReceiver<SessionEvent> {
        let (tx, rx) = mpsc::unbounded_channel();
        let mut sessions = self.shared.sessions.lock().unwrap_or_else(PoisonError::into_inner);
        if self.shared.closed.lock().unwrap_or_else(PoisonError::into_inner).is_some() {
            let _ = tx.send(SessionEvent::Disconnected);
        } else {
            sessions.insert(session_id.to_owned(), tx);
        }
        rx
    }

    pub fn unsubscribe(&self, session_id: &str) {
        self.shared.sessions.lock().unwrap_or_else(PoisonError::into_inner).remove(session_id);
    }

    /// Send `payload` to `to` in `session_id`.
    pub fn send_signal(
        &self,
        to: &str,
        session_id: &str,
        payload: SignalPayload,
    ) -> Result<(), SignalingError> {
        let message = SignalMessage::Signal(SignalEnvelope {
            to: to.to_owned(),
            from: self.shared.device_id.clone(),
            session_id: session_id.to_owned(),
            payload,
            from_user_id: None,
            relay_ticket: None,
        });
        let text = serde_json::to_string(&message).expect("signal serializes");
        self.shared.out.push_signal(Signal::Text(text))
    }

    /// Tell the backend what became of mailbox items (`mailbox_ack`).
    pub fn send_mailbox_ack(&self, results: Vec<MailboxResult>) -> Result<(), SignalingError> {
        let text = serde_json::to_string(&SignalMessage::MailboxAck { results }).expect("ack serializes");
        self.shared.out.push_signal(Signal::Text(text))
    }

    /// Send one `link_stat` frame (PROTOCOL.md "Link stats"), already serialized. Refused (no
    /// send) once this socket's Worker said it does not know the frame ([`Self::sends_link_stats`]).
    pub fn send_link_stat(&self, text: String) -> Result<(), SignalingError> {
        if !self.sends_link_stats() {
            return Err(SignalingError::Closed);
        }
        *self.shared.link_stat_sent.lock().unwrap_or_else(PoisonError::into_inner) =
            Some(std::time::Instant::now());
        self.shared.out.push_signal(Signal::Text(text))
    }

    /// Whether this socket's keepalives still send the application ping: false once the Mac said on
    /// it that it is going to sleep (`going_offline`, [`keepalive_signals`]).
    pub fn sends_app_ping(&self) -> bool {
        !self.shared.quiet.load(std::sync::atomic::Ordering::Relaxed)
    }

    /// Whether this socket still sends `link_stat`: false once an older Worker refused one.
    pub fn sends_link_stats(&self) -> bool {
        !self.shared.link_stat_refused.load(std::sync::atomic::Ordering::Relaxed)
    }

    /// Say why this Mac is about to let go (`going_offline`, PROTOCOL.md "Why a Mac is offline")
    /// and wait up to `wait` for the backend to keep it, so the caller lets go only once phones
    /// can be told. After `sleep` this socket sends no application ping (`quiet`): the service
    /// must not hear the Mac awake on it again. The socket stays open: a sleeping Mac's stays half
    /// open, and the process that quits closes it as it exits.
    pub async fn going_offline(&self, reason: &str, wait: std::time::Duration) -> OfflineNote {
        if self.closed_reason().is_some() {
            return OfflineNote::Closed;
        }
        let mut events = self.shared.events.subscribe();
        if reason == "sleep" {
            self.shared.quiet.store(true, std::sync::atomic::Ordering::Relaxed);
        }
        *self.shared.going_offline_sent.lock().unwrap_or_else(PoisonError::into_inner) =
            Some(std::time::Instant::now());
        let text = serde_json::to_string(&SignalMessage::GoingOffline { reason: reason.to_owned() })
            .expect("going_offline serializes");
        if self.shared.out.push_signal(Signal::Text(text)).is_err() {
            return OfflineNote::Closed;
        }
        let answer = async {
            loop {
                match events.recv().await {
                    Ok(SignalingEvent::OfflineNoted(Some(kept))) => return OfflineNote::Noted(kept),
                    Ok(SignalingEvent::OfflineNoted(None)) => return OfflineNote::NotKept,
                    Ok(SignalingEvent::Disconnected(_)) | Err(broadcast::error::RecvError::Closed) => {
                        return OfflineNote::Closed;
                    }
                    Ok(_) | Err(broadcast::error::RecvError::Lagged(_)) => {}
                }
            }
        };
        tokio::time::timeout(wait, answer).await.unwrap_or(OfflineNote::TimedOut)
    }

    /// Close the socket. Sessions see `Disconnected`.
    pub fn close(&self) {
        self.shared.out.close();
    }
}

impl Shared {
    /// A WebSocket ping went out; the first one since the last pong times the round trip.
    fn ping_sent(&self) {
        let mut ping = self.ping.lock().unwrap_or_else(PoisonError::into_inner);
        ping.0.get_or_insert_with(std::time::Instant::now);
    }

    fn pong_received(&self) {
        let mut ping = self.ping.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(sent) = ping.0.take() {
            ping.1 = Some(sent.elapsed());
        }
    }

    /// Whether `text` answers one of our application pings: `pong` (0.15.0 and later), or the
    /// session-less `bad_request` an older Worker sends back for it. Each answer settles one ping.
    fn answers_app_ping(&self, text: &str) -> bool {
        let unanswered = &self.pings_unanswered;
        let settle = || {
            unanswered
                .fetch_update(
                    std::sync::atomic::Ordering::Relaxed,
                    std::sync::atomic::Ordering::Relaxed,
                    |n| n.checked_sub(1),
                )
                .is_ok()
        };
        if text == APP_PONG {
            settle();
            return true;
        }
        if unanswered.load(std::sync::atomic::Ordering::Relaxed) == 0 {
            return false;
        }
        match serde_json::from_str::<SignalMessage>(text) {
            Ok(SignalMessage::Error { code, session_id: None, .. }) if code == "bad_request" => settle(),
            _ => false,
        }
    }

    /// Whether `text` is an older Worker's refusal of the `link_stat` this socket just sent: a
    /// session-less `bad_request "unknown frame type"` within [`LINK_STAT_ANSWER_WITHIN`] of it.
    /// It stops this socket's stats; it never reaches a dial (it would fail every dial in flight).
    fn answers_link_stat(&self, text: &str) -> bool {
        if !text.contains(UNKNOWN_FRAME_TYPE) {
            return false;
        }
        let sent = *self.link_stat_sent.lock().unwrap_or_else(PoisonError::into_inner);
        if sent.is_none_or(|at| at.elapsed() >= LINK_STAT_ANSWER_WITHIN) {
            return false;
        }
        match serde_json::from_str::<SignalMessage>(text) {
            Ok(SignalMessage::Error { code, message, session_id: None })
                if code == "bad_request" && message == UNKNOWN_FRAME_TYPE =>
            {
                self.link_stat_refused.store(true, std::sync::atomic::Ordering::Relaxed);
                tracing::debug!("this Worker does not take link_stat; not sending it on this socket");
                true
            }
            _ => false,
        }
    }

    /// Whether `text` is an older Worker's refusal of the `going_offline` this socket just sent:
    /// a session-less `bad_request "unknown frame type"` within [`LINK_STAT_ANSWER_WITHIN`] of
    /// it. It answers the wait as "not kept" and never reaches a dial.
    fn answers_going_offline(&self, text: &str) -> bool {
        if !text.contains(UNKNOWN_FRAME_TYPE) {
            return false;
        }
        let mut sent = self.going_offline_sent.lock().unwrap_or_else(PoisonError::into_inner);
        if sent.is_none_or(|at| at.elapsed() >= LINK_STAT_ANSWER_WITHIN) {
            return false;
        }
        match serde_json::from_str::<SignalMessage>(text) {
            Ok(SignalMessage::Error { code, message, session_id: None })
                if code == "bad_request" && message == UNKNOWN_FRAME_TYPE =>
            {
                // One refusal per word said: a later one is a stat's, or a dial's.
                *sent = None;
                drop(sent);
                tracing::debug!("this Worker does not take going_offline");
                let _ = self.events.send(SignalingEvent::OfflineNoted(None));
                true
            }
            _ => false,
        }
    }

    fn dispatch_text(&self, text: &str, incoming: &mpsc::UnboundedSender<IncomingSession>) {
        if self.answers_going_offline(text) || self.answers_link_stat(text) || self.answers_app_ping(text) {
            return;
        }
        let message = match serde_json::from_str::<SignalMessage>(text) {
            Ok(message) => message,
            Err(error) => {
                tracing::debug!(%error, "ignoring signaling message");
                return;
            }
        };
        match message {
            SignalMessage::Hello { you, macs } => {
                let _ = self.events.send(SignalingEvent::Hello { you, macs });
            }
            SignalMessage::Presence { mac } => {
                let _ = self.events.send(SignalingEvent::Presence(mac));
            }
            SignalMessage::Error { code, message, session_id } => {
                let _ = self.events.send(SignalingEvent::Error { code, message, session_id });
            }
            SignalMessage::Mailbox { items } => {
                let _ = self.mailbox.send(items.clone());
                let _ = self.events.send(SignalingEvent::Mailbox(items));
            }
            SignalMessage::ChiefCall(call) => {
                let _ = self.chief_phone.send(ChiefPhoneSignal::Call(call));
            }
            SignalMessage::ChiefVoicemail { waiting } => {
                let _ = self.chief_phone.send(ChiefPhoneSignal::Voicemail { waiting });
            }
            SignalMessage::MailboxAck { .. } | SignalMessage::GoingOffline { .. } => {}
            SignalMessage::OfflineNoted { reason } => {
                *self.going_offline_sent.lock().unwrap_or_else(PoisonError::into_inner) = None;
                let _ = self.events.send(SignalingEvent::OfflineNoted(reason));
            }
            SignalMessage::Signal(envelope) => {
                let mut sessions = self.sessions.lock().unwrap_or_else(PoisonError::into_inner);
                if let Some(tx) = sessions.get(&envelope.session_id) {
                    if tx.send(SessionEvent::Signal(envelope.clone())).is_err() {
                        sessions.remove(&envelope.session_id);
                    }
                    return;
                }
                if !matches!(
                    envelope.payload,
                    SignalPayload::WebrtcOffer { .. }
                        | SignalPayload::WgInit { .. }
                        | SignalPayload::TailnetInit { .. }
                ) {
                    tracing::debug!(
                        session = envelope.session_id,
                        "dropping a signal for an unknown session"
                    );
                    return;
                }
                let (tx, rx) = mpsc::unbounded_channel();
                sessions.insert(envelope.session_id.clone(), tx);
                drop(sessions);
                let _ = incoming.send(IncomingSession { first: envelope, events: rx });
            }
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_keepalive_tick_sends_the_websocket_ping_and_the_application_ping() {
        use crate::send_queue::Signal;
        assert_eq!(super::keepalive_signals(false), [Signal::Ping, Signal::Text("ping".to_owned())]);
        // The service's answer is not a signaling message; the reader ignores it.
        assert!(serde_json::from_str::<super::SignalMessage>("pong").is_err());
    }

    fn shared_for_test() -> (super::Shared, broadcast::Receiver<SignalingEvent>) {
        let (mailbox, _rx) = mpsc::unbounded_channel();
        let (chief_phone, _chief_rx) = mpsc::unbounded_channel();
        let events = broadcast::channel(16).0;
        let rx = events.subscribe();
        let shared = super::Shared {
            device_id: "d".into(),
            inbound: tokio::sync::watch::channel(0).0,
            opened: std::time::Instant::now(),
            last_inbound: Mutex::new((std::time::Instant::now(), std::time::SystemTime::now())),
            ping: Mutex::new((None, None)),
            out: Arc::new(SendQueue::default()),
            sessions: Mutex::new(HashMap::new()),
            events,
            mailbox,
            chief_phone,
            closed: Mutex::new(None),
            pings_unanswered: std::sync::atomic::AtomicU32::new(0),
            link_stat_sent: Mutex::new(None),
            link_stat_refused: std::sync::atomic::AtomicBool::new(false),
            going_offline_sent: Mutex::new(None),
            quiet: std::sync::atomic::AtomicBool::new(false),
        };
        (shared, rx)
    }

    #[test]
    fn an_older_workers_answer_to_the_application_ping_is_not_an_error_of_a_dial() {
        let (shared, mut events) = shared_for_test();
        let (incoming, _in_rx) = mpsc::unbounded_channel();
        let old_answer = r#"{"type":"error","code":"bad_request","message":"invalid JSON"}"#;
        // A ping is outstanding: its answer from an older Worker is swallowed, once.
        shared.pings_unanswered.store(1, std::sync::atomic::Ordering::Relaxed);
        shared.dispatch_text(old_answer, &incoming);
        assert!(events.try_recv().is_err());
        // No ping outstanding: the same frame is a real session-less error and reaches the dial.
        shared.dispatch_text(old_answer, &incoming);
        assert!(matches!(events.try_recv(), Ok(SignalingEvent::Error { session_id: None, .. })));
        // An error that names a session is never taken for a ping's answer.
        shared.pings_unanswered.store(1, std::sync::atomic::Ordering::Relaxed);
        shared.dispatch_text(
            r#"{"type":"error","code":"bad_request","message":"x","sessionId":"s1"}"#,
            &incoming,
        );
        assert!(matches!(events.try_recv(), Ok(SignalingEvent::Error { session_id: Some(_), .. })));
        // A 0.15.0 Worker's pong settles a ping and is dropped.
        shared.dispatch_text("pong", &incoming);
        assert_eq!(shared.pings_unanswered.load(std::sync::atomic::Ordering::Relaxed), 0);
        assert!(events.try_recv().is_err());
    }

    #[test]
    fn subscribing_after_close_does_not_retain_a_dead_session() {
        let (shared, _events) = shared_for_test();
        *shared.closed.lock().unwrap() = Some("signaling socket closed".to_owned());
        let client = super::SignalingClient {
            shared: Arc::new(shared),
            incoming: Arc::new(tokio::sync::Mutex::new(mpsc::unbounded_channel().1)),
            mailbox: Arc::new(tokio::sync::Mutex::new(mpsc::unbounded_channel().1)),
            chief_phone: Arc::new(tokio::sync::Mutex::new(mpsc::unbounded_channel().1)),
        };

        let mut events = client.subscribe("closed-session");
        assert!(matches!(events.try_recv(), Ok(SessionEvent::Disconnected)));
        assert!(client.shared.sessions.lock().unwrap().is_empty());
    }

    use super::*;

    #[test]
    fn an_older_workers_refusal_of_link_stat_stops_stats_and_fails_no_dial() {
        let (shared, mut events) = shared_for_test();
        let (incoming, _in_rx) = mpsc::unbounded_channel();
        let refusal = r#"{"type":"error","code":"bad_request","message":"unknown frame type"}"#;
        // No stat sent: the same frame is a real session-less error.
        shared.dispatch_text(refusal, &incoming);
        assert!(matches!(events.try_recv(), Ok(SignalingEvent::Error { session_id: None, .. })));
        assert!(!shared.link_stat_refused.load(std::sync::atomic::Ordering::Relaxed));
        // A stat just went out: its refusal is swallowed and stops stats on this socket.
        *shared.link_stat_sent.lock().unwrap() = Some(std::time::Instant::now());
        // An outstanding app ping does not take the stat's refusal for its own answer.
        shared.pings_unanswered.store(1, std::sync::atomic::Ordering::Relaxed);
        shared.dispatch_text(refusal, &incoming);
        assert!(events.try_recv().is_err());
        assert!(shared.link_stat_refused.load(std::sync::atomic::Ordering::Relaxed));
        assert_eq!(shared.pings_unanswered.load(std::sync::atomic::Ordering::Relaxed), 1);
        // Another bad_request is not the stat's refusal.
        shared.pings_unanswered.store(0, std::sync::atomic::Ordering::Relaxed);
        shared.dispatch_text(
            r#"{"type":"error","code":"bad_request","message":"to must be a deviceId"}"#,
            &incoming,
        );
        assert!(matches!(events.try_recv(), Ok(SignalingEvent::Error { session_id: None, .. })));
        // A refusal that names a session is never the stat's.
        shared.dispatch_text(
            r#"{"type":"error","code":"bad_request","message":"unknown frame type","sessionId":"s1"}"#,
            &incoming,
        );
        assert!(matches!(events.try_recv(), Ok(SignalingEvent::Error { session_id: Some(_), .. })));
    }

    #[test]
    fn mailbox_frames_match_the_contract() {
        let frame: SignalMessage = serde_json::from_str(
            r#"{"type":"mailbox","items":[{"id":"r1","from":"p","sealed":"AQ","at":5},{"id":"r2","from":"p","sealed":"AQ"}]}"#,
        )
        .unwrap();
        let SignalMessage::Mailbox { items } = frame else { panic!("{frame:?}") };
        assert_eq!(
            items[0],
            MailboxItem { id: "r1".into(), from: "p".into(), sealed: "AQ".into(), at: Some(5) }
        );
        assert_eq!(items[1].at, None);
        let ack = SignalMessage::MailboxAck {
            results: vec![
                MailboxResult { id: "r1".into(), applied: true, reason: None, sig: Some("ab".into()) },
                MailboxResult { id: "r2".into(), applied: false, reason: Some("replayed".into()), sig: None },
            ],
        };
        assert_eq!(
            serde_json::to_value(&ack).unwrap(),
            serde_json::json!({"type":"mailbox_ack","results":[{"id":"r1","applied":true,"sig":"ab"},
                {"id":"r2","applied":false,"reason":"replayed"}]})
        );
    }

    #[test]
    fn wire_shapes_match_the_contract() {
        let offer = SignalMessage::Signal(SignalEnvelope {
            to: "mac".into(),
            from: "phone".into(),
            session_id: "s".into(),
            payload: SignalPayload::WebrtcIce {
                candidate: "c".into(),
                sdp_mid: Some("0".into()),
                sdp_m_line_index: Some(0),
            },
            from_user_id: None,
            relay_ticket: None,
        });
        let json: serde_json::Value = serde_json::to_value(&offer).unwrap();
        assert_eq!(
            json,
            serde_json::json!({"type":"signal","to":"mac","from":"phone","sessionId":"s",
                "payload":{"kind":"webrtc-ice","candidate":"c","sdpMid":"0","sdpMLineIndex":0}})
        );
        let init: SignalPayload = serde_json::from_value(serde_json::json!(
            {"kind":"wg-init","publicKey":"k","endpoints":["1.2.3.4:5"],"overlayIP":"10.77.0.2"}))
        .unwrap();
        assert!(matches!(init, SignalPayload::WgInit { .. }));
        let with_relayed: SignalPayload = serde_json::from_value(serde_json::json!(
            {"kind":"wg-init","publicKey":"k","endpoints":["1.2.3.4:5","9.9.9.9:7"],"overlayIP":"10.77.0.2",
             "relayed":["9.9.9.9:7"]}))
        .unwrap();
        assert!(
            matches!(with_relayed, SignalPayload::WgInit { ref relayed, .. } if relayed == &["9.9.9.9:7"])
        );
        let hello: SignalMessage = serde_json::from_str(
            r#"{"type":"hello","you":"p","macs":[{"deviceId":"m","name":"Mac","online":true,"lastSeenAt":1}]}"#,
        )
        .unwrap();
        assert!(matches!(hello, SignalMessage::Hello { .. }));
    }

    #[test]
    fn wg_versions_and_tls_relayed_addresses() {
        let resp: SignalPayload = serde_json::from_value(serde_json::json!(
            {"kind":"wg-resp","publicKey":"k","endpoints":["9.9.9.9:7"],"overlayIP":"10.77.0.1",
             "relayed":["9.9.9.9:7"],"relayedTls":["9.9.9.9:7"],"version":2}))
        .unwrap();
        assert!(
            matches!(resp, SignalPayload::WgResp { version: 2, ref relayed_tls, .. } if relayed_tls == &["9.9.9.9:7"])
        );
        // An older Mac's wg-resp has neither: version 0.
        let old: SignalPayload = serde_json::from_value(serde_json::json!(
            {"kind":"wg-resp","publicKey":"k","endpoints":[],"overlayIP":"10.77.0.1"}))
        .unwrap();
        assert!(matches!(old, SignalPayload::WgResp { version: 0, .. }));
        let text = serde_json::to_string(&old).unwrap();
        assert!(!text.contains("version") && !text.contains("relayed"), "{text}");
    }

    #[test]
    fn a_quiet_socket_sends_no_application_ping() {
        use crate::send_queue::Signal;
        // A Mac that said it is going to sleep must not be heard awake again on that socket.
        assert_eq!(super::keepalive_signals(true), [Signal::Ping]);
    }

    #[test]
    fn going_offline_frames_match_the_contract() {
        let said = SignalMessage::GoingOffline { reason: "sleep".into() };
        assert_eq!(
            serde_json::to_value(&said).unwrap(),
            serde_json::json!({"type":"going_offline","reason":"sleep"})
        );
        let noted: SignalMessage =
            serde_json::from_str(r#"{"type":"offline_noted","reason":"quit"}"#).unwrap();
        assert_eq!(noted, SignalMessage::OfflineNoted { reason: Some("quit".into()) });
        let unknown: SignalMessage =
            serde_json::from_str(r#"{"type":"offline_noted","reason":null}"#).unwrap();
        assert_eq!(unknown, SignalMessage::OfflineNoted { reason: None });
        assert_eq!(super::OFFLINE_REASONS, ["quit", "sleep", "connections_off", "signed_out"]);
    }

    #[test]
    fn the_answer_to_going_offline_reaches_its_wait_and_an_older_workers_refusal_fails_no_dial() {
        let (shared, mut events) = shared_for_test();
        let (incoming, _in_rx) = mpsc::unbounded_channel();
        shared.dispatch_text(r#"{"type":"offline_noted","reason":"quit"}"#, &incoming);
        assert!(matches!(events.try_recv(), Ok(SignalingEvent::OfflineNoted(Some(r))) if r == "quit"));
        let refusal = r#"{"type":"error","code":"bad_request","message":"unknown frame type"}"#;
        // Said just now: an older Worker's refusal is that word's answer, not a dial's error.
        *shared.going_offline_sent.lock().unwrap() = Some(std::time::Instant::now());
        shared.dispatch_text(refusal, &incoming);
        assert!(matches!(events.try_recv(), Ok(SignalingEvent::OfflineNoted(None))));
        assert!(events.try_recv().is_err());
        // Only one refusal per word: the next is a real session-less error.
        shared.dispatch_text(refusal, &incoming);
        assert!(matches!(events.try_recv(), Ok(SignalingEvent::Error { session_id: None, .. })));
    }

    #[test]
    fn chief_phone_frames_match_the_contract() {
        let call: SignalMessage = serde_json::from_str(
            r#"{"type":"chief_call","callId":"c1","ticket":"t","roomUrl":"wss://api.example/v1/chief-phone/calls/c1/mac","fromMasked":"+1•••1234","startedAt":1765800000000}"#,
        )
        .unwrap();
        let SignalMessage::ChiefCall(ref inner) = call else { panic!("{call:?}") };
        assert_eq!(inner.call_id, "c1");
        assert_eq!(inner.room_url, "wss://api.example/v1/chief-phone/calls/c1/mac");
        assert_eq!(
            serde_json::to_value(&call).unwrap(),
            serde_json::json!({"type":"chief_call","callId":"c1","ticket":"t",
                "roomUrl":"wss://api.example/v1/chief-phone/calls/c1/mac","fromMasked":"+1•••1234","startedAt":1765800000000_u64})
        );
        let voicemail: SignalMessage =
            serde_json::from_str(r#"{"type":"chief_voicemail","waiting":2}"#).unwrap();
        assert_eq!(voicemail, SignalMessage::ChiefVoicemail { waiting: 2 });
    }

    /// A frame type this build does not know (a newer Worker's) is dropped, never an error that
    /// reaches a dial, and the frames after it still arrive.
    #[test]
    fn an_unknown_frame_type_is_ignored_and_chief_frames_are_queued() {
        let (mut shared, mut events) = shared_for_test();
        let (chief_tx, mut chief_rx) = mpsc::unbounded_channel();
        shared.chief_phone = chief_tx;
        let (incoming, _in_rx) = mpsc::unbounded_channel();
        shared.dispatch_text(r#"{"type":"chief_something_new","x":1}"#, &incoming);
        assert!(events.try_recv().is_err());
        shared.dispatch_text(r#"{"type":"chief_voicemail","waiting":3}"#, &incoming);
        shared.dispatch_text(
            r#"{"type":"chief_call","callId":"c","ticket":"t","roomUrl":"ws://127.0.0.1:1/mac"}"#,
            &incoming,
        );
        assert_eq!(chief_rx.try_recv().unwrap(), ChiefPhoneSignal::Voicemail { waiting: 3 });
        assert!(matches!(chief_rx.try_recv().unwrap(), ChiefPhoneSignal::Call(c) if c.call_id == "c"));
        assert!(events.try_recv().is_err());
    }

    #[test]
    fn signal_url_shapes() {
        assert_eq!(
            signal_url("https://api.example.dev/", "team 1", "dev").unwrap(),
            "wss://api.example.dev/v1/teams/team%201/signal?deviceId=dev"
        );
        assert!(signal_url("ftp://x", "t", "d").is_err());
    }
}
