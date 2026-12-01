//! The link's WebSocket relay (PROTOCOL.md "WebSocket relay"): WireGuard
//! datagrams in relay frames (`cmux_transport::relay_frame`, the frame the
//! host relay uses) over one WebSocket to the mobile Worker, on the host the
//! app already signs in and signals through. It is the last way a session
//! reaches its peer, after plain UDP and TURN (over UDP, then TLS on 443),
//! for networks that let only cmux's own domains out, or only real HTTP
//! inside TLS through an inspecting proxy: the join is a plain HTTP/1.1
//! `GET` with `Upgrade: websocket` on 443, the same as the signaling socket.
//!
//! The relay is one more carrier of the session's WireGuard tunnel
//! ([`super::wireguard`]): the Worker sees ciphertext and two device ids,
//! never the link. A side joins when nothing it tried reached the peer
//! (or the peer asks, or a debug option forces it), and leaves once a
//! better route carries both directions again.

use std::future::Future;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use cmux_braid_carrier::{Carrier, CarrierKind, Endpoint, OpenFuture};
use cmux_transport::relay_frame::{FrameKind, PeerId, RELAY_FRAME_MAX_PAYLOAD, RelayFrame};
use futures_util::{SinkExt, StreamExt};
use serde::Serialize;
use tokio::sync::{broadcast, mpsc, watch};
use tokio::task::JoinHandle;
use tokio::time::Instant;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

use crate::build_space::BuildSpace;
use crate::class_queue::{ClassQueue, Queued, SendClass};

/// The WebSocket subprotocol a join offers (the Worker selects it).
pub const SUBPROTOCOL: &str = "cmux-relay.v1";
/// The header a join presents this device's relay ticket in: the
/// `relayTicket` the service stamped on the session's signals to this device.
pub const TICKET_HEADER: &str = "x-cmux-relay-ticket";
/// The relay's stand-in for the peer's address: a route through the relay
/// names no real address, and this one is never a peer endpoint.
pub const RELAY_PEER: SocketAddr = SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), 443);
/// Bound on the join: TCP, TLS and the upgrade.
pub const JOIN_WAIT: Duration = Duration::from_secs(10);
/// The application ping (answered by the relay without waking it), so a
/// proxy or NAT that drops idle connections keeps this one.
const PING_EVERY: Duration = Duration::from_secs(20);
/// Nothing at all from the relay this long (pongs included): the socket is
/// dead (a middlebox that black-holed it without a reset).
const SILENT_DEAD: Duration = Duration::from_secs(50);
/// A write that takes longer than this means the stream is stuck.
const WRITE_WAIT: Duration = Duration::from_secs(10);
/// Datagrams received before new ones are dropped.
const INBOUND_QUEUE: usize = 1024;
/// The application ping and its answer (the signaling socket's, PROTOCOL.md).
const APP_PING: &str = "ping";

/// A current access token, asked for at each join (a session outlives any
/// one token).
pub type TokenFuture = Pin<Box<dyn Future<Output = Option<String>> + Send>>;

/// Where this side joins the relay, and as whom.
#[derive(Clone)]
pub struct RelayEndpoint {
    /// The Worker's base URL (`https://mobile-api.cmux.dev`), the one
    /// signaling uses.
    pub base_url: String,
    /// A dev build's build space, sent like on every other request.
    pub build_space: Option<BuildSpace>,
    /// This side's device id: the relay admits the two devices of the
    /// session.
    pub device_id: String,
    /// How a join leaves this device: the system's proxy for the service
    /// (`CONNECT`, PAC included) and the OS trust store, as signaling. The
    /// dial sets it from [`super::DialOptions::egress`].
    pub egress: crate::egress::Egress,
    /// Relays a join races after [`Self::base_url`] (RFD 0164 CF3, [`crate::own_relay`]): our
    /// own `cmux-relay`s serving the same join. Empty (the default) leaves one dial to
    /// `base_url`, as before.
    pub alternates: Vec<String>,
    token: Arc<dyn Fn() -> TokenFuture + Send + Sync>,
}

impl std::fmt::Debug for RelayEndpoint {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("RelayEndpoint")
            .field("base_url", &self.base_url)
            .field("device_id", &self.device_id)
            .field("alternates", &self.alternates)
            .finish_non_exhaustive()
    }
}

impl RelayEndpoint {
    /// An endpoint that asks `token` for an access token at each join.
    pub fn new(
        base_url: impl Into<String>,
        build_space: Option<BuildSpace>,
        device_id: impl Into<String>,
        token: impl Fn() -> TokenFuture + Send + Sync + 'static,
    ) -> Self {
        Self {
            base_url: base_url.into(),
            build_space,
            device_id: device_id.into(),
            egress: crate::egress::Egress::default(),
            alternates: crate::own_relay::urls(),
            token: Arc::new(token),
        }
    }

    /// An endpoint with one fixed token (the phone's dial carries a fresh one).
    pub fn with_token(
        base_url: impl Into<String>,
        build_space: Option<BuildSpace>,
        device_id: impl Into<String>,
        token: impl Into<String>,
    ) -> Self {
        let token: String = token.into();
        Self::new(base_url, build_space, device_id, move || {
            let token = token.clone();
            Box::pin(async move { Some(token) })
        })
    }

    /// The host a join connects to (for the network diagnosis).
    pub fn host(&self) -> String {
        let rest = self.base_url.split_once("://").map_or(self.base_url.as_str(), |(_, rest)| rest);
        rest.split(['/', '?']).next().unwrap_or_default().to_owned()
    }

    /// This endpoint as a braid carrier endpoint (RFD 0164 B7): the WebSocket relay, the last
    /// rung of every ladder. The address carries the port the join dials (443, or 80 for a plain
    /// `http://` service, unless the URL names one).
    pub fn carrier_endpoint(&self) -> Endpoint {
        let host = self.host();
        let plain = self.base_url.starts_with("http://") || self.base_url.starts_with("ws://");
        let named_port = host.rsplit_once(':').is_some_and(|(name, port)| {
            !name.is_empty() && !port.ends_with(']') && port.parse::<u16>().is_ok()
        });
        let address =
            if named_port { host.clone() } else { format!("{host}:{}", if plain { 80 } else { 443 }) };
        Endpoint { kind: CarrierKind::WssRelay, address, host, login: None }
    }
}

/// The relay as a braid carrier ([`cmux_braid_carrier::Carrier`]): opening its endpoint joins
/// `session_id`'s relay as the endpoint's device, taking only `peer_device`'s frames.
pub struct RelayRung<'a> {
    pub endpoint: &'a RelayEndpoint,
    pub session_id: &'a str,
    pub peer_device: &'a str,
    pub ticket: Option<&'a str>,
}

impl Carrier for RelayRung<'_> {
    type Link = RelayCarrier;

    fn kind(&self) -> CarrierKind {
        CarrierKind::WssRelay
    }

    fn open<'b>(&'b self, endpoint: &'b Endpoint) -> OpenFuture<'b, RelayCarrier> {
        Box::pin(async move {
            if endpoint.kind != CarrierKind::WssRelay {
                return Err(std::io::Error::other("the endpoint is another carrier's"));
            }
            RelayCarrier::join(self.endpoint, self.session_id, self.peer_device, self.ticket)
                .await
                .map_err(std::io::Error::other)
        })
    }
}

impl<'a> RelayRung<'a> {
    /// The rung joining `session_id` as `endpoint`'s device, taking `peer_device`'s frames.
    pub fn new(
        endpoint: &'a RelayEndpoint,
        session_id: &'a str,
        peer_device: &'a str,
        ticket: Option<&'a str>,
    ) -> Self {
        Self { endpoint, session_id, peer_device, ticket }
    }

    /// [`Carrier::open`] on this rung's own endpoint, with the failure as the relay's own (the
    /// session's retries read [`RelayFailure::is_final`]).
    pub async fn join(&self) -> Result<RelayCarrier, RelayFailure> {
        self.join_preferring(None).await.map(|(carrier, _)| carrier)
    }

    /// [`Self::join`], answering which of our own relays carried it (`None`: the endpoint's,
    /// the service's). `prefer`, when it is one of [`RelayEndpoint::alternates`], is raced
    /// first and the endpoint's own after it: the relay the peer named in its `wg-relay` cue
    /// (RFD 0164 CF3), so both ends meet there when one of them cannot reach the service's.
    /// A URL not on this side's own list is ignored: a cue never makes this side dial a host
    /// it was not configured with.
    pub async fn join_preferring(
        &self,
        prefer: Option<&str>,
    ) -> Result<(RelayCarrier, Option<String>), RelayFailure> {
        if self.endpoint.alternates.is_empty() {
            let endpoint = self.endpoint.carrier_endpoint();
            return self.open(&endpoint).await.map(|carrier| (carrier, None)).map_err(RelayFailure::from_io);
        }
        let mut targets = Vec::with_capacity(1 + self.endpoint.alternates.len());
        let prefer = prefer.filter(|url| self.endpoint.alternates.iter().any(|own| own == url));
        if let Some(url) = prefer {
            targets.push(url.to_owned());
        }
        targets.push(self.endpoint.base_url.clone());
        targets.extend(self.endpoint.alternates.iter().filter(|own| Some(own.as_str()) != prefer).cloned());
        let (carrier, index) = self.race_targets(&targets).await?;
        let won = &targets[index];
        Ok((carrier, (*won != self.endpoint.base_url).then(|| won.clone())))
    }

    /// [`Self::join`] with alternates (RFD 0164 CF3): the endpoint's own relay first, then each
    /// of [`RelayEndpoint::alternates`] [`ALTERNATE_STAGGER`] after the one before, each given
    /// the join's whole wait; the first relay to admit the device wins and the others are
    /// dropped. A refusal from one (Cloudflare's relay off, `503`) does not stop the rest. The
    /// error, when none admits, is the last one's. Answers which relay won (0: the endpoint's).
    pub async fn join_racing(&self) -> Result<(RelayCarrier, usize), RelayFailure> {
        let mut targets = Vec::with_capacity(1 + self.endpoint.alternates.len());
        targets.push(self.endpoint.base_url.clone());
        targets.extend(self.endpoint.alternates.iter().cloned());
        self.race_targets(&targets).await
    }

    /// The race behind [`Self::join_racing`] and [`Self::join_preferring`], over `targets` in
    /// order; answers the winner's index in `targets`.
    async fn race_targets(&self, targets: &[String]) -> Result<(RelayCarrier, usize), RelayFailure> {
        let policy = cmux_braid_path::race::RacePolicy {
            stagger: ALTERNATE_STAGGER,
            attempt_timeout: JOIN_WAIT,
            last_attempt_timeout: JOIN_WAIT,
            max_in_flight: targets.len(),
            max_attempts: targets.len(),
        };
        let won = cmux_braid_path::race::race(targets, policy, |base_url: String| async move {
            let primary = base_url == self.endpoint.base_url;
            let mut endpoint = self.endpoint.clone();
            endpoint.base_url = base_url;
            endpoint.alternates.clear();
            let result = if primary {
                RelayCarrier::join(&endpoint, self.session_id, self.peer_device, self.ticket).await
            } else {
                // Our relay places nothing: no netcheck.
                RelayCarrier::join_with(&endpoint, self.session_id, self.peer_device, self.ticket, None).await
            };
            result.map_err(std::io::Error::other)
        })
        .await
        .map_err(RelayFailure::from_io)?;
        if won.target_index != 0 {
            tracing::info!(
                relay = won.target_index,
                elapsed_ms = won.elapsed.as_millis() as u64,
                "link relay joined through an alternate"
            );
        }
        Ok((won.value, won.target_index))
    }
}

/// How long the endpoint's own relay has alone before an alternate starts ([`RelayRung::join_racing`]).
pub const ALTERNATE_STAGGER: Duration = Duration::from_millis(250);

/// `https://host` → `wss://host/v1/relay/<session>?deviceId=<id>`.
pub fn relay_url(base_url: &str, session_id: &str, device_id: &str) -> Option<String> {
    let base = base_url.trim_end_matches('/');
    let ws = if let Some(rest) = base.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if let Some(rest) = base.strip_prefix("http://") {
        format!("ws://{rest}")
    } else if base.starts_with("ws://") || base.starts_with("wss://") {
        base.to_owned()
    } else {
        return None;
    };
    let id_ok = |text: &str| !text.is_empty() && text.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-');
    (id_ok(session_id) && id_ok(device_id))
        .then(|| format!("{ws}/v1/relay/{session_id}?deviceId={device_id}"))
}

/// [`relay_url`] with `&netcheck=<value>` when there is one (PROTOCOL.md
/// "Relay placement": a client may add its netcheck to a relay join).
pub fn join_url(base_url: &str, session_id: &str, device_id: &str, netcheck: Option<&str>) -> Option<String> {
    let mut url = relay_url(base_url, session_id, device_id)?;
    crate::netcheck::with_value(&mut url, netcheck);
    Some(url)
}

/// Why a join failed: what the network diagnosis tells the person.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum RelayFailure {
    /// No access token to join with.
    NoToken,
    /// The service answered and refused (`401` a token, `403`
    /// `not_in_session`, `404` an older service without the relay, `503`
    /// `relay_off`), or the system's proxy needs a sign-in (`407`).
    Refused { status: u16, code: String },
    /// The system's proxy would not carry the join (its policy, or the
    /// network needs a proxy and none is set). Not final: the proxy
    /// settings can change with the network.
    ProxyRefused { detail: String },
    /// The TLS handshake failed: a certificate this side does not trust,
    /// as a TLS-inspecting proxy presents.
    TlsRejected { detail: String },
    /// No connection: DNS, TCP refused or reset, no route.
    Unreachable { detail: String },
    /// No answer within [`JOIN_WAIT`].
    Timeout,
}

impl std::fmt::Display for RelayFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.describe())
    }
}

impl std::error::Error for RelayFailure {}

impl RelayFailure {
    /// A carrier's open error back as the relay's failure: the one [`RelayRung`] wrapped, else
    /// an unreachable relay with the error's text.
    pub fn from_io(error: std::io::Error) -> Self {
        let detail = error.to_string();
        match error.into_inner().map(|inner| inner.downcast::<RelayFailure>()) {
            Some(Ok(failure)) => *failure,
            _ => Self::Unreachable { detail },
        }
    }

    /// A short line for logs and the diagnosis.
    pub fn describe(&self) -> String {
        match self {
            Self::NoToken => "no access token".into(),
            Self::Refused { status, code } if code.is_empty() => format!("refused ({status})"),
            Self::Refused { status, code } => format!("refused ({status} {code})"),
            Self::ProxyRefused { detail } => format!("proxy refused: {detail}"),
            Self::TlsRejected { detail } => format!("TLS rejected: {detail}"),
            Self::Unreachable { detail } => format!("unreachable: {detail}"),
            Self::Timeout => format!("no answer in {} s", JOIN_WAIT.as_secs()),
        }
    }

    /// The relay is turned off (`503 relay_off`) or absent (`404`, an older
    /// service): retrying in this session does not help.
    pub fn is_final(&self) -> bool {
        matches!(self, Self::Refused { status: 404 | 503, .. } | Self::Refused { status: 403, .. })
    }
}

/// A failed join as a [`RelayFailure`]: a proxy that wants a sign-in is a
/// `407`; one that refused by policy is [`RelayFailure::ProxyRefused`].
fn classify_websocket(error: crate::egress::WebSocketError) -> RelayFailure {
    use crate::egress::{EgressError, WebSocketError};
    match error {
        WebSocketError::Upgrade(error) => classify(error),
        WebSocketError::Tls(detail) => RelayFailure::TlsRejected { detail },
        WebSocketError::BadUrl(detail) => RelayFailure::Unreachable { detail },
        WebSocketError::Egress(error @ EgressError::Io(_)) => {
            RelayFailure::Unreachable { detail: error.to_string() }
        }
        WebSocketError::Egress(
            error @ (EgressError::ProxyAuthMissing { .. }
            | EgressError::ProxyAuthRefused { .. }
            | EgressError::ProxyAuthUnsupported { .. }),
        ) => RelayFailure::Refused { status: 407, code: error.to_string() },
        WebSocketError::Egress(error) => RelayFailure::ProxyRefused { detail: error.to_string() },
    }
}

/// The failed upgrade as a [`RelayFailure`].
fn classify(error: tokio_tungstenite::tungstenite::Error) -> RelayFailure {
    use tokio_tungstenite::tungstenite::Error;
    match error {
        Error::Http(response) => {
            let status = response.status().as_u16();
            let code = response
                .body()
                .as_deref()
                .and_then(|body| serde_json::from_slice::<serde_json::Value>(body).ok())
                .and_then(|value| {
                    value["error"]["code"].as_str().or_else(|| value["error"].as_str()).map(str::to_owned)
                })
                .unwrap_or_default();
            RelayFailure::Refused { status, code }
        }
        Error::Tls(error) => RelayFailure::TlsRejected { detail: error.to_string() },
        Error::Io(error) => match error.get_ref().and_then(|inner| inner.downcast_ref::<rustls::Error>()) {
            Some(tls) => RelayFailure::TlsRejected { detail: tls.to_string() },
            None => RelayFailure::Unreachable { detail: format!("{:?}: {error}", error.kind()) },
        },
        other => RelayFailure::Unreachable { detail: other.to_string() },
    }
}

/// A joined relay socket as a carrier of the session's tunnel: what is
/// queued goes to the peer's socket, by class (the TURN carrier's queue), packed
/// into as few frames as fit; what the peer sends arrives on `inbound`.
pub struct RelayCarrier {
    queue: Arc<ClassQueue>,
    hold: HoldPort,
    pub(crate) inbound: mpsc::Receiver<Bytes>,
    dead: watch::Receiver<bool>,
    peer_online: watch::Receiver<bool>,
    tasks: Vec<JoinHandle<()>>,
    /// When the join answered.
    pub joined_at: Instant,
}

/// The relay socket's text side for the relay-held send queue (RFD 0142 R8,
/// [`crate::relay_hold`]): hold frames out, the relay's hold frames in. Cheap
/// to clone; it outlives nothing (a dead socket drops what is written).
#[derive(Clone)]
pub struct HoldPort {
    text: mpsc::Sender<String>,
    frames: broadcast::Sender<crate::relay_hold::Incoming>,
    /// Frames that came before anyone subscribed (the relay drains held items
    /// the moment the socket joins, maybe before the session's reader starts).
    unread: Arc<std::sync::Mutex<std::collections::VecDeque<crate::relay_hold::Incoming>>>,
    dead: watch::Receiver<bool>,
}

impl std::fmt::Debug for HoldPort {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("HoldPort").field("dead", &*self.dead.borrow()).finish_non_exhaustive()
    }
}

/// Hold frames a port buffers for a slow reader before the oldest go.
const HOLD_FRAMES: usize = 256;
/// Hold frames out the writer has not taken yet, at most.
const HOLD_TEXT_QUEUE: usize = 128;

impl HoldPort {
    /// Write one hold frame (`hold` or `held_ack`) to the relay. `false` when the
    /// socket is dead or the queue is full: route the send another way.
    pub fn send_text(&self, text: String) -> bool {
        !*self.dead.borrow() && self.text.try_send(text).is_ok()
    }

    /// The relay's hold frames (`held`, `hold_refused`, `held_item`, `delivered`): those that
    /// arrived while nobody was subscribed, then the rest as they come, with no gap between.
    pub fn subscribe(
        &self,
    ) -> (Vec<crate::relay_hold::Incoming>, broadcast::Receiver<crate::relay_hold::Incoming>) {
        let mut unread = self.unread.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let frames = self.frames.subscribe();
        (unread.drain(..).collect(), frames)
    }

    pub fn is_dead(&self) -> bool {
        *self.dead.borrow()
    }

    /// Becomes `true` when the socket fails.
    pub fn dead(&self) -> watch::Receiver<bool> {
        self.dead.clone()
    }
}

impl std::fmt::Debug for RelayCarrier {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("RelayCarrier").field("dead", &self.is_dead()).finish_non_exhaustive()
    }
}

impl RelayCarrier {
    /// Join session `session_id`'s relay as `endpoint`'s device, with its
    /// `ticket` for the session; only frames that name `peer_device` (the
    /// relay stamps the sender) are taken.
    ///
    /// With netcheck on (`netcheck.rs`, off by default), the join carries
    /// this network's cached round trips (`&netcheck=wnam:31,...`), so the
    /// Worker places a relay the hub did not prewarm by them; a join never
    /// waits on a measurement.
    pub async fn join(
        endpoint: &RelayEndpoint,
        session_id: &str,
        peer_device: &str,
        ticket: Option<&str>,
    ) -> Result<Self, RelayFailure> {
        let netcheck = crate::netcheck::cached_value(&endpoint.base_url, endpoint.build_space.as_ref());
        Self::join_with(endpoint, session_id, peer_device, ticket, netcheck.as_deref()).await
    }

    /// [`Self::join`] reporting `netcheck` (a `netcheck=` value) as given.
    pub(crate) async fn join_with(
        endpoint: &RelayEndpoint,
        session_id: &str,
        peer_device: &str,
        ticket: Option<&str>,
        netcheck: Option<&str>,
    ) -> Result<Self, RelayFailure> {
        crate::install_crypto_provider();
        let url = join_url(&endpoint.base_url, session_id, &endpoint.device_id, netcheck)
            .ok_or_else(|| RelayFailure::Unreachable { detail: "not a relay URL".into() })?;
        let token = (endpoint.token)().await.ok_or(RelayFailure::NoToken)?;
        let mut request = url
            .into_client_request()
            .map_err(|error| RelayFailure::Unreachable { detail: error.to_string() })?;
        let headers = request.headers_mut();
        let header = |text: &str| {
            text.parse().map_err(|_| RelayFailure::Unreachable { detail: "not a header value".into() })
        };
        headers.insert("authorization", header(&format!("Bearer {token}"))?);
        headers.insert("sec-websocket-protocol", header(SUBPROTOCOL)?);
        if let Some(ticket) = ticket {
            headers.insert(TICKET_HEADER, header(ticket)?);
        }
        if let Some(space) = &endpoint.build_space {
            headers.insert(crate::build_space::HEADER, header(space.as_str())?);
        }
        let request = cmux_egress::ws::checked(request, "cmux_mobile_link::dial::relay").map_err(classify)?;
        let host = request.uri().host().unwrap_or_default().trim_matches(['[', ']']).to_owned();
        let (socket, via) =
            tokio::time::timeout(JOIN_WAIT, crate::egress::connect_websocket(request, &endpoint.egress))
                .await
                .map_err(|_| RelayFailure::Timeout)?
                .map_err(classify_websocket)?;
        let path = crate::egress::PathKind::of(&via, &host);
        if path != crate::egress::PathKind::Direct {
            tracing::info!(path = path.as_str(), host, "relay joined through the proxy");
        }
        let expected = uuid::Uuid::parse_str(peer_device).ok().map(|id| PeerId(*id.as_bytes()));
        Ok(Self::run(socket, expected))
    }

    fn run<S>(socket: tokio_tungstenite::WebSocketStream<S>, expected: Option<PeerId>) -> Self
    where
        S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
    {
        let (mut sink, mut source) = socket.split();
        let queue = Arc::new(ClassQueue::default());
        let (inbound_tx, inbound) = mpsc::channel(INBOUND_QUEUE);
        let (dead_tx, dead) = watch::channel(false);
        let dead_tx = Arc::new(dead_tx);
        let (peer_tx, peer_online) = watch::channel(false);
        let (text_tx, mut text_rx) = mpsc::channel::<String>(HOLD_TEXT_QUEUE);
        let (frames_tx, _) = broadcast::channel(HOLD_FRAMES);
        let unread = Arc::new(std::sync::Mutex::new(std::collections::VecDeque::new()));
        let hold = HoldPort {
            text: text_tx,
            frames: frames_tx.clone(),
            unread: Arc::clone(&unread),
            dead: dead.clone(),
        };
        let writer = {
            let (queue, dead_tx) = (Arc::clone(&queue), Arc::clone(&dead_tx));
            tokio::spawn(async move {
                let mut ping = tokio::time::interval_at(Instant::now() + PING_EVERY, PING_EVERY);
                let mut carry: Option<Queued> = None;
                loop {
                    let first = match carry.take() {
                        Some(item) => item,
                        None => tokio::select! {
                            item = queue.next() => match item {
                                Some(item) => item,
                                None => break,
                            },
                            Some(text) = text_rx.recv() => {
                                let sent = tokio::time::timeout(WRITE_WAIT, sink.send(Message::Text(text.into()))).await;
                                if !matches!(sent, Ok(Ok(()))) {
                                    break;
                                }
                                continue;
                            }
                            _ = ping.tick() => {
                                let sent = tokio::time::timeout(WRITE_WAIT, sink.send(Message::Text(APP_PING.into()))).await;
                                if !matches!(sent, Ok(Ok(()))) {
                                    break;
                                }
                                continue;
                            }
                        },
                    };
                    // Every datagram that is ready now, in one frame.
                    let mut batch = vec![first.datagram];
                    let mut size = 2 + batch[0].len();
                    while let Some(next) = queue.try_next() {
                        if size + 2 + next.datagram.len() > RELAY_FRAME_MAX_PAYLOAD {
                            carry = Some(next);
                            break;
                        }
                        size += 2 + next.datagram.len();
                        batch.push(next.datagram);
                    }
                    let records: Vec<&[u8]> = batch.iter().map(|datagram| &datagram[..]).collect();
                    let Ok(frame) =
                        RelayFrame::datagrams(PeerId([0; 16]), &records).and_then(|frame| frame.encode())
                    else {
                        // A datagram no frame can carry (empty, or larger than a frame).
                        continue;
                    };
                    tracing::trace!(datagrams = records.len(), bytes = frame.len(), "relay frame out");
                    let sent =
                        tokio::time::timeout(WRITE_WAIT, sink.send(Message::Binary(frame.into()))).await;
                    if !matches!(sent, Ok(Ok(()))) {
                        tracing::debug!("relay write failed or stalled; the relay socket is dead");
                        break;
                    }
                }
                queue.close();
                dead_tx.send_replace(true);
                let _ = sink.close().await;
            })
        };
        let reader = {
            let (queue, dead_tx) = (Arc::clone(&queue), Arc::clone(&dead_tx));
            tokio::spawn(async move {
                let mut heard = Instant::now();
                loop {
                    let next = tokio::select! {
                        next = source.next() => next,
                        () = tokio::time::sleep_until(heard + SILENT_DEAD) => {
                            tracing::debug!("relay socket silent; dead");
                            break;
                        }
                    };
                    let message = match next {
                        Some(Ok(message)) => message,
                        Some(Err(error)) => {
                            tracing::debug!(%error, "relay socket failed");
                            break;
                        }
                        None => break,
                    };
                    heard = Instant::now();
                    match message {
                        Message::Binary(bytes) => {
                            let Ok(frame) = RelayFrame::decode(&bytes) else { continue };
                            if frame.kind != FrameKind::Datagrams
                                || expected.is_some_and(|peer| peer != frame.peer)
                            {
                                tracing::debug!(kind = ?frame.kind, "relay frame from another than the peer dropped");
                                continue;
                            }
                            let Ok(datagrams) = frame.split_datagrams() else { continue };
                            for datagram in datagrams {
                                match inbound_tx.try_send(Bytes::copy_from_slice(datagram)) {
                                    Ok(()) | Err(mpsc::error::TrySendError::Full(_)) => {}
                                    Err(mpsc::error::TrySendError::Closed(_)) => return,
                                }
                            }
                        }
                        Message::Text(text) => {
                            let Ok(value) = serde_json::from_str::<serde_json::Value>(&text) else {
                                continue;
                            };
                            match value["type"].as_str() {
                                Some("joined") => {
                                    peer_tx.send_replace(value["peer"].as_bool().unwrap_or(false));
                                }
                                Some("peer") => {
                                    peer_tx.send_replace(value["online"].as_bool().unwrap_or(false));
                                }
                                Some("error") => {
                                    tracing::debug!(code = %value["code"], "relay refused a frame");
                                }
                                Some("held" | "hold_refused" | "held_item" | "delivered") => {
                                    if let Some(frame) = crate::relay_hold::Incoming::parse(&text) {
                                        // No subscriber yet: keep it for the first (bounded).
                                        let mut unread =
                                            unread.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                                        if frames_tx.receiver_count() > 0 {
                                            let _ = frames_tx.send(frame);
                                        } else {
                                            if unread.len() == HOLD_FRAMES {
                                                unread.pop_front();
                                            }
                                            unread.push_back(frame);
                                        }
                                    }
                                }
                                _ => {}
                            }
                        }
                        Message::Close(frame) => {
                            tracing::debug!(?frame, "relay socket closed by the service");
                            break;
                        }
                        _ => {}
                    }
                }
                queue.close();
                dead_tx.send_replace(true);
            })
        };
        Self {
            queue,
            hold,
            inbound,
            dead,
            peer_online,
            tasks: vec![writer, reader],
            joined_at: Instant::now(),
        }
    }

    /// Queue one datagram to the peer, in `class` (dropped past its class's
    /// bound; WireGuard and TCP retransmit).
    /// The next datagram from the peer (`None`: the socket ended).
    pub async fn recv(&mut self) -> Option<Bytes> {
        self.inbound.recv().await
    }

    pub fn send(&self, datagram: &[u8], class: SendClass) {
        self.queue.push(Queued { datagram: Bytes::copy_from_slice(datagram), to: RELAY_PEER }, class);
    }

    /// Whether the socket failed, closed or went silent.
    pub fn is_dead(&self) -> bool {
        *self.dead.borrow()
    }

    /// Becomes `true` when the socket fails.
    pub fn dead(&self) -> watch::Receiver<bool> {
        self.dead.clone()
    }

    /// Whether the relay last said the peer's socket is joined.
    pub fn peer_online(&self) -> bool {
        *self.peer_online.borrow()
    }

    /// The relay's word on the peer's socket, as it changes.
    pub fn peer_online_watch(&self) -> watch::Receiver<bool> {
        self.peer_online.clone()
    }

    /// The socket's text side for relay-held sends.
    pub fn hold_port(&self) -> HoldPort {
        self.hold.clone()
    }

    /// Debug and tests: close the socket, as a proxy that resets it would.
    pub fn kill(&self) {
        self.queue.close();
    }
}

impl Drop for RelayCarrier {
    fn drop(&mut self) {
        self.queue.close();
        for task in &self.tasks {
            task.abort();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_relay_url_is_the_signaling_host_with_the_session_and_device() {
        let session = "6f1c2a8e-1b7d-4c2e-9a51-3b9f0d2e7c11";
        let device = "0a6b7c8d-1111-4222-8333-944455566677";
        assert_eq!(
            relay_url("https://mobile-api.cmux.dev/", session, device).as_deref(),
            Some(
                "wss://mobile-api.cmux.dev/v1/relay/6f1c2a8e-1b7d-4c2e-9a51-3b9f0d2e7c11?deviceId=0a6b7c8d-1111-4222-8333-944455566677"
            )
        );
        assert_eq!(
            relay_url("http://127.0.0.1:9000", session, device).as_deref(),
            Some(&*format!("ws://127.0.0.1:9000/v1/relay/{session}?deviceId={device}"))
        );
        assert_eq!(relay_url("ftp://x", session, device), None);
        // Ids go into the path and query as they are: nothing but hex and dashes.
        assert_eq!(relay_url("https://x", "../../v1/ice", device), None);
        assert_eq!(relay_url("https://x", session, "a&b=c"), None);
    }

    #[test]
    fn a_join_url_carries_netcheck_only_when_there_is_one() {
        let session = "6f1c2a8e-1b7d-4c2e-9a51-3b9f0d2e7c11";
        let device = "0a6b7c8d-1111-4222-8333-944455566677";
        let plain = relay_url("https://mobile-api.cmux.dev", session, device);
        assert_eq!(join_url("https://mobile-api.cmux.dev", session, device, None), plain);
        assert_eq!(
            join_url("https://mobile-api.cmux.dev", session, device, Some("wnam:31,enam:72")),
            plain.map(|url| url + "&netcheck=wnam:31,enam:72")
        );
        assert_eq!(join_url("ftp://x", session, device, Some("wnam:31")), None);
    }

    /// Wire lockstep, new client to old relay: a relay that reads only
    /// `deviceId` (every relay before netcheck, and the test relay) takes a
    /// join that reports `netcheck=` and carries frames as before.
    #[tokio::test]
    async fn a_join_with_netcheck_works_against_a_relay_that_ignores_it() {
        use tokio_tungstenite::tungstenite::handshake::server::{Request, Response};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let session = "6f1c2a8e-1b7d-4c2e-9a51-3b9f0d2e7c11";
        let device = "0a6b7c8d-1111-4222-8333-944455566677";
        let peer_device = "1b7c8d9e-2222-4333-8444-a55566677788";
        let peer = PeerId(*uuid::Uuid::parse_str(peer_device).unwrap().as_bytes());
        let server = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let mut seen = String::new();
            // tungstenite's handshake callback returns its own large `ErrorResponse`; this test never builds one.
            #[allow(clippy::result_large_err)]
            let callback = |request: &Request, mut response: Response| {
                seen = request.uri().to_string();
                response.headers_mut().insert("sec-websocket-protocol", SUBPROTOCOL.parse().unwrap());
                Ok(response)
            };
            let mut socket = tokio_tungstenite::accept_hdr_async(stream, callback).await.unwrap();
            // The old relay's read of the query: `deviceId` and nothing else.
            let (_, query) = seen.split_once('?').unwrap();
            let joined = query.split('&').find_map(|kv| kv.strip_prefix("deviceId=")).unwrap().to_owned();
            let frame = RelayFrame::datagrams(peer, &[b"hello"]).unwrap().encode().unwrap();
            socket.send(Message::Binary(frame.into())).await.unwrap();
            let Some(Ok(Message::Binary(bytes))) = socket.next().await else { panic!("no frame") };
            let echoed = RelayFrame::decode(&bytes).unwrap();
            (
                seen,
                joined,
                echoed.split_datagrams().unwrap().into_iter().map(<[u8]>::to_vec).collect::<Vec<_>>(),
            )
        });
        let endpoint = RelayEndpoint::with_token(format!("http://{addr}"), None, device, "user:u");
        let mut carrier =
            RelayCarrier::join_with(&endpoint, session, peer_device, None, Some("wnam:31,enam:72"))
                .await
                .unwrap();
        assert_eq!(&carrier.inbound.recv().await.unwrap()[..], b"hello");
        carrier.send(b"back", SendClass::Control);
        let (seen, joined, echoed) = server.await.unwrap();
        assert_eq!(seen, format!("/v1/relay/{session}?deviceId={device}&netcheck=wnam:31,enam:72"));
        assert_eq!(joined, device);
        assert_eq!(echoed, vec![b"back".to_vec()]);
    }

    #[test]
    fn the_endpoint_names_its_host_and_hides_its_token() {
        let endpoint =
            RelayEndpoint::with_token("https://mobile-api.cmux.dev/x", None, "dev", "secret-token");
        assert_eq!(endpoint.host(), "mobile-api.cmux.dev");
        assert!(!format!("{endpoint:?}").contains("secret-token"));
    }

    #[test]
    fn the_relay_is_a_braid_carrier_on_the_last_rung() {
        let endpoint = |base: &str| RelayEndpoint::with_token(base, None, "dev", "t").carrier_endpoint();
        let wss = endpoint("https://mobile-api.cmux.dev/");
        assert_eq!(wss.kind, CarrierKind::WssRelay);
        assert_eq!(wss.address, "mobile-api.cmux.dev:443");
        assert_eq!(wss.host, "mobile-api.cmux.dev");
        assert!(wss.on_443() && wss.login.is_none());
        assert_eq!(endpoint("http://127.0.0.1:9000").address, "127.0.0.1:9000");
        assert_eq!(endpoint("http://relay.test").address, "relay.test:80");
        assert_eq!(endpoint("https://[::1]").address, "[::1]:443");
        assert_eq!(endpoint("https://[::1]:8443").address, "[::1]:8443");
        assert_eq!(cmux_braid_carrier::rank(&wss).0, cmux_braid_carrier::Rung::LastResort);
        // A network whose only way out is a proxy keeps the relay on 443, and drops it elsewhere.
        let proxy = cmux_braid_carrier::NetFacts { proxy_only: true, ..Default::default() };
        assert!(cmux_braid_carrier::usable(&wss, proxy));
        assert!(!cmux_braid_carrier::usable(&endpoint("https://relay.test:8443"), proxy));
        let rung = RelayRung {
            endpoint: &RelayEndpoint::with_token("https://x", None, "dev", "t"),
            session_id: "s",
            peer_device: "p",
            ticket: None,
        };
        assert_eq!(rung.kind(), CarrierKind::WssRelay);
        assert!(rung.reliable());
    }

    #[test]
    fn a_relay_failure_survives_the_carrier_error() {
        let refused = RelayFailure::Refused { status: 503, code: "relay_off".into() };
        let back = RelayFailure::from_io(std::io::Error::other(refused.clone()));
        assert_eq!(back, refused);
        assert!(back.is_final(), "a refusal stays final through the carrier");
        let other = RelayFailure::from_io(std::io::Error::other("no route"));
        assert_eq!(other, RelayFailure::Unreachable { detail: "no route".into() });
    }

    /// Opening another carrier's endpoint is refused before any join.
    #[tokio::test]
    async fn the_relay_rung_opens_only_relay_endpoints() {
        let relay = RelayEndpoint::with_token("https://x", None, "dev", "t");
        let rung = RelayRung { endpoint: &relay, session_id: "s", peer_device: "p", ticket: None };
        let turn = Endpoint {
            kind: CarrierKind::TurnTls,
            address: "t.example:443".into(),
            host: "t.example".into(),
            login: None,
        };
        let error = rung.open(&turn).await.expect_err("refused");
        assert!(error.to_string().contains("another carrier"));
    }

    #[test]
    fn a_refusal_that_retrying_cannot_change_is_final() {
        let refused = |status, code: &str| RelayFailure::Refused { status, code: code.into() };
        assert!(refused(503, "relay_off").is_final());
        assert!(refused(404, "not_found").is_final());
        assert!(refused(403, "not_in_session").is_final());
        assert!(!refused(401, "unauthorized").is_final());
        assert!(!refused(502, "").is_final());
        assert!(!RelayFailure::Timeout.is_final());
        // A proxy's policy can change with the network: the join is tried again.
        assert!(!RelayFailure::ProxyRefused { detail: "proxy said 403".into() }.is_final());
        assert_eq!(refused(503, "relay_off").describe(), "refused (503 relay_off)");
    }

    /// The writer packs what is queued into frames of at most 16 KiB, by
    /// class, and the reader takes only frames from the expected peer.
    #[tokio::test]
    async fn datagrams_cross_in_packed_frames_and_only_from_the_peer() {
        let (client, server) = tokio::io::duplex(1 << 20);
        let (client, server) = tokio::join!(
            tokio_tungstenite::client_async("ws://relay.test/x", client),
            tokio_tungstenite::accept_async(server)
        );
        let (client, _) = client.unwrap();
        let mut server = server.unwrap();
        let peer = PeerId([7; 16]);
        let mut carrier = RelayCarrier::run(client, Some(peer));
        // Enough full-size datagrams to need two frames.
        for i in 0..20u8 {
            carrier.send(&[i; 1200], SendClass::Bulk);
        }
        carrier.send(&[0xaa; 32], SendClass::Control);
        let mut received = Vec::new();
        let mut frames = 0;
        while received.len() < 21 {
            let Some(Ok(Message::Binary(bytes))) = server.next().await else { panic!("no frame") };
            let frame = RelayFrame::decode(&bytes).unwrap();
            assert!(frame.payload.len() <= RELAY_FRAME_MAX_PAYLOAD);
            frames += 1;
            received.extend(frame.split_datagrams().unwrap().into_iter().map(<[u8]>::to_vec));
        }
        assert!((2..=4).contains(&frames), "{frames} frames");
        assert_eq!(received.iter().map(Vec::len).sum::<usize>(), 20 * 1200 + 32);
        // A frame from someone else is dropped; the peer's arrives.
        let stranger = RelayFrame::datagrams(PeerId([9; 16]), &[b"no"]).unwrap().encode().unwrap();
        let from_peer = RelayFrame::datagrams(peer, &[b"yes", b"too"]).unwrap().encode().unwrap();
        server.send(Message::Binary(stranger.into())).await.unwrap();
        server.send(Message::Text(r#"{"type":"peer","online":true}"#.into())).await.unwrap();
        server.send(Message::Binary(from_peer.into())).await.unwrap();
        assert_eq!(&carrier.inbound.recv().await.unwrap()[..], b"yes");
        assert_eq!(&carrier.inbound.recv().await.unwrap()[..], b"too");
        assert!(carrier.peer_online());
        assert!(!carrier.is_dead());
        // The service closes the socket: the carrier is dead.
        server.close(None).await.unwrap();
        let mut dead = carrier.dead();
        tokio::time::timeout(Duration::from_secs(5), dead.wait_for(|dead| *dead)).await.unwrap().unwrap();
    }
}
