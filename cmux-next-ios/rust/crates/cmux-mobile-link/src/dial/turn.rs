//! TURN allocations as WireGuard carriers (PROTOCOL.md "WireGuard over
//! TURN").
//!
//! The allocation always relays UDP to the peer; only the leg between this
//! side and the TURN server changes:
//!
//! - UDP (`turn:host:port?transport=udp`), tried first;
//! - TLS (`turns:host:443?transport=tcp`, RFC 5766 §2.1 over TLS), when UDP
//!   gets no allocation: networks that block UDP almost always pass TLS on
//!   443. Plain TCP (`turn:...?transport=tcp`) is the last choice.
//!
//! The TCP leg goes through the system's proxy for the TURN server (PAC
//! included) with `CONNECT` or SOCKS5, and TLS verifies against the OS trust
//! store ([`crate::egress`]), so a network whose only way out is its proxy,
//! or that inspects TLS with a company root, still carries the tunnel. A
//! proxy that refuses it says why ([`Allocated::refusal`]).
//!
//! Over TCP and TLS every STUN message and ChannelData message is framed
//! by its own length (RFC 5766 §11.5, ChannelData padded to 4 bytes), so
//! [`StreamConn`] turns the stream back into the messages the `turn` crate's
//! client expects from a packet socket. Datagrams queue by class
//! ([`crate::class_queue`]) in front of the allocation, so on a backed-up
//! stream control and input still go first and stale video is dropped.

use std::collections::{HashMap, HashSet};
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use bytes::Bytes;
use futures_util::{StreamExt, stream::FuturesUnordered};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadHalf, WriteHalf};
use tokio::net::TcpStream;
use tokio::sync::{mpsc, watch};
use tokio::task::JoinHandle;
use webrtc::stun::agent::TransactionId;
use webrtc::stun::attributes::{ATTR_NONCE, ATTR_REALM, ATTR_USERNAME};
use webrtc::stun::fingerprint::FINGERPRINT;
use webrtc::stun::integrity::MessageIntegrity;
use webrtc::stun::message as stun_message;
use webrtc::stun::textattrs::{Nonce, Realm, Username};
use webrtc::util::Conn;

use cmux_braid_carrier::{Carrier, CarrierKind, Endpoint, Login, NetFacts, OpenFuture};

use super::DialOptions;
use crate::api::IceServer;
use crate::class_queue::{ClassQueue, Queued, SendClass};

/// Bound on a UDP allocation; the dial goes on without one after this.
const UDP_WAIT: Duration = Duration::from_millis(2000);
/// Bound on a UDP allocation when no TCP or TLS TURN server is listed, so
/// there is nothing to hand a slow one over to. A lost answer or two on a
/// lossy link takes it past `UDP_WAIT`: the longest of 80 lossy-3 dials in
/// `lan_roundtrip` (idle and under load) took 2211 ms, through the 437
/// release. Past this, the dial goes on without a relay instead of waiting
/// out the turn crate's 7 sends (7.8 s).
const NO_STREAM_UDP_WAIT: Duration = Duration::from_millis(3000);
/// A stream allocation starts this long after the UDP one, unless UDP
/// failed sooner: UDP to the nearest TURN server takes two round trips
/// where it works, so a network that answers UDP never opens a TLS
/// connection it does not need. A dial starts it at once instead (relay
/// first): it pays one TLS connection, dropped when UDP wins, so that a
/// network that drops UDP is not held for the stagger.
const STREAM_STAGGER: Duration = Duration::from_millis(500);
/// Bound on a stream allocation (TCP, TLS and two TURN round trips).
const STREAM_WAIT: Duration = Duration::from_millis(4000);
/// The same through a proxy: one more round trip (`CONNECT`) and the
/// proxy's own connection to the server.
const PROXIED_STREAM_WAIT: Duration = Duration::from_millis(6000);
/// When the stream allocation finished first, UDP gets this much longer.
const UDP_GRACE: Duration = Duration::from_millis(250);
/// STUN retransmission timeout on a stream: TCP already retransmits, so
/// a request is repeated only when the server truly did not answer.
const STREAM_RTO_MS: u16 = 1500;
/// Datagrams received from the TURN server before new ones are dropped.
const INBOUND_QUEUE: usize = 1024;
/// Bound on the TCP connect and TLS handshake to a TURN server.
const CONNECT_WAIT: Duration = Duration::from_secs(10);
/// A write to the TURN stream that takes longer than this means the stream
/// is stuck (a middlebox that black-holes it without a reset): it is dead.
const STREAM_WRITE_WAIT: Duration = Duration::from_secs(10);
/// TCP keepalive on the TURN stream, so a silent dead connection is noticed.
const STREAM_KEEPALIVE: Duration = Duration::from_secs(10);
/// A peer address the allocation could not send to (say a refused
/// permission) is skipped this long, so it does not stall the queue.
const FAILED_TARGET_WAIT: Duration = Duration::from_secs(5);
/// The largest STUN or ChannelData message on a stream (RFC 5766: 16-bit
/// length) with its header and padding.
#[cfg(test)]
const MAX_MESSAGE: usize = 20 + 65_535 + 3;

/// How this side reaches its TURN server.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TurnTransport {
    Udp,
    Tcp,
    Tls,
}

impl TurnTransport {
    /// Whether the leg to the server is a stream (the path `turn-tls`).
    pub fn is_stream(self) -> bool {
        self != Self::Udp
    }
}

/// One TURN server from `/v1/ice`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TurnServer {
    /// `host:port` to connect to.
    pub address: String,
    /// The host name, for TLS server name verification.
    pub host: String,
    pub transport: TurnTransport,
    pub username: String,
    pub credential: String,
}

impl TurnTransport {
    /// The braid carrier this leg is.
    pub fn carrier_kind(self) -> CarrierKind {
        match self {
            Self::Udp => CarrierKind::TurnUdp,
            Self::Tcp => CarrierKind::TurnTcp,
            Self::Tls => CarrierKind::TurnTls,
        }
    }
}

impl TurnServer {
    /// The server as a braid endpoint, which ranks it among the dial's rungs.
    pub fn endpoint(&self) -> Endpoint {
        Endpoint {
            kind: self.transport.carrier_kind(),
            address: self.address.clone(),
            host: self.host.clone(),
            login: Some(Login { user: self.username.clone(), secret: self.credential.clone() }),
        }
    }
}

/// `host[:port]` or `[v6][:port]` → `(host, port)`.
fn split_host_port(text: &str, default_port: u16) -> Option<(String, u16)> {
    if let Some(rest) = text.strip_prefix('[') {
        let (host, after) = rest.split_once(']')?;
        let port = match after.strip_prefix(':') {
            Some(port) => port.parse().ok()?,
            None if after.is_empty() => default_port,
            None => return None,
        };
        return Some((host.to_owned(), port));
    }
    match text.rsplit_once(':') {
        Some((host, port)) => Some((host.to_owned(), port.parse().ok()?)),
        None => Some((text.to_owned(), default_port)),
    }
}

fn parse_url(url: &str, username: &str, credential: &str) -> Option<TurnServer> {
    let (secure, rest) = if let Some(rest) = url.strip_prefix("turns:") {
        (true, rest)
    } else {
        (false, url.strip_prefix("turn:")?)
    };
    let (host_port, query) = rest.split_once('?').unwrap_or((rest, ""));
    let wanted = query.split('&').find_map(|pair| pair.strip_prefix("transport="));
    let transport = match (secure, wanted) {
        (true, None | Some("tcp")) => TurnTransport::Tls,
        (false, None | Some("udp")) => TurnTransport::Udp,
        (false, Some("tcp")) => TurnTransport::Tcp,
        _ => return None,
    };
    let (host, port) = split_host_port(host_port, if secure { 5349 } else { 3478 })?;
    if host.is_empty() {
        return None;
    }
    let address = if host.contains(':') { format!("[{host}]:{port}") } else { format!("{host}:{port}") };
    Some(TurnServer {
        address,
        host,
        transport,
        username: username.to_owned(),
        credential: credential.to_owned(),
    })
}

/// The TURN servers of `servers` to try: the first one over UDP, and the
/// best one over a stream (TLS on 443, else any TLS, else plain TCP).
pub fn turn_servers(servers: &[IceServer]) -> (Option<TurnServer>, Option<TurnServer>) {
    turn_servers_for(servers, None)
}

/// [`turn_servers`] for the pair with `peer`: within a transport, the relay
/// with the lowest round trip over both legs goes first
/// ([`super::relay_rank`]); with no measurement, the listed order.
pub fn turn_servers_for(
    servers: &[IceServer],
    peer: Option<&str>,
) -> (Option<TurnServer>, Option<TurnServer>) {
    let (udp, streams) = turn_server_candidates(servers, peer);
    let stream = streams.into_iter().next();
    (udp, stream)
}

/// The first UDP endpoint and every ranked stream endpoint from an ICE list,
/// relays ranked for the pair with `peer` within each transport.
fn turn_server_candidates(
    servers: &[IceServer],
    peer: Option<&str>,
) -> (Option<TurnServer>, Vec<TurnServer>) {
    let mut all = ranked_servers(servers, peer);
    // A server whose last allocation failed goes behind the others (stable:
    // the ranked order otherwise), so the next dial, redial or TURN retry
    // starts on one that may answer.
    all.sort_by_key(|server| failed_recently(&server.address));
    let endpoints: Vec<Endpoint> = all.iter().map(TurnServer::endpoint).collect();
    let udp = cmux_braid_carrier::best(&endpoints, &[CarrierKind::TurnUdp], NetFacts::default())
        .and_then(|best| all.iter().find(|server| server.endpoint() == *best).cloned());
    let streams = ranked_stream_servers(&all);
    (udp, streams)
}

/// Stream TURN endpoints in the order the carrier ladder uses. Keep every
/// endpoint at a rank so a failed preferred relay can fall through to the
/// next advertised TLS or TCP listener within the dial's stream deadline.
fn ranked_stream_servers(servers: &[TurnServer]) -> Vec<TurnServer> {
    let mut streams: Vec<_> = servers.iter().filter(|server| server.transport.is_stream()).cloned().collect();
    streams.sort_by_key(|server| cmux_braid_carrier::rank(&server.endpoint()));
    streams
}

/// A TURN server whose allocation failed is tried after the others for this
/// long (a server that went away is not asked first by every dial after).
const FAILED_SERVER_WAIT: Duration = Duration::from_secs(60);

/// TURN servers (`host:port`) whose last allocation failed, and when.
fn failed_servers() -> &'static Mutex<HashMap<String, tokio::time::Instant>> {
    static FAILED: std::sync::OnceLock<Mutex<HashMap<String, tokio::time::Instant>>> =
        std::sync::OnceLock::new();
    FAILED.get_or_init(Mutex::default)
}

/// Note how an allocation on `address` ended.
fn note_server(address: &str, allocated: bool) {
    let mut failed = failed_servers().lock().unwrap_or_else(PoisonError::into_inner);
    if allocated {
        failed.remove(address);
    } else {
        tracing::info!(server = address, "TURN allocation failed; other servers go first");
        failed.insert(address.to_owned(), tokio::time::Instant::now());
    }
}

/// Whether an allocation on `address` failed within [`FAILED_SERVER_WAIT`].
fn failed_recently(address: &str) -> bool {
    let mut failed = failed_servers().lock().unwrap_or_else(PoisonError::into_inner);
    failed.retain(|_, at| at.elapsed() < FAILED_SERVER_WAIT);
    failed.contains_key(address)
}

/// Every TURN server of `servers`, its relay (host) ranked for the pair with
/// `peer` ([`super::relay_rank::ranked_for`]); stable, so a host's own URLs
/// keep their listed order.
fn ranked_servers(servers: &[IceServer], peer: Option<&str>) -> Vec<TurnServer> {
    let mut all = servers_in_order(servers);
    let mut relays: Vec<String> = Vec::new();
    for server in &all {
        if !relays.contains(&server.host) {
            relays.push(server.host.clone());
        }
    }
    if relays.len() < 2 {
        return all;
    }
    let ranked = super::relay_rank::ranked_for(&relays, peer);
    // Unranked (no measurement, or the listed order won): the service's
    // URL order exactly, hosts interleaved as listed.
    if ranked == relays {
        return all;
    }
    all.sort_by_key(|server| ranked.iter().position(|relay| *relay == server.host));
    all
}

/// The UDP TURN servers of `servers` (each relay once, by host) to probe
/// for the relay ranking: `(relay, host:port)`.
pub(super) fn probe_targets(servers: &[IceServer]) -> Vec<(String, String)> {
    let mut out: Vec<(String, String)> = Vec::new();
    for server in servers_in_order(servers) {
        if server.transport == TurnTransport::Udp && !out.iter().any(|(relay, _)| *relay == server.host) {
            out.push((server.host, server.address));
        }
    }
    out
}

/// Probe `options`' relays for the ranking, unless this side sends no UDP
/// to them (the probes would only mark every relay dead). Never waits.
pub(super) fn refresh_ranking(options: &DialOptions) {
    if options.block_udp || options.drop_outbound_udp || options.force_relay {
        return;
    }
    let targets = probe_targets(&options.ice_servers);
    // One relay: nothing to choose between.
    if targets.len() >= 2 {
        super::relay_rank::refresh(targets);
    }
}

/// The UDP TURN servers of `servers` in the order [`turn_servers_for`]
/// would try them.
fn udp_fallbacks(servers: &[IceServer], peer: Option<&str>) -> Vec<TurnServer> {
    let mut udp: Vec<TurnServer> = ranked_servers(servers, peer)
        .into_iter()
        .filter(|server| server.transport == TurnTransport::Udp)
        .collect();
    udp.sort_by_key(|server| failed_recently(&server.address));
    udp
}

/// TURN as a braid carrier ([`cmux_braid_carrier::Carrier`]): opening an endpoint allocates on its
/// server, over the leg its kind names, in a task of its own ([`TurnCarrier::allocate_on`]).
pub struct TurnRung<'o> {
    kind: CarrierKind,
    options: &'o DialOptions,
}

impl<'o> TurnRung<'o> {
    /// `None` for a kind that is not a TURN leg.
    pub fn new(kind: CarrierKind, options: &'o DialOptions) -> Option<Self> {
        matches!(kind, CarrierKind::TurnUdp | CarrierKind::TurnTcp | CarrierKind::TurnTls)
            .then_some(Self { kind, options })
    }
}

impl Carrier for TurnRung<'_> {
    type Link = TurnCarrier;

    fn kind(&self) -> CarrierKind {
        self.kind
    }

    fn open<'a>(&'a self, endpoint: &'a Endpoint) -> OpenFuture<'a, TurnCarrier> {
        Box::pin(async move {
            let transport = match endpoint.kind {
                CarrierKind::TurnUdp => TurnTransport::Udp,
                CarrierKind::TurnTcp => TurnTransport::Tcp,
                CarrierKind::TurnTls => TurnTransport::Tls,
                other => return Err(std::io::Error::other(format!("{other:?} is not a TURN leg"))),
            };
            if endpoint.kind != self.kind {
                return Err(std::io::Error::other("the endpoint is another carrier's"));
            }
            let login = endpoint.login.clone().ok_or_else(|| std::io::Error::other("TURN needs a login"))?;
            let server = TurnServer {
                address: endpoint.address.clone(),
                host: endpoint.host.clone(),
                transport,
                username: login.user,
                credential: login.secret,
            };
            TurnCarrier::allocate_on(server, self.options).await.map_err(std::io::Error::other)
        })
    }
}

/// Why a WireGuard dial with these options cannot work, before it starts:
/// relay only and UDP blocked have no path but TURN.
pub fn missing_turn(options: &DialOptions) -> Option<&'static str> {
    let (udp, stream) = turn_servers(&options.ice_servers);
    if options.block_udp && stream.is_none() {
        return Some("UDP blocked needs a TURN server over TLS, and the service offered none");
    }
    if options.relay_only && udp.is_none() && stream.is_none() {
        return Some("relay only needs a TURN server, and the service offered none");
    }
    None
}

/// The TLS client configuration for TURN over TLS: the OS trust store (a
/// company root an MDM profile installed included), or a test's own roots.
/// This TLS is not what keeps the link private: WireGuard encrypts and
/// authenticates every datagram end to end inside it, so a TLS-inspecting
/// proxy that the OS trusts sees the same ciphertext the TURN server sees
/// (SECURITY.md "Link transport").
fn tls_config(options: &DialOptions) -> Result<Arc<rustls::ClientConfig>, String> {
    match &options.turn_tls_roots {
        Some(roots) => crate::egress::tls::client_config(&crate::egress::TlsTrust::Only(Arc::clone(roots))),
        None => crate::egress::tls::client_config(&options.egress.trust),
    }
}

/// Why an allocation failed: a proxy's answer (it will say the same again
/// soon, and a person can act on it), or anything else.
#[derive(Debug)]
enum AllocFailure {
    Proxy(crate::egress::EgressError),
    Other(String),
}

impl From<String> for AllocFailure {
    fn from(message: String) -> Self {
        Self::Other(message)
    }
}

impl std::fmt::Display for AllocFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Proxy(error) => error.fmt(f),
            Self::Other(message) => f.write_str(message),
        }
    }
}

impl std::error::Error for AllocFailure {}

/// An allocation, or why the stream one was refused.
#[derive(Default)]
pub(crate) struct Allocated {
    pub carrier: Option<TurnCarrier>,
    /// The proxy refused the TCP or TLS leg (sign-in it cannot do, a
    /// policy): a dial with no other path fails with this, at once.
    pub refusal: Option<crate::egress::EgressError>,
}

/// The next STUN or ChannelData message on a TURN stream, into `buffer`:
/// its length without ChannelData padding. `None` at a clean end of stream.
pub async fn read_message<R: AsyncRead + Unpin>(
    reader: &mut R,
    buffer: &mut [u8],
) -> std::io::Result<Option<usize>> {
    let mut head = [0u8; 4];
    match reader.read_exact(&mut head).await {
        Ok(_) => {}
        Err(error) if error.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(error) => return Err(error),
    }
    let length = usize::from(u16::from_be_bytes([head[2], head[3]]));
    let (message, framed) = match head[0] >> 6 {
        // STUN: a 20-byte header; the length already counts whole words.
        0b00 => (20 + length, 20 + length),
        // ChannelData: a 4-byte header, padded to 4 bytes on a stream.
        0b01 => (4 + length, (4 + length + 3) & !3),
        _ => {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "not a STUN or ChannelData message",
            ));
        }
    };
    if framed > buffer.len() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "TURN message larger than the buffer",
        ));
    }
    buffer[..4].copy_from_slice(&head);
    reader.read_exact(&mut buffer[4..framed]).await?;
    Ok(Some(message))
}

/// A TURN stream as the packet socket the `turn` crate expects: every
/// message read is "from" the other end (the server, for a client; the
/// client, for the test server), every message written goes to it. Any
/// read or write failure marks the stream dead.
pub struct StreamConn<S> {
    reader: tokio::sync::Mutex<ReadHalf<S>>,
    writer: tokio::sync::Mutex<WriteHalf<S>>,
    local: SocketAddr,
    server: SocketAddr,
    dead: watch::Sender<bool>,
    closed: AtomicBool,
}

impl<S: AsyncRead + AsyncWrite + Send + 'static> StreamConn<S> {
    pub fn new(stream: S, local: SocketAddr, server: SocketAddr) -> Self {
        let (reader, writer) = tokio::io::split(stream);
        Self {
            reader: tokio::sync::Mutex::new(reader),
            writer: tokio::sync::Mutex::new(writer),
            local,
            server,
            dead: watch::channel(false).0,
            closed: AtomicBool::new(false),
        }
    }

    /// Becomes `true` once the stream failed or ended.
    pub fn dead(&self) -> watch::Receiver<bool> {
        self.dead.subscribe()
    }

    fn fail(&self, error: std::io::Error) -> webrtc::util::Error {
        self.dead.send_replace(true);
        webrtc::util::Error::from(error)
    }
}

#[async_trait::async_trait]
impl<S: AsyncRead + AsyncWrite + Send + Sync + 'static> Conn for StreamConn<S> {
    async fn connect(&self, _addr: SocketAddr) -> webrtc::util::Result<()> {
        Ok(())
    }

    async fn recv(&self, buf: &mut [u8]) -> webrtc::util::Result<usize> {
        self.recv_from(buf).await.map(|(len, _)| len)
    }

    async fn recv_from(&self, buf: &mut [u8]) -> webrtc::util::Result<(usize, SocketAddr)> {
        let mut reader = self.reader.lock().await;
        match read_message(&mut *reader, buf).await {
            Ok(Some(len)) => Ok((len, self.server)),
            Ok(None) => {
                Err(self.fail(std::io::Error::new(std::io::ErrorKind::UnexpectedEof, "TURN stream ended")))
            }
            Err(error) => Err(self.fail(error)),
        }
    }

    async fn send(&self, buf: &[u8]) -> webrtc::util::Result<usize> {
        self.send_to(buf, self.server).await
    }

    async fn send_to(&self, buf: &[u8], _target: SocketAddr) -> webrtc::util::Result<usize> {
        if self.closed.load(Ordering::Relaxed) {
            return Err(
                self.fail(std::io::Error::new(std::io::ErrorKind::NotConnected, "TURN stream closed"))
            );
        }
        let mut writer = self.writer.lock().await;
        // The client pads ChannelData already; STUN is whole words. Flush
        // every message: TLS would otherwise keep a record until the next.
        let write = async {
            writer.write_all(buf).await?;
            writer.flush().await
        };
        match tokio::time::timeout(STREAM_WRITE_WAIT, write).await {
            Ok(Ok(())) => Ok(buf.len()),
            Ok(Err(error)) => Err(self.fail(error)),
            Err(_) => {
                Err(self.fail(std::io::Error::new(std::io::ErrorKind::TimedOut, "TURN stream write stalled")))
            }
        }
    }

    fn local_addr(&self) -> webrtc::util::Result<SocketAddr> {
        Ok(self.local)
    }

    fn remote_addr(&self) -> Option<SocketAddr> {
        Some(self.server)
    }

    async fn close(&self) -> webrtc::util::Result<()> {
        self.closed.store(true, Ordering::Relaxed);
        let _ = self.writer.lock().await.shutdown().await;
        self.dead.send_replace(true);
        Ok(())
    }

    fn as_any(&self) -> &(dyn std::any::Any + Send + Sync) {
        self
    }
}

/// Switches fast relay failover on in a process that never calls
/// [`set_fast_failover`] (`1`: on).
pub const FAST_FAILOVER_ENV: &str = "CMUX_FAST_RELAY_FAILOVER";
/// 0: follow [`FAST_FAILOVER_ENV`]; 1: off; 2: on.
static FAST_FAILOVER: std::sync::atomic::AtomicU8 = std::sync::atomic::AtomicU8::new(0);
static FAST_FAILOVER_FROM_ENV: std::sync::LazyLock<bool> =
    std::sync::LazyLock::new(|| std::env::var(FAST_FAILOVER_ENV).is_ok_and(|v| v.trim() == "1"));

/// Fast relay failover (off by default until tested on a real phone). A
/// dead TURN server used to be found only once this side's own route
/// through it went quiet, a probe up to 10 s away on an idle link, and then
/// after a server check of at least its 2 s floor ([`FAST_CHECK_CEILING`]): 9.8 s from the kill to live (cmux#70423's failover cell). On:
/// the peer's nudge (its route to our relayed address went quiet,
/// `Control::PeerQuiet`) starts the server check at once, and every check
/// is bounded by the server's own measured round trip
/// ([`TurnCarrier::fast_server_bound`]) instead of the peer's.
pub fn fast_failover() -> bool {
    match FAST_FAILOVER.load(Ordering::Relaxed) {
        1 => false,
        2 => true,
        _ => *FAST_FAILOVER_FROM_ENV,
    }
}

/// Turn fast relay failover on or off for this process (`None`: back to
/// [`FAST_FAILOVER_ENV`]).
pub fn set_fast_failover(on: Option<bool>) {
    FAST_FAILOVER.store(
        match on {
            None => 0,
            Some(false) => 1,
            Some(true) => 2,
        },
        Ordering::Relaxed,
    );
}

/// The shortest server check bound under [`fast_failover`]: two answers
/// in a row lost to scheduling or a radio wake are not a dead server.
pub(super) const FAST_CHECK_FLOOR: Duration = Duration::from_millis(600);
/// The longest fast check: the slow check's floor
/// (`wireguard::paths::TURN_SERVER_CHECK_FLOOR`, held equal there).
pub(super) const FAST_CHECK_CEILING: Duration = Duration::from_secs(2);
/// The server round trips a fast check waits ([`TurnCarrier::fast_server_bound`]).
const FAST_CHECK_RTTS: u32 = 4;

/// A TURN allocation used as one more WireGuard carrier: the peer sends
/// plain UDP to `relayed`, and this side sends through the TURN server to
/// the peer's public endpoints.
pub struct TurnCarrier {
    /// Peer addresses to ask the server's permission for ahead of any datagram.
    permits: mpsc::UnboundedSender<Vec<SocketAddr>>,
    pub relayed: SocketAddr,
    pub transport: TurnTransport,
    queue: Arc<ClassQueue>,
    pub inbound: mpsc::Receiver<(Bytes, SocketAddr)>,
    tasks: Vec<JoinHandle<()>>,
    relay: Arc<dyn Conn + Send + Sync>,
    client: webrtc::turn::client::Client,
    /// The socket or stream to the server.
    conn: Arc<dyn Conn + Send + Sync>,
    dead: watch::Receiver<bool>,
    /// Marks the allocation dead: its stream failed, or (UDP) the server
    /// stopped answering ([`Self::check_server`]).
    dead_tx: Arc<watch::Sender<bool>>,
    /// When anything last came from the server (a STUN answer, relayed data).
    heard: ServerHeard,
    /// A [`Self::check_server`] is under way.
    checking: Arc<AtomicBool>,
    /// The smoothed round trip to the server, in µs (0: none yet): the
    /// Allocate exchange's, then each answered server check's.
    server_rtt_us: Arc<AtomicU64>,
    /// The server's address as the client sends to it, and as listed.
    server: Option<SocketAddr>,
    address: String,
    duplicates: Arc<Duplicates>,
}

/// When the connection to a TURN server last received anything.
type ServerHeard = Arc<Mutex<Option<tokio::time::Instant>>>;

impl TurnCarrier {
    /// Allocate on the servers `options` offer: UDP first (unless UDP is
    /// blocked), then, if UDP gives nothing, a stream (TLS on 443 first).
    /// `None` when there is no server or every allocation failed in time.
    #[cfg(test)]
    pub async fn allocate(options: &DialOptions) -> Option<Self> {
        Self::allocate_with(options, None, false, None).await.carrier
    }

    /// [`Self::allocate`], keeping in `late` each attempt that ran past its
    /// bound: it still runs, and a grant it lands later is this side's
    /// allocation after all ([`LateTurn::landed`]) instead of being
    /// released. The bounds, and what this returns, are `allocate`'s.
    pub(crate) async fn allocate_keeping(options: &DialOptions, late: &LateTurn) -> Option<Self> {
        Self::allocate_with(options, None, false, Some(late)).await.carrier
    }

    /// [`Self::allocate`], told by the STUN wait running beside it whether
    /// UDP looks blocked (`udp_silent` true: STUN asked, nothing came back
    /// in [`super::wireguard::STUN_SILENT`]). On such a network the stream
    /// allocation starts then instead of after its whole stagger, and UDP
    /// gets no grace once the stream is ready: waiting out UDP there held
    /// every dial on a network that drops UDP (a hotel, a guest network)
    /// about 1.5 s before TURN over TLS. `stream_now` (a dial): the stream
    /// allocation starts at once, beside UDP, instead of after its stagger.
    /// Each attempt that runs past its bound is kept in `late` (when given)
    /// instead of dropping its answer.
    pub(crate) async fn allocate_with(
        options: &DialOptions,
        udp_silent: Option<watch::Receiver<bool>>,
        stream_now: bool,
        late: Option<&LateTurn>,
    ) -> Allocated {
        let refusal = std::sync::Mutex::new(None);
        let carrier = Self::allocate_noting(options, udp_silent, stream_now, late, &refusal).await;
        let refusal = refusal.into_inner().unwrap_or_else(std::sync::PoisonError::into_inner);
        Allocated { refusal: if carrier.is_some() { None } else { refusal }, carrier }
    }

    async fn allocate_noting(
        options: &DialOptions,
        udp_silent: Option<watch::Receiver<bool>>,
        stream_now: bool,
        late: Option<&LateTurn>,
        refusal: &std::sync::Mutex<Option<crate::egress::EgressError>>,
    ) -> Option<Self> {
        let silent_now = || udp_silent.as_ref().is_some_and(|silent| *silent.borrow());
        let peer = options.relay_peer.as_deref();
        refresh_ranking(options);
        let (udp, streams) = turn_server_candidates(&options.ice_servers, peer);
        let udp = udp.filter(|_| !options.block_udp);
        let tried_udp = udp.is_some();
        // UDP_WAIT hands a slow UDP allocation over to the stream one; with
        // no stream server there is nothing to hand over to, and UDP gets
        // NO_STREAM_UDP_WAIT (on a lossy link, losing an answer or two
        // takes it past UDP_WAIT), within the dial's own bound.
        let udp_wait = if !streams.is_empty() {
            UDP_WAIT
        } else {
            NO_STREAM_UDP_WAIT.min(options.timeout.max(UDP_WAIT))
        };
        // Every UDP server listed, the one `turn_servers` picks first: a dead
        // first server (its process gone, its host unreachable) hands over to
        // the next one, each with its own `udp_wait`, instead of leaving a
        // relay-only dial and every redial and TURN retry after it on a server
        // that will never answer (cmux#53760's pair matrix, ios-mac relay
        // failover: 3/3 failed idle and under duress).
        let udp_servers: Vec<TurnServer> = match udp {
            Some(first) => std::iter::once(first.clone())
                .chain(
                    udp_fallbacks(&options.ice_servers, peer).into_iter().filter(|server| *server != first),
                )
                .collect(),
            None => Vec::new(),
        };
        let udp = async {
            for server in udp_servers {
                let address = server.address.clone();
                let relay = server.host.clone();
                match bounded(udp_wait, Self::spawn_on(server, options), late).await {
                    Ok(carrier) => {
                        note_server(&address, true);
                        if let Some(peer) = peer {
                            super::relay_rank::note_carried(peer, &relay);
                        }
                        return Some(carrier);
                    }
                    Err(_) => note_server(&address, false),
                }
            }
            None
        };
        let stream_attempt = |delay: Duration| {
            Self::allocate_streams(streams.clone(), options, late, refusal, delay, udp_silent.clone(), peer)
        };
        if !tried_udp {
            return stream_attempt(Duration::ZERO).await.map(|(carrier, _)| carrier);
        }
        tokio::pin!(udp);
        let started = tokio::time::Instant::now();
        // Relay first (a dial): the stream attempt runs beside UDP from the
        // start, so a network that drops UDP has TLS ready by the time STUN
        // has been silent long enough to tell.
        let staggered = stream_attempt(if stream_now { Duration::ZERO } else { STREAM_STAGGER });
        tokio::pin!(staggered);
        tokio::select! {
            udp = &mut udp => match udp {
                Some(carrier) => Some(carrier),
                // UDP failed: the stream need not wait out its stagger, and
                // one already under way (its stagger over, or cut short
                // because UDP looked blocked) goes on.
                None if started.elapsed() >= STREAM_STAGGER || silent_now() => {
                    staggered.await.map(|(carrier, _)| carrier)
                }
                None => stream_attempt(Duration::ZERO).await.map(|(carrier, _)| carrier),
            },
            stream = &mut staggered => match stream {
                // UDP looks blocked: its allocation would only run out its wait.
                Some((carrier, _)) if silent_now() => Some(carrier),
                // The stream left through the system's proxy: a network whose
                // TCP must go through a proxy almost never lets UDP out, and
                // waiting out STUN's silence there held every proxied dial
                // 250 ms (netlab proxy rows). Taken now; a direct path that
                // works later still takes the link over (the upgrade probe).
                Some((carrier, true)) => Some(carrier),
                // UDP gets its grace, cut short once STUN has been silent.
                Some((carrier, false)) => tokio::select! {
                    udp = tokio::time::timeout(UDP_GRACE, &mut udp) => match udp {
                        Ok(Some(udp)) => Some(udp),
                        _ => Some(carrier),
                    },
                    () = until_silent(udp_silent.clone()) => Some(carrier),
                },
                None => udp.await,
            },
        }
    }

    /// Stagger ranked streams within the existing allocation deadline. Starting
    /// a backup leaves earlier attempts eligible until a relay answers.
    async fn allocate_streams(
        streams: Vec<TurnServer>,
        options: &DialOptions,
        late: Option<&LateTurn>,
        refusal: &std::sync::Mutex<Option<crate::egress::EgressError>>,
        delay: Duration,
        silent: Option<watch::Receiver<bool>>,
        peer: Option<&str>,
    ) -> Option<(Self, bool)> {
        let first = streams.first()?.clone();
        // Each stream server's relay (host), to credit the one that carries.
        let relays: Vec<(String, String)> =
            streams.iter().map(|server| (server.address.clone(), server.host.clone())).collect();
        // Ask the system's proxy settings (a PAC file may be fetched and run)
        // beside the stagger, not inside the allocation's bound; a proxied leg
        // gets one more round trip (`CONNECT`) and the proxy's own connection.
        let hops = async {
            let (host, port) = split_host_port(&first.address, 443).unwrap_or_default();
            crate::egress::proxy::hops(
                &host,
                port,
                first.transport == TurnTransport::Tls,
                &options.egress.proxy,
            )
            .await
        };
        let wait = async {
            tokio::select! {
                () = tokio::time::sleep(delay) => {}
                () = until_silent(silent) => {}
            }
        };
        let (hops, ()) = tokio::join!(hops, wait);
        let proxied = hops.first().is_some_and(|hop| *hop != crate::egress::Hop::Direct);
        let limit = if proxied { PROXIED_STREAM_WAIT } else { STREAM_WAIT };
        let deadline = tokio::time::Instant::now() + limit;
        let mut pending = FuturesUnordered::new();
        let mut servers = streams.into_iter();
        while let Some(server) = servers.next() {
            let now = tokio::time::Instant::now();
            if now >= deadline {
                break;
            }
            let slots = u32::try_from(servers.len() + 1).unwrap_or(u32::MAX);
            let next_start = now + (deadline - now) / slots;
            pending.push(Self::spawn_on(server, options));
            while let Ok(Some(result)) = tokio::time::timeout_at(next_start, pending.next()).await {
                match result {
                    Ok(Ok(carrier)) => {
                        if let Some(peer) = peer
                            && let Some((_, relay)) =
                                relays.iter().find(|(address, _)| *address == carrier.address)
                        {
                            super::relay_rank::note_carried(peer, relay);
                        }
                        return Some((carrier, proxied));
                    }
                    Ok(Err(AllocFailure::Proxy(error))) => {
                        tracing::warn!(%error, "the proxy refused TURN over TLS");
                        *refusal.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(error);
                    }
                    Ok(Err(error)) => tracing::debug!(%error, "TURN stream allocation failed"),
                    Err(_) => tracing::debug!("TURN stream allocation task ended"),
                }
            }
        }
        if let Some(late) = late {
            for attempt in pending {
                late.keep(attempt);
            }
        }
        None
    }

    /// Allocate on `server` in a task of its own: a caller that gives up (a
    /// timeout, the losing side of the UDP and TLS race) drops only the
    /// answer, and the task still finishes and releases what it opened.
    async fn allocate_on(server: TurnServer, options: &DialOptions) -> Result<Self, AllocFailure> {
        Self::spawn_on(server, options)
            .await
            .map_err(|_| AllocFailure::Other("the TURN allocation task ended".to_owned()))?
    }

    /// The allocation task of [`Self::allocate_on`], its answer to come.
    fn spawn_on(server: TurnServer, options: &DialOptions) -> Attempt {
        let (tx, rx) = tokio::sync::oneshot::channel();
        let options = options.clone();
        tokio::spawn(async move {
            let result = Self::allocate_inner(server, &options).await;
            // Unwanted by now: dropping the carrier releases the allocation.
            let _ = tx.send(result);
        });
        rx
    }

    /// The TCP leg to `server`: through the system's proxy for it when the
    /// settings name one (`CONNECT host:443`, the TURN server's name, not an
    /// address: the proxy resolves it).
    async fn connect_tcp(
        server: &TurnServer,
        options: &DialOptions,
    ) -> Result<(TcpStream, crate::egress::Via), AllocFailure> {
        let (host, port) = split_host_port(&server.address, 443)
            .ok_or_else(|| AllocFailure::Other(format!("bad TURN address {}", server.address)))?;
        let secure = server.transport == TurnTransport::Tls;
        // The direct hop dials the remembered literals when DNS is down
        // (`route_literals`); TLS still names the host.
        let direct = |_: &str, _: u16| async {
            let targets = options
                .routes
                .resolve(&server.address, 0)
                .await
                .map_err(|e| crate::egress::EgressError::Io(format!("{}: {e}", server.address)))?;
            TcpStream::connect(&targets[..])
                .await
                .map_err(|e| crate::egress::EgressError::Io(format!("{}: {e}", server.address)))
        };
        match crate::egress::connect_tcp_with(&host, port, secure, &options.egress, direct).await {
            Ok((tcp, via)) => {
                if let crate::egress::Via::Proxy(hop) = &via {
                    tracing::info!(%hop, server = server.address, "TURN over TLS through the proxy");
                }
                Ok((tcp, via))
            }
            Err(error) if error.is_proxy_refusal() => Err(AllocFailure::Proxy(error)),
            Err(error) => Err(AllocFailure::Other(error.to_string())),
        }
    }

    async fn connect_stream(
        server: &TurnServer,
        options: &DialOptions,
    ) -> Result<(Arc<dyn Conn + Send + Sync>, watch::Receiver<bool>), AllocFailure> {
        let (tcp, via) = Self::connect_tcp(server, options).await?;
        let _ = tcp.set_nodelay(true);
        let keepalive =
            socket2::TcpKeepalive::new().with_time(STREAM_KEEPALIVE).with_interval(STREAM_KEEPALIVE / 2);
        let _ = socket2::SockRef::from(&tcp).set_tcp_keepalive(&keepalive);
        let local = tcp.local_addr().map_err(|e| e.to_string())?;
        let peer = tcp.peer_addr().map_err(|e| e.to_string())?;
        if server.transport == TurnTransport::Tcp {
            let conn = StreamConn::new(tcp, local, peer);
            let dead = conn.dead();
            return Ok((Arc::new(conn), dead));
        }
        let name = rustls::pki_types::ServerName::try_from(server.host.clone()).map_err(|e| e.to_string())?;
        let tls = tokio_rustls::TlsConnector::from(tls_config(options)?)
            .connect(name, tcp)
            .await
            .map_err(|e| format!("TLS to {}: {e}", server.host))?;
        crate::egress::note(crate::egress::PathKind::of(&via, &server.host));
        let conn = StreamConn::new(tls, local, peer);
        let dead = conn.dead();
        Ok((Arc::new(conn), dead))
    }

    async fn allocate_inner(server: TurnServer, options: &DialOptions) -> Result<Self, AllocFailure> {
        // UDP: the server's IPv4 literal (the socket is IPv4), resolved here rather than in the
        // `turn` crate so a dial with DNS down reaches it at its remembered literal.
        let udp_target = if server.transport == TurnTransport::Udp {
            let found = options.routes.resolve(&server.address, 0).await.map_err(|e| e.to_string())?;
            Some(
                found
                    .into_iter()
                    .find(SocketAddr::is_ipv4)
                    .ok_or_else(|| "no IPv4 address for the TURN server".to_owned())?,
            )
        } else {
            None
        };
        let (conn, dead): (Arc<dyn Conn + Send + Sync>, Option<watch::Receiver<bool>>) = match server
            .transport
        {
            TurnTransport::Udp => {
                let socket: Arc<dyn Conn + Send + Sync> =
                    Arc::new(super::wireguard::bind_udp().map_err(|e| e.to_string())?);
                // Behind a firewall that drops WireGuard (debug): the
                // allocation works, the tunnel's datagrams through it do not.
                let socket: Arc<dyn Conn + Send + Sync> = if options.drop_wireguard_udp {
                    Arc::new(super::dpi::DpiConn::new(socket))
                } else {
                    socket
                };
                (socket, None)
            }
            TurnTransport::Tcp | TurnTransport::Tls => {
                let (conn, dead) = tokio::time::timeout(CONNECT_WAIT, Self::connect_stream(&server, options))
                    .await
                    .map_err(|_| AllocFailure::Other("TURN server connect timed out".to_owned()))??;
                (conn, Some(dead))
            }
        };
        // The server address the client compares against: the stream's peer.
        let turn_serv_addr = match (&dead, conn.remote_addr()) {
            (Some(_), Some(peer)) => peer.to_string(),
            _ => udp_target.map_or_else(|| server.address.clone(), |target| target.to_string()),
        };
        // Watch the server's replies for the realm and nonce a CreatePermission
        // of ours needs (the `turn` crate keeps them to itself).
        let auth = Arc::new(Mutex::new(None));
        let heard: ServerHeard = Arc::default();
        let conn: Arc<dyn Conn + Send + Sync> =
            Arc::new(TapConn { inner: conn, auth: Arc::clone(&auth), heard: Arc::clone(&heard) });
        let config = || webrtc::turn::client::ClientConfig {
            stun_serv_addr: String::new(),
            turn_serv_addr: turn_serv_addr.clone(),
            username: server.username.clone(),
            password: server.credential.clone(),
            realm: String::new(),
            software: String::new(),
            rto_in_ms: if server.transport.is_stream() { STREAM_RTO_MS } else { 0 },
            conn: Arc::clone(&conn),
            vnet: None,
        };
        let mut client = webrtc::turn::client::Client::new(config()).await.map_err(|e| e.to_string())?;
        client.listen().await.map_err(|e| e.to_string())?;
        let allocate_started = tokio::time::Instant::now();
        let mut allocated = client.allocate().await;
        // An Allocate is two round trips to the server (the anonymous one
        // its 401 answers, then the signed one).
        let allocate_rtt = allocate_started.elapsed() / 2;
        // The server's answer to the Allocate was lost and the retransmit met
        // the allocation it made (437): delete that one, then allocate again
        // from the same socket. A new socket does not help where a NAT or
        // relay keeps one 5-tuple to the server.
        if server.transport == TurnTransport::Udp
            && let Err(error) = &allocated
            && is_allocation_mismatch(&error.to_string())
        {
            let _ = client.close().await;
            let released = release_allocation(&*conn, &turn_serv_addr, &server).await;
            tracing::debug!(?released, "TURN allocation already held (437): released it, allocating again");
            client = webrtc::turn::client::Client::new(config()).await.map_err(|e| e.to_string())?;
            client.listen().await.map_err(|e| e.to_string())?;
            allocated = client.allocate().await;
        }
        let relay: Arc<dyn Conn + Send + Sync> = match allocated {
            Ok(relay) => Arc::new(relay),
            Err(error) => {
                let _ = client.close().await;
                let _ = conn.close().await;
                return Err(error.to_string().into());
            }
        };
        let relayed = relay.local_addr().map_err(|e| e.to_string())?;
        let server_addr: Option<SocketAddr> = turn_serv_addr.parse().ok();
        if let Some(reached) = server_addr {
            options.routes.confirm(&server.host, reached.ip());
        }
        let queue = Arc::new(ClassQueue::default());
        let (inbound_tx, inbound) = mpsc::channel(INBOUND_QUEUE);
        let (permits, permit_requests) = mpsc::unbounded_channel();
        let duplicates = Arc::new(Duplicates::default());
        let sender = {
            let (relay, queue) = (Arc::clone(&relay), Arc::clone(&queue));
            let early = EarlyPermits {
                conn: Arc::clone(&conn),
                server: server_addr,
                auth,
                username: server.username.clone(),
                password: server.credential.clone(),
            };
            tokio::spawn(sender_loop(relay, queue, early, permit_requests, Arc::clone(&duplicates)))
        };
        let receiver = {
            let (relay, counts) = (Arc::clone(&relay), Arc::clone(&duplicates));
            tokio::spawn(async move {
                let mut buffer = vec![0u8; 65_536];
                while let Ok((len, from)) = relay.recv_from(&mut buffer).await {
                    counts.received.fetch_add(1, Ordering::Relaxed);
                    match inbound_tx.try_send((Bytes::copy_from_slice(&buffer[..len]), from)) {
                        Ok(()) | Err(mpsc::error::TrySendError::Full(_)) => {}
                        Err(mpsc::error::TrySendError::Closed(_)) => return,
                    }
                }
            })
        };
        let mut tasks = vec![sender, receiver];
        // A stream that dies takes the allocation with it: stop sending
        // into it (the session takes a new allocation).
        let (dead_tx, dead_rx) = watch::channel(false);
        let dead_tx = Arc::new(dead_tx);
        if let Some(mut stream_dead) = dead {
            let queue = Arc::clone(&queue);
            let dead_tx = Arc::clone(&dead_tx);
            tasks.push(tokio::spawn(async move {
                if stream_dead.wait_for(|dead| *dead).await.is_ok() {
                    queue.close();
                    dead_tx.send_replace(true);
                }
            }));
        }
        tracing::info!(%relayed, server = server.address, transport = ?server.transport, "TURN allocation for WireGuard");
        Ok(Self {
            permits,
            relayed,
            transport: server.transport,
            queue,
            inbound,
            tasks,
            relay,
            client,
            conn,
            dead: dead_rx,
            dead_tx,
            heard,
            checking: Arc::default(),
            server_rtt_us: Arc::new(AtomicU64::new(
                u64::try_from(allocate_rtt.as_micros()).unwrap_or(u64::MAX).max(1),
            )),
            server: server_addr,
            address: server.address.clone(),
            duplicates,
        })
    }

    /// Datagrams this carrier sent twice, and their bytes to the server
    /// (see [`sender_loop`]).
    pub fn duplicates(&self) -> (u64, u64) {
        (self.duplicates.datagrams.load(Ordering::Relaxed), self.duplicates.bytes.load(Ordering::Relaxed))
    }

    /// What this carrier carried so far.
    pub fn carried(&self) -> Carried {
        let load = |counter: &AtomicU64| counter.load(Ordering::Relaxed);
        Carried {
            sent: load(&self.duplicates.sent),
            failed: load(&self.duplicates.failed),
            skipped: load(&self.duplicates.skipped),
            received: load(&self.duplicates.received),
        }
    }

    /// Queue one datagram to `to` through the TURN server, in `class`
    /// (dropped past its class's bound; WireGuard and TCP retransmit).
    pub fn send(&self, datagram: &[u8], to: SocketAddr, class: SendClass) {
        self.queue.push(Queued { datagram: Bytes::copy_from_slice(datagram), to }, class);
    }

    /// Ask the server for permission to send to `targets` now, all in one
    /// request, ahead of the first datagram: until the server answers, the
    /// datagrams go as Send indications right behind the request (a server
    /// handles one client's requests in order), instead of each datagram's
    /// first send waiting a round trip for its own permission. Put the
    /// address that matters first.
    pub fn permit(&self, targets: &[SocketAddr]) {
        if !targets.is_empty() {
            let _ = self.permits.send(targets.to_vec());
        }
    }

    /// The path through this allocation went quiet: ask the server whether
    /// it is still there, with a STUN Binding request now and another at
    /// half of `bound`. Nothing at all from the server (an answer, relayed
    /// data) within `bound` of the first: the allocation is dead (its watch
    /// says so, the session takes a new one) and the server goes behind the
    /// others ([`turn_servers`]). The caller derives `bound` from the path's
    /// smoothed RTT, with a floor (`Paths::turn_server_bound`). Only for
    /// UDP: a stream reports its own failure, and a quiet path whose server
    /// answers is the peer's or the link's matter.
    pub fn check_server(&self, bound: Duration) {
        let Some(server) = self.server else { return };
        if self.transport.is_stream() || self.is_dead() || self.checking.swap(true, Ordering::AcqRel) {
            return;
        }
        let (conn, heard, checking) =
            (Arc::clone(&self.conn), Arc::clone(&self.heard), Arc::clone(&self.checking));
        let (dead_tx, queue, address) =
            (Arc::clone(&self.dead_tx), Arc::clone(&self.queue), self.address.clone());
        let server_rtt_us = Arc::clone(&self.server_rtt_us);
        tokio::spawn(async move {
            let started = tokio::time::Instant::now();
            let answered = |since: tokio::time::Instant| {
                heard.lock().unwrap_or_else(PoisonError::into_inner).filter(|at| *at >= since)
            };
            // A request now and one resend at half the bound (one lost
            // datagram is not a dead server); any datagram from the server
            // since `started` (the answer, or relayed data) keeps it.
            for deadline in [started + bound / 2, started + bound] {
                let sent = tokio::time::Instant::now();
                if let Some(request) = binding_request() {
                    let _ = conn.send_to(&request, server).await;
                }
                tokio::time::sleep_until(deadline).await;
                if let Some(at) = answered(started) {
                    // An upper bound of this request's round trip (any
                    // datagram counts): smoothed in, 1/4 of the new one.
                    if at >= sent {
                        let sample = u64::try_from((at - sent).as_micros()).unwrap_or(u64::MAX).max(1);
                        let old = server_rtt_us.load(Ordering::Relaxed);
                        let new = if old == 0 { sample } else { (old * 3 + sample) / 4 };
                        server_rtt_us.store(new, Ordering::Relaxed);
                    }
                    checking.store(false, Ordering::Release);
                    return;
                }
            }
            tracing::info!(
                server = address,
                ?bound,
                "TURN server silent past its bound; the allocation is dead"
            );
            note_server(&address, false);
            queue.close();
            dead_tx.send_replace(true);
        });
    }

    /// The bound of a server check under [`fast_failover`]: four of the
    /// server's own round trips ([`Self::server_rtt_us`]), at least
    /// [`FAST_CHECK_FLOOR`], never over the slow path's 2 s floor. The slow
    /// bound came from the peer's RTT, which says nothing of the server's
    /// leg (Leo's phone, 2026-11-27); this one is measured on that leg.
    pub fn fast_server_bound(&self) -> Duration {
        let rtt = Duration::from_micros(self.server_rtt_us.load(Ordering::Relaxed));
        (rtt * FAST_CHECK_RTTS).clamp(FAST_CHECK_FLOOR, FAST_CHECK_CEILING)
    }

    /// Whether the allocation is dead: its stream to the server failed, or
    /// (UDP) [`Self::check_server`] found the server gone.
    pub fn is_dead(&self) -> bool {
        *self.dead.borrow()
    }

    /// Becomes `true` when the allocation dies ([`Self::is_dead`]).
    pub fn dead(&self) -> watch::Receiver<bool> {
        self.dead.clone()
    }

    /// Debug and tests: close the connection to the server, as a middlebox
    /// that resets it would (a stream allocation then reports itself dead).
    pub fn kill(&self) {
        self.queue.close();
        let conn = Arc::clone(&self.conn);
        tokio::spawn(async move {
            let _ = conn.close().await;
        });
    }
}

/// Realm and nonce of the TURN server, as its error replies gave them.
type TurnAuth = Arc<Mutex<Option<(Realm, Nonce)>>>;

/// The connection to the TURN server, which notes the realm and nonce of
/// the server's error replies (401 to the first request, 438 for a stale
/// nonce) on their way to the `turn` client.
struct TapConn {
    inner: Arc<dyn Conn + Send + Sync>,
    auth: TurnAuth,
    heard: ServerHeard,
}

impl TapConn {
    fn observe(&self, data: &[u8]) {
        *self.heard.lock().unwrap_or_else(PoisonError::into_inner) = Some(tokio::time::Instant::now());
        if !stun_message::is_message(data) {
            return;
        }
        let mut message = stun_message::Message::new();
        message.raw = data.to_vec();
        if message.decode().is_err() || message.typ.class != stun_message::CLASS_ERROR_RESPONSE {
            return;
        }
        if let (Ok(realm), Ok(nonce)) =
            (Realm::get_from_as(&message, ATTR_REALM), Nonce::get_from_as(&message, ATTR_NONCE))
        {
            *self.auth.lock().unwrap_or_else(PoisonError::into_inner) = Some((realm, nonce));
        }
    }
}

#[async_trait::async_trait]
impl Conn for TapConn {
    async fn connect(&self, addr: SocketAddr) -> webrtc::util::Result<()> {
        self.inner.connect(addr).await
    }

    async fn recv(&self, buf: &mut [u8]) -> webrtc::util::Result<usize> {
        let len = self.inner.recv(buf).await?;
        self.observe(&buf[..len]);
        Ok(len)
    }

    async fn recv_from(&self, buf: &mut [u8]) -> webrtc::util::Result<(usize, SocketAddr)> {
        let (len, from) = self.inner.recv_from(buf).await?;
        self.observe(&buf[..len]);
        Ok((len, from))
    }

    async fn send(&self, buf: &[u8]) -> webrtc::util::Result<usize> {
        self.inner.send(buf).await
    }

    async fn send_to(&self, buf: &[u8], target: SocketAddr) -> webrtc::util::Result<usize> {
        self.inner.send_to(buf, target).await
    }

    fn local_addr(&self) -> webrtc::util::Result<SocketAddr> {
        self.inner.local_addr()
    }

    fn remote_addr(&self) -> Option<SocketAddr> {
        self.inner.remote_addr()
    }

    async fn close(&self) -> webrtc::util::Result<()> {
        self.inner.close().await
    }

    fn as_any(&self) -> &(dyn std::any::Any + Send + Sync) {
        self
    }
}

/// What the sender needs to write its own CreatePermission and Send
/// indications to the server.
struct EarlyPermits {
    conn: Arc<dyn Conn + Send + Sync>,
    server: Option<SocketAddr>,
    auth: TurnAuth,
    username: String,
    password: String,
}

fn peer_address(addr: &SocketAddr) -> webrtc::turn::proto::peeraddr::PeerAddress {
    webrtc::turn::proto::peeraddr::PeerAddress { ip: addr.ip(), port: addr.port() }
}

impl EarlyPermits {
    /// One CreatePermission for every address in `targets`, written at once.
    /// `false` when there is nothing to send it with (no realm and nonce
    /// seen yet, or the server's address is not an IP).
    async fn request(&self, targets: &[SocketAddr]) -> bool {
        let Some(server) = self.server else { return false };
        let Some((realm, nonce)) = self.auth.lock().unwrap_or_else(PoisonError::into_inner).clone() else {
            return false;
        };
        let Some(raw) = self.permission_request(targets, realm, nonce) else { return false };
        self.conn.send_to(&raw, server).await.is_ok()
    }

    fn permission_request(&self, targets: &[SocketAddr], realm: Realm, nonce: Nonce) -> Option<Vec<u8>> {
        let integrity = MessageIntegrity::new_long_term_integrity(
            self.username.clone(),
            realm.text.clone(),
            self.password.clone(),
        );
        let mut setters: Vec<Box<dyn stun_message::Setter>> = vec![
            Box::new(TransactionId::new()),
            Box::new(stun_message::MessageType::new(
                stun_message::METHOD_CREATE_PERMISSION,
                stun_message::CLASS_REQUEST,
            )),
        ];
        for target in targets {
            setters.push(Box::new(peer_address(target)));
        }
        setters.push(Box::new(Username::new(ATTR_USERNAME, self.username.clone())));
        setters.push(Box::new(realm));
        setters.push(Box::new(nonce));
        setters.push(Box::new(integrity));
        setters.push(Box::new(FINGERPRINT));
        let mut message = stun_message::Message::new();
        message.build(&setters).ok()?;
        Some(message.raw)
    }

    /// A Send indication to `to`: the server relays it once it has a
    /// permission for `to`, and drops it before. Its bytes on the wire, or
    /// `None` when it was not sent.
    async fn indicate(&self, datagram: &[u8], to: SocketAddr) -> Option<usize> {
        let server = self.server?;
        let mut message = stun_message::Message::new();
        let built = message.build(&[
            Box::new(TransactionId::new()),
            Box::new(stun_message::MessageType::new(
                stun_message::METHOD_SEND,
                stun_message::CLASS_INDICATION,
            )),
            Box::new(webrtc::turn::proto::data::Data(datagram.to_vec())),
            Box::new(peer_address(&to)),
            Box::new(FINGERPRINT),
        ]);
        built.ok()?;
        self.conn.send_to(&message.raw, server).await.ok()
    }
}

/// The task that sends the queued datagrams through the allocation.
///
/// The `turn` crate's `send_to` holds its client for a whole server round
/// trip at a time: the CreatePermission of a peer address's first datagram,
/// and the ChannelBind that datagram starts (the bind keeps the client
/// locked until the server answers, retransmitting on loss). Every send
/// waits behind that. So an address named to [`TurnCarrier::permit`] gets
/// its permission request written at once, with the others in the same
/// request, and until the crate has its channel to the address, its
/// datagrams go as Send indications while the crate is busy instead of
/// queueing behind it. The crate still sends one datagram at a time, in
/// order, and so makes and refreshes its own permission and channel.
///
/// A WireGuard datagram the crate does not send within [`CRATE_SEND_GRACE`]
/// in that window also goes as an indication: the peer may get it twice.
/// WireGuard drops the second copy on its own (a data counter or handshake
/// timestamp already seen; a response for a handshake already done), so
/// nothing here relies on more than WireGuard guarantees. Any other
/// datagram is never sent twice. Once a crate send to the address comes
/// back within the grace after one that did not, or after two others (its
/// round trips are done, its channel is bound), that address leaves its
/// early window.
///
/// The crate holds its client the same way later, for as long as a server
/// round trip, every time it refreshes its permissions (every 120 s) or its
/// allocation (at half its lifetime): every send waits behind it, keys
/// included (Leo, 2026-11-24: "im also still noticing in intervals lag
/// spikes when just typing on phone"; 104 to 202 ms at each refresh in
/// `examples/typing_echo.rs` at lte, the server 70 ms away). So an address
/// the crate is ready for goes around a busy crate the same way: its
/// datagrams go as Send indications under the permission the crate keeps
/// refreshing, and a WireGuard datagram the crate holds past the grace
/// also goes as one. Between refreshes the crate's sends come back within
/// the grace, and nothing goes twice.
async fn sender_loop(
    relay: Arc<dyn Conn + Send + Sync>,
    queue: Arc<ClassQueue>,
    early: EarlyPermits,
    mut permit_requests: mpsc::UnboundedReceiver<Vec<SocketAddr>>,
    duplicates: Arc<Duplicates>,
) {
    let mut sent = CrateSends::default();
    // Addresses with a permission request of ours on the wire, until the
    // crate is past its round trips to them.
    let mut early_window: HashSet<SocketAddr> = HashSet::new();
    // The datagram the crate is sending, if it has not returned yet.
    let mut busy: Option<JoinHandle<CrateSend>> = None;
    loop {
        let queued = tokio::select! {
            biased;
            Some(targets) = permit_requests.recv() => {
                let fresh: Vec<SocketAddr> = targets
                    .into_iter()
                    .filter(|addr| !early_window.contains(addr) && !sent.ready.contains(addr))
                    .collect();
                if !fresh.is_empty() && early.request(&fresh).await {
                    early_window.extend(fresh);
                }
                continue;
            }
            queued = queue.next() => queued,
        };
        let Some(Queued { datagram, to }) = queued else { break };
        if busy.as_ref().is_some_and(|task| task.is_finished()) {
            sent.settle(busy.take()).await;
        }
        early_window.retain(|addr| !sent.ready.contains(addr));
        if sent.failed.get(&to).is_some_and(|at| at.elapsed() < FAILED_TARGET_WAIT) {
            duplicates.skipped.fetch_add(1, Ordering::Relaxed);
            continue;
        }
        // In its early window, or ready: either way the server holds a
        // permission for it, so an indication arrives.
        let around = early_window.contains(&to) || sent.ready.contains(&to);
        if busy.is_some() && around && early.indicate(&datagram, to).await.is_some() {
            duplicates.sent.fetch_add(1, Ordering::Relaxed);
            continue;
        }
        // The crate goes on with the next datagram once it is done with the last.
        sent.settle(busy.take()).await;
        let task = {
            let (relay, datagram, counts) = (Arc::clone(&relay), datagram.clone(), Arc::clone(&duplicates));
            tokio::spawn(async move {
                let started = tokio::time::Instant::now();
                let ok = match relay.send_to(&datagram, to).await {
                    Ok(_) => {
                        counts.sent.fetch_add(1, Ordering::Relaxed);
                        true
                    }
                    Err(error) => {
                        // At most once per address per FAILED_TARGET_WAIT:
                        // what follows is that address going dark, so it is
                        // in the default log.
                        counts.failed.fetch_add(1, Ordering::Relaxed);
                        tracing::info!(%error, %to, "TURN send failed; skipping this peer address for a while");
                        false
                    }
                };
                CrateSend { to, ok, took: started.elapsed() }
            })
        };
        busy = Some(task);
        if !around {
            // Nothing else may carry it: wait for the crate, as before.
            sent.settle(busy.take()).await;
            continue;
        }
        let task = busy.as_mut().expect("just set");
        if let Ok(done) = tokio::time::timeout(CRATE_SEND_GRACE, task).await {
            busy = None;
            sent.note(done);
        } else if is_wireguard(&datagram)
            && let Some(wire) = early.indicate(&datagram, to).await
        {
            duplicates.datagrams.fetch_add(1, Ordering::Relaxed);
            duplicates.bytes.fetch_add(wire as u64, Ordering::Relaxed);
        }
    }
    sent.settle(busy.take()).await;
}

/// How long a WireGuard datagram to an address in its early window waits
/// for the crate before it also goes as a Send indication. The crate's own
/// send is a few microseconds of work, a channel data message on the
/// socket; only a server round trip (permission or channel bind, 1 RTT or
/// more) takes it past this. A slow link alone does not: the crate's send
/// returns once the datagram is on the local socket, not when it arrives.
const CRATE_SEND_GRACE: Duration = Duration::from_millis(5);

/// Datagrams sent twice (a Send indication beside the crate's own send)
/// and their bytes on the wire to the server, and what the carrier carried
/// at all: its close line read `datagrams=0` on every healthy carrier (only
/// duplicates counted), so a carrier that never moved a byte and one that
/// carried a session closed alike (Leo, 2026-11-27: "so between mac and ios
/// connections something broke").
#[derive(Debug, Default)]
pub struct Duplicates {
    pub datagrams: AtomicU64,
    pub bytes: AtomicU64,
    /// Datagrams that went to the server (the crate's sends that returned
    /// ok, and Send indications that went alone).
    pub sent: AtomicU64,
    /// The crate's sends that failed (each skips its address for
    /// `FAILED_TARGET_WAIT`).
    pub failed: AtomicU64,
    /// Datagrams dropped because their address was in that wait.
    pub skipped: AtomicU64,
    /// Datagrams relayed from the peer to this side.
    pub received: AtomicU64,
}

/// What a [`TurnCarrier`] carried (see [`Duplicates`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Carried {
    pub sent: u64,
    pub failed: u64,
    pub skipped: u64,
    pub received: u64,
}

fn is_wireguard(datagram: &[u8]) -> bool {
    use cmux_transport::{DatagramClass, classify};
    matches!(
        classify(datagram),
        DatagramClass::WireGuardInitiation
            | DatagramClass::WireGuardResponse
            | DatagramClass::WireGuardCookieReply
            | DatagramClass::WireGuardData
    )
}

/// One send the crate finished.
struct CrateSend {
    to: SocketAddr,
    ok: bool,
    took: Duration,
}

/// What the crate's sends showed about each peer address.
#[derive(Default)]
struct CrateSends {
    /// Addresses whose last send failed, and when.
    failed: HashMap<SocketAddr, tokio::time::Instant>,
    /// Addresses where a send took the grace or longer (a server round trip).
    slow: HashSet<SocketAddr>,
    /// Sends the crate finished to each address.
    finished: HashMap<SocketAddr, u32>,
    /// Addresses where a send came back within the grace after a slow one,
    /// or after two others (a round trip shorter than the grace): the
    /// crate's permission and channel are in place.
    ready: HashSet<SocketAddr>,
}

impl CrateSends {
    /// Wait for the crate's send in flight, if any, and note how it went.
    async fn settle(&mut self, busy: Option<JoinHandle<CrateSend>>) {
        if let Some(task) = busy {
            self.note(task.await);
        }
    }

    fn note(&mut self, done: Result<CrateSend, tokio::task::JoinError>) {
        let Ok(CrateSend { to, ok, took }) = done else { return };
        if !ok {
            self.failed.insert(to, tokio::time::Instant::now());
            return;
        }
        self.failed.remove(&to);
        let finished = self.finished.entry(to).or_default();
        *finished += 1;
        if took >= CRATE_SEND_GRACE {
            self.slow.insert(to);
        } else if self.slow.contains(&to) || *finished > 2 {
            self.ready.insert(to);
        }
    }
}

/// Whether a TURN client error is a 437 (Allocation Mismatch).
fn is_allocation_mismatch(error: &str) -> bool {
    error.contains("error 437")
}

/// Retransmission timeout of [`release_allocation`]'s requests, doubled per
/// retransmit, and the requests sent per transaction.
const RELEASE_RTO: Duration = Duration::from_millis(200);
const RELEASE_SENDS: u32 = 4;

/// Delete the allocation `conn` holds on `server_addr` (RFC 8656 §7: a
/// Refresh with LIFETIME 0), whose Allocate answer this side never got: an
/// unauthenticated Refresh for the server's nonce and realm, then the signed
/// one. A 437 to the signed Refresh means nothing was held: also done.
async fn release_allocation(
    conn: &(dyn Conn + Send + Sync),
    server_addr: &str,
    server: &TurnServer,
) -> Result<(), String> {
    use webrtc::stun::attributes::{ATTR_NONCE, ATTR_REALM, ATTR_USERNAME};
    use webrtc::stun::error_code::{CODE_ALLOC_MISMATCH, ErrorCodeAttribute};
    use webrtc::stun::fingerprint::FINGERPRINT;
    use webrtc::stun::integrity::MessageIntegrity;
    use webrtc::stun::message::{
        CLASS_ERROR_RESPONSE, CLASS_REQUEST, Getter, METHOD_REFRESH, Message, MessageType, Setter,
    };
    use webrtc::stun::textattrs::TextAttribute;
    use webrtc::turn::proto::lifetime::Lifetime;

    let to: SocketAddr = tokio::net::lookup_host(server_addr)
        .await
        .map_err(|e| e.to_string())?
        .next()
        .ok_or("no TURN server address")?;
    let refresh = |extra: Vec<Box<dyn Setter>>| -> Result<Message, String> {
        let mut setters: Vec<Box<dyn Setter>> = vec![
            Box::new(webrtc::stun::agent::TransactionId::new()),
            Box::new(MessageType::new(METHOD_REFRESH, CLASS_REQUEST)),
            Box::new(Lifetime(Duration::ZERO)),
        ];
        setters.extend(extra);
        setters.push(Box::new(FINGERPRINT));
        let mut msg = Message::new();
        msg.build(&setters).map_err(|e| e.to_string())?;
        Ok(msg)
    };
    let unsigned = refresh(Vec::new())?;
    let challenge = transact(conn, to, &unsigned).await?;
    let realm = TextAttribute::get_from_as(&challenge, ATTR_REALM).map_err(|e| e.to_string())?;
    let nonce = TextAttribute::get_from_as(&challenge, ATTR_NONCE).map_err(|e| e.to_string())?;
    let integrity = MessageIntegrity::new_long_term_integrity(
        server.username.clone(),
        realm.text.clone(),
        server.credential.clone(),
    );
    let signed = refresh(vec![
        Box::new(TextAttribute::new(ATTR_USERNAME, server.username.clone())),
        Box::new(realm),
        Box::new(nonce),
        Box::new(integrity),
    ])?;
    let answer = transact(conn, to, &signed).await?;
    if answer.typ.class == CLASS_ERROR_RESPONSE {
        let mut code = ErrorCodeAttribute::default();
        if code.get_from(&answer).is_ok() && code.code == CODE_ALLOC_MISMATCH {
            return Ok(());
        }
        return Err(format!("Refresh error response ({})", code.code.0));
    }
    Ok(())
}

/// Send `request` to `to` on `conn` and return the response with its
/// transaction id, retransmitting after [`RELEASE_RTO`], doubled each time.
async fn transact(
    conn: &(dyn Conn + Send + Sync),
    to: SocketAddr,
    request: &webrtc::stun::message::Message,
) -> Result<webrtc::stun::message::Message, String> {
    let mut buffer = vec![0u8; 1500];
    let mut wait = RELEASE_RTO;
    for _ in 0..RELEASE_SENDS {
        conn.send_to(&request.raw, to).await.map_err(|e| e.to_string())?;
        let deadline = tokio::time::Instant::now() + wait;
        loop {
            let Ok(received) = tokio::time::timeout_at(deadline, conn.recv_from(&mut buffer)).await else {
                break;
            };
            let (len, _) = received.map_err(|e| e.to_string())?;
            let mut answer = webrtc::stun::message::Message::new();
            answer.raw = buffer[..len].to_vec();
            if answer.decode().is_ok() && answer.transaction_id == request.transaction_id {
                return Ok(answer);
            }
        }
        wait *= 2;
    }
    Err("TURN server did not answer".to_owned())
}

/// Returns once the STUN wait beside an allocation saw UDP look blocked;
/// never when there is no STUN wait, or it ended with UDP answering.
async fn until_silent(silent: Option<watch::Receiver<bool>>) {
    if let Some(mut silent) = silent
        && silent.wait_for(|silent| *silent).await.is_ok()
    {
        return;
    }
    std::future::pending::<()>().await;
}

/// An allocation task's answer ([`TurnCarrier::spawn_on`]).
type Attempt = tokio::sync::oneshot::Receiver<Result<TurnCarrier, AllocFailure>>;

/// `attempt`'s carrier, or why there is none: its own failure (a proxy's
/// refusal among them), the task's end, or `limit` passing. Past `limit` the
/// attempt goes on: kept in `late` (when given) its grant can still be
/// taken; otherwise its answer is dropped and it releases what it opens.
async fn bounded(
    limit: Duration,
    mut attempt: Attempt,
    late: Option<&LateTurn>,
) -> Result<TurnCarrier, AllocFailure> {
    match tokio::time::timeout(limit, &mut attempt).await {
        Ok(Ok(Ok(carrier))) => Ok(carrier),
        Ok(Ok(Err(error))) => {
            tracing::debug!(%error, "TURN allocation failed");
            Err(error)
        }
        Ok(Err(_)) => {
            tracing::debug!("TURN allocation task ended");
            Err(AllocFailure::Other("the TURN allocation task ended".to_owned()))
        }
        Err(_) => {
            tracing::debug!(kept = late.is_some(), "TURN allocation timed out");
            if let Some(late) = late {
                late.keep(attempt);
            }
            Err(AllocFailure::Other("TURN allocation timed out".to_owned()))
        }
    }
}

/// Allocation attempts that ran past their bound and still run (a slow
/// network's first seconds: the server granted, its answer is on the way).
/// The first that lands is taken ([`Self::landed`]) instead of asking the
/// server again: a roam that missed TURN in its wait has a relay as soon as
/// the grant arrives, not after a new allocation's round trips. Dropped, it
/// drops their answers, and each attempt releases what it opens.
#[derive(Default)]
pub(crate) struct LateTurn(Mutex<Late>);

#[derive(Default)]
struct Late {
    attempts: Vec<Attempt>,
    /// The task waiting in [`LateTurn::landed`], woken when an attempt joins.
    waiting: Option<std::task::Waker>,
}

impl LateTurn {
    fn keep(&self, attempt: Attempt) {
        let mut late = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        late.attempts.push(attempt);
        if let Some(waker) = late.waiting.take() {
            waker.wake();
        }
    }

    /// The first late attempt to land a carrier, or `None` once every one
    /// failed (at once when there is none). Cancel-safe: the attempts stay
    /// here while it waits, and one kept meanwhile is waited for too.
    pub(crate) async fn landed(&self) -> Option<TurnCarrier> {
        std::future::poll_fn(|cx| {
            let mut late = self.0.lock().unwrap_or_else(PoisonError::into_inner);
            let mut index = 0;
            while index < late.attempts.len() {
                match std::future::Future::poll(std::pin::Pin::new(&mut late.attempts[index]), cx) {
                    std::task::Poll::Ready(Ok(Ok(carrier))) => {
                        late.attempts.swap_remove(index);
                        return std::task::Poll::Ready(Some(carrier));
                    }
                    std::task::Poll::Ready(_) => {
                        late.attempts.swap_remove(index);
                    }
                    std::task::Poll::Pending => index += 1,
                }
            }
            if late.attempts.is_empty() {
                return std::task::Poll::Ready(None);
            }
            late.waiting = Some(cx.waker().clone());
            std::task::Poll::Pending
        })
        .await
    }
}

impl Drop for TurnCarrier {
    fn drop(&mut self) {
        // The sender (the first task) stops on its own once the queue is
        // closed: aborting it in the middle of a write would leave half a
        // message on a stream.
        self.queue.close();
        let (datagrams, bytes) = self.duplicates();
        let Carried { sent, failed, skipped, received } = self.carried();
        let dead = *self.dead.borrow();
        tracing::info!(
            sent,
            received,
            failed,
            skipped,
            dead,
            relayed = %self.relayed,
            server = self.address,
            datagrams,
            bytes,
            "TURN carrier closed (datagrams/bytes: sent twice in the early window)"
        );
        for task in self.tasks.iter().skip(1) {
            task.abort();
        }
        // Release the allocation; without a runtime it simply expires.
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            let (relay, client) = (Arc::clone(&self.relay), self.client.clone());
            runtime.spawn(async move {
                let _ = relay.close().await;
                let _ = client.close().await;
            });
        }
    }
}

/// One timed TURN allocation (measurement support: cmux-mobile-path-probe).
#[derive(Debug, Clone)]
pub struct TimedAllocation {
    /// The server allocated on (`host:port`).
    pub server: String,
    pub transport: TurnTransport,
    /// Connect plus allocate: from the first byte sent (the TCP SYN on a
    /// stream) until the server granted the allocation.
    pub elapsed: Duration,
    /// The relayed address the server granted.
    pub relayed: SocketAddr,
}

/// Allocate once on the first TURN server of `servers` reached over
/// `transport` (TLS: on 443 first, as [`turn_servers`] ranks them), time it,
/// and release it at once. This is the allocation a WireGuard dial makes,
/// alone: no STUN beside it, no stagger.
#[doc(hidden)]
pub async fn timed_allocation(
    servers: &[IceServer],
    transport: TurnTransport,
    options: &DialOptions,
) -> Result<TimedAllocation, String> {
    let mut candidates: Vec<TurnServer> =
        servers_in_order(servers).into_iter().filter(|server| server.transport == transport).collect();
    // UDP: the first listed, as a dial takes it. A stream: in the dial's order (443 first, stable).
    candidates.sort_by_key(|server| cmux_braid_carrier::rank(&server.endpoint()));
    let server = candidates.into_iter().next().ok_or_else(|| format!("no TURN server over {transport:?}"))?;
    let address = server.address.clone();
    // Through the braid carrier, as the ladder opens a TURN rung.
    let rung = TurnRung::new(transport.carrier_kind(), options).ok_or("not a TURN leg")?;
    let endpoint = server.endpoint();
    let started = tokio::time::Instant::now();
    let carrier = tokio::time::timeout(CONNECT_WAIT + STREAM_WAIT, rung.open(&endpoint))
        .await
        .map_err(|_| "TURN allocation timed out".to_owned())?
        .map_err(|error| error.to_string())?;
    let elapsed = started.elapsed();
    let relayed = carrier.relayed;
    drop(carrier);
    Ok(TimedAllocation { server: address, transport, elapsed, relayed })
}

/// A STUN Binding request (RFC 5389 §7): a TURN server answers it without
/// credentials, so its answer says only that the server is there.
pub(super) fn binding_request() -> Option<Vec<u8>> {
    let mut message = stun_message::Message::new();
    message
        .build(&[
            Box::new(TransactionId::new()),
            Box::new(stun_message::BINDING_REQUEST),
            Box::new(FINGERPRINT),
        ])
        .ok()?;
    Some(message.raw)
}

/// Every TURN server of `servers`, in the order listed.
fn servers_in_order(servers: &[IceServer]) -> Vec<TurnServer> {
    servers
        .iter()
        .filter_map(|server| Some((server, server.username.as_deref()?, server.credential.as_deref()?)))
        .flat_map(|(server, username, credential)| {
            server.urls.iter().filter_map(move |url| parse_url(url, username, credential))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// B7: a TURN server is a braid carrier. The dial's ranking and an open through the trait
    /// reach the same allocation a dial makes.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_turn_server_opens_as_a_braid_carrier() {
        let turn = crate::testing::TestTurn::start().await;
        let options = DialOptions {
            ice_servers: vec![turn.udp_only()],
            include_loopback: true,
            ..DialOptions::default()
        };
        let (udp, stream) = turn_servers(&options.ice_servers);
        let endpoint = udp.expect("the test server's UDP leg").endpoint();
        assert_eq!(stream, None);
        assert_eq!(endpoint.kind, CarrierKind::TurnUdp);
        assert!(TurnRung::new(CarrierKind::WssRelay, &options).is_none());
        let rung = TurnRung::new(CarrierKind::TurnUdp, &options).expect("a TURN kind");
        assert!(!rung.reliable());
        let carrier = rung.open(&endpoint).await.expect("an allocation through the trait");
        assert_eq!(carrier.transport, TurnTransport::Udp);
        let tls = Endpoint { kind: CarrierKind::TurnTls, ..endpoint.clone() };
        assert!(rung.open(&tls).await.is_err(), "a rung opens only its own kind");
    }

    /// lossy-3 lost 2 dials in 20 (lan_roundtrip, before): the server's
    /// answer to the Allocate was lost, the client's retransmit met the
    /// allocation that answer made, the server said 437, and the dial had
    /// no relay. A fresh socket's allocation must come up instead.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_lost_allocate_answer_still_allocates() {
        let turn = crate::testing::TestTurn::start().await;
        turn.drop_allocate_successes(1);
        let options = DialOptions {
            ice_servers: vec![turn.udp_only()],
            include_loopback: true,
            ..DialOptions::default()
        };
        let started = tokio::time::Instant::now();
        let carrier =
            TurnCarrier::allocate(&options).await.expect("a TURN allocation despite the lost answer");
        assert_eq!(carrier.transport, TurnTransport::Udp);
        assert!(started.elapsed() < UDP_WAIT, "took {:?}", started.elapsed());
    }

    /// With UDP blocked and no stream server listed, the allocation gives
    /// up at NO_STREAM_UDP_WAIT, not after the turn crate's 7 sends (7.8 s).
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_blocked_udp_allocation_with_no_stream_server_gives_up_at_its_bound() {
        let turn = crate::testing::TestTurn::start().await;
        turn.set_udp_blocked(true);
        let options = DialOptions {
            ice_servers: vec![turn.udp_only()],
            include_loopback: true,
            ..DialOptions::default()
        };
        let started = tokio::time::Instant::now();
        assert!(TurnCarrier::allocate(&options).await.is_none());
        let elapsed = started.elapsed();
        assert!(elapsed >= NO_STREAM_UDP_WAIT - Duration::from_millis(50), "took {elapsed:?}");
        assert!(elapsed < NO_STREAM_UDP_WAIT + Duration::from_millis(500), "took {elapsed:?}");
    }

    /// cmux#53760's pair matrix, ios-mac relay failover (3/3 failed, idle and
    /// under duress): with relay A gone and relay B listed, every redial of
    /// the relay-only phone allocated on A again and failed with "no TURN
    /// allocation, and plain UDP is off" until the 90 s bound. An allocation
    /// must hand a dead first UDP server over to the next one, and the next
    /// allocation must start on the one that answered.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_dead_first_udp_server_hands_over_to_the_next() {
        let first = crate::testing::TestTurn::start().await;
        let second = crate::testing::TestTurn::start().await;
        let options = DialOptions {
            ice_servers: vec![first.udp_only(), second.udp_only()],
            include_loopback: true,
            ..DialOptions::default()
        };
        drop(first);
        let carrier = TurnCarrier::allocate(&options).await.expect("an allocation on the second server");
        assert!(second.is_relayed(&carrier.relayed), "allocated on {}", carrier.relayed);
        drop(carrier);
        // The next dial, redial or TURN retry does not wait out the dead one first.
        let started = tokio::time::Instant::now();
        let carrier = TurnCarrier::allocate(&options).await.expect("a second allocation");
        assert!(second.is_relayed(&carrier.relayed), "allocated on {}", carrier.relayed);
        assert!(started.elapsed() < UDP_WAIT, "waited on the dead server: {:?}", started.elapsed());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_slow_working_turn_stream_can_win_after_a_backup_fails() {
        let turn = crate::testing::TestTurn::start().await;
        // This relay answers within STREAM_WAIT, after the backup gets its turn.
        turn.delay_streams(STREAM_WAIT / 2 + Duration::from_millis(400));
        let backup = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let backup_addr = backup.local_addr().unwrap();
        let mut ice = turn.ice.clone();
        ice.urls.retain(|url| url.starts_with("turns:"));
        ice.urls.push(format!("turns:{backup_addr}?transport=tcp"));
        let options = DialOptions {
            ice_servers: vec![ice],
            turn_tls_roots: Some(Arc::clone(&turn.roots)),
            ..DialOptions::default()
        };
        let reject = async {
            let (socket, _) = backup.accept().await.unwrap();
            drop(socket);
        };
        let (carrier, ()) = tokio::time::timeout(STREAM_WAIT + Duration::from_secs(1), async {
            tokio::join!(TurnCarrier::allocate(&options), reject)
        })
        .await
        .expect("the backup was attempted");
        assert!(turn.is_relayed(&carrier.expect("the preferred allocation was kept").relayed));
    }

    /// A UDP allocation never learned its server was gone (only a stream
    /// does), so a relay-only session sat on it until the link's 45 s
    /// keepalive timeout and a redial (cmux#53760's relay failover: 62 s
    /// resume). The quiet path's server check must declare it dead within
    /// its bound, and must not when the server answers.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_silent_udp_turn_server_is_declared_dead_within_its_bound() {
        let live = crate::testing::TestTurn::start().await;
        let gone = crate::testing::TestTurn::start().await;
        let carrier_on = |turn: &crate::testing::TestTurn| DialOptions {
            ice_servers: vec![turn.udp_only()],
            include_loopback: true,
            ..DialOptions::default()
        };
        let kept = TurnCarrier::allocate(&carrier_on(&live)).await.expect("an allocation");
        let lost = TurnCarrier::allocate(&carrier_on(&gone)).await.expect("an allocation");
        // The server goes silent now, not when a spawned close gets to run:
        // `drop` only spawns `Server::close`, so under load the dropped
        // server still answered the first Binding request and the check
        // (rightly) kept the allocation, a false red with 9 s of slack
        // (cmux job 141410318885).
        gone.set_udp_blocked(true);
        // The bound is the product's: dead no earlier than `bound` after the
        // check starts. The wait for it is wall clock on a runtime that
        // shares a pool host with a parallel test binary, so it gets seconds
        // of scheduling slack (the old 2x bound was a flaky false red,
        // cmux job 140297613671); a regression to the 45 s keepalive still
        // fails it. The bound itself is wide enough for the live server's
        // one-datagram answer to land under that load.
        let bound = Duration::from_millis(1000);
        let started = tokio::time::Instant::now();
        kept.check_server(bound);
        lost.check_server(bound);
        let mut dead = lost.dead();
        tokio::time::timeout(bound + Duration::from_secs(8), dead.wait_for(|dead| *dead))
            .await
            .expect("the silent server's allocation is declared dead")
            .expect("watch open");
        let at = started.elapsed();
        assert!(at >= bound - Duration::from_millis(20), "declared dead early: {at:?}");
        assert!(lost.is_dead());
        assert!(!kept.is_dead(), "a server that answers keeps its allocation");
        tokio::time::sleep(bound).await;
        assert!(!kept.is_dead(), "a server that answers keeps its allocation");
        drop(gone);
    }

    fn ice(urls: &[&str]) -> Vec<IceServer> {
        vec![IceServer {
            urls: urls.iter().map(|url| (*url).to_owned()).collect(),
            username: Some("u".into()),
            credential: Some("c".into()),
        }]
    }

    /// The dial's URL order follows the relay ranking: unmeasured, the
    /// service's order exactly (interleaved hosts included); measured, the
    /// faster relay's URLs first.
    #[test]
    fn turn_urls_follow_the_relay_ranking() {
        let servers = ice(&[
            "turn:slow.example:3478?transport=udp",
            "turns:fast.example:443?transport=tcp",
            "turns:slow.example:443?transport=tcp",
            "turn:fast.example:3478?transport=udp",
        ]);
        let peer = "turn-rank-test-peer";
        let hosts = |list: Vec<TurnServer>| list.into_iter().map(|s| s.host).collect::<Vec<_>>();
        assert_eq!(
            hosts(ranked_servers(&servers, Some(peer))),
            ["slow.example", "fast.example", "slow.example", "fast.example"]
        );
        let mut far = std::collections::BTreeMap::new();
        far.insert("slow.example".to_owned(), 200);
        far.insert("fast.example".to_owned(), 20);
        super::super::relay_rank::note_far(peer, &far);
        assert_eq!(
            hosts(ranked_servers(&servers, Some(peer))),
            ["fast.example", "fast.example", "slow.example", "slow.example"]
        );
    }

    /// Cloudflare's `generate-ice-servers` list: UDP 3478 first, then TLS
    /// on 443 over TLS on 5349 and plain TCP.
    #[test]
    fn picks_udp_then_tls_on_443() {
        let servers = ice(&[
            "stun:stun.cloudflare.com:3478",
            "turn:turn.cloudflare.com:3478?transport=udp",
            "turn:turn.cloudflare.com:3478?transport=tcp",
            "turn:turn.cloudflare.com:80?transport=tcp",
            "turns:turn.cloudflare.com:5349?transport=tcp",
            "turns:turn.cloudflare.com:443?transport=tcp",
        ]);
        let (udp, stream) = turn_servers(&servers);
        let udp = udp.unwrap();
        assert_eq!((udp.address.as_str(), udp.transport), ("turn.cloudflare.com:3478", TurnTransport::Udp));
        let stream = stream.unwrap();
        assert_eq!(
            (stream.address.as_str(), stream.transport),
            ("turn.cloudflare.com:443", TurnTransport::Tls)
        );
        assert_eq!(stream.host, "turn.cloudflare.com");
        assert_eq!((stream.username.as_str(), stream.credential.as_str()), ("u", "c"));
        // Only plain TCP: that is the stream.
        let (_, tcp) = turn_servers(&ice(&["turn:t.example:80?transport=tcp"]));
        assert_eq!(tcp.unwrap().transport, TurnTransport::Tcp);
        // Defaults and IPv6.
        let (udp, stream) = turn_servers(&ice(&["turn:[2001:db8::1]", "turns:t.example"]));
        assert_eq!(udp.unwrap().address, "[2001:db8::1]:3478");
        assert_eq!(stream.unwrap().address, "t.example:5349");
        // No credentials, no TURN.
        let bare = vec![IceServer { urls: vec!["turn:t.example".into()], username: None, credential: None }];
        assert_eq!(turn_servers(&bare), (None, None));
    }

    /// TURN over TLS alone (UDP blocked, and only the `turns:` listener, so a
    /// refused TLS leg does not fall through to plain TCP), leaving this
    /// device as `egress` says.
    fn tls_only(turn: &crate::testing::TestTurn, egress: crate::egress::Egress) -> DialOptions {
        let urls = turn.ice.urls.iter().filter(|url| url.starts_with("turns:")).cloned().collect();
        DialOptions {
            ice_servers: vec![IceServer { urls, ..turn.ice.clone() }],
            block_udp: true,
            include_loopback: true,
            egress,
            ..DialOptions::default()
        }
    }

    /// A company network that inspects TLS re-signs the TURN server's
    /// certificate with its own root, which an MDM profile installed and the
    /// OS trusts. TURN over TLS takes it (the OS trust store), and still
    /// refuses it where the OS does not trust that root.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn turn_over_tls_trusts_a_company_root_the_os_trusts() {
        use crate::egress::{Egress, TlsTrust};
        let ca = crate::testing::TestCa::new();
        let turn = crate::testing::TestTurn::start_signed_by(&ca).await;
        let trusted = Egress { trust: TlsTrust::SystemWith(ca.roots()), ..Egress::default() };
        let carrier = TurnCarrier::allocate(&tls_only(&turn, trusted))
            .await
            .expect("TURN over TLS through the company's TLS inspection, its root trusted by the OS");
        assert_eq!(carrier.transport, TurnTransport::Tls);
        drop(carrier);
        // The OS does not trust that root: refused.
        assert!(TurnCarrier::allocate(&tls_only(&turn, Egress::default())).await.is_none());
        // The web PKI bundled in the app alone refuses it even where the OS
        // trusts it: what the link did before.
        let bundled = Egress { trust: TlsTrust::Bundled, ..Egress::default() };
        assert!(TurnCarrier::allocate(&tls_only(&turn, bundled)).await.is_none());
        // The refused handshakes never finished on the server's side.
        assert_eq!(turn.stream_connections(), 1);
    }

    /// A network whose only way out is its proxy: TURN over TLS goes through
    /// it, an HTTP proxy with `CONNECT` (with and without Basic sign-in) or a
    /// SOCKS5 one, and never around it ("Proxy only").
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn turn_over_tls_goes_through_the_proxy() {
        use crate::egress::{Egress, Hop, ProxyConfig, ProxyServer};
        use crate::testing::{ProxyAuth, TestProxy, TestSocks5, TestTurn};
        let turn = TestTurn::start().await;
        for auth in [ProxyAuth::None, ProxyAuth::Basic("ann".into(), "s3cret".into())] {
            let proxy = TestProxy::start(auth.clone()).await;
            let egress = Egress { proxy: proxy.config(), require_proxy: true, ..Egress::default() };
            let options =
                DialOptions { turn_tls_roots: Some(Arc::clone(&turn.roots)), ..tls_only(&turn, egress) };
            let carrier = TurnCarrier::allocate(&options)
                .await
                .unwrap_or_else(|| panic!("no TURN over TLS through the proxy ({auth:?})"));
            assert_eq!(carrier.transport, TurnTransport::Tls);
            assert_eq!(proxy.tunnels(), vec![turn.tls_address()], "{auth:?}");
            assert_eq!(proxy.refused(), 0, "{auth:?}");
        }
        let socks = TestSocks5::start(Some(("ann", "s3cret"))).await;
        let server = ProxyServer::new("127.0.0.1", socks.port).with_credentials("ann", "s3cret");
        let egress = Egress {
            proxy: ProxyConfig::Fixed(vec![Hop::Socks5(server)]),
            require_proxy: true,
            ..Egress::default()
        };
        let options =
            DialOptions { turn_tls_roots: Some(Arc::clone(&turn.roots)), ..tls_only(&turn, egress) };
        let carrier = TurnCarrier::allocate(&options).await.expect("TURN over TLS through the SOCKS proxy");
        assert_eq!(carrier.transport, TurnTransport::Tls);
        assert_eq!(socks.tunnels(), vec![turn.tls_address()]);
    }

    #[test]
    fn udp_blocked_and_relay_only_need_their_server() {
        let udp_only = DialOptions { ice_servers: ice(&["turn:t.example:3478"]), ..DialOptions::default() };
        assert!(missing_turn(&udp_only).is_none());
        assert!(missing_turn(&DialOptions { block_udp: true, ..udp_only.clone() }).is_some());
        assert!(missing_turn(&DialOptions { relay_only: true, ..udp_only }).is_none());
        let stun_only = DialOptions { ice_servers: ice(&["stun:s.example:3478"]), ..DialOptions::default() };
        assert!(missing_turn(&DialOptions { relay_only: true, ..stun_only }).is_some());
        let tls = DialOptions {
            ice_servers: ice(&["turns:t.example:443?transport=tcp"]),
            block_udp: true,
            ..DialOptions::default()
        };
        assert!(missing_turn(&tls).is_none());
    }

    /// STUN and padded ChannelData messages come out of a byte stream one
    /// by one, however the bytes were split.
    #[tokio::test]
    async fn stream_framing_splits_stun_and_padded_channel_data() {
        let mut stun = vec![0x01, 0x01, 0x00, 0x08];
        stun.extend_from_slice(&[0x21, 0x12, 0xA4, 0x42]);
        stun.extend_from_slice(&[7; 12]);
        stun.extend_from_slice(&[9; 8]);
        // ChannelData 0x4000 with 5 bytes, padded with 3 zeros.
        let mut channel = vec![0x40, 0x00, 0x00, 0x05, 1, 2, 3, 4, 5, 0, 0, 0];
        let mut wire = stun.clone();
        wire.append(&mut channel);
        let (mut client, mut server) = tokio::io::duplex(8);
        let writer = tokio::spawn(async move {
            for chunk in wire.chunks(3) {
                server.write_all(chunk).await.unwrap();
            }
        });
        let mut buffer = vec![0u8; MAX_MESSAGE];
        let len = read_message(&mut client, &mut buffer).await.unwrap().unwrap();
        assert_eq!(&buffer[..len], &stun[..]);
        let len = read_message(&mut client, &mut buffer).await.unwrap().unwrap();
        assert_eq!(&buffer[..len], &[0x40, 0x00, 0x00, 0x05, 1, 2, 3, 4, 5]);
        writer.await.unwrap();
        assert_eq!(read_message(&mut client, &mut buffer).await.unwrap(), None);
        // Neither STUN nor ChannelData: the stream is unusable.
        let (mut client, mut server) = tokio::io::duplex(64);
        server.write_all(&[0xC0, 0, 0, 0]).await.unwrap();
        assert!(read_message(&mut client, &mut buffer).await.is_err());
    }

    /// A UDP relay in front of `target` that holds every datagram `delay`
    /// each way (a phone far from its TURN server); returns its address.
    async fn delaying_proxy(target: SocketAddr, delay: Duration) -> SocketAddr {
        let front = Arc::new(tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap());
        let back = Arc::new(tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap());
        let address = front.local_addr().unwrap();
        let client = Arc::new(std::sync::Mutex::new(None::<SocketAddr>));
        {
            let (front, back, client) = (Arc::clone(&front), Arc::clone(&back), Arc::clone(&client));
            tokio::spawn(async move {
                let mut buffer = vec![0u8; 65_536];
                while let Ok((len, from)) = front.recv_from(&mut buffer).await {
                    *client.lock().unwrap() = Some(from);
                    let (back, data) = (Arc::clone(&back), buffer[..len].to_vec());
                    tokio::spawn(async move {
                        tokio::time::sleep(delay).await;
                        let _ = back.send_to(&data, target).await;
                    });
                }
            });
        }
        tokio::spawn(async move {
            let mut buffer = vec![0u8; 65_536];
            while let Ok((len, _)) = back.recv_from(&mut buffer).await {
                let Some(to) = *client.lock().unwrap() else { continue };
                let (front, data) = (Arc::clone(&front), buffer[..len].to_vec());
                tokio::spawn(async move {
                    tokio::time::sleep(delay).await;
                    let _ = front.send_to(&data, to).await;
                });
            }
        });
        address
    }

    /// The first datagram to each of two peers, 100 ms from the TURN server
    /// each way: the `turn` crate alone waits a round trip for each peer's
    /// permission, one peer after the other (about 300 ms for the first
    /// datagram, 500 ms for the second). With the permissions asked for at
    /// once and the datagrams right behind them, both arrive in one way.
    #[tokio::test]
    async fn permissions_go_out_together_and_ahead_of_the_first_datagrams() {
        let turn = crate::testing::TestTurn::start().await;
        let udp_port: u16 = turn.udp_only().urls[0]
            .split(':')
            .nth(2)
            .and_then(|rest| rest.split('?').next())
            .and_then(|port| port.parse().ok())
            .expect("the TURN UDP port");
        let delay = Duration::from_millis(100);
        let proxy = delaying_proxy(SocketAddr::from(([127, 0, 0, 1], udp_port)), delay).await;
        let server = TurnServer {
            address: proxy.to_string(),
            host: "127.0.0.1".into(),
            transport: TurnTransport::Udp,
            username: "cmuxMobile".into(),
            credential: "secret".into(),
        };
        let carrier = TurnCarrier::allocate_inner(server, &DialOptions::default()).await.expect("allocation");
        let first = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let second = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let (first_addr, second_addr) = (first.local_addr().unwrap(), second.local_addr().unwrap());
        carrier.permit(&[first_addr, second_addr]);
        let started = tokio::time::Instant::now();
        // WireGuard datagrams: only those go as indications beside the crate.
        carrier.send(&wg_data(1), first_addr, SendClass::Control);
        carrier.send(&wg_data(2), second_addr, SendClass::Control);
        let mut buffer = [0u8; 64];
        let (len, _) = tokio::time::timeout(Duration::from_secs(3), first.recv_from(&mut buffer))
            .await
            .expect("first datagram")
            .unwrap();
        assert_eq!(&buffer[..len], &wg_data(1)[..]);
        let first_at = started.elapsed();
        let (len, _) = tokio::time::timeout(Duration::from_secs(3), second.recv_from(&mut buffer))
            .await
            .expect("second datagram")
            .unwrap();
        assert_eq!(&buffer[..len], &wg_data(2)[..]);
        let second_at = started.elapsed();
        let round_trip = delay * 2;
        assert!(first_at < round_trip, "the first datagram waited for its permission: {first_at:?}");
        assert!(second_at < round_trip, "the second datagram waited for its permission: {second_at:?}");
    }

    /// A carrier through a TURN server one way `delay` away, and a peer.
    async fn delayed_carrier(
        delay: Duration,
    ) -> (TurnCarrier, tokio::net::UdpSocket, crate::testing::TestTurn) {
        let turn = crate::testing::TestTurn::start().await;
        let udp_port: u16 = turn.udp_only().urls[0]
            .split(':')
            .nth(2)
            .and_then(|rest| rest.split('?').next())
            .and_then(|port| port.parse().ok())
            .expect("the TURN UDP port");
        let proxy = delaying_proxy(SocketAddr::from(([127, 0, 0, 1], udp_port)), delay).await;
        let server = TurnServer {
            address: proxy.to_string(),
            host: "127.0.0.1".into(),
            transport: TurnTransport::Udp,
            username: "cmuxMobile".into(),
            credential: "secret".into(),
        };
        let carrier = TurnCarrier::allocate_inner(server, &DialOptions::default()).await.expect("allocation");
        let peer = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
        (carrier, peer, turn)
    }

    /// A WireGuard transport data datagram with `counter`.
    fn wg_data(counter: u64) -> Vec<u8> {
        let mut datagram = vec![0u8; 64];
        datagram[0] = 4;
        datagram[8..16].copy_from_slice(&counter.to_le_bytes());
        datagram
    }

    /// Sends `count` datagrams from `make`, one every 2 ms, and returns how
    /// many times each arrived at `peer` (by its bytes) within `settle`.
    async fn send_and_count(
        carrier: &TurnCarrier,
        peer: &tokio::net::UdpSocket,
        make: impl Fn(u64) -> Vec<u8>,
        range: std::ops::Range<u64>,
        settle: Duration,
    ) -> HashMap<Vec<u8>, u32> {
        let to = peer.local_addr().unwrap();
        for n in range {
            carrier.send(&make(n), to, SendClass::Control);
            tokio::time::sleep(Duration::from_millis(2)).await;
        }
        let mut arrived: HashMap<Vec<u8>, u32> = HashMap::new();
        let mut buffer = [0u8; 256];
        while let Ok(Ok((len, _))) = tokio::time::timeout(settle, peer.recv_from(&mut buffer)).await {
            *arrived.entry(buffer[..len].to_vec()).or_default() += 1;
        }
        arrived
    }

    // Several threads, as the app runs.
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn datagrams_go_twice_only_until_the_crate_has_its_channel() {
        let delay = Duration::from_millis(50);
        let (carrier, peer, _turn) = delayed_carrier(delay).await;
        carrier.permit(&[peer.local_addr().unwrap()]);
        // The dial's first datagrams, while the crate makes its permission
        // and channel: every one arrives, and few go twice.
        let early = send_and_count(&carrier, &peer, wg_data, 0..60, delay * 6).await;
        for n in 0..60 {
            assert!(early.contains_key(&wg_data(n)), "datagram {n} never arrived");
        }
        let (twice, bytes) = carrier.duplicates();
        assert!((1..=3).contains(&twice), "{twice} datagrams went twice in the early window");
        assert!(bytes > 0);
        // After it: not one more duplicate, and each datagram arrives once.
        let later = send_and_count(&carrier, &peer, wg_data, 60..160, delay * 6).await;
        assert_eq!(carrier.duplicates().0, twice, "a datagram went twice after the channel was bound");
        for n in 60..160 {
            assert_eq!(later.get(&wg_data(n)), Some(&1), "datagram {n}");
        }
    }

    /// The close line names what the carrier carried, both ways: before,
    /// it had only the duplicate count, 0 on a healthy carrier and on one
    /// that never moved a byte alike.
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn a_carrier_counts_what_it_carried_both_ways() {
        let (mut carrier, peer, _turn) = delayed_carrier(Duration::from_millis(5)).await;
        assert_eq!(carrier.carried(), Carried::default());
        carrier.permit(&[peer.local_addr().unwrap()]);
        let plain = |n: u64| format!("plain datagram {n}").into_bytes();
        let arrived = send_and_count(&carrier, &peer, plain, 0..20, Duration::from_millis(300)).await;
        assert_eq!(arrived.len(), 20);
        for n in 0..3 {
            peer.send_to(&plain(n), carrier.relayed).await.unwrap();
        }
        for _ in 0..3 {
            tokio::time::timeout(Duration::from_secs(3), carrier.inbound.recv()).await.unwrap().unwrap();
        }
        let carried = carrier.carried();
        assert_eq!((carried.sent, carried.failed, carried.skipped, carried.received), (20, 0, 0, 3));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn datagrams_that_are_not_wireguard_never_go_twice() {
        let delay = Duration::from_millis(50);
        let (carrier, peer, _turn) = delayed_carrier(delay).await;
        carrier.permit(&[peer.local_addr().unwrap()]);
        let plain = |n: u64| format!("plain datagram {n}").into_bytes();
        let arrived = send_and_count(&carrier, &peer, plain, 0..60, delay * 6).await;
        assert_eq!(carrier.duplicates(), (0, 0));
        for n in 0..60 {
            assert_eq!(arrived.get(&plain(n)), Some(&1), "datagram {n}");
        }
    }

    /// A Conn that records what it sends, and holds every send while `held`
    /// is true (the turn crate's relay during a refresh).
    struct Recorder {
        sent: std::sync::Mutex<Vec<(Vec<u8>, SocketAddr)>>,
        held: watch::Receiver<bool>,
    }

    #[async_trait::async_trait]
    impl Conn for Recorder {
        async fn connect(&self, _addr: SocketAddr) -> webrtc::util::Result<()> {
            Ok(())
        }
        async fn recv(&self, _buf: &mut [u8]) -> webrtc::util::Result<usize> {
            std::future::pending().await
        }
        async fn recv_from(&self, _buf: &mut [u8]) -> webrtc::util::Result<(usize, SocketAddr)> {
            std::future::pending().await
        }
        async fn send(&self, _buf: &[u8]) -> webrtc::util::Result<usize> {
            Ok(0)
        }
        async fn send_to(&self, buf: &[u8], target: SocketAddr) -> webrtc::util::Result<usize> {
            let _ = self.held.clone().wait_for(|held| !*held).await;
            self.sent.lock().unwrap().push((buf.to_vec(), target));
            Ok(buf.len())
        }
        fn local_addr(&self) -> webrtc::util::Result<SocketAddr> {
            Ok("127.0.0.1:1".parse().unwrap())
        }
        fn remote_addr(&self) -> Option<SocketAddr> {
            None
        }
        async fn close(&self) -> webrtc::util::Result<()> {
            Ok(())
        }
        fn as_any(&self) -> &(dyn std::any::Any + Send + Sync) {
            self
        }
    }

    /// Leo, 2026-11-24: "im also still noticing in intervals lag spikes when
    /// just typing on phone". Long after the early window, the turn crate
    /// holds every send for a round trip each time it refreshes its
    /// permissions (every 120 s) or allocation. While it does, keys to an
    /// address it is ready for go around it as Send indications at once;
    /// the held one still goes through the crate when it is let go.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn keys_go_around_a_crate_held_by_a_refresh_as_send_indications() {
        let (hold, held) = watch::channel(false);
        let relay = Arc::new(Recorder { sent: Default::default(), held });
        let (_never, free) = watch::channel(false);
        let conn = Arc::new(Recorder { sent: Default::default(), held: free });
        let server: SocketAddr = "127.0.0.1:3478".parse().unwrap();
        let peer: SocketAddr = "127.0.0.1:5000".parse().unwrap();
        let early = EarlyPermits {
            conn: conn.clone(),
            server: Some(server),
            auth: Arc::default(),
            username: "u".into(),
            password: "p".into(),
        };
        let queue = Arc::new(ClassQueue::default());
        let (_permits, permit_requests) = mpsc::unbounded_channel();
        let duplicates = Arc::new(Duplicates::default());
        let task = tokio::spawn(sender_loop(
            relay.clone(),
            Arc::clone(&queue),
            early,
            permit_requests,
            Arc::clone(&duplicates),
        ));
        let key = |n: u64| Queued { datagram: Bytes::from(wg_data(n)), to: peer };
        let settle = || tokio::time::sleep(Duration::from_millis(50));

        // Three quick sends: the crate is ready for the peer.
        for n in 0..3 {
            queue.push(key(n), SendClass::Input);
            settle().await;
        }
        assert_eq!(relay.sent.lock().unwrap().len(), 3);
        assert!(conn.sent.lock().unwrap().is_empty(), "nothing goes around a crate that is not busy");

        hold.send_replace(true);
        let held_at = tokio::time::Instant::now();
        for n in 3..6 {
            queue.push(key(n), SendClass::Input);
        }
        settle().await;
        let around = conn.sent.lock().unwrap().clone();
        assert_eq!(around.len(), 3, "keys 3 to 5 went around the held crate");
        for ((raw, to), n) in around.iter().zip(3u64..) {
            assert_eq!(*to, server);
            let mut message = stun_message::Message::new();
            message.raw = raw.clone();
            message.decode().expect("a STUN message");
            assert_eq!(
                message.typ,
                stun_message::MessageType::new(stun_message::METHOD_SEND, stun_message::CLASS_INDICATION)
            );
            use webrtc::stun::message::Getter as _;
            let mut data = webrtc::turn::proto::data::Data::default();
            data.get_from(&message).expect("DATA");
            assert_eq!(data.0, wg_data(n));
            let mut to_peer = webrtc::turn::proto::peeraddr::PeerAddress::default();
            to_peer.get_from(&message).expect("XOR-PEER-ADDRESS");
            assert_eq!((to_peer.ip, to_peer.port), (peer.ip(), peer.port()));
        }
        assert!(held_at.elapsed() < Duration::from_millis(200));
        assert_eq!(relay.sent.lock().unwrap().len(), 3, "nothing passed the held crate");
        assert_eq!(duplicates.datagrams.load(Ordering::Relaxed), 1, "only the held key goes twice");

        hold.send_replace(false);
        settle().await;
        assert_eq!(relay.sent.lock().unwrap().len(), 4, "the held key went once let go");
        queue.push(key(6), SendClass::Input);
        settle().await;
        assert_eq!(relay.sent.lock().unwrap().len(), 5, "and the crate carries keys again");
        assert_eq!(conn.sent.lock().unwrap().len(), 3);
        task.abort();
    }
}
