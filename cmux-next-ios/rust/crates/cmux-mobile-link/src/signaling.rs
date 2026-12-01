//! The signaling WebSocket (PROTOCOL.md "Signaling WebSocket"): JSON text
//! frames for hello, presence, signal and error. (The binary WireGuard relay
//! frames are retired: a tunnel without a UDP path uses TURN over TLS.)
//! One task owns the socket; envelopes are routed to the dial or
//! answer that owns their `sessionId`. The first signal of a new session
//! (`webrtc-offer`, `wg-init`) opens that session's subscription atomically
//! and is handed to [`SignalingClient::next_session`] (a Mac answering
//! dials), so trickled signals that follow it are never lost. Other signals
//! for unknown sessions are dropped.

use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, Mutex, PoisonError};

use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use tokio::sync::{broadcast, mpsc};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

use crate::send_queue::{SendQueue, Signal};

/// A Mac as the backend reports it.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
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
    /// The peer relay this Mac offers its owner's other devices (RFD 0142 T-d, PROTOCOL.md
    /// "Peer relays"): set while it is online and said so with [`SignalingClient::send_peer_relay`];
    /// absent from a Worker before it and from a Mac that offers none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_relay: Option<crate::peer_relay::PeerRelayOffer>,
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
        /// The hop/1 allocation among `relayed`. Older peers send plain WireGuard to its port.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        hop: Option<String>,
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
        /// This side's round trip to each relay it was offered, in ms, by
        /// relay host (PROTOCOL.md "Relay ranking"; a dead relay as
        /// `relay_rank::DEAD_MS`): the peer ranks relays for the pair by the
        /// sum of both legs. Absent from older peers, which rank nothing.
        #[serde(rename = "relayRtt", default, skip_serializing_if = "BTreeMap::is_empty")]
        relay_rtt: BTreeMap<String, u32>,
        /// The dialer asks the service for its own relay ticket now, as a
        /// `wg-ticket` back to it (PROTOCOL.md "Early relay ticket"), so it
        /// can join the relay while the answer is still on its way. Set only
        /// by a dialer that will join at once (its only path is the relay);
        /// absent from older phones. Older services and Macs ignore it.
        #[serde(rename = "ticketEarly", default, skip_serializing_if = "std::ops::Not::not")]
        ticket_early: bool,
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
        /// This side's round trip to each relay it was offered, in ms, by
        /// relay host (PROTOCOL.md "Relay ranking"; a dead relay as
        /// `relay_rank::DEAD_MS`): the peer ranks relays for the pair by the
        /// sum of both legs. Absent from older peers, which rank nothing.
        #[serde(rename = "relayRtt", default, skip_serializing_if = "BTreeMap::is_empty")]
        relay_rtt: BTreeMap<String, u32>,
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
        /// The hop/1 allocation among `relayed`. Older peers send plain WireGuard to its port.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        hop: Option<String>,
        /// Which of `endpoints` are public addresses the sender's router
        /// mapped for it (PCP, NAT-PMP or UPnP-IGD; PROTOCOL.md "Mapped
        /// endpoints"); absent from older peers, which offer none, and older
        /// peers ignore it (the address is still one of `endpoints`).
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        mapped: Vec<String>,
        /// Which protocol mapped them: `pcp`, `nat-pmp` or `upnp`.
        #[serde(rename = "mappedBy", default, skip_serializing_if = "Option::is_none")]
        mapped_by: Option<String>,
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
    WgRelay {
        /// The phone's early cue names the peer relay its dial picked (RFD 0142 T-d,
        /// PROTOCOL.md "Peer relays"), by device id: the Mac joins that device's relay at the
        /// URL in its own presence book, or the PoP's when it holds no such offer. Absent:
        /// the PoP's, as before. Older Macs ignore it.
        #[serde(rename = "peerRelay", default, skip_serializing_if = "Option::is_none")]
        peer_relay: Option<String>,
    },
    /// From the service, never from a peer: the dialer's own relay ticket
    /// (`relayTicket` on the envelope), sent back the moment the service
    /// forwards a `wg-init` that set `ticketEarly` (PROTOCOL.md "Early relay
    /// ticket"). Only a dialer that asked gets it.
    #[serde(rename = "wg-ticket")]
    WgTicket {},
    #[serde(rename = "bye")]
    Bye {
        #[serde(default)]
        reason: String,
    },
    /// Local only, never on the wire: a phone resumed a dormant WireGuard
    /// tunnel with a new in-tunnel connection, no signaling involved
    /// (`dial::wireguard::dormant`). The Mac's own process puts it in its
    /// session queue, so its answer loop takes the link as it takes any
    /// other; `ticket` names the waiting stream.
    #[serde(skip)]
    WgResumed { ticket: u64 },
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
    /// This device's own ticket for the session's WebSocket relay, if a backend
    /// stamps one on forwarded `wg-*` signals; a relay join then presents it. The
    /// production backend stamps none: a join is admitted by its Bearer token and
    /// the session its hub bound (PROTOCOL.md "WebSocket relay"). Clients never set it.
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
    /// Its place in the sender phone's queue for this Mac: 1, 2, 3, ... in post order
    /// (PROTOCOL.md "Store and forward", API 0.18.0). An older hub sends none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seq: Option<u64>,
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
#[allow(clippy::large_enum_variant)] // a few per dial; boxing buys nothing
pub enum SignalMessage {
    Hello {
        you: String,
        #[serde(default)]
        macs: Vec<MacPresence>,
        /// A Mac's local hub's wire version ([`crate::local::HUB_VERSION`]);
        /// absent (0) from the Worker and from hubs before it was sent.
        #[serde(rename = "hubVersion", default, skip_serializing_if = "is_zero")]
        hub_version: u32,
    },
    Presence {
        mac: MacPresence,
    },
    Signal(Box<SignalEnvelope>),
    /// Backend → Mac: sealed replies held for it (API 0.13.0).
    Mailbox {
        items: Vec<MailboxItem>,
    },
    /// Mac → backend: what became of each mailbox item.
    #[serde(rename = "mailbox_ack")]
    MailboxAck {
        results: Vec<MailboxResult>,
    },
    Error {
        code: String,
        #[serde(default)]
        message: String,
        #[serde(default, rename = "sessionId")]
        session_id: Option<String>,
    },
}

/// `relay` in `wg-init` / `wg-resp`: this side can join cmux's WebSocket
/// relay (PROTOCOL.md "WebSocket relay") when nothing else reaches the peer.
pub const RELAY_READY: &str = "ready";
/// `relay`: this side joins the relay at once, since it has no other path
/// (no plain UDP and no TURN allocation); the peer joins too, without
/// waiting for its own paths to fail.
pub const RELAY_NOW: &str = "now";
/// `relay`: this side joins the relay as its dial starts, beside the direct
/// race (the phone when its tunnel starts, the Mac on the phone's offer), and
/// sends its first handshake through it too; when both sides said so, the
/// relay is up the moment direct UDP and TURN turn out not to work, rather
/// than 3 s later. An older peer reads it as [`RELAY_READY`].
pub const RELAY_FIRST: &str = "first";

/// The WireGuard protocol version this side speaks (`version` in `wg-init`
/// and `wg-resp`, PROTOCOL.md):
///
/// - 0 (absent): sends WireGuard datagrams through the backend relay frames
///   until the peer's relay marker confirms a direct route;
/// - 2: never sends relay frames; confirms routes with an in-tunnel `reach`
///   message, and may offer TURN relayed addresses reached over TCP or TLS.
/// - 3: takes datagrams from the peer's second socket on another interface
///   (cell beside Wi-Fi), and its in-tunnel `metered` message naming them.
///
/// A side treats a version-0 peer's authenticated datagrams as the
/// confirmation, since that peer's marker can no longer arrive.
pub const WG_VERSION: u32 = 3;

/// The version whose peers read `reach` and trickled endpoints (2). A
/// feature checks the version that brought it, never [`WG_VERSION`]: a bump
/// would take the feature away from every peer one version behind.
pub const WG_REACH_VERSION: u32 = 2;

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
    Disconnected(String),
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
/// How long the WebSocket upgrade may take before the attempt fails and the caller retries.
pub const CONNECT_WAIT: std::time::Duration = std::time::Duration::from_secs(20);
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
/// application ping (its time proves the device awake to the service).
pub(crate) fn keepalive_signals() -> [Signal; 2] {
    [Signal::Ping, Signal::Text(APP_PING.to_owned())]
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

struct Shared {
    device_id: String,
    // Use the currently attached signaling identity for a new relay ticket
    // after a PoP explicitly refuses the one a sleeping phone had.
    ice_base: String,
    token: String,
    build_space: Option<crate::build_space::BuildSpace>,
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
    /// When the last `peer_relay` went out ([`SignalingClient::send_peer_relay`]); an older
    /// Worker's refusal of it is swallowed as `link_stat`'s is.
    peer_relay_sent: Mutex<Option<std::time::Instant>>,
    /// An older Worker refused `peer_relay`: none is sent on this socket again.
    peer_relay_refused: std::sync::atomic::AtomicBool,
    /// The peer relay offers this socket heard in `hello` and `presence` (RFD 0142 T-d).
    peer_relays: Mutex<crate::peer_relay::PeerRelayBook>,
    /// Whether a `wg-relay` for an unknown session opens one (relay first on this
    /// side): the phone's early cue to join the relay (PROTOCOL.md "Early join"). Else
    /// it is dropped, as a Mac before relay first drops it.
    early_relay_cue: std::sync::atomic::AtomicBool,
    /// A socket to a Mac's local hub (`local_hub.rs`), not the Worker: its
    /// sessions never move onto a Worker socket, nor a Worker's onto it.
    local: std::sync::atomic::AtomicBool,
    /// The `hubVersion` of this socket's hello: 0 from the Worker, an older
    /// hub, or before the hello arrives.
    hub_version: std::sync::atomic::AtomicU32,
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
    /// This process's own sessions into the queue [`Self::next_session`]
    /// reads ([`Self::inject_session`]).
    local: mpsc::UnboundedSender<IncomingSession>,
    local_rx: Arc<tokio::sync::Mutex<mpsc::UnboundedReceiver<IncomingSession>>>,
    mailbox: Arc<tokio::sync::Mutex<mpsc::UnboundedReceiver<Vec<MailboxItem>>>>,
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
    // Direct: the base's raced, remembered dial (`signal_dial`, IPv6 and IPv4
    // racing). Through a proxy: `CONNECT` or SOCKS5 to the proxy.
    let direct = |_: &str, _: u16| {
        let request = &request;
        async move {
            crate::signal_dial::connect_tcp(request)
                .await
                .map_err(|error| crate::egress::EgressError::Io(error.to_string()))
        }
    };
    let (tcp, via) = crate::egress::connect_tcp_with(&host, port, secure, &egress, direct)
        .await
        .map_err(|error| SignalingError::Connect(error.to_string()))?;
    if let crate::egress::Via::Proxy(hop) = &via {
        tracing::info!(%hop, host, "signaling through the proxy");
    }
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
    crate::egress::note(crate::egress::PathKind::of(&via, &host));
    Ok(socket)
}

impl SignalingClient {
    pub(crate) async fn fresh_ice(&self) -> Result<crate::api::IceConfig, crate::api::ApiError> {
        crate::api::ApiClient::new(&self.shared.ice_base, &self.shared.token)
            .with_build_space(self.shared.build_space.clone())
            .ice()
            .await
    }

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
        let mut url = signal_url(base_url, team_id, device_id)?;
        // This network's netcheck when one is cached and the switch is on (PROTOCOL.md "Relay
        // placement", `netcheck.rs`); a connect never waits on a measurement.
        crate::netcheck::append_query(&mut url, base_url, build_space);
        let client = Self::open(url, base_url, token, device_id, build_space, egress).await?;
        // Measured after the upgrade, in the background: the next connect and relay join on this
        // network carry it.
        crate::netcheck::refresh_in_background(base_url, token, build_space, egress);
        Ok(client)
    }

    /// Open the socket at `url` (a [`signal_url`], maybe with more query),
    /// leaving this device as `egress` says.
    async fn open(
        url: String,
        base_url: &str,
        token: &str,
        device_id: &str,
        build_space: Option<&crate::build_space::BuildSpace>,
        egress: &crate::egress::Egress,
    ) -> Result<Self, SignalingError> {
        crate::install_crypto_provider();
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
        // Opened on the liveness thread (`liveness.rs`), so its reads, writes and keepalive run
        // there too. Within `CONNECT_WAIT`: an upgrade a loaded host or a lost answer stalls
        // would otherwise hold the reconnect, and the Mac stays offline, with no end.
        let connecting = crate::liveness::spawn(async move {
            match tokio::time::timeout(CONNECT_WAIT, open_socket(request, egress)).await {
                Ok(connected) => connected,
                Err(_) => Err(SignalingError::Connect(format!(
                    "no answer to the upgrade within {}s",
                    CONNECT_WAIT.as_secs()
                ))),
            }
        });
        let socket = connecting.await.map_err(|e| SignalingError::Connect(e.to_string()))??;
        let (sink, mut source) = socket.split();
        let out = Arc::new(SendQueue::default());
        let (incoming_tx, incoming_rx) = mpsc::unbounded_channel();
        let (local_tx, local_rx) = mpsc::unbounded_channel();
        let (mailbox_tx, mailbox_rx) = mpsc::unbounded_channel();
        let shared = Arc::new(Shared {
            device_id: device_id.to_owned(),
            ice_base: base_url
                .strip_prefix("ws")
                .map_or_else(|| base_url.to_owned(), |suffix| format!("http{suffix}")),
            token: token.to_owned(),
            build_space: build_space.cloned(),
            inbound: tokio::sync::watch::channel(0).0,
            opened: std::time::Instant::now(),
            last_inbound: Mutex::new((std::time::Instant::now(), std::time::SystemTime::now())),
            ping: Mutex::new((None, None)),
            out: Arc::clone(&out),
            sessions: Mutex::new(HashMap::new()),
            events: broadcast::channel(256).0,
            mailbox: mailbox_tx,
            closed: Mutex::new(None),
            pings_unanswered: std::sync::atomic::AtomicU32::new(0),
            link_stat_sent: Mutex::new(None),
            link_stat_refused: std::sync::atomic::AtomicBool::new(false),
            peer_relay_sent: Mutex::new(None),
            peer_relay_refused: std::sync::atomic::AtomicBool::new(false),
            peer_relays: Mutex::default(),
            early_relay_cue: std::sync::atomic::AtomicBool::new(false),
            local: std::sync::atomic::AtomicBool::new(false),
            hub_version: std::sync::atomic::AtomicU32::new(0),
        });
        let pinger = Arc::clone(&out);
        crate::liveness::spawn(async move { out.write_out(sink).await });
        let reader_shared = Arc::clone(&shared);
        crate::liveness::spawn(async move {
            let shared = reader_shared;
            let mut keepalive = next_keepalive(tokio::time::Instant::now());
            let mut last_inbound = tokio::time::Instant::now();
            let reason = loop {
                let next = tokio::select! {
                    next = source.next() => next,
                    () = tokio::time::sleep_until(keepalive) => {
                        let now = tokio::time::Instant::now();
                        // A tick this late means this process did not run (a starved or swapping
                        // host), not that the service went quiet: what it sent meanwhile is still
                        // unread. The stall is not counted as silence.
                        let late = now.saturating_duration_since(keepalive);
                        keepalive = next_keepalive(now);
                        if last_inbound.elapsed().saturating_sub(late) >= KEEPALIVE_TIMEOUT {
                            pinger.close();
                            break "signaling keepalive timed out".to_owned();
                        }
                        for signal in keepalive_signals() {
                            let is_app_ping = matches!(&signal, Signal::Text(text) if text == APP_PING);
                            let is_ping = signal == Signal::Ping;
                            if pinger.push_keepalive(signal).is_ok() {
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
            *shared.closed.lock().unwrap_or_else(PoisonError::into_inner) = Some(reason.clone());
            let sessions: Vec<_> = shared
                .sessions
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .drain()
                .map(|(_, tx)| tx)
                .collect();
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
            local: local_tx,
            local_rx: Arc::new(tokio::sync::Mutex::new(local_rx)),
            incoming: Arc::new(tokio::sync::Mutex::new(incoming_rx)),
            mailbox: Arc::new(tokio::sync::Mutex::new(mailbox_rx)),
        })
    }

    pub fn device_id(&self) -> &str {
        &self.shared.device_id
    }

    /// Connect to a Mac's local hub (`local_hub.rs`) at `ws://host:port`:
    /// no Worker, no account token (`token` is the hub's own). The URL
    /// carries this side's [`HUB_VERSION`](crate::local::HUB_VERSION)
    /// (`&hubVersion=`), which an older hub ignores.
    pub async fn connect_local(base_url: &str, token: &str, device_id: &str) -> Result<Self, SignalingError> {
        let url = format!(
            "{}&{}={}",
            signal_url(base_url, crate::local::LOCAL_TEAM, device_id)?,
            crate::local::HUB_VERSION_PARAM,
            crate::local::HUB_VERSION
        );
        // A hub on this network: never through a proxy (its address is local).
        let local = crate::egress::Egress { proxy: crate::egress::ProxyConfig::Direct, ..Default::default() };
        let client = Self::open(url, base_url, token, device_id, None, &local).await?;
        client.shared.local.store(true, std::sync::atomic::Ordering::Relaxed);
        Ok(client)
    }

    /// The hub's wire version from its hello ([`crate::local::HUB_VERSION`]):
    /// 0 from the Worker, from a hub older than the field, or before the
    /// hello arrived.
    pub fn hub_version(&self) -> u32 {
        self.shared.hub_version.load(std::sync::atomic::Ordering::Relaxed)
    }

    /// Whether this socket runs to a Mac's local hub rather than the Worker.
    pub fn is_local(&self) -> bool {
        self.shared.local.load(std::sync::atomic::Ordering::Relaxed)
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

    /// The next session a peer started (a Mac answering dials), already
    /// subscribed; `None` once the socket is closed. Drop or
    /// [`unsubscribe`](Self::unsubscribe) a session you refuse.
    pub async fn next_session(&self) -> Option<IncomingSession> {
        let mut incoming = self.incoming.lock().await;
        let mut local = self.local_rx.lock().await;
        tokio::select! {
            biased;
            // Never `None`: this client holds the sender.
            Some(session) = local.recv() => Some(session),
            session = incoming.recv() => session,
        }
    }

    /// Queue a session this process started itself (a resumed dormant
    /// tunnel) for [`Self::next_session`]; `false` once the socket is gone.
    pub(crate) fn inject_session(&self, session: IncomingSession) -> bool {
        self.closed_reason().is_none() && self.local.send(session).is_ok()
    }

    /// Route every later signal and relay frame of `session_id` to the
    /// returned receiver.
    pub fn subscribe(&self, session_id: &str) -> mpsc::UnboundedReceiver<SessionEvent> {
        let (tx, rx) = mpsc::unbounded_channel();
        if self.closed_reason().is_some() {
            let _ = tx.send(SessionEvent::Disconnected);
        }
        self.shared.sessions.lock().unwrap_or_else(PoisonError::into_inner).insert(session_id.to_owned(), tx);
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
        let message = SignalMessage::Signal(Box::new(SignalEnvelope {
            to: to.to_owned(),
            from: self.shared.device_id.clone(),
            session_id: session_id.to_owned(),
            payload,
            from_user_id: None,
            relay_ticket: None,
        }));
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

    /// Offer this device as a peer relay at `url` to its owner's other devices (`peer_relay`,
    /// PROTOCOL.md "Peer relays"; an empty `url` withdraws it). The service puts it in this
    /// device's presence while its socket is open. Sent only while [`crate::peer_relay::enabled`]
    /// and until an older Worker refused the frame on this socket: `Ok(false)` when not sent.
    pub fn send_peer_relay(&self, url: &str) -> Result<bool, SignalingError> {
        if !crate::peer_relay::enabled()
            || self.shared.peer_relay_refused.load(std::sync::atomic::Ordering::Relaxed)
        {
            return Ok(false);
        }
        let text = serde_json::json!({"type": "peer_relay", "url": url}).to_string();
        *self.shared.peer_relay_sent.lock().unwrap_or_else(PoisonError::into_inner) =
            Some(std::time::Instant::now());
        self.shared.out.push_signal(Signal::Text(text)).map(|()| true)
    }

    /// The peer relay offers this socket heard over hub presence (RFD 0142 T-d), as of now.
    pub fn peer_relays(&self) -> crate::peer_relay::PeerRelayBook {
        self.shared.peer_relays.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }

    /// Let a `wg-relay` that arrives for an unknown session open it (default off: it is
    /// dropped). The answer then joins the relay at once, with the Bearer token (and a
    /// relay ticket only if the service stamped one), and waits for the `wg-init`
    /// ([`crate::dial::answer`]).
    pub fn accept_early_relay_cue(&self, accept: bool) {
        self.shared.early_relay_cue.store(accept, std::sync::atomic::Ordering::Relaxed);
    }

    /// Whether this socket still sends `link_stat`: false once an older Worker refused one.
    pub fn sends_link_stats(&self) -> bool {
        !self.shared.link_stat_refused.load(std::sync::atomic::Ordering::Relaxed)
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

    /// Whether `text` is an older Worker's refusal of the `link_stat` or `peer_relay` this socket
    /// just sent: a session-less `bad_request "unknown frame type"` within
    /// [`LINK_STAT_ANSWER_WITHIN`] of it (the later of the two, when both went out). It stops
    /// that frame on this socket; it never reaches a dial (it would fail every dial in flight).
    fn answers_link_stat(&self, text: &str) -> bool {
        if !text.contains(UNKNOWN_FRAME_TYPE) {
            return false;
        }
        let recent = |sent: &Mutex<Option<std::time::Instant>>| {
            (*sent.lock().unwrap_or_else(PoisonError::into_inner))
                .filter(|at| at.elapsed() < LINK_STAT_ANSWER_WITHIN)
        };
        let (refused, frame) = match (recent(&self.link_stat_sent), recent(&self.peer_relay_sent)) {
            (None, None) => return false,
            (Some(stat), Some(peer)) if stat >= peer => (&self.link_stat_refused, "link_stat"),
            (Some(_), None) => (&self.link_stat_refused, "link_stat"),
            _ => (&self.peer_relay_refused, "peer_relay"),
        };
        match serde_json::from_str::<SignalMessage>(text) {
            Ok(SignalMessage::Error { code, message, session_id: None })
                if code == "bad_request" && message == UNKNOWN_FRAME_TYPE =>
            {
                refused.store(true, std::sync::atomic::Ordering::Relaxed);
                tracing::debug!(frame, "this Worker does not take the frame; not sending it on this socket");
                true
            }
            _ => false,
        }
    }

    fn dispatch_text(&self, text: &str, incoming: &mpsc::UnboundedSender<IncomingSession>) {
        if self.answers_link_stat(text) || self.answers_app_ping(text) {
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
            SignalMessage::Hello { you, macs, hub_version } => {
                self.hub_version.store(hub_version, std::sync::atomic::Ordering::Relaxed);
                self.peer_relays.lock().unwrap_or_else(PoisonError::into_inner).hello(&macs);
                let _ = self.events.send(SignalingEvent::Hello { you, macs });
            }
            SignalMessage::Presence { mac } => {
                self.peer_relays.lock().unwrap_or_else(PoisonError::into_inner).presence(&mac);
                let _ = self.events.send(SignalingEvent::Presence(mac));
            }
            SignalMessage::Error { code, message, session_id } => {
                let _ = self.events.send(SignalingEvent::Error { code, message, session_id });
            }
            SignalMessage::Mailbox { items } => {
                let _ = self.mailbox.send(items.clone());
                let _ = self.events.send(SignalingEvent::Mailbox(items));
            }
            SignalMessage::MailboxAck { .. } => {}
            SignalMessage::Signal(envelope) => {
                let envelope = *envelope;
                let mut sessions = self.sessions.lock().unwrap_or_else(PoisonError::into_inner);
                if let Some(tx) = sessions.get(&envelope.session_id) {
                    if tx.send(SessionEvent::Signal(envelope.clone())).is_err() {
                        sessions.remove(&envelope.session_id);
                    }
                    return;
                }
                let early_cue = matches!(envelope.payload, SignalPayload::WgRelay { .. })
                    && self.early_relay_cue.load(std::sync::atomic::Ordering::Relaxed);
                if !early_cue
                    && !matches!(
                        envelope.payload,
                        SignalPayload::WebrtcOffer { .. }
                            | SignalPayload::WgInit { .. }
                            | SignalPayload::TailnetInit { .. }
                    )
                {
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

/// How long the old signaling socket may take to answer after a network
/// change when no new one could open (the old network's socket is usually
/// dead, and `bye` and new dials need a live one).
pub const NETWORK_PROBE: std::time::Duration = std::time::Duration::from_millis(1000);
/// The shortest wait for that answer: a few round trips of a fast network, plus scheduling.
pub const NETWORK_PROBE_FLOOR: std::time::Duration = std::time::Duration::from_millis(300);

/// How long to wait for the old socket after a network change: four of its measured round
/// trips (a live socket answers in one), between [`NETWORK_PROBE_FLOOR`] and [`NETWORK_PROBE`].
/// A flat 1 s was 90% of a roam's reconnect at an 80 ms round trip (ask-48f698fc26); a socket
/// that never timed a pong keeps the full second.
pub fn network_probe(rtt: Option<std::time::Duration>) -> std::time::Duration {
    rtt.map_or(NETWORK_PROBE, |rtt| (rtt * 4).clamp(NETWORK_PROBE_FLOOR, NETWORK_PROBE))
}

/// The shortest wait for a new signaling socket after a network change while an old one could
/// be kept: a WebSocket open on a new path (TCP, TLS, upgrade) at a slow cellular round trip.
pub const NETWORK_OPEN_FLOOR: std::time::Duration = std::time::Duration::from_millis(1000);
/// The longest such wait, and the wait for an old socket that never timed a pong.
pub const NETWORK_OPEN_CAP: std::time::Duration = std::time::Duration::from_millis(3000);

/// How long a new signaling socket may take to open after a network change before a live old
/// socket is kept instead: eight of the old socket's round trips (an open takes three or four),
/// between [`NETWORK_OPEN_FLOOR`] and [`NETWORK_OPEN_CAP`]. Unbounded, a new route that drops
/// every packet held the roam until the OS gave up on the TCP connect.
pub fn network_open_budget(rtt: Option<std::time::Duration>) -> std::time::Duration {
    rtt.map_or(NETWORK_OPEN_CAP, |rtt| (rtt * 8).clamp(NETWORK_OPEN_FLOOR, NETWORK_OPEN_CAP))
}

/// Which signaling socket a network change left ([`after_network_change`]).
#[derive(Debug)]
pub enum AfterNetworkChange<T, E> {
    /// A new socket opened on the new path: use it (and [`crate::dial::wireguard::rehome`] every
    /// session onto it, if the opener did not).
    Opened(T),
    /// No new socket opened in time, and the old one answered its probe: keep the old one.
    /// `open_slow`: the open was still going when its budget passed (it is dropped).
    OldAnswered { open_slow: bool },
    /// Neither: the open failed (its error) or there was no old socket to keep.
    Failed(Option<E>),
}

impl<T, E> AfterNetworkChange<T, E> {
    /// Whether the old socket answered (it is the one to keep).
    pub fn old_answered(&self) -> bool {
        matches!(self, Self::OldAnswered { .. })
    }
}

/// The signaling socket after a network change: `open` (a new socket on the new path) starts at
/// once, and the old socket is probed beside it, never before it.
///
/// A changed path is proof that the old socket's is gone (its TCP connection is bound to the
/// old interface or route), as Chromium treats an IP address change for its TCP sockets
/// (`ERR_NETWORK_CHANGED`, no probe). Probing the old socket first and opening only once that
/// probe timed out put the probe's whole window ([`network_probe`], up to 1 s) in front of every
/// roam's signaling: the peer learns the phone's new relayed address only through the new
/// socket, so a port-restricted Mac could not answer until then (netlab `move`, about 1.2 s of
/// a 1.4 s recovery).
///
/// The open is bounded while there is an old socket to keep ([`network_open_budget`]): a new
/// route that drops every packet would otherwise hold the roam until the OS gives up on the TCP
/// connect. Once that budget passes the probe has its answer: a live old socket is kept, else
/// the open is waited for (the only way back).
pub async fn after_network_change<T, E>(
    old: Option<&SignalingClient>,
    open: impl std::future::Future<Output = Result<T, E>>,
) -> AfterNetworkChange<T, E> {
    let Some(old) = old else {
        return match open.await {
            Ok(socket) => AfterNetworkChange::Opened(socket),
            Err(error) => AfterNetworkChange::Failed(Some(error)),
        };
    };
    let rtt = old.rtt();
    let probe = {
        let old = old.clone();
        tokio::spawn(async move { old.probe(network_probe(rtt)).await })
    };
    // Aborts the probe whichever way this returns (a dropped caller too).
    struct AbortOnDrop(tokio::task::JoinHandle<bool>);
    impl Drop for AbortOnDrop {
        fn drop(&mut self) {
            self.0.abort();
        }
    }
    let mut probe = AbortOnDrop(probe);
    tokio::pin!(open);
    match tokio::time::timeout(network_open_budget(rtt), open.as_mut()).await {
        Ok(Ok(socket)) => AfterNetworkChange::Opened(socket),
        Ok(Err(error)) => {
            if (&mut probe.0).await.unwrap_or(false) {
                AfterNetworkChange::OldAnswered { open_slow: false }
            } else {
                AfterNetworkChange::Failed(Some(error))
            }
        }
        Err(_) => {
            if (&mut probe.0).await.unwrap_or(false) {
                return AfterNetworkChange::OldAnswered { open_slow: true };
            }
            match open.await {
                Ok(socket) => AfterNetworkChange::Opened(socket),
                Err(error) => AfterNetworkChange::Failed(Some(error)),
            }
        }
    }
}

#[cfg(test)]
mod network_change_tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn the_wait_after_a_network_change_follows_the_sockets_round_trip() {
        assert_eq!(network_probe(None), NETWORK_PROBE);
        assert_eq!(network_probe(Some(Duration::from_millis(10))), NETWORK_PROBE_FLOOR);
        assert_eq!(network_probe(Some(Duration::from_millis(100))), Duration::from_millis(400));
        assert_eq!(network_probe(Some(Duration::from_secs(2))), NETWORK_PROBE);
    }

    #[test]
    fn the_new_sockets_open_after_a_network_change_is_bounded_by_the_old_ones_round_trip() {
        assert_eq!(network_open_budget(None), NETWORK_OPEN_CAP);
        assert_eq!(network_open_budget(Some(Duration::from_millis(80))), NETWORK_OPEN_FLOOR);
        assert_eq!(network_open_budget(Some(Duration::from_millis(200))), Duration::from_millis(1600));
        assert_eq!(network_open_budget(Some(Duration::from_secs(1))), NETWORK_OPEN_CAP);
        // Past the budget the old socket's probe has its answer: the probe is never longer.
        assert!(NETWORK_PROBE <= NETWORK_OPEN_FLOOR);
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_keepalive_tick_sends_the_websocket_ping_and_the_application_ping() {
        use crate::send_queue::Signal;
        assert_eq!(super::keepalive_signals(), [Signal::Ping, Signal::Text("ping".to_owned())]);
        // The service's answer is not a signaling message; the reader ignores it.
        assert!(serde_json::from_str::<super::SignalMessage>("pong").is_err());
    }

    fn shared_for_test() -> (super::Shared, broadcast::Receiver<SignalingEvent>) {
        let (mailbox, _rx) = mpsc::unbounded_channel();
        let events = broadcast::channel(16).0;
        let rx = events.subscribe();
        let shared = super::Shared {
            device_id: "d".into(),
            ice_base: String::new(),
            token: String::new(),
            build_space: None,
            local: std::sync::atomic::AtomicBool::new(false),
            hub_version: std::sync::atomic::AtomicU32::new(0),
            inbound: tokio::sync::watch::channel(0).0,
            opened: std::time::Instant::now(),
            last_inbound: Mutex::new((std::time::Instant::now(), std::time::SystemTime::now())),
            ping: Mutex::new((None, None)),
            out: Arc::new(SendQueue::default()),
            sessions: Mutex::new(HashMap::new()),
            events,
            mailbox,
            closed: Mutex::new(None),
            pings_unanswered: std::sync::atomic::AtomicU32::new(0),
            link_stat_sent: Mutex::new(None),
            link_stat_refused: std::sync::atomic::AtomicBool::new(false),
            peer_relay_sent: Mutex::new(None),
            peer_relay_refused: std::sync::atomic::AtomicBool::new(false),
            peer_relays: Mutex::default(),
            early_relay_cue: std::sync::atomic::AtomicBool::new(false),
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
            r#"{"type":"mailbox","items":[{"id":"r1","from":"p","sealed":"AQ","at":5},{"id":"r2","from":"p","sealed":"AQ"},{"id":"r3","from":"p","sealed":"AQ","at":6,"seq":7}]}"#,
        )
        .unwrap();
        let SignalMessage::Mailbox { items } = frame else { panic!("{frame:?}") };
        assert_eq!(
            items[0],
            MailboxItem { id: "r1".into(), from: "p".into(), sealed: "AQ".into(), at: Some(5), seq: None }
        );
        assert_eq!(items[1].at, None);
        // A store-and-forward hub (API 0.18.0) adds each item's `seq`; an older one sends none.
        assert_eq!((items[1].seq, items[2].seq), (None, Some(7)));
        assert_eq!(
            serde_json::to_value(&items[2]).unwrap(),
            serde_json::json!({"id":"r3","from":"p","sealed":"AQ","at":6,"seq":7})
        );
        assert!(serde_json::to_value(&items[0]).unwrap().get("seq").is_none());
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

    /// Early relay ticket, both ways: an older phone's `wg-init` (no
    /// `ticketEarly`) reads as not asking, a new one that does not ask writes
    /// no field an older service or Mac could trip on, and only an asking one
    /// writes `ticketEarly: true`. `wg-ticket` carries nothing but its kind.
    #[test]
    fn early_ticket_is_asked_only_by_a_new_dialer() {
        let old: SignalPayload = serde_json::from_value(serde_json::json!(
            {"kind":"wg-init","publicKey":"k","endpoints":[],"overlayIP":"10.77.0.2","relay":"now"}))
        .unwrap();
        assert!(matches!(old, SignalPayload::WgInit { ticket_early: false, .. }));
        let init = |ticket_early| SignalPayload::WgInit {
            public_key: "k".into(),
            endpoints: Vec::new(),
            overlay_ip: "10.77.0.2".into(),
            lanes: Vec::new(),
            relayed: Vec::new(),
            relayed_tls: Vec::new(),
            version: 0,
            relay: Some(RELAY_NOW.into()),
            ticket_early,
            relay_rtt: BTreeMap::new(),
            hop: None,
        };
        let quiet = serde_json::to_value(init(false)).unwrap();
        assert!(quiet.get("ticketEarly").is_none(), "{quiet}");
        let asking = serde_json::to_value(init(true)).unwrap();
        assert_eq!(asking["ticketEarly"], serde_json::json!(true));
        let ticket: SignalEnvelope = serde_json::from_value(serde_json::json!(
            {"to":"phone","from":"mac","sessionId":"s","payload":{"kind":"wg-ticket"},"relayTicket":"t"}))
        .unwrap();
        assert!(matches!(ticket.payload, SignalPayload::WgTicket {}));
        assert_eq!(ticket.relay_ticket.as_deref(), Some("t"));
    }

    #[test]
    fn wire_shapes_match_the_contract() {
        let offer = SignalMessage::Signal(Box::new(SignalEnvelope {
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
        }));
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
    fn wg_endpoints_mapped_label_old_and_new() {
        // A new Mac's announcement: the mapped address is a plain endpoint
        // plus the label, which an older phone (unknown fields) skips.
        let new = SignalPayload::WgEndpoints {
            generation: 5,
            endpoints: vec!["192.168.1.9:4000".into(), "203.0.113.7:4000".into()],
            relayed: Vec::new(),
            relayed_tls: Vec::new(),
            mapped: vec!["203.0.113.7:4000".into()],
            mapped_by: Some("upnp".into()),
            hop: None,
        };
        let value = serde_json::to_value(&new).unwrap();
        assert_eq!(value["mapped"], serde_json::json!(["203.0.113.7:4000"]));
        assert_eq!(value["mappedBy"], "upnp");
        assert_eq!(value["endpoints"][1], "203.0.113.7:4000");
        assert_eq!(serde_json::from_value::<SignalPayload>(value).unwrap(), new);
        // An older Mac's: nothing mapped, and nothing new written back.
        let old: SignalPayload = serde_json::from_value(serde_json::json!(
            {"kind":"wg-endpoints","generation":1,"endpoints":["203.0.113.7:4000"]}))
        .unwrap();
        assert!(
            matches!(&old, SignalPayload::WgEndpoints { mapped, mapped_by: None, .. } if mapped.is_empty())
        );
        let text = serde_json::to_string(&old).unwrap();
        assert!(!text.contains("mapped"), "{text}");
    }

    /// Relay ranking (`relayRtt`), old and new both ways: a new peer's
    /// vector round-trips; an older peer's message (no field) parses with an
    /// empty vector and writes none back; and the new field is only an extra
    /// key that a decoder without it skips.
    #[test]
    fn wg_relay_rtt_old_and_new() {
        for kind in ["wg-init", "wg-resp"] {
            let json = serde_json::json!(
                {"kind":kind,"publicKey":"k","endpoints":[],"overlayIP":"10.77.0.1",
                 "relayRtt":{"turn-a.example":18,"turn-b.example":10000}});
            let new: SignalPayload = serde_json::from_value(json.clone()).unwrap();
            let vector = match &new {
                SignalPayload::WgInit { relay_rtt, .. } | SignalPayload::WgResp { relay_rtt, .. } => {
                    relay_rtt.clone()
                }
                other => panic!("{other:?}"),
            };
            assert_eq!(vector.get("turn-a.example"), Some(&18));
            assert_eq!(vector.len(), 2);
            assert_eq!(serde_json::to_value(&new).unwrap()["relayRtt"], json["relayRtt"]);

            // An older peer's message: no vector, none written back.
            let old: SignalPayload = serde_json::from_value(serde_json::json!(
                {"kind":kind,"publicKey":"k","endpoints":[],"overlayIP":"10.77.0.1"}))
            .unwrap();
            assert!(matches!(&old,
                SignalPayload::WgInit { relay_rtt, .. } | SignalPayload::WgResp { relay_rtt, .. } if relay_rtt.is_empty()));
            assert!(!serde_json::to_string(&old).unwrap().contains("relayRtt"));

            // An older peer decoding the new message: the fields it knows,
            // the vector skipped (a decoder of the pre-field shape).
            #[derive(Deserialize)]
            #[allow(dead_code)]
            struct OlderWg {
                kind: String,
                #[serde(rename = "publicKey")]
                public_key: String,
                endpoints: Vec<String>,
                #[serde(rename = "overlayIP")]
                overlay_ip: String,
            }
            let older: OlderWg = serde_json::from_value(serde_json::to_value(&new).unwrap()).unwrap();
            assert_eq!(older.kind, kind);
        }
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

    /// Lockstep (P7 13f): the Worker's hello has no `hubVersion` (0) and
    /// writes none back; a newer hub's hello, with fields this side does not
    /// know yet, still parses.
    #[test]
    fn lockstep_hello_hub_version_both_ways() {
        let worker: SignalMessage = serde_json::from_str(r#"{"type":"hello","you":"p","macs":[]}"#).unwrap();
        assert!(matches!(worker, SignalMessage::Hello { hub_version: 0, .. }));
        assert!(!serde_json::to_string(&worker).unwrap().contains("hubVersion"));
        let newer: SignalMessage = serde_json::from_str(
            r#"{"type":"hello","you":"p","macs":[{"deviceId":"m","name":"","online":true,"future":1}],
                "hubVersion":9,"caps":["x"],"future":{"a":1}}"#,
        )
        .unwrap();
        assert!(matches!(newer, SignalMessage::Hello { hub_version: 9, ref macs, .. } if macs.len() == 1));
        let ours =
            SignalMessage::Hello { you: "p".into(), macs: vec![], hub_version: crate::local::HUB_VERSION };
        let text = serde_json::to_string(&ours).unwrap();
        assert!(text.contains(&format!("\"hubVersion\":{}", crate::local::HUB_VERSION)), "{text}");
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
