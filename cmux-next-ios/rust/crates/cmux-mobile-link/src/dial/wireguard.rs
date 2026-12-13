//! WireGuard transport: a per-session userspace tunnel (cmux-wg: boringtun
//! plus smoltcp). Keys, endpoints and overlay addresses travel in
//! `wg-init` / `wg-resp`. Endpoints are the host address and the
//! STUN-discovered reflexive address of the tunnel's UDP socket; the dialer
//! adds the relayed address of a TURN allocation when `/v1/ice` offers a
//! TURN server (`turn.rs`: UDP first, TLS on 443 when UDP gets none), and
//! so does a Mac whose network answers no STUN. Until the peer confirms a
//! route, every datagram is sent on every route that might work: the route
//! the peer's datagrams arrive on, the TURN allocation, and the peer's
//! endpoints (the hole punch). When none of that reaches the peer, both
//! sides join cmux's WebSocket relay (`relay.rs`, PROTOCOL.md "WebSocket
//! relay"), one more carrier of the same tunnel. The link is one TCP stream
//! to `overlayIP:7420`.
//!
//! Roaming (`roam.rs`): after a network change a side moves the session onto
//! a fresh UDP socket and TURN allocation, re-learns its reflexive address,
//! and tells the peer its new endpoints inside the tunnel. The session, its
//! keys and its TCP streams stay.

use std::collections::HashSet;
use std::io;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::task::{Context, Poll};
use std::time::Duration;

use base64::Engine;
use bytes::Bytes;
use cmux_transport::PathId;
use cmux_wg::{
    DueProbes, InterfaceAddress, IpNetwork, Origin, Received, UltraChoice, Underlay, WgConfig, WgNet,
};
use tokio::io::ReadBuf;
use tokio::net::UdpSocket;
use tokio::sync::{mpsc, oneshot, watch};
use tokio::time::Instant;
use zeroize::Zeroizing;

use super::relay::{RELAY_PEER, RelayCarrier};
use super::turn::{Allocated, TurnCarrier, TurnTransport};
use super::{
    DialError, DialFuture, DialOptions, Dialed, Dialer, LinkPath, SessionEvents, TransportKind, UltraSetting,
};
use crate::api::stun_servers;
use crate::class_queue::{SendClass, send_class};
use crate::signaling::{
    RELAY_NOW, RELAY_READY, SessionEvent, SignalEnvelope, SignalPayload, SignalingClient, WG_VERSION,
};
use crate::timing::Timeline;

pub use super::turn::missing_turn;

#[path = "wireguard_roam.rs"]
mod roam;
use roam::{Control, Session};
#[path = "lane_wait.rs"]
mod lane_wait;
#[path = "wireguard_paths.rs"]
mod paths;
pub use roam::{network_changed, rehome, roam_timeline};
#[doc(hidden)]
pub use roam::{
    relay_held, roam_session, session_endpoints, simulate_network_loss, simulate_relay_loss,
    simulate_turn_loss,
};

/// The link's TCP port inside the tunnel (PROTOCOL.md).
pub const LINK_PORT: u16 = 7420;
/// Overlay TCP port of the open chat's stream (PROTOCOL.md "Lanes", `chat`).
pub const CHAT_PORT: u16 = 7430;
/// Overlay TCP port of the stream for large bodies (PROTOCOL.md "Lanes", `body`).
pub const BODY_PORT: u16 = 7431;
/// The overlay TCP port of the Workspaces list's stream (PROTOCOL.md "Lanes", `list`).
pub const LIST_PORT: u16 = 7432;

// Every stream of a link is a link connection to the tunnel: one that got the tunnel's
// 60 s timeout instead ended a minute into a phone's suspension and closed the whole link,
// though the main stream waits 10 minutes. A port added above goes here too.
const _: () = assert!(
    cmux_wg::is_link_port(LINK_PORT)
        && cmux_wg::is_link_port(CHAT_PORT)
        && cmux_wg::is_link_port(BODY_PORT)
        && cmux_wg::is_link_port(LIST_PORT),
    "a link stream's port is missing from cmux_wg::LINK_PORTS"
);

/// The tunnel's ranks between this link's TCP streams when more than one has a backlog
/// (`cmux_wg::WgNet::set_port_rank`; lower first): input ([`INPUT_RANK`]), the tab on screen
/// (the open chats' stream), the Workspaces list's pages (a full read of the list), the main
/// stream (everything else: the other chats, the list's deltas, [`cmux_wg::UNRANKED`]), then
/// large bodies. The first three are strict. With no tab on screen nothing but input is ahead
/// of the list; under a tab that keeps sending the list still gets
/// `cmux_wg::GUARD_SHARE_PERCENT` of the bytes, so it is slowed and never stopped. A stream
/// with a few packets queued is not held by any rank, so a key or a word never waits; a held
/// stream still sends one packet each 250 ms, so none is starved. Both ends set the same
/// ranks; each ranks what it sends.
pub const STREAM_RANKS: [(u16, u8); 3] = [(CHAT_PORT, 40), (LIST_PORT, 50), (BODY_PORT, 200)];
/// The input stream's rank. It shares [`LINK_PORT`] with the main stream, so each end ranks
/// it by the phone's port of that connection once it is open.
pub const INPUT_RANK: u8 = 25;

/// `CMUX_LINK_STREAM_RANKS=off` leaves the streams unranked (to compare), read once.
fn stream_ranks_on() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| {
        std::env::var("CMUX_LINK_STREAM_RANKS").map_or(true, |value| value != "off" && value != "0")
    })
}

/// The overlay TCP port of a lane that is told apart by its port.
fn side_port(lane: crate::link::Lane) -> Option<u16> {
    match lane {
        crate::link::Lane::Chat => Some(CHAT_PORT),
        crate::link::Lane::Body => Some(BODY_PORT),
        crate::link::Lane::List => Some(LIST_PORT),
        crate::link::Lane::Bulk | crate::link::Lane::Input => None,
    }
}
/// How long the input lane's second connection may take before input stays
/// on the main stream.
const LANE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);
/// Overlay addresses: each tunnel is its own userspace network, so fixed
/// addresses never collide across sessions.
const DIALER_OVERLAY: Ipv4Addr = Ipv4Addr::new(10, 77, 0, 2);
const ANSWER_OVERLAY: Ipv4Addr = Ipv4Addr::new(10, 77, 0, 1);
/// Room for TURN's ChannelData header and the paths' own headers.
const MTU: u16 = 1280;
pub(crate) const KEEPALIVE_SECONDS: u16 = 10;
/// A confirmed route silent this long is no longer trusted: every datagram
/// goes on every route again until the peer confirms one. Longer than the
/// WireGuard keepalive (10 s), shorter than the link keepalive timeout
/// (20 s), so a route that dies in both directions recovers on TURN before
/// the link gives up.
const DIRECT_STALE: Duration = Duration::from_secs(14);
const STUN_WAIT: Duration = Duration::from_millis(1500);
/// Once one STUN server answered, how much longer the others get. Cloudflare
/// lists STUN on 3478 and on 53, and cellular networks often take port 53 for
/// their own DNS or drop it: waiting out [`STUN_WAIT`] for that one held
/// every dial and roam on such a network 1.5 s (link-reliability-20261023.md).
/// A second answer only adds a reflexive address the first usually shares.
const STUN_GRACE: Duration = Duration::from_millis(150);
/// STUN asked and nothing answered in this long: UDP looks blocked, and a
/// TURN allocation running beside the wait starts its TCP or TLS attempt
/// now instead of after its stagger (RFC 8305's 250 ms). STUN to the
/// nearest server takes one round trip where UDP works.
pub(crate) const STUN_SILENT: Duration = Duration::from_millis(250);

/// The STUN wait's half of [`stun_turn_link`].
struct StunSide {
    /// True while STUN was asked and nothing answered in [`STUN_SILENT`].
    udp_silent: watch::Sender<bool>,
    /// True once the allocation beside the wait took a TCP or TLS carrier.
    stream_ready: watch::Receiver<bool>,
}

/// The TURN allocation's half of [`stun_turn_link`].
struct TurnSide {
    udp_silent: watch::Receiver<bool>,
    stream_ready: watch::Sender<bool>,
}

/// What a STUN wait and the TURN allocation beside it tell each other, so
/// that a network that drops UDP costs neither the STUN wait
/// ([`STUN_WAIT`]) nor the allocation's UDP wait: both used to run out
/// in full before TURN over TLS carried the dial.
fn stun_turn_link() -> (StunSide, TurnSide) {
    let (silent_tx, silent_rx) = watch::channel(false);
    let (ready_tx, ready_rx) = watch::channel(false);
    (
        StunSide { udp_silent: silent_tx, stream_ready: ready_rx },
        TurnSide { udp_silent: silent_rx, stream_ready: ready_tx },
    )
}

/// The clock of one STUN wait (a dial's gather or a roam's): [`STUN_WAIT`]
/// at most, [`STUN_GRACE`] after the first answer. Beside a TURN
/// allocation it raises `udp_silent` when nothing answered in
/// [`STUN_SILENT`], and ends the wait at once when, with nothing answered,
/// the allocation took a TCP or TLS carrier.
struct StunClock {
    deadline: Instant,
    silent_at: Option<Instant>,
    answered: bool,
    side: Option<StunSide>,
}

impl StunClock {
    /// `asked`: whether any STUN request went out (no request, no silence
    /// to read anything into).
    fn new(asked: bool, side: Option<StunSide>) -> Self {
        let now = Instant::now();
        let silent_at = (asked && side.is_some()).then(|| now + STUN_SILENT);
        Self { deadline: now + STUN_WAIT, silent_at, answered: false, side }
    }

    /// A STUN server answered: UDP works, and the others get the grace.
    fn answered(&mut self) {
        self.answered = true;
        self.silent_at = None;
        self.deadline = self.deadline.min(Instant::now() + STUN_GRACE);
        if let Some(side) = self.side.take() {
            let _ = side.udp_silent.send(false);
        }
    }

    /// The next item `recv` yields, or `None` once the wait is over.
    async fn next<T>(&mut self, recv: impl std::future::Future<Output = Option<T>>) -> Option<T> {
        tokio::pin!(recv);
        loop {
            let silent_at = self.silent_at;
            let answered = self.answered;
            let stream_ready = self.side.as_mut().map(|side| &mut side.stream_ready);
            let stream_taken = async {
                let ready = match stream_ready {
                    Some(ready) if !answered => ready.wait_for(|ready| *ready).await.map(|_| ()).is_ok(),
                    _ => false,
                };
                if !ready {
                    std::future::pending::<()>().await;
                }
            };
            let silence = async {
                match silent_at {
                    Some(at) => tokio::time::sleep_until(at).await,
                    None => std::future::pending().await,
                }
            };
            tokio::select! {
                item = &mut recv => return item,
                () = tokio::time::sleep_until(self.deadline) => return None,
                () = stream_taken => return None,
                () = silence => {
                    self.silent_at = None;
                    if let Some(side) = &self.side {
                        let _ = side.udp_silent.send(true);
                    }
                }
            }
        }
    }
}

/// The TURN allocation beside a [`StunClock`]: at once when `eager`, else
/// only once UDP looks blocked. It tells the clock when it took a TCP or
/// TLS carrier.
async fn turn_beside(options: &DialOptions, eager: bool, side: TurnSide) -> Allocated {
    let TurnSide { mut udp_silent, stream_ready } = side;
    if !eager && udp_silent.wait_for(|silent| *silent).await.map(|_| ()).is_err() {
        // The STUN wait ended without UDP looking blocked.
        return Allocated::default();
    }
    let turn = TurnCarrier::allocate_with(options, Some(udp_silent)).await;
    if turn.carrier.as_ref().is_some_and(|turn| turn.transport.is_stream()) {
        let _ = stream_ready.send(true);
    }
    turn
}

/// A dial with no TURN allocation and no plain UDP that can work (UDP off,
/// or STUN never answered) because a proxy refused TURN over TLS: the
/// proxy's reason, said now, instead of a timeout 25 s later.
fn refused_by_proxy(udp_useless: bool, allocated: &Allocated) -> Option<DialError> {
    if !udp_useless || allocated.carrier.is_some() {
        return None;
    }
    allocated.refusal.as_ref().map(|refusal| DialError::Transport(refusal.to_string()))
}

pub struct WireGuardDialer;

fn transport_error(error: impl std::fmt::Display) -> DialError {
    DialError::Transport(error.to_string())
}

fn keypair() -> (Zeroizing<[u8; 32]>, [u8; 32]) {
    let mut private = Zeroizing::new([0u8; 32]);
    getrandom::fill(&mut private[..]).expect("operating system randomness");
    let secret = x25519_dalek::StaticSecret::from(*private);
    let public = x25519_dalek::PublicKey::from(&secret);
    (Zeroizing::new(secret.to_bytes()), public.to_bytes())
}

fn b64(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

fn parse_key(text: &str) -> Result<[u8; 32], DialError> {
    base64::engine::general_purpose::STANDARD
        .decode(text)
        .ok()
        .and_then(|bytes| <[u8; 32]>::try_from(bytes).ok())
        .ok_or_else(|| DialError::Unexpected("bad WireGuard public key".into()))
}

/// Receive and send buffer of a tunnel's UDP socket. A roam resends up to
/// [`REPLAY_BYTES`] at once, several times (one per event of the roam), as
/// does the peer, on top of a stream at full rate: the OS default (about
/// 200 KB on Linux) drops part of such bursts, and TCP inside the tunnel then waits out its 1 s
/// retransmission timeout. The OS caps it (Linux `net.core.rmem_max`).
const UDP_BUFFER: usize = 2 * 1024 * 1024;

/// A UDP socket for the tunnel, on any port, with [`UDP_BUFFER`] buffers.
pub(super) fn bind_udp() -> io::Result<UdpSocket> {
    let socket =
        socket2::Socket::new(socket2::Domain::IPV4, socket2::Type::DGRAM, Some(socket2::Protocol::UDP))?;
    let _ = socket.set_recv_buffer_size(UDP_BUFFER);
    let _ = socket.set_send_buffer_size(UDP_BUFFER);
    socket.set_nonblocking(true)?;
    socket.bind(&SocketAddr::from((Ipv4Addr::UNSPECIFIED, 0)).into())?;
    UdpSocket::from_std(socket.into())
}

/// The machine's primary local address (no packet is sent).
pub fn primary_local_ip() -> Option<IpAddr> {
    let probe = std::net::UdpSocket::bind("0.0.0.0:0").ok()?;
    probe.connect("192.0.2.1:9").ok()?;
    probe.local_addr().ok().map(|addr| addr.ip()).filter(|ip| !ip.is_unspecified())
}

/// Whether this side uses no plain UDP at all (relay only, or UDP blocked).
fn no_plain_udp(options: &DialOptions) -> bool {
    options.relay_only || options.block_udp || options.force_relay
}

/// The options a dial or answer runs with: debug "relay via cmux only"
/// (`force_relay`) takes no TURN allocation either, so it lists no TURN
/// server.
fn effective_options(options: &DialOptions) -> std::borrow::Cow<'_, DialOptions> {
    if !options.force_relay {
        return std::borrow::Cow::Borrowed(options);
    }
    let mut forced = options.clone();
    for server in &mut forced.ice_servers {
        server.urls.retain(|url| !url.starts_with("turn:") && !url.starts_with("turns:"));
    }
    forced.ice_servers.retain(|server| !server.urls.is_empty());
    std::borrow::Cow::Owned(forced)
}

/// The host of the first TURN server `options` list (for the diagnosis).
fn turn_host(options: &DialOptions) -> Option<String> {
    let url = options
        .ice_servers
        .iter()
        .flat_map(|server| &server.urls)
        .find(|url| url.starts_with("turn:") || url.starts_with("turns:"))?;
    let rest = url.split_once(':')?.1;
    let rest = rest.split('?').next()?;
    let host = match rest.strip_prefix('[') {
        Some(v6) => v6.split(']').next()?,
        None => rest.split(':').next()?,
    };
    Some(host.to_owned())
}

/// Record what plain UDP and TURN did for a side that has no path yet.
fn diagnose_gather(options: &DialOptions, udp_blocked: bool, turn: Option<&TurnCarrier>, wanted_turn: bool) {
    let diagnosis = &options.diagnosis;
    if no_plain_udp(options) {
        diagnosis.udp("off");
    } else if udp_blocked {
        diagnosis.udp("blocked");
    }
    if options.force_relay {
        diagnosis.turn("off", None);
    } else if super::turn::turn_servers(&options.ice_servers) == (None, None) {
        diagnosis.turn("none_offered", None);
    } else if wanted_turn && turn.is_none() && !diagnosis.turn_refused() {
        diagnosis.turn("no_allocation", turn_host(options));
    }
}

/// This session's relay, when this side has one and the peer offered it
/// (`relay` in its `wg-init` / `wg-resp`); else the diagnosis says the peer
/// cannot relay.
fn relay_plan(
    options: &DialOptions,
    own_now: bool,
    peer: Option<&str>,
    ticket: Option<String>,
) -> Option<roam::RelayPlan> {
    let endpoint = options.relay.clone()?;
    let Some(peer) = peer else {
        options.diagnosis.relay("peer_cannot", Some(endpoint.host()));
        return None;
    };
    Some(roam::RelayPlan { endpoint, now: own_now || peer == RELAY_NOW, ticket })
}

/// Whether a side with this gather has no way to the peer but the relay:
/// no plain UDP (off, or no STUN answer) and no TURN allocation.
fn only_the_relay(options: &DialOptions, udp_blocked: bool, turn: Option<&TurnCarrier>) -> bool {
    options.relay.is_some() && turn.is_none() && (no_plain_udp(options) || udp_blocked)
}

/// Asked for a TURN allocation (`wanted`) and got none in time, though a TURN
/// server is configured: the session takes it once the server answers.
fn missed_turn(wanted: bool, turn: Option<&TurnCarrier>, options: &DialOptions) -> bool {
    wanted && turn.is_none() && super::turn::turn_servers(&options.ice_servers) != (None, None)
}

/// At most this many host addresses are offered (an announcement carries
/// at most 16 endpoints, with the reflexive and relayed ones).
const MAX_HOST_IPS: usize = 8;

/// The IPv4 addresses of this machine's interfaces (the tunnel's socket is
/// IPv4), as WebRTC gathers its host candidates.
fn interface_ips() -> Vec<IpAddr> {
    webrtc::util::ifaces::ifaces()
        .unwrap_or_default()
        .into_iter()
        .filter_map(|interface| interface.addr.map(|addr| addr.ip()))
        .collect()
}

/// The host addresses offered as endpoints: the primary one (the default
/// route's) first, then every other usable IPv4 interface address. A Mac on
/// Ethernet and Wi-Fi is reachable from a phone on the Wi-Fi only at its
/// Wi-Fi address, and a peer on Tailscale only at its Tailscale one; WebRTC
/// offers them all as host candidates, and so does this. Loopback (added on
/// its own in tests), link-local and IPv6 addresses are left out, and CGNAT
/// (Tailscale) ones when the options exclude them.
fn host_ips(primary: Option<IpAddr>, interfaces: &[IpAddr], options: &DialOptions) -> Vec<IpAddr> {
    let usable = |ip: &IpAddr| match ip {
        IpAddr::V4(v4) => {
            !(v4.is_loopback()
                || v4.is_link_local()
                || v4.is_unspecified()
                || v4.is_multicast()
                || v4.is_broadcast()
                || (options.exclude_cgnat && super::is_cgnat(*ip)))
        }
        IpAddr::V6(_) => false,
    };
    let mut ips: Vec<IpAddr> = Vec::new();
    for ip in primary.into_iter().chain(interfaces.iter().copied()) {
        if usable(&ip) && !ips.contains(&ip) && ips.len() < MAX_HOST_IPS {
            ips.push(ip);
        }
    }
    ips
}

/// Host endpoints of a socket on `port` (no STUN).
fn host_endpoints(port: u16, options: &DialOptions) -> Vec<SocketAddr> {
    if no_plain_udp(options) {
        return Vec::new();
    }
    let mut endpoints = Vec::new();
    if options.include_loopback {
        endpoints.push(SocketAddr::new(Ipv4Addr::LOCALHOST.into(), port));
    }
    let ips = host_ips(primary_local_ip(), &interface_ips(), options);
    let networks = cmux_transport::local_networks();
    let prefix_of =
        |ip: IpAddr| networks.iter().find(|network| network.address == ip).map(|network| network.prefix);
    for ip in one_per_subnet(ips, prefix_of, kernel_source_toward) {
        endpoints.push(SocketAddr::new(ip, port));
    }
    endpoints
}

/// The address this machine's kernel sends from toward `target` (a route lookup:
/// a connected UDP socket sends nothing).
fn kernel_source_toward(target: IpAddr) -> Option<IpAddr> {
    let probe = std::net::UdpSocket::bind("0.0.0.0:0").ok()?;
    probe.connect(SocketAddr::new(target, 9)).ok()?;
    probe.local_addr().ok().map(|addr| addr.ip()).filter(|ip| !ip.is_unspecified())
}

/// One host address per subnet. The tunnel's one wildcard socket answers from
/// the address the kernel routes a subnet through, whichever of this machine's
/// addresses the peer sent to: a Mac on its office Wi-Fi and wired into the same
/// /22 (I29: .225 on Wi-Fi, .222 wired) offered both, and a phone that probed the
/// Wi-Fi address got its answers from the wired one, a reply from an address it
/// never sent to (asymmetric, which some access points drop). Of the addresses
/// on one subnet only the one the kernel sends from toward that subnet
/// (`source_toward`, asked for another address in it) is kept, so the phone sends
/// to the address the answers come from; the order is kept. `prefix_of` gives an
/// address's prefix length on its interface. An address with no known subnet, or
/// a subnet whose source the kernel will not say, keeps all.
fn one_per_subnet(
    ips: Vec<IpAddr>,
    prefix_of: impl Fn(IpAddr) -> Option<u8>,
    source_toward: impl Fn(IpAddr) -> Option<IpAddr>,
) -> Vec<IpAddr> {
    let subnet = |ip: &IpAddr| -> Option<(u32, u8)> {
        let IpAddr::V4(v4) = ip else { return None };
        let prefix = prefix_of(*ip)?.min(32);
        if prefix >= 31 {
            return None;
        }
        let mask = u32::MAX.checked_shl(u32::from(32 - prefix)).unwrap_or(0);
        Some((u32::from(*v4) & mask, prefix))
    };
    let mut keep = vec![true; ips.len()];
    for (index, ip) in ips.iter().enumerate() {
        let Some(own) = subnet(ip) else { continue };
        let siblings: Vec<usize> = (0..ips.len()).filter(|other| subnet(&ips[*other]) == Some(own)).collect();
        if siblings.len() < 2 || siblings[0] != index {
            continue;
        }
        // Another address in the subnet, none of ours: the route lookup's target.
        let (base, prefix) = own;
        let size = 1u32.checked_shl(u32::from(32 - prefix)).unwrap_or(0);
        let target = (1..size.saturating_sub(1))
            .map(|offset| IpAddr::V4(Ipv4Addr::from(base.wrapping_add(offset))))
            .find(|candidate| !ips.contains(candidate));
        let Some(source) = target.and_then(&source_toward) else { continue };
        if !siblings.iter().any(|sibling| ips[*sibling] == source) {
            continue;
        }
        for sibling in siblings {
            keep[sibling] = ips[sibling] == source;
        }
    }
    ips.into_iter().zip(keep).filter_map(|(ip, keep)| keep.then_some(ip)).collect()
}

/// The IPv4 addresses of the STUN servers in `options`.
async fn resolve_stun(options: &DialOptions) -> Vec<SocketAddr> {
    let mut addresses = Vec::new();
    for server in stun_servers(&options.ice_servers) {
        let Ok(mut found) = tokio::net::lookup_host(server.as_str()).await else { continue };
        if let Some(address) = found.find(SocketAddr::is_ipv4) {
            addresses.push(address);
        }
    }
    addresses
}

/// The endpoints offered to the peer: `endpoints` as text, without CGNAT
/// addresses when the options exclude them.
fn offered(endpoints: impl IntoIterator<Item = SocketAddr>, options: &DialOptions) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for endpoint in endpoints {
        if options.exclude_cgnat && super::is_cgnat(endpoint.ip()) {
            continue;
        }
        let text = endpoint.to_string();
        if !out.contains(&text) {
            out.push(text);
        }
    }
    out
}

/// What [`gather_endpoints`] found.
#[derive(Debug)]
struct Gathered {
    /// Host and server-reflexive endpoints, as offered to the peer.
    endpoints: Vec<String>,
    /// The STUN servers asked (kept for roaming).
    stun: Vec<SocketAddr>,
    /// How many STUN servers answered.
    answered: usize,
}

impl Gathered {
    /// STUN servers were asked and none answered: this network most likely
    /// drops UDP, so this side needs its own TURN allocation.
    fn udp_looks_blocked(&self) -> bool {
        !self.stun.is_empty() && self.answered == 0
    }
}

/// Host and server-reflexive endpoints of `socket`, and the STUN servers
/// used. `side`: the link to a TURN allocation running beside this.
async fn gather_endpoints(socket: &UdpSocket, options: &DialOptions, side: Option<StunSide>) -> Gathered {
    let none = Gathered { endpoints: Vec::new(), stun: Vec::new(), answered: 0 };
    if no_plain_udp(options) {
        return none;
    }
    let port = match socket.local_addr() {
        Ok(addr) => addr.port(),
        Err(_) => return none,
    };
    let mut endpoints = host_endpoints(port, options);
    let servers = resolve_stun(options).await;
    let mut transactions = Vec::new();
    for address in &servers {
        let mut transaction = [0u8; 12];
        getrandom::fill(&mut transaction).expect("operating system randomness");
        if socket.send_to(&cmux_transport::stun::binding_request(transaction), address).await.is_ok() {
            transactions.push(transaction);
        }
    }
    let mut clock = StunClock::new(!transactions.is_empty(), side);
    let mut buffer = [0u8; 1500];
    let mut answered = 0;
    while !transactions.is_empty() {
        let Some((len, _)) = clock.next(async { socket.recv_from(&mut buffer).await.ok() }).await else {
            break;
        };
        let found = transactions.iter().position(|transaction| {
            cmux_transport::stun::parse_binding_success(&buffer[..len], transaction).is_ok_and(|reflexive| {
                if !endpoints.contains(&reflexive) {
                    endpoints.push(reflexive);
                }
                true
            })
        });
        if let Some(index) = found {
            transactions.swap_remove(index);
            answered += 1;
            clock.answered();
        }
    }
    Gathered { endpoints: offered(endpoints, options), stun: servers, answered }
}

/// This side's TURN relayed addresses as offered to the peer: all of them,
/// and those whose allocation rides TCP or TLS.
fn relayed_of(turn: Option<&TurnCarrier>) -> (Vec<String>, Vec<String>) {
    let all: Vec<String> = turn.iter().map(|turn| turn.relayed.to_string()).collect();
    let stream =
        turn.iter().filter(|turn| turn.transport.is_stream()).map(|turn| turn.relayed.to_string()).collect();
    (all, stream)
}

/// Whether a TURN server may relay to `addr`: public unicast only (TURN
/// servers refuse private and loopback peers), except loopback in tests.
fn turn_reachable(addr: &SocketAddr, options: &DialOptions) -> bool {
    match addr.ip() {
        IpAddr::V4(ip) => {
            (options.include_loopback && ip.is_loopback())
                || !(ip.is_private()
                    || ip.is_loopback()
                    || ip.is_link_local()
                    || ip.is_unspecified()
                    || super::is_cgnat(IpAddr::V4(ip)))
        }
        IpAddr::V6(ip) => {
            (options.include_loopback && ip.is_loopback())
                || !(ip.is_loopback() || ip.is_unspecified() || (ip.segments()[0] & 0xfe00) == 0xfc00)
        }
    }
}

/// How many Macs' last answers [`PEER_HINTS`] keeps.
const PEER_HINT_MACS: usize = 16;

/// The TURN targets of each Mac's last answer in this process, newest last.
static PEER_HINTS: Mutex<Vec<(String, Vec<SocketAddr>)>> = Mutex::new(Vec::new());

/// Keep `mac`'s answered TURN targets for its next dial.
fn remember_peer_hints(mac: &str, targets: Vec<SocketAddr>) {
    if targets.is_empty() {
        return;
    }
    let mut hints = PEER_HINTS.lock().unwrap_or_else(PoisonError::into_inner);
    hints.retain(|(known, _)| known != mac);
    if hints.len() >= PEER_HINT_MACS {
        hints.remove(0);
    }
    hints.push((mac.to_owned(), targets));
}

/// What the allocation permits before `mac` answers: the caller's hints,
/// then `mac`'s last answer here, one address per IP (a TURN permission
/// covers an IP, every port).
fn peer_hints(mac: &str, options: &DialOptions) -> Vec<SocketAddr> {
    let remembered = PEER_HINTS
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .iter()
        .find(|(known, _)| known == mac)
        .map(|(_, targets)| targets.clone())
        .unwrap_or_default();
    let mut ips = HashSet::new();
    options
        .peer_addr_hints
        .iter()
        .copied()
        .chain(remembered)
        .filter(|addr| {
            !(options.exclude_cgnat && super::is_cgnat(addr.ip())) && turn_reachable(addr, options)
        })
        .filter(|addr| ips.insert(addr.ip()))
        .collect()
}

/// The peer endpoints this side sends to through its TURN allocation. Relay
/// only keeps these: like WebRTC's `relay` policy, only this side's
/// candidates are restricted to relayed ones.
fn turn_targets(endpoints: &[String], options: &DialOptions) -> Vec<SocketAddr> {
    endpoints
        .iter()
        .filter_map(|text| text.parse::<SocketAddr>().ok())
        .filter(|addr| !(options.exclude_cgnat && super::is_cgnat(addr.ip())))
        .filter(|addr| turn_reachable(addr, options))
        .collect()
}

/// The class of a datagram the tunnel's pacer sent in `priority`.
/// Handshake messages, keepalives and anything not WireGuard data keep the
/// class their shape gives (control). Ultra-mode parity repairs the data it
/// follows, so it takes that data's class.
fn send_class_of(datagram: &[u8], priority: cmux_wg::Priority) -> SendClass {
    match send_class(datagram) {
        SendClass::Control if !cmux_wg::is_ultra_parity(datagram) => SendClass::Control,
        _ => match priority {
            // Screen is a cmux-wg class added after this link (11-22); the link never
            // sends one, and it counts as input like the tip's link counts it.
            cmux_wg::Priority::Interactive | cmux_wg::Priority::Screen => SendClass::Input,
            cmux_wg::Priority::Bulk => SendClass::Bulk,
            cmux_wg::Priority::Media => SendClass::Media,
        },
    }
}

/// The peer's endpoints this side may use for plain UDP.
fn usable_endpoints(endpoints: &[String], options: &DialOptions) -> Vec<String> {
    if no_plain_udp(options) {
        return Vec::new();
    }
    endpoints
        .iter()
        .filter(|text| {
            text.parse::<SocketAddr>()
                .is_ok_and(|addr| !(options.exclude_cgnat && super::is_cgnat(addr.ip())))
        })
        .cloned()
        .collect()
}

/// Time between "your datagrams reach me" messages while they keep arriving.
pub(crate) const MARKER_INTERVAL: Duration = Duration::from_secs(3);
/// After a route change the `reach` message is repeated this much later
/// (each wait after the previous one) while the peer's datagrams keep
/// arriving: it is one UDP datagram in the tunnel, and the peer sends on
/// every route until one arrives.
const REACH_REPEATS: [Duration; 3] =
    [Duration::from_millis(100), Duration::from_millis(300), Duration::from_millis(1000)];
/// A route the peer's `reach` chose over the one its datagrams arrive on
/// (reachability is one-way) is kept this long past each such `reach`.
/// An idle link sends only WireGuard keepalives (every 10 s), each answered
/// by one `reach`, so this outlives two of them.
const REACH_PIN: Duration = Duration::from_secs(25);
/// A confirmed route that no `reach` confirmed for this long (2.5 keepalive
/// intervals, so an idle link keeps it) is no longer trusted: our sending
/// on it may have broken while the peer's datagrams still arrive.
const REACH_STALE: Duration = Duration::from_secs(25);
/// A `reach` naming another route than the current one moves the route
/// there only if no `reach` confirmed the current route for this long (one
/// arrives at least every [`MARKER_INTERVAL`] while it works), or if it
/// names a direct route and the current one is relayed (an upgrade).
const REACH_SWITCH_AFTER: Duration = Duration::from_secs(4);
/// How recent an arrival counts as "still arriving" for the route rules.
const RELAYED_RECENT: Duration = Duration::from_secs(1);

/// How a route reaches the peer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Carrier {
    /// Plain UDP from the tunnel's socket.
    Udp,
    /// Through this side's TURN allocation.
    Turn,
    /// Through cmux's WebSocket relay (`relay.rs`); its route's address is
    /// always [`RELAY_PEER`].
    Relay,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Route {
    carrier: Carrier,
    addr: SocketAddr,
}

/// What a path label needs to know besides the route.
#[derive(Debug, Default)]
struct Labels {
    /// The peer's TURN relayed addresses: plain UDP to one rides the peer's
    /// TURN server.
    peer_relayed: HashSet<SocketAddr>,
    /// Those of them whose allocation rides TCP or TLS.
    peer_relayed_tls: HashSet<SocketAddr>,
}

/// The path label of a route. Plain UDP to one of the peer's TURN relayed
/// addresses rides the peer's TURN server: the answering Mac reaches a
/// relay-only phone that way, so it is [`LinkPath::Turn`] (or
/// [`LinkPath::TurnTls`]) even though this side sends plain UDP.
fn path_of(route: Option<Route>, labels: &Labels, own: Option<TurnTransport>) -> LinkPath {
    match route {
        Some(Route { carrier: Carrier::Udp, addr }) if labels.peer_relayed_tls.contains(&addr) => {
            LinkPath::TurnTls
        }
        Some(Route { carrier: Carrier::Udp, addr }) if labels.peer_relayed.contains(&addr) => LinkPath::Turn,
        Some(Route { carrier: Carrier::Udp, .. }) => LinkPath::Direct,
        Some(Route { carrier: Carrier::Turn, .. }) if own.is_some_and(TurnTransport::is_stream) => {
            LinkPath::TurnTls
        }
        Some(Route { carrier: Carrier::Turn, .. }) => LinkPath::Turn,
        Some(Route { carrier: Carrier::Relay, .. }) => LinkPath::HttpsRelay,
        None => LinkPath::NoPath,
    }
}

/// The candidate types of a route, as the person's link report names them: this side's TURN
/// allocation is a local relay candidate, a peer's relayed address a remote one, and a plain UDP
/// peer address is its host, tailnet or reflexive address by where it is. This side's own end of
/// plain UDP is its host address on a LAN or a tailnet and its NAT mapping across the internet.
/// cmux's HTTPS relay is no ICE candidate: both ends unnamed.
fn candidates_of(route: Option<Route>, labels: &Labels) -> crate::link_report::CandidatePair {
    use crate::link_report::{CandidateKind, CandidatePair, kind_of_peer_addr};
    match route {
        Some(Route { carrier: Carrier::Udp, addr }) if labels.peer_relayed.contains(&addr) => {
            CandidatePair { local: Some(kind_of_peer_addr_local(addr)), remote: Some(CandidateKind::Relay) }
        }
        Some(Route { carrier: Carrier::Udp, addr }) => {
            let remote = kind_of_peer_addr(addr.ip());
            CandidatePair { local: Some(remote), remote: Some(remote) }
        }
        Some(Route { carrier: Carrier::Turn, addr }) => CandidatePair {
            local: Some(CandidateKind::Relay),
            remote: Some(if labels.peer_relayed.contains(&addr) {
                CandidateKind::Relay
            } else {
                kind_of_peer_addr(addr.ip())
            }),
        },
        Some(Route { carrier: Carrier::Relay, .. }) | None => CandidatePair::default(),
    }
}

/// This side's end of plain UDP to a peer's relayed address: its NAT mapping (the TURN server is
/// on the internet), or its host address when the TURN server is on this network.
fn kind_of_peer_addr_local(relayed: SocketAddr) -> crate::link_report::CandidateKind {
    match crate::link_report::kind_of_peer_addr(relayed.ip()) {
        crate::link_report::CandidateKind::Host => crate::link_report::CandidateKind::Host,
        _ => crate::link_report::CandidateKind::ServerReflexive,
    }
}

/// How long after a roam (this side's or the peer's) every datagram also
/// goes to the peer's plain UDP candidates, so a new NAT mapping opens on
/// both sides while the route settles.
const ROAM_SPRAY: Duration = Duration::from_secs(3);
/// Spacing of those extra datagrams inside the window.
const ROAM_SPRAY_GAP: Duration = Duration::from_millis(100);
/// Data messages sent in this long before a roam, a route change or a new
/// TURN allocation are sent again on the new route (the newest that fit
/// [`REPLAY_BYTES`]): those that went into
/// the dead route would otherwise cost TCP inside the tunnel its 1 s
/// minimum retransmission timeout, or after a long outage (airplane mode)
/// its backed-off one. WireGuard's replay window drops the copies that did
/// arrive. As long as the link's own keepalive timeout.
const REPLAY_AGE: Duration = Duration::from_secs(20);
/// At most this many datagrams are kept for that (about 100 ms of a
/// 15 Mbit/s stream; a whole outage of retransmissions and keepalives).
const REPLAY_MAX: usize = 128;
/// A replay sends only the newest of those that fit this many bytes: a
/// burst past what a buffer on the path holds drops part of it (a TURN
/// server's relay socket, which this side does not size, drops what
/// arrives last; the TURN carrier's input class holds as much). About
/// 50 full-size datagrams, half a second of a busy terminal.
const REPLAY_BYTES: usize = 64 * 1024;
const _: () = assert!(REPLAY_BYTES <= crate::class_queue::INPUT_BYTES);
/// A route that flips between two addresses of the same peer (a LAN and a
/// hairpinned public address while candidates are sprayed) replays at most
/// this often; a roam of this side always replays.
const REPLAY_GAP: Duration = Duration::from_secs(1);
/// While the confirmed route is TURN, plain UDP candidates are tried this
/// often, so the session goes back to a direct path once one works again.
const UPGRADE_SPRAY_GAP: Duration = Duration::from_secs(5);
/// A side on another confirmed route that heard nothing through cmux's
/// relay this long leaves it (so does a side whose peer never joined): both
/// directions travel elsewhere, and a relay socket that carries nothing is
/// only one more connection to keep. A side that needs it again rejoins.
const RELAY_LEAVE_AFTER: Duration = Duration::from_secs(60);
/// A handshake initiation of ours that nothing from the peer has answered
/// yet is sent again after each of these waits (3.75 s in all), on the TURN
/// routes only (through our allocation, and to the peer's relayed
/// addresses): those are what the race below loses, and a copy on every
/// route would count against the peer's handshake rate limit (10 a second
/// per peer, cookie replies past it). The first one can be lost on a route that
/// starts working a moment later: the answering Mac's first initiation
/// reaches the phone's TURN server before the phone has a permission for
/// the Mac, and behind a NAT whose mapping depends on the destination the
/// phone's own initiation (sent to the Mac's announced reflexive address,
/// mapped toward the STUN server) never arrives either. boringtun itself
/// retries only after its REKEY_TIMEOUT (5 s). A duplicate the peer already
/// answered is dropped there (its timestamp is not newer).
const HANDSHAKE_REPEATS: [Duration; 4] = [
    Duration::from_millis(250),
    Duration::from_millis(500),
    Duration::from_millis(1000),
    Duration::from_millis(2000),
];

/// Our latest handshake initiation, until the peer answers ([`HANDSHAKE_REPEATS`]).
struct HandshakeRepeat {
    datagram: Bytes,
    class: SendClass,
    /// Repeats already sent.
    sent: usize,
    timer: std::pin::Pin<Box<tokio::time::Sleep>>,
}

/// The carriers: one UDP socket for direct paths and an optional TURN
/// allocation (over UDP, or over TLS where UDP is blocked).
///
/// Reachability can be one-way (one side's OS or firewall drops its
/// outbound UDP), so receiving the peer's datagrams proves only the
/// peer→us direction. Until the peer confirms it receives what we send,
/// every datagram goes on the route its datagrams arrive on and through
/// TURN as well. The confirmation is an in-tunnel `reach` message
/// (PROTOCOL.md), sent by a side whenever an authenticated UDP or TURN
/// datagram from its peer arrives (at most every 3 s, and at once when the
/// route changed). An older peer (protocol version 0) never sends it: its
/// datagrams count as the confirmation, as before the marker existed.
///
/// An address the OS refuses to send to (macOS Local Network privacy
/// returns `EHOSTUNREACH` for LAN peers) is never chosen as the route again,
/// so a peer reachable on the LAN one way and through TURN the other way
/// settles on TURN instead of flapping. A roam forgets those refusals: the
/// new network may route them.
///
/// The roaming side of the tunnel (`roam.rs`) changes the carriers through
/// [`Control`] messages, which the underlay applies before its next send or
/// receive.
struct HybridUnderlay {
    socket: UdpSocket,
    options: DialOptions,
    /// The peer's endpoints as it last announced them.
    peer_endpoints: Vec<String>,
    /// Peer endpoints for plain UDP.
    candidates: Vec<SocketAddr>,
    turn: Option<TurnCarrier>,
    /// Peer endpoints this side reaches through its TURN allocation.
    turn_targets: Vec<SocketAddr>,
    /// cmux's WebSocket relay, once this side joined it (`relay.rs`).
    relay: Option<RelayCarrier>,
    /// Since when another route than the relay has been the confirmed one
    /// while the relay is held ([`RELAY_LEAVE_AFTER`]).
    relay_elsewhere_since: Option<Instant>,
    /// What the session's relay watch reads (whether a relay socket is
    /// held, when the peer was last heard) and sets.
    relay_shared: Arc<roam::RelayShared>,
    /// Something authenticated: the dial's diagnosis was told once.
    reached: bool,
    labels: Labels,
    /// The peer speaks protocol version 2: it sends `reach` messages.
    peer_reaches: bool,
    /// The route of the latest authenticated peer datagram (peer→us works).
    direct: Option<Route>,
    last_direct: Option<Instant>,
    /// When plain UDP from the peer last authenticated.
    last_udp: Option<Instant>,
    /// Addresses the OS refused plain UDP to.
    refused: HashSet<SocketAddr>,
    /// The peer said it receives what we send (us→peer works).
    confirmed: bool,
    last_marker: Option<Instant>,
    /// Repeats of `reach` still due after a route change ([`REACH_REPEATS`]).
    reach_repeats: usize,
    /// Asks the session's control task to send the peer a `reach` message
    /// naming the address and carrier its datagram came in on.
    reach_out: mpsc::UnboundedSender<(SocketAddr, Carrier)>,
    /// Where plain UDP from the peer last came from (not its relayed address).
    last_udp_from: Option<SocketAddr>,
    /// The route was chosen by the peer's `reach`, not by where its datagrams
    /// arrive, until then ([`REACH_PIN`]).
    pinned_until: Option<Instant>,
    /// This side's earlier TURN relayed addresses: a `reach` naming one is
    /// stale (it was in flight across a new allocation).
    retired_relayed: Vec<SocketAddr>,
    /// When a `reach` last confirmed the current route.
    last_fit: Option<Instant>,
    /// When a `reach` last told the peer its direct UDP arrives while most
    /// of its datagrams come relayed.
    last_upgrade_reach: Option<Instant>,
    /// When the route last changed.
    route_since: Instant,
    /// When a datagram last arrived on the route.
    last_on_route: Option<Instant>,
    /// When a datagram last arrived relayed (through a TURN server).
    last_relayed_arrival: Option<Instant>,
    path: watch::Sender<LinkPath>,
    /// The direct path's peer address, beside `path` ([`super::peer_scope`]).
    peer: watch::Sender<Option<IpAddr>>,
    /// The route's candidate types, beside `path` ([`crate::link_report`]).
    route_kinds: watch::Sender<crate::link_report::CandidatePair>,
    control: mpsc::UnboundedReceiver<Control>,
    /// STUN transactions of the current socket still unanswered, and where
    /// the reflexive addresses go.
    stun: Vec<([u8; 12], SocketAddr)>,
    reflexive: Option<mpsc::UnboundedSender<SocketAddr>>,
    /// Until when candidates are sprayed after a roam, and when next.
    spray_until: Option<Instant>,
    next_spray: Option<Instant>,
    /// The current roam's marks, until the new route is confirmed.
    roam: Option<Timeline>,
    /// The socket's network is gone (debug and tests): nothing it sends
    /// leaves and nothing arrives.
    blackhole: bool,
    /// Test support: addresses plain UDP was sent to; with
    /// `DialOptions::restrict_inbound_udp`, UDP from anywhere else is dropped.
    sent_to: HashSet<SocketAddr>,
    /// What was sent lately, for the replay after a route change.
    recent: std::collections::VecDeque<(Instant, Bytes, SendClass)>,
    /// When a route change last replayed.
    last_replay: Option<Instant>,
    /// A replay is due as soon as a route is known: there was none to send
    /// it on (right after a roam). Sending it to every candidate instead
    /// overflowed the peer's socket buffer and lost the very datagrams the
    /// replay is for.
    replay_pending: bool,
    /// The tunnel's receive task, woken when a control message applied on
    /// the send side brings a new socket or TURN allocation: nothing would
    /// otherwise poll it until a timer fires (the old socket's readiness is
    /// what the task waits on).
    recv_waker: Option<std::task::Waker>,
    /// Our handshake initiation still waiting for an answer.
    handshake_repeat: Option<HandshakeRepeat>,
    /// Every route as a path of the shared selector, probed in the tunnel
    /// (`wireguard_paths.rs`): once one answers, the selector picks the
    /// route and sprays around a quiet one; until then the rules above do.
    paths: paths::Paths,
    /// The selector held a route at the last send: when it lets go (every
    /// path died), the route it chose is no longer trusted.
    selector_held: bool,
    /// Where the latest plain UDP and TURN datagrams came from: a probe's
    /// answer goes back the way the probe came.
    last_udp_source: Option<SocketAddr>,
    last_turn_source: Option<SocketAddr>,
    /// Peer addresses its authenticated datagrams came from that no
    /// announcement named (a peer-reflexive NAT mapping), newest last: paths
    /// too, so a direct route found that way can still win.
    learned: Vec<SocketAddr>,
    /// The selector's quiet route was replayed through the relays.
    suspect_replayed: bool,
    /// The tunnel was told that the suspect route is silent
    /// ([`Self::note_suspect_silence`]): it is then told when that ends too.
    suspect_told: bool,
    /// The route moved, fell silent (nothing arrives on it, and datagrams
    /// now go on every route) or was lost since the tunnel last asked ([`Underlay::take_path_change`]): its
    /// TCP then resends what was in flight at once instead of waiting out a
    /// retransmit timer that backed off while the old route lost it. Without
    /// it, typing stalled about five seconds after Wi-Fi dropped mid-stream
    /// although the relayed route carried datagrams within milliseconds.
    path_changed: bool,
    /// The change owed to the tunnel put datagrams on another route (the
    /// route went silent and they go on every route, the route moved, a
    /// network changed), and `told_moved`: so did the one it was last told.
    /// A silence that ended on the same route and a relay that joined are
    /// changes too (the tunnel resends), but the route is the one its TCP
    /// already knows ([`Underlay::moved_to_new_route`]).
    route_moved: bool,
    told_moved: bool,
    /// Test support (`DialOptions::impair_inbound`): received datagrams
    /// held until their delivery time, and the timer for the first.
    delayed: std::collections::VecDeque<(Instant, Vec<u8>, Origin)>,
    delay_timer: Option<std::pin::Pin<Box<tokio::time::Sleep>>>,
}

/// Peer-reflexive addresses kept as paths at once (newest win).
const MAX_LEARNED: usize = 4;
const UDP_PATH: PathId = PathId(0);
const TURN_PATH: PathId = PathId(2);
/// Datagrams that came through cmux's relay.
const RELAY_PATH: PathId = PathId(3);

/// What a side's underlay starts with.
struct UnderlaySpec<'a> {
    socket: UdpSocket,
    peer_endpoints: &'a [String],
    peer_relayed: &'a [String],
    peer_relayed_tls: &'a [String],
    peer_version: u32,
    turn: Option<TurnCarrier>,
    reach_out: mpsc::UnboundedSender<(SocketAddr, Carrier)>,
    path: watch::Sender<LinkPath>,
    control: mpsc::UnboundedReceiver<Control>,
    relay_shared: Arc<roam::RelayShared>,
}

fn addresses(texts: &[String]) -> HashSet<SocketAddr> {
    texts.iter().filter_map(|text| text.parse().ok()).collect()
}

impl HybridUnderlay {
    fn new(spec: UnderlaySpec<'_>, options: &DialOptions) -> Self {
        let mut underlay = Self {
            socket: spec.socket,
            options: options.clone(),
            peer_endpoints: Vec::new(),
            candidates: Vec::new(),
            turn: spec.turn,
            turn_targets: Vec::new(),
            relay: None,
            relay_elsewhere_since: None,
            relay_shared: spec.relay_shared,
            reached: false,
            labels: Labels {
                peer_relayed: addresses(spec.peer_relayed),
                peer_relayed_tls: addresses(spec.peer_relayed_tls),
            },
            peer_reaches: spec.peer_version >= WG_VERSION,
            direct: None,
            last_direct: None,
            last_udp: None,
            refused: HashSet::new(),
            confirmed: false,
            last_marker: None,
            reach_repeats: 0,
            reach_out: spec.reach_out,
            last_udp_from: None,
            pinned_until: None,
            retired_relayed: Vec::new(),
            last_fit: None,
            last_upgrade_reach: None,
            route_since: Instant::now(),
            last_on_route: None,
            last_relayed_arrival: None,
            path: spec.path,
            peer: watch::channel(None).0,
            route_kinds: watch::channel(crate::link_report::CandidatePair::default()).0,
            control: spec.control,
            stun: Vec::new(),
            reflexive: None,
            spray_until: None,
            next_spray: None,
            roam: None,
            blackhole: false,
            sent_to: HashSet::new(),
            recent: std::collections::VecDeque::new(),
            last_replay: None,
            replay_pending: false,
            recv_waker: None,
            handshake_repeat: None,
            paths: paths::Paths::new(),
            selector_held: false,
            last_udp_source: None,
            last_turn_source: None,
            learned: Vec::new(),
            suspect_replayed: false,
            suspect_told: false,
            path_changed: false,
            route_moved: false,
            told_moved: false,
            delayed: std::collections::VecDeque::new(),
            delay_timer: None,
        };
        underlay.set_peer_endpoints(spec.peer_endpoints.to_vec());
        underlay.sync_paths();
        underlay
    }

    fn set_peer_endpoints(&mut self, endpoints: Vec<String>) {
        self.candidates =
            usable_endpoints(&endpoints, &self.options).iter().filter_map(|text| text.parse().ok()).collect();
        self.peer_endpoints = endpoints;
        self.retarget_turn();
    }

    fn retarget_turn(&mut self) {
        self.turn_targets =
            if self.turn.is_some() { turn_targets(&self.peer_endpoints, &self.options) } else { Vec::new() };
    }

    /// Apply the roaming side's changes, then bring the selector's paths in
    /// line with the routes they leave.
    fn apply(&mut self, control: Control) {
        match &control {
            Control::Rebind { .. } => {
                // New mappings: what the old socket learned is stale.
                self.learned.clear();
                self.paths.forget_carrier(Carrier::Turn);
                self.paths.on_network_change();
            }
            Control::Turn(_) | Control::Blackhole => self.paths.forget_carrier(Carrier::Turn),
            Control::Relay(_) => self.paths.forget_carrier(Carrier::Relay),
            _ => {}
        }
        self.apply_one(control);
        self.sync_paths();
    }

    /// The routes this side can send on, as the selector's paths: plain UDP
    /// to each usable peer endpoint and to its relayed addresses, and our
    /// TURN allocation to each endpoint it reaches (with its permission).
    fn sync_paths(&mut self) {
        let mut wanted = Vec::new();
        if !no_plain_udp(&self.options) {
            let mut relayed: Vec<SocketAddr> = self.labels.peer_relayed.iter().copied().collect();
            relayed.sort();
            for addr in self.candidates.iter().copied().chain(self.learned.iter().copied()).chain(relayed) {
                let route = Route { carrier: Carrier::Udp, addr };
                if !self.refused.contains(&addr)
                    && !wanted.iter().any(|want: &paths::Wanted| want.route == route)
                {
                    wanted.push(paths::Wanted { route, relayed: self.labels.peer_relayed.contains(&addr) });
                }
            }
        }
        if self.turn.as_ref().is_some_and(|turn| !turn.is_dead()) {
            for addr in self.turn_targets.iter().copied() {
                wanted.push(paths::Wanted { route: Route { carrier: Carrier::Turn, addr }, relayed: true });
            }
        }
        if self.relay_alive() {
            wanted.push(paths::Wanted {
                route: Route { carrier: Carrier::Relay, addr: RELAY_PEER },
                relayed: true,
            });
        }
        self.paths.sync(&wanted);
    }

    /// An authenticated datagram came on plain UDP from a direct address
    /// no announcement named: make it a path, probed like the others.
    fn learn(&mut self, route: Route) {
        let addr = route.addr;
        if route.carrier != Carrier::Udp
            || no_plain_udp(&self.options)
            || self.labels.peer_relayed.contains(&addr)
            || self.refused.contains(&addr)
            || self.candidates.contains(&addr)
            || self.learned.contains(&addr)
        {
            return;
        }
        if self.learned.len() >= MAX_LEARNED {
            self.learned.remove(0);
        }
        tracing::debug!(%addr, "WireGuard learned a peer address from its datagrams");
        self.learned.push(addr);
        self.sync_paths();
    }

    fn apply_one(&mut self, control: Control) {
        let now = Instant::now();
        match control {
            Control::Rebind { socket, stun, reflexive, timeline } => {
                tracing::debug!(local = ?socket.local_addr().ok(), "WireGuard roams onto a new socket");
                // The old route's address stays a candidate (a peer-reflexive
                // one may be in no announcement).
                if let Some(route) = self.direct.take()
                    && route.carrier == Carrier::Udp
                    && !no_plain_udp(&self.options)
                    && !self.candidates.contains(&route.addr)
                {
                    self.candidates.push(route.addr);
                }
                self.socket = socket;
                self.blackhole = false;
                // The old allocation belongs to the old network's 5-tuple; a
                // `reach` still in flight that names it is stale.
                self.retire_turn();
                self.turn_targets.clear();
                self.route_since = now;
                self.last_direct = None;
                self.last_udp = None;
                // A `reach` still in flight names the old network's addresses.
                self.last_udp_from = None;
                self.pinned_until = None;
                self.last_fit = None;
                self.refused.clear();
                self.sent_to.clear();
                self.confirmed = false;
                self.last_marker = None;
                self.spray_until = Some(now + ROAM_SPRAY);
                self.next_spray = None;
                self.stun.clear();
                for server in stun {
                    let mut transaction = [0u8; 12];
                    getrandom::fill(&mut transaction).expect("operating system randomness");
                    let request = cmux_transport::stun::binding_request(transaction);
                    if self.socket.try_send_to(&request, server).is_ok() {
                        self.stun.push((transaction, server));
                    }
                }
                self.reflexive = Some(reflexive);
                self.roam = Some(timeline);
                self.publish_path();
                self.route_moved = true;
                self.replay_recent(true);
                self.wake_receiver();
            }
            Control::Turn(turn) => {
                tracing::debug!(relayed = %turn.relayed, transport = ?turn.transport, "WireGuard takes a TURN allocation");
                self.retire_turn();
                // The server may hand the old relayed address out again: a
                // `reach` naming it is then about this allocation.
                self.retired_relayed.retain(|addr| *addr != turn.relayed);
                self.turn = Some(turn);
                self.wake_receiver();
                self.retarget_turn();
                self.publish_path();
                // What went into a dead allocation (or nowhere, while a
                // relay-only roam had no carrier) is sent again on the new one.
                if self.direct.is_none_or(|route| route.carrier == Carrier::Turn) {
                    self.replay_recent(true);
                }
            }
            Control::PeerEndpoints { endpoints, relayed, relayed_tls } => {
                tracing::debug!(?endpoints, ?relayed, ?relayed_tls, "WireGuard peer announced new endpoints");
                // The route in use, when the peer still lists its address:
                // the second announcement of one roam (sent once the peer's
                // other addresses are gathered, when datagrams already take
                // the new route) or a TURN allocation it took again.
                let listed = self.direct.filter(|route| endpoints.contains(&route.addr.to_string()));
                // An empty list says only that the peer's network changed.
                if !endpoints.is_empty() {
                    // A route a `reach` chose to an address the peer no longer
                    // lists (its old relayed one, after a roam) is over.
                    if self.pinned_until.is_some()
                        && self.direct.is_some_and(|route| !endpoints.contains(&route.addr.to_string()))
                    {
                        self.pinned_until = None;
                        self.demote("the peer left the chosen route's address");
                    }
                    // So is a route to a relayed address the peer replaced (its
                    // old allocation is gone). Relabeled below it would pass for
                    // a direct route, which a relayed arrival never displaces
                    // while it delivered within RELAYED_RECENT: the new relay's
                    // first datagram takes the route instead, and until then
                    // every route gets what is sent.
                    if !relayed.is_empty()
                        && self.direct.is_some_and(|route| {
                            route.carrier == Carrier::Udp
                                && self.labels.peer_relayed.contains(&route.addr)
                                && !relayed.contains(&route.addr.to_string())
                        })
                    {
                        self.direct = None;
                        self.pinned_until = None;
                        self.demote("the peer replaced the route's relayed address");
                    }
                    self.set_peer_endpoints(endpoints);
                    // A roaming phone announces its new TURN address; an
                    // older peer lists none, and the old ones stay (a stale
                    // entry only matters for a datagram from it).
                    if !relayed.is_empty() {
                        self.labels.peer_relayed = addresses(&relayed);
                        self.labels.peer_relayed_tls = addresses(&relayed_tls);
                    }
                    self.publish_path();
                }
                self.spray_until = Some(now + ROAM_SPRAY);
                self.next_spray = None;
                self.last_marker = None;
                // What we sent toward its old network may be lost. The route
                // moved unless it is still the listed one: then the tunnel
                // resends and keeps what this route taught it.
                self.route_moved |= listed.is_none() || self.direct != listed;
                self.replay_recent(true);
            }
            Control::Reached { from, via_turn } => self.reached(from, via_turn),
            Control::Blackhole => {
                self.blackhole = true;
                self.retire_turn();
                self.turn_targets.clear();
            }
            Control::KillTurn => {
                if let Some(turn) = &self.turn {
                    turn.kill();
                }
            }
            Control::Relay(relay) => {
                tracing::info!("WireGuard joins cmux's relay");
                self.relay = Some(relay);
                self.relay_elsewhere_since = None;
                self.relay_shared.set_held(true);
                self.wake_receiver();
                self.publish_path();
                // What went nowhere while nothing reached the peer goes again.
                if self.direct.is_none_or(|route| route.carrier != Carrier::Udp) {
                    self.replay_recent(true);
                }
            }
            Control::KillRelay => {
                if let Some(relay) = &self.relay {
                    relay.kill();
                }
            }
        }
    }

    /// The relay socket is joined and alive.
    fn relay_alive(&self) -> bool {
        self.relay.as_ref().is_some_and(|relay| !relay.is_dead())
    }

    /// Let go of the relay socket: `voluntary` when another route carries
    /// the session, else because it died. The session joins again if
    /// nothing else works. A socket that died while the session rode it (or
    /// had no other confirmed route, or the relay is forced) is joined again
    /// at once, unless the peer is heard on another path first.
    fn drop_relay(&mut self, why: &str, voluntary: bool) {
        let Some(relay) = self.relay.take() else { return };
        tracing::info!(why, "WireGuard leaves cmux's relay");
        let rode = self.direct.is_none_or(|route| route.carrier == Carrier::Relay) || !self.confirmed;
        if voluntary {
            self.relay_shared.left();
        } else if relay.is_dead() && (rode || self.options.force_relay) {
            self.relay_shared.lost();
        } else {
            self.relay_shared.set_held(false);
        }
        self.paths.forget_carrier(Carrier::Relay);
        self.sync_paths();
        if self.direct.is_some_and(|route| route.carrier == Carrier::Relay) {
            self.direct = None;
            self.demote("the relay socket is gone");
        }
    }

    /// Leave the relay once another route has been the confirmed one for
    /// [`RELAY_LEAVE_AFTER`]: a direct path or TURN carries what this side
    /// sends again (the roam to a network that allows them). The selector's
    /// probes keep crossing an alive relay path, so arrivals there say
    /// nothing; a peer that still needs the relay to reach this side asks it
    /// back (`wg-relay`, the relay watch), and the rejoin then sticks. Debug "relay via
    /// cmux only", and a session that needed the relay again soon after
    /// leaving it ([`roam::RelayShared::sticky`]), stay on it.
    fn maybe_leave_relay(&mut self) {
        let Some(relay) = &self.relay else { return };
        if relay.is_dead() {
            self.drop_relay("the relay socket died", false);
            return;
        }
        if self.options.force_relay || self.relay_shared.sticky() {
            return;
        }
        let now = Instant::now();
        let elsewhere = self.confirmed && self.direct.is_some_and(|route| route.carrier != Carrier::Relay);
        if !elsewhere {
            self.relay_elsewhere_since = None;
            return;
        }
        let since = *self.relay_elsewhere_since.get_or_insert(now);
        if now.duration_since(since) > self.options.relay_leave_after.unwrap_or(RELAY_LEAVE_AFTER) {
            self.drop_relay("another route carries what this side sends", true);
        }
    }

    /// Through the relay, when this side has joined it.
    fn send_relay(&self, datagram: &[u8], class: SendClass) {
        if let Some(relay) = &self.relay {
            relay.send(datagram, class);
        }
    }

    /// The peer's `reach`: our datagrams arrived from `from` (our address as
    /// it saw it), on its TURN allocation when `via_turn`. That names the
    /// carrier that works (our TURN when `from` is our relayed address, else
    /// plain UDP) and whether its destination was the peer's relayed
    /// address. The current route is confirmed only when it is that pair;
    /// otherwise the route becomes that pair (pinned, since our datagrams
    /// may arrive one way while the peer's arrive another).
    fn reached(&mut self, from: Option<SocketAddr>, via_turn: bool) {
        let now = Instant::now();
        let Some(from) = from else {
            // No route named (not sent by this version): the current route.
            self.confirmed = true;
            self.publish_path();
            return;
        };
        if self.retired_relayed.contains(&from) {
            // Sent before this side's TURN allocation was replaced.
            return;
        }
        let carrier = if from == RELAY_PEER {
            Carrier::Relay
        } else if self.turn.as_ref().is_some_and(|turn| turn.relayed == from) {
            Carrier::Turn
        } else {
            Carrier::Udp
        };
        let fits = |route: &Route, labels: &Labels| {
            route.carrier == carrier
                && (carrier == Carrier::Relay || labels.peer_relayed.contains(&route.addr) == via_turn)
        };
        if self.direct.is_some_and(|route| fits(&route, &self.labels)) {
            if !self.confirmed {
                tracing::debug!(direct = ?self.direct, "peer confirmed our datagrams reach it");
            }
            self.confirmed = true;
            self.last_fit = Some(now);
            if self.pinned_until.is_some() {
                self.pinned_until = Some(now + REACH_PIN);
            }
        } else if !self.paths.drives()
            && let Some(route) = self.route_for(carrier, via_turn)
        {
            // Both may work (copies on every route before confirmation): take
            // the named one only to upgrade to a direct route, or when the
            // current one has gone unconfirmed.
            let upgrade =
                self.is_direct(route) && !self.direct.is_some_and(|current| self.is_direct(current));
            // Unconfirmed for a while since it became the route (a `reach`
            // for it would have arrived at least every 3 s if it worked).
            let since = self.last_fit.map_or(self.route_since, |at| at.max(self.route_since));
            let stale = now.duration_since(since) > REACH_SWITCH_AFTER;
            if upgrade || stale {
                tracing::debug!(?route, current = ?self.direct, "the peer receives us on another route; sending there");
                self.direct = Some(route);
                self.route_since = now;
                self.pinned_until = Some(now + REACH_PIN);
                self.confirmed = true;
                self.last_fit = Some(now);
                self.route_moved = true;
                self.replay_recent(false);
            }
        }
        self.publish_path();
    }

    /// Drop this side's TURN allocation, remembering its relayed address: a
    /// `reach` naming it was sent before the change.
    fn retire_turn(&mut self) {
        if let Some(old) = self.turn.take().map(|turn| turn.relayed) {
            self.retired_relayed.push(old);
            if self.retired_relayed.len() > 8 {
                self.retired_relayed.remove(0);
            }
        }
    }

    /// Plain UDP to one of the peer's own addresses (not its relayed one).
    fn is_direct(&self, route: Route) -> bool {
        route.carrier == Carrier::Udp && !self.labels.peer_relayed.contains(&route.addr)
    }

    /// A route on `carrier` to the peer's relayed address (`via_turn`) or to
    /// one of its plain addresses.
    fn route_for(&self, carrier: Carrier, via_turn: bool) -> Option<Route> {
        if carrier == Carrier::Relay {
            return self.relay_alive().then_some(Route { carrier, addr: RELAY_PEER });
        }
        if carrier == Carrier::Udp && no_plain_udp(&self.options) {
            // Plain UDP is off here: whatever arrived, it was not ours.
            return None;
        }
        let usable = |addr: &SocketAddr| carrier == Carrier::Turn || !self.refused.contains(addr);
        let addr = if via_turn {
            let mut relayed: Vec<SocketAddr> =
                self.labels.peer_relayed.iter().copied().filter(usable).collect();
            relayed.sort();
            relayed.first().copied()
        } else if carrier == Carrier::Turn {
            self.turn_targets.iter().copied().find(|addr| !self.labels.peer_relayed.contains(addr))
        } else {
            self.last_udp_from.filter(usable)
        }?;
        if carrier == Carrier::Turn && self.turn.is_none() {
            return None;
        }
        Some(Route { carrier, addr })
    }

    /// Keep `datagram` for a replay, with the class it went out in.
    fn record(&mut self, datagram: &[u8], class: SendClass) {
        // Handshake messages are never worth repeating.
        if cmux_transport::classify(datagram) != cmux_transport::DatagramClass::WireGuardData {
            return;
        }
        let now = Instant::now();
        while self.recent.len() >= REPLAY_MAX
            || self.recent.front().is_some_and(|(at, _, _)| now.duration_since(*at) > REPLAY_AGE)
        {
            self.recent.pop_front();
        }
        self.recent.push_back((now, Bytes::copy_from_slice(datagram), class));
    }

    /// Send what went out lately again, on the current route: the newest
    /// that fit [`REPLAY_BYTES`] (what went into a dead route is the
    /// newest), oldest first (out of order, what was lost would also make
    /// TCP inside the tunnel see duplicate ACKs and resend its window). Replays for a route change (not `forced`) happen at
    /// most every [`REPLAY_GAP`].
    fn replay_recent(&mut self, forced: bool) {
        self.path_changed = true;
        if self.direct.is_none() {
            self.replay_pending = true;
            return;
        }
        self.replay_pending = false;
        let now = Instant::now();
        if !forced {
            if self.last_replay.is_some_and(|last| now.duration_since(last) < REPLAY_GAP) {
                return;
            }
            self.last_replay = Some(now);
        }
        let recent = self.replay_set(now);
        if !recent.is_empty() {
            tracing::debug!(count = recent.len(), "WireGuard resends recent datagrams on the new route");
        }
        for (datagram, class) in recent {
            self.transmit(&datagram, class);
        }
    }

    /// What a replay sends: the newest datagrams that fit [`REPLAY_BYTES`],
    /// oldest first.
    fn replay_set(&self, now: Instant) -> Vec<(Bytes, SendClass)> {
        let mut budget = REPLAY_BYTES;
        let mut recent: Vec<(Bytes, SendClass)> = self
            .recent
            .iter()
            .rev()
            .filter(|(at, _, _)| now.duration_since(*at) <= REPLAY_AGE)
            .take_while(|(_, datagram, _)| {
                let fits = datagram.len() <= budget;
                budget = budget.saturating_sub(datagram.len());
                fits
            })
            .map(|(_, datagram, class)| (datagram.clone(), *class))
            .collect();
        recent.reverse();
        recent
    }

    /// The selector's route just went quiet: what went into it lately (and
    /// was lost if it is cut) goes again through the relays only, our TURN
    /// allocation and the peer's relayed addresses, so the tunnel's own
    /// retransmit timers need not wait it out. One or two routes, inside
    /// the replay budget and [`REPLAY_GAP`]; a replay to every candidate
    /// overflowed the peer's socket buffer before.
    fn replay_on_relays(&mut self) {
        let now = Instant::now();
        if self.last_replay.is_some_and(|last| now.duration_since(last) < REPLAY_GAP) {
            return;
        }
        let relayed: Vec<SocketAddr> = if no_plain_udp(&self.options) {
            Vec::new()
        } else {
            self.labels.peer_relayed.iter().copied().filter(|addr| !self.refused.contains(addr)).collect()
        };
        if relayed.is_empty() && (self.turn.is_none() || self.turn_targets.is_empty()) && self.relay.is_none()
        {
            return;
        }
        self.last_replay = Some(now);
        let recent = self.replay_set(now);
        tracing::debug!(count = recent.len(), "WireGuard resends recent datagrams through the relays");
        for (datagram, class) in recent {
            for addr in &relayed {
                let _ = self.send_udp(&datagram, *addr);
            }
            self.send_turn_targets(&datagram, class);
            self.send_relay(&datagram, class);
        }
    }

    /// Remember a handshake initiation we just sent, to repeat it until the
    /// peer answers (a newer one replaces it).
    fn note_initiation(&mut self, datagram: &[u8], class: SendClass) {
        if cmux_transport::classify(datagram) != cmux_transport::DatagramClass::WireGuardInitiation {
            return;
        }
        self.handshake_repeat = Some(HandshakeRepeat {
            datagram: Bytes::copy_from_slice(datagram),
            class,
            sent: 0,
            timer: Box::pin(tokio::time::sleep(HANDSHAKE_REPEATS[0])),
        });
        // The receive task polls the timer: have it register this one.
        self.wake_receiver();
    }

    /// Send the pending handshake initiation again when its wait is over.
    fn poll_handshake_repeat(&mut self, cx: &mut Context<'_>) {
        loop {
            let Some(repeat) = &mut self.handshake_repeat else { return };
            if repeat.timer.as_mut().poll(cx).is_pending() {
                return;
            }
            repeat.sent += 1;
            let (datagram, class, sent) = (repeat.datagram.clone(), repeat.class, repeat.sent);
            match HANDSHAKE_REPEATS.get(sent) {
                Some(wait) => repeat.timer.as_mut().reset(Instant::now() + *wait),
                None => self.handshake_repeat = None,
            }
            tracing::debug!(repeat = sent, "WireGuard repeats an unanswered handshake initiation");
            self.send_on_relays(&datagram, class);
        }
    }

    /// Through our TURN allocation, and plain UDP to the peer's relayed
    /// addresses (its TURN allocation).
    fn send_on_relays(&mut self, datagram: &[u8], class: SendClass) {
        self.send_turn_targets(datagram, class);
        self.send_relay(datagram, class);
        if no_plain_udp(&self.options) {
            return;
        }
        let mut relayed: Vec<SocketAddr> = self.labels.peer_relayed.iter().copied().collect();
        relayed.sort();
        for addr in relayed {
            if !self.refused.contains(&addr) && !self.send_udp(datagram, addr) {
                self.refused.insert(addr);
                self.paths.remove(Route { carrier: Carrier::Udp, addr });
            }
        }
    }

    fn wake_receiver(&self) {
        if let Some(waker) = &self.recv_waker {
            waker.wake_by_ref();
        }
    }

    fn drain_control(&mut self) {
        while let Ok(control) = self.control.try_recv() {
            self.apply(control);
        }
    }

    /// Send one UDP datagram; `false` when the OS refused it.
    fn send_udp(&mut self, datagram: &[u8], target: SocketAddr) -> bool {
        if self.options.refuse_udp_to.is_some_and(|refuse| refuse(&target)) {
            return false;
        }
        if self.options.drop_outbound_udp
            || self.options.block_udp
            || self.options.force_relay
            || self.blackhole
            || self.options.drop_udp_to.is_some_and(|drop| drop(&target))
        {
            return true;
        }
        if self.options.drop_wireguard_udp && super::dpi::carries_wireguard(datagram) {
            super::dpi::count_drop();
            return true;
        }
        if self.options.restrict_inbound_udp {
            self.sent_to.insert(target);
        }
        // A full socket drops the datagram; WireGuard and TCP retransmit.
        match self.socket.try_send_to(datagram, target) {
            Ok(_) => true,
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => true,
            Err(error) => {
                tracing::trace!(%error, %target, "UDP send failed");
                false
            }
        }
    }

    /// Through this side's TURN allocation to every peer endpoint it can
    /// reach.
    fn send_turn_targets(&self, datagram: &[u8], class: SendClass) {
        if let Some(turn) = &self.turn {
            for target in &self.turn_targets {
                turn.send(datagram, *target, class);
            }
        }
    }

    /// Send on `route`; `false` when it cannot carry anything (the OS
    /// refused the address, which is then never used for plain UDP again,
    /// or the TURN allocation is gone).
    fn send_route(&mut self, route: Route, datagram: &[u8], class: SendClass) -> bool {
        match route.carrier {
            Carrier::Udp => {
                if self.send_udp(datagram, route.addr) {
                    return true;
                }
                self.refused.insert(route.addr);
                self.paths.remove(route);
                false
            }
            Carrier::Turn => match &self.turn {
                Some(turn) if !turn.is_dead() => {
                    turn.send(datagram, route.addr, class);
                    true
                }
                _ => false,
            },
            Carrier::Relay => {
                if !self.relay_alive() {
                    return false;
                }
                self.send_relay(datagram, class);
                true
            }
        }
    }

    /// Plain UDP to every usable candidate and learned peer address but
    /// `except`.
    fn spray(&mut self, datagram: &[u8], except: Option<SocketAddr>) {
        let mut refused = Vec::new();
        let learned = self.learned.iter().copied().filter(|addr| !self.candidates.contains(addr));
        let targets: Vec<SocketAddr> = self.candidates.iter().copied().chain(learned).collect();
        for candidate in targets {
            if Some(candidate) != except
                && !self.refused.contains(&candidate)
                && !self.send_udp(datagram, candidate)
            {
                refused.push(candidate);
            }
        }
        for addr in &refused {
            self.paths.remove(Route { carrier: Carrier::Udp, addr: *addr });
        }
        self.refused.extend(refused);
    }

    /// With a route: also try the other candidates (the peer's relayed
    /// addresses among them), often right after a roam or while the route is
    /// not confirmed (it may work only toward us), now and then while the
    /// route is not plain UDP (so a direct path is found again).
    fn maybe_spray(&mut self, datagram: &[u8], route: Route) {
        let now = Instant::now();
        let roaming = self.spray_until.is_some_and(|until| now < until);
        // A route through a TURN server, ours or the peer's (plain UDP to its
        // relayed address, as a `reach` may choose), is not direct: keep
        // offering the direct candidates so the path upgrades when they work.
        let relayed = route.carrier != Carrier::Udp || self.labels.peer_relayed.contains(&route.addr);
        let gap = if roaming || !self.confirmed {
            ROAM_SPRAY_GAP
        } else if relayed {
            UPGRADE_SPRAY_GAP
        } else {
            return;
        };
        if self.next_spray.is_some_and(|next| now < next) {
            return;
        }
        self.next_spray = Some(now + gap);
        self.spray(datagram, Some(route.addr));
    }

    fn direct_only(&self) -> bool {
        self.confirmed && self.direct.is_some()
    }

    fn publish_path(&mut self) {
        let own = self.turn.as_ref().map(|turn| turn.transport);
        let path = path_of(self.direct, &self.labels, own);
        if self.direct_only()
            && let Some(roam) = self.roam.take()
        {
            roam.mark(if path == LinkPath::Direct { "roam_direct" } else { "roam_turn" });
        }
        self.path.send_if_modified(|current| std::mem::replace(current, path) != path);
        self.relay_shared.set_on_relay(path == LinkPath::HttpsRelay || path == LinkPath::NoPath);
        self.relay_shared.set_confirmed_elsewhere(
            self.confirmed && self.direct.is_some_and(|route| route.carrier != Carrier::Relay),
        );
        let peer = self.direct.filter(|_| path == LinkPath::Direct).map(|route| route.addr.ip());
        self.peer.send_if_modified(|current| std::mem::replace(current, peer) != peer);
        let kinds = candidates_of(self.direct, &self.labels);
        self.route_kinds.send_if_modified(|current| std::mem::replace(current, kinds) != kinds);
    }

    fn demote(&mut self, why: &str) {
        if self.confirmed {
            tracing::debug!(why, "WireGuard route no longer confirmed; sending on every route again");
        }
        self.confirmed = false;
        self.publish_path();
    }

    /// A STUN answer to this socket's own binding request: consumed.
    fn stun_answer(&mut self, datagram: &[u8], source: SocketAddr) -> bool {
        if self.stun.is_empty() {
            return false;
        }
        let Some(index) = self.stun.iter().position(|(_, server)| *server == source) else { return false };
        let Ok(reflexive) = cmux_transport::stun::parse_binding_success(datagram, &self.stun[index].0) else {
            return false;
        };
        self.stun.swap_remove(index);
        if let Some(tx) = &self.reflexive {
            let _ = tx.send(reflexive);
        }
        true
    }

    /// Test support: [`DialOptions::impair_inbound`] drops `datagram` or
    /// holds it for later (`true`: it is not delivered now).
    fn impaired(&mut self, datagram: &[u8], origin: Origin) -> bool {
        let Some(impair) = self.options.impair_inbound else { return false };
        let Some(from) = origin.addr else { return false };
        match impair(origin.path != UDP_PATH, &from) {
            None => true,
            Some(delay) if delay.is_zero() => false,
            Some(delay) => {
                // In delivery order: a slow (relayed) datagram must not hold
                // back a fast (direct) one queued after it.
                let at = Instant::now() + delay;
                let index = self.delayed.partition_point(|(due, ..)| *due <= at);
                self.delayed.insert(index, (at, datagram.to_vec(), origin));
                true
            }
        }
    }

    /// The first held datagram whose time came, into `buffer`.
    fn pop_delayed(&mut self, buffer: &mut [u8]) -> Option<Received> {
        if self.delayed.front().is_none_or(|(at, ..)| *at > Instant::now()) {
            return None;
        }
        let (_, datagram, origin) = self.delayed.pop_front()?;
        let len = datagram.len().min(buffer.len());
        buffer[..len].copy_from_slice(&datagram[..len]);
        match origin.path {
            TURN_PATH => self.last_turn_source = origin.addr,
            RELAY_PATH => {}
            _ => self.last_udp_source = origin.addr,
        }
        Some(Received { len, origin })
    }

    /// The suspect route is silent: datagrams that went into it are lost, a
    /// path change for the tunnel's TCP, as `cmux-wg`'s own multipath carrier
    /// reports it. Told once per suspect episode, and only while nothing
    /// arrives on the route. A route turns suspect on one probe answered
    /// late, and behind an upload's queue on a relayed route that is every
    /// routine probe: the route still delivers, nothing in flight is lost,
    /// and a report then restarts the upload's send window every few
    /// seconds for nothing. If such a route does fall silent before its
    /// probe is answered, the tunnel is told then (it asks on every pass).
    fn note_suspect_silence(&mut self, now: Instant) {
        if self.suspect_silence_due(now).is_some_and(|at| now >= at) {
            self.suspect_told = true;
            self.path_changed = true;
            self.route_moved = true;
        }
    }

    /// When the suspect route's silence is to be reported, while that
    /// report is still owed: the moment its silence window ends, or `now`
    /// for a route nothing ever arrived on.
    fn suspect_silence_due(&self, now: Instant) -> Option<Instant> {
        if !self.suspect_replayed || self.suspect_told {
            return None;
        }
        Some(self.paths.chosen_silent_at().unwrap_or(now))
    }

    /// The route that went quiet answers again, or the selector left it: the
    /// spray is over. If the tunnel was told the route fell silent, that is a
    /// change for it too. Its resend at the start of the silence may have
    /// gone into the same cut (a blip with no relayed route to carry it),
    /// and the next would wait out a whole retransmit timer although the
    /// route is back.
    fn note_suspect_end(&mut self) {
        if self.suspect_replayed && !self.paths.suspect() {
            self.suspect_replayed = false;
            if std::mem::take(&mut self.suspect_told) {
                self.path_changed = true;
            }
        }
    }

    /// The selector's route, once one of its paths answered: it carries
    /// everything (plus the upgrade sprays while it is relayed). A suspect
    /// route sends on every route instead. `false`: the selector holds
    /// nothing, and the route rules below decide.
    fn transmit_selected(&mut self, datagram: &[u8], class: SendClass) -> bool {
        let now = Instant::now();
        let held = std::mem::replace(&mut self.selector_held, self.paths.drives());
        if held && !self.selector_held {
            // Every path died: the route it held may be dead too.
            self.path_changed = true;
            self.route_moved = true;
            self.demote("the path selector lost every route");
        }
        self.note_suspect_end();
        if let Some(route) = self.paths.current() {
            if self.direct != Some(route) {
                tracing::debug!(?route, from = ?self.direct, "the path selector moves the route");
                self.direct = Some(route);
                self.route_since = now;
                self.last_on_route = None;
                self.pinned_until = None;
                self.confirmed = true;
                self.last_fit = Some(now);
                // What went into the old route (and was lost if it went
                // quiet) goes again on the new one, at most every REPLAY_GAP.
                self.route_moved = true;
                self.replay_recent(false);
            }
            if !self.confirmed {
                // An answered probe proves both directions.
                self.confirmed = true;
                self.last_fit = Some(now);
            }
            self.publish_path();
            if self.send_route(route, datagram, class) {
                self.paths.sent(route, now);
                self.maybe_spray(datagram, route);
                return true;
            }
            // Refused: the path is gone; the selector picks another next time.
            self.direct = None;
            self.demote("send refused");
            return false;
        }
        if self.paths.suspect() {
            // The chosen route went quiet: every route until it answers or
            // another one takes over.
            if !self.suspect_replayed {
                self.suspect_replayed = true;
                self.replay_on_relays();
            }
            self.note_suspect_silence(now);
            self.paths.sent_everywhere(now);
            self.spray(datagram, None);
            self.send_turn_targets(datagram, class);
            self.send_relay(datagram, class);
            return true;
        }
        false
    }

    fn transmit(&mut self, datagram: &[u8], class: SendClass) {
        self.maybe_leave_relay();
        if self.transmit_selected(datagram, class) {
            return;
        }
        if self.pinned_until.is_some_and(|until| Instant::now() >= until) {
            // The peer stopped confirming the route its `reach` chose.
            self.pinned_until = None;
            self.demote("chosen route no longer confirmed");
        }
        if self.direct_only()
            && self.peer_reaches
            && self.last_fit.is_some_and(|at| at.elapsed() > REACH_STALE)
        {
            // Datagrams still arrive, but the peer stopped confirming ours.
            self.demote("route no longer confirmed by the peer");
        }
        if self.direct_only() && self.last_direct.is_some_and(|last| last.elapsed() > DIRECT_STALE) {
            // Nothing came back on the route for a while: offer every route
            // again (the peer's `reach` re-confirms this one if it works).
            self.demote("route silent");
        }
        if self.direct_only()
            && let Some(route) = self.direct
        {
            if self.send_route(route, datagram, class) {
                self.maybe_spray(datagram, route);
                return;
            }
            self.direct = None;
            self.demote("send refused");
        }
        // Not confirmed: the route the peer's datagrams arrive on, and every
        // other way, since what we send may not arrive on it.
        match self.direct {
            Some(route) => {
                if !self.send_route(route, datagram, class) {
                    self.direct = None;
                    self.publish_path();
                }
                if route.carrier == Carrier::Udp {
                    self.send_turn_targets(datagram, class);
                }
                if route.carrier != Carrier::Relay {
                    self.send_relay(datagram, class);
                }
                self.maybe_spray(datagram, route);
            }
            None => {
                self.spray(datagram, None);
                self.send_turn_targets(datagram, class);
                self.send_relay(datagram, class);
            }
        }
    }
}

impl Underlay for HybridUnderlay {
    fn send(&mut self, datagram: &[u8]) {
        self.drain_control();
        let class = send_class(datagram);
        self.record(datagram, class);
        self.transmit(datagram, class);
        self.note_initiation(datagram, class);
    }

    fn send_classified(&mut self, datagram: &[u8], priority: cmux_wg::Priority) {
        self.drain_control();
        let class = send_class_of(datagram, priority);
        self.record(datagram, class);
        self.transmit(datagram, class);
        self.note_initiation(datagram, class);
    }

    /// A probe on one of the selector's paths goes on its route only. A
    /// probe's answer (`path` is where the probe arrived) goes back on the
    /// reverse of the route it came on, and nowhere else: an answered probe
    /// proves both directions of one route, so a route that works only one
    /// way (macOS Local Network privacy, a firewall) never becomes alive.
    fn send_on(&mut self, path: PathId, datagram: &[u8]) {
        self.drain_control();
        let class = send_class(datagram);
        if let Some(route) = self.paths.route_of(path) {
            let _ = self.send_route(route, datagram, class);
            return;
        }
        let reverse = match path {
            UDP_PATH => self.last_udp_source.map(|addr| Route { carrier: Carrier::Udp, addr }),
            TURN_PATH => self.last_turn_source.map(|addr| Route { carrier: Carrier::Turn, addr }),
            RELAY_PATH => Some(Route { carrier: Carrier::Relay, addr: RELAY_PEER }),
            _ => None,
        };
        match reverse {
            Some(route) if route.carrier != Carrier::Udp || !no_plain_udp(&self.options) => {
                let _ = self.send_route(route, datagram, class);
            }
            _ => self.transmit(datagram, class),
        }
    }

    fn poll_probes(&mut self, now: Instant) -> DueProbes {
        self.drain_control();
        let mut due = self.paths.poll(now);
        // A suspect route that still delivered a moment ago: the tunnel
        // passes again when its silence window ends, so a cut is reported
        // then and not at the tunnel's next send or timer.
        if let Some(at) = self.suspect_silence_due(now) {
            due.next = Some(due.next.map_or(at, |next| next.min(at)));
        }
        due
    }

    fn on_pong(&mut self, path: PathId, id: u64, now: Instant) {
        self.paths.on_pong(path, id, now);
    }

    fn poll_recv(&mut self, cx: &mut Context<'_>, buffer: &mut [u8]) -> Poll<io::Result<Received>> {
        if !self.recv_waker.as_ref().is_some_and(|waker| waker.will_wake(cx.waker())) {
            self.recv_waker = Some(cx.waker().clone());
        }
        while let Poll::Ready(Some(control)) = self.control.poll_recv(cx) {
            self.apply(control);
        }
        self.poll_handshake_repeat(cx);
        if let Some(received) = self.pop_delayed(buffer) {
            return Poll::Ready(Ok(received));
        }
        loop {
            let mut read = ReadBuf::new(buffer);
            match self.socket.poll_recv_from(cx, &mut read) {
                Poll::Ready(Ok(source)) => {
                    let len = read.filled().len();
                    if self.blackhole
                        || self.options.block_udp
                        || self.options.force_relay
                        || (self.options.restrict_inbound_udp && !self.sent_to.contains(&source))
                        || self.stun_answer(&buffer[..len], source)
                    {
                        continue;
                    }
                    // A firewall that drops WireGuard (debug): the datagram never arrived.
                    if self.options.drop_wireguard_udp && super::dpi::carries_wireguard(&buffer[..len]) {
                        super::dpi::count_drop();
                        continue;
                    }
                    let origin = Origin { path: UDP_PATH, addr: Some(source) };
                    if self.impaired(&buffer[..len], origin) {
                        continue;
                    }
                    self.last_udp_source = Some(source);
                    return Poll::Ready(Ok(Received { len, origin }));
                }
                // ICMP unreachable and friends: keep going on TURN.
                Poll::Ready(Err(error)) => {
                    tracing::trace!(%error, "UDP receive error");
                    if self.blackhole {
                        // A socket whose network went away can fail every
                        // receive at once; wait for the roam instead of spinning.
                        break;
                    }
                    continue;
                }
                Poll::Pending => break,
            }
        }
        while let Some(turn) = &mut self.turn
            && let Poll::Ready(Some((datagram, from))) = turn.inbound.poll_recv(cx)
        {
            let origin = Origin { path: TURN_PATH, addr: Some(from) };
            if self.impaired(&datagram, origin) {
                continue;
            }
            let len = datagram.len().min(buffer.len());
            buffer[..len].copy_from_slice(&datagram[..len]);
            self.last_turn_source = Some(from);
            return Poll::Ready(Ok(Received { len, origin }));
        }
        while let Some(relay) = &mut self.relay {
            match relay.inbound.poll_recv(cx) {
                Poll::Ready(Some(datagram)) => {
                    let origin = Origin { path: RELAY_PATH, addr: Some(RELAY_PEER) };
                    if self.impaired(&datagram, origin) {
                        continue;
                    }
                    let len = datagram.len().min(buffer.len());
                    buffer[..len].copy_from_slice(&datagram[..len]);
                    return Poll::Ready(Ok(Received { len, origin }));
                }
                // The socket is gone: its route with it.
                Poll::Ready(None) => {
                    self.drop_relay("the relay socket closed", false);
                    break;
                }
                Poll::Pending => break,
            }
        }
        if let Some(&(at, ..)) = self.delayed.front() {
            let timer = self.delay_timer.get_or_insert_with(|| Box::pin(tokio::time::sleep_until(at)));
            if timer.deadline() != at {
                timer.as_mut().reset(at);
            }
            if timer.as_mut().poll(cx).is_ready()
                && let Some(received) = self.pop_delayed(buffer)
            {
                return Poll::Ready(Ok(received));
            }
        }
        Poll::Pending
    }

    fn authenticated(&mut self, origin: Origin) {
        let now = Instant::now();
        let carrier = match origin.path {
            UDP_PATH => Carrier::Udp,
            TURN_PATH => Carrier::Turn,
            RELAY_PATH => Carrier::Relay,
            _ => return,
        };
        let Some(addr) = origin.addr else { return };
        // The peer answered (or sent anything authenticated): the path works.
        self.handshake_repeat = None;
        if !self.reached {
            self.reached = true;
            self.options.diagnosis.reached();
        }
        self.relay_shared.heard(now);

        let route = Route { carrier, addr };
        self.learn(route);
        self.paths.heard(route, now);
        if let Some(roam) = &self.roam {
            roam.mark("roam_first_packet");
        }
        if carrier == Carrier::Udp {
            self.last_udp = Some(now);
            if !self.labels.peer_relayed.contains(&addr) {
                self.last_udp_from = Some(addr);
            }
        }
        // Plain UDP wins over TURN while it keeps arriving, an address the OS
        // refuses to send to is never the route, and a route the peer's
        // `reach` chose stays while it is confirmed.
        let udp_fresh = self.last_udp.is_some_and(|last| now.duration_since(last) <= DIRECT_STALE);
        let keep_udp = carrier != Carrier::Udp
            && udp_fresh
            && self.direct.is_some_and(|current| current.carrier == Carrier::Udp);
        // Nor does a copy through cmux's relay displace a TURN route that
        // still delivers: TURN is the nearer relay.
        let keep_turn = carrier == Carrier::Relay
            && self.direct.is_some_and(|current| current.carrier != Carrier::Relay)
            && self.last_on_route.is_some_and(|at| now.duration_since(at) <= RELAYED_RECENT);
        let refused = carrier == Carrier::Udp && self.refused.contains(&addr);
        let pinned = self.pinned_until.is_some_and(|until| now < until);
        let arrival_direct = self.is_direct(route);
        // The peer's direct UDP arrives while most of its datagrams come
        // relayed (its route is TURN): tell it at once, so it can upgrade.
        let upgrade = self.peer_reaches
            && arrival_direct
            && self.last_relayed_arrival.is_some_and(|at| now.duration_since(at) <= RELAYED_RECENT)
            && self.last_upgrade_reach.is_none_or(|at| now.duration_since(at) >= ROAM_SPRAY_GAP);
        if upgrade {
            self.last_upgrade_reach = Some(now);
            let _ = self.reach_out.send((addr, carrier));
        }
        if !arrival_direct {
            self.last_relayed_arrival = Some(now);
        }
        if self.direct == Some(route) {
            self.last_on_route = Some(now);
        }
        // A relayed copy never displaces a direct route that still delivers
        // (both arrive while either side sends on every route).
        let downgrade = !arrival_direct
            && self.direct.is_some_and(|current| self.is_direct(current))
            && self.last_on_route.is_some_and(|at| now.duration_since(at) <= RELAYED_RECENT);
        // Once a path answered a probe the selector picks the route.
        let selected = self.paths.drives();
        if !keep_udp
            && !keep_turn
            && !refused
            && !pinned
            && !downgrade
            && !selected
            && self.direct != Some(route)
        {
            if self.direct.is_some() {
                // The peer confirmed the old route, not this one (our UDP may
                // be dropped silently): send on every route until it confirms
                // what arrives here, and tell it at once that its datagrams
                // reach us here.
                tracing::debug!(?route, "WireGuard route changed");
                self.confirmed = false;
                self.last_fit = None;
                self.last_marker = None;
                self.direct = Some(route);
                self.route_since = now;
                self.last_on_route = Some(now);
                let forced = self.replay_pending;
                self.route_moved = true;
                self.replay_recent(forced);
            } else {
                self.direct = Some(route);
                self.route_since = now;
                self.last_on_route = Some(now);
                if self.replay_pending {
                    self.route_moved = true;
                    self.replay_recent(true);
                }
            }
        }
        self.last_direct = Some(now);
        if !self.peer_reaches {
            // An older peer's confirmation went through the retired relay and
            // never arrives: what it sends is all we will learn.
            self.confirmed = true;
        } else {
            let due = match self.last_marker {
                // A new route (or a roam): send now, then repeat.
                None => {
                    self.reach_repeats = REACH_REPEATS.len();
                    true
                }
                Some(last) if self.reach_repeats > 0 => {
                    let wait = REACH_REPEATS[REACH_REPEATS.len() - self.reach_repeats];
                    let due = now.duration_since(last) >= wait;
                    if due {
                        self.reach_repeats -= 1;
                    }
                    due
                }
                Some(last) => now.duration_since(last) >= MARKER_INTERVAL,
            };
            if due {
                self.last_marker = Some(now);
                let _ = self.reach_out.send((addr, carrier));
            }
        }
        self.publish_path();
    }

    fn take_path_change(&mut self) -> bool {
        // Asked on every pass of the tunnel, so the end of a spray is seen
        // with the datagram that ended it, not at the next send.
        self.note_suspect_end();
        self.note_suspect_silence(Instant::now());
        let changed = std::mem::take(&mut self.path_changed);
        let moved = std::mem::take(&mut self.route_moved);
        if changed {
            self.told_moved = moved;
            tracing::debug!(route = ?self.direct, moved, "WireGuard tells the tunnel its route changed");
        }
        changed
    }

    /// This link's routes are unlike one another (a LAN, a TURN allocation,
    /// cmux's relay), so when a change put datagrams on another route the
    /// tunnel's TCP starts over there instead of keeping the old route's
    /// round trip and window. A change that did not (the quiet route answers
    /// again, a relay joined) keeps them: starting over twice for one blip,
    /// the second time on the route TCP already knew, cost a second's
    /// timeout and the window for nothing.
    fn moved_to_new_route(&self) -> bool {
        self.told_moved
    }

    /// Small datagrams overtake queued large ones on the relayed routes
    /// (their send classes) and when a datagram is sent on every route, so
    /// Auto repair does not read each gap that fills late as a loss.
    fn reorders(&self) -> bool {
        true
    }

    fn has_peer(&self) -> bool {
        true
    }

    fn peer_hint(&self) -> Option<SocketAddr> {
        self.direct.map(|route| route.addr)
    }
}

/// Holds the tunnel; dropping it ends the session.
struct Guard {
    session: Arc<Session>,
}

impl Drop for Guard {
    fn drop(&mut self) {
        self.session.close();
    }
}

/// The loss repair counters of the tunnel a link's `transport` holds ([`Guard`]), for the link's
/// path report ([`crate::link_proof`]): `None` for another transport, or once the tunnel is gone.
pub(crate) fn repair_of(transport: &(dyn std::any::Any + Send)) -> Option<crate::link_proof::RepairCounts> {
    let net = transport.downcast_ref::<Guard>()?.session.net().ok()?;
    let stats = net.ultra_stats();
    Some(crate::link_proof::RepairCounts { turned_on: stats.auto_on, rebuilt: stats.recovered })
}

struct Tunnel {
    session: Arc<Session>,
    path: watch::Receiver<LinkPath>,
    peer: super::PeerAddr,
    route: crate::link_report::RouteWatch,
}

/// What a side knows when it starts its tunnel.
struct TunnelSpec<'a> {
    session_id: &'a str,
    peer_device: &'a str,
    socket: UdpSocket,
    private_key: Zeroizing<[u8; 32]>,
    peer_key: [u8; 32],
    own_ip: Ipv4Addr,
    peer_ip: Ipv4Addr,
    peer_endpoints: &'a [String],
    /// Which peer endpoints are its TURN relayed addresses (told in
    /// `wg-init` or `wg-resp`): plain UDP to them is a TURN path.
    peer_relayed: &'a [String],
    peer_relayed_tls: &'a [String],
    /// The peer's protocol version (`version` in its `wg-*`).
    peer_version: u32,
    /// What this side offered the peer.
    own_endpoints: Vec<String>,
    turn: Option<TurnCarrier>,
    /// This side keeps a TURN allocation (again after a roam, or when its
    /// stream to the server dies): the phone whenever offered one, the Mac
    /// when its network blocked UDP.
    keeps_turn: bool,
    dialer: bool,
    stun: Vec<SocketAddr>,
    /// cmux's relay for this session: this side's endpoint when both sides
    /// can join it, and whether to join at once.
    relay: Option<roam::RelayPlan>,
}

/// Whether the device's network is cellular now, as the app last said
/// ([`set_cellular_path`]). False until it says (and always on the Mac): an
/// unknown path is not metered, so Auto's repair data is not capped.
static CELLULAR_PATH: AtomicBool = AtomicBool::new(false);

/// The device's network changed: `cellular` when its preferred route is a
/// cellular interface (iOS `NWPath.usesInterfaceType(.cellular)`). Every
/// tunnel in Auto reads it live ([`ultra_for_dial`]): on cellular its repair
/// data stays within its data bytes, and its peer is told to keep to that.
pub fn set_cellular_path(cellular: bool) {
    CELLULAR_PATH.store(cellular, Ordering::Relaxed);
}

/// The last value [`set_cellular_path`] stored.
pub fn cellular_path() -> bool {
    CELLULAR_PATH.load(Ordering::Relaxed)
}

/// The ultra choice a tunnel asks for (`CMUX_WG_ULTRA` still wins): Auto
/// reads [`set_cellular_path`]'s flag live, so a link that roams onto
/// cellular caps its repair data, and one that roams to Wi-Fi lifts the cap.
pub fn ultra_for_dial(setting: UltraSetting) -> UltraChoice {
    match setting {
        UltraSetting::Off => UltraChoice::Off,
        UltraSetting::Auto => UltraChoice::Auto { metered: Some(&CELLULAR_PATH) },
        UltraSetting::Always => UltraChoice::ALWAYS,
    }
}

fn start_tunnel(
    signaling: &SignalingClient,
    spec: TunnelSpec<'_>,
    options: &DialOptions,
) -> Result<Tunnel, DialError> {
    let current = Arc::new(Mutex::new(signaling.clone()));
    let (path_tx, path_rx) = watch::channel(LinkPath::NoPath);
    let (control_tx, control_rx) = mpsc::unbounded_channel();
    let (reach_tx, reach_rx) = mpsc::unbounded_channel();
    let (relayed, relayed_tls) = relayed_of(spec.turn.as_ref());
    let turn_dead = spec.turn.as_ref().map(TurnCarrier::dead);
    let relay_shared = Arc::new(roam::RelayShared::default());
    let underlay = HybridUnderlay::new(
        UnderlaySpec {
            socket: spec.socket,
            peer_endpoints: spec.peer_endpoints,
            peer_relayed: spec.peer_relayed,
            peer_relayed_tls: spec.peer_relayed_tls,
            peer_version: spec.peer_version,
            turn: spec.turn,
            reach_out: reach_tx,
            path: path_tx,
            control: control_rx,
            relay_shared: Arc::clone(&relay_shared),
        },
        options,
    );
    let host = |ip: Ipv4Addr| IpNetwork::new(IpAddr::V4(ip), 32).expect("host prefix");
    let config = WgConfig {
        private_key: spec.private_key,
        addresses: vec![InterfaceAddress { address: IpAddr::V4(spec.own_ip), prefix: 32 }],
        mtu: MTU,
        peer_public_key: spec.peer_key,
        preshared_key: None,
        allowed_ips: vec![host(spec.peer_ip)],
        endpoint: None,
        // Align Keepalives (phone only): the link pings on every 10 s beat
        // (`LinkConfig::aligned`), a tunnel datagram as often as this
        // keepalive, so the tunnel sends none of its own at another instant.
        persistent_keepalive: (!options.aligned_keepalives).then_some(KEEPALIVE_SECONDS),
        peer_addresses: vec![IpAddr::V4(spec.peer_ip)],
        ultra: ultra_for_dial(options.ultra),
    };
    let peer = underlay.peer.subscribe();
    let route = underlay.route_kinds.subscribe();
    let net = WgNet::start_with_underlay(config, underlay).map_err(transport_error)?;
    if stream_ranks_on() {
        // Not fatal: without ranks the streams share a slow path evenly, as before.
        for (port, rank) in STREAM_RANKS {
            let _ = net.set_port_rank(port, rank);
        }
    }
    let session = Session::register(roam::SessionParts {
        session_id: spec.session_id.to_owned(),
        peer: spec.peer_device.to_owned(),
        dialer: spec.dialer,
        peer_ip: spec.peer_ip,
        signaling: current,
        net: Arc::new(Mutex::new(Some(Arc::new(net)))),
        control: control_tx,
        reach: reach_rx,
        options: options.clone(),
        stun: spec.stun,
        endpoints: spec.own_endpoints,
        relayed: (relayed, relayed_tls),
        keeps_turn: spec.keeps_turn,
        turn_dead,
        relay: spec.relay,
        relay_shared,
    });
    session.escalate_when_silent(
        path_rx.clone(),
        if spec.dialer { roam::SILENT_TUNNEL_DIALER } else { roam::SILENT_TUNNEL_ANSWER },
    );
    Ok(Tunnel { session, path: path_rx, peer, route })
}

/// The running tunnel, unless `bye` already dropped it.
fn running(net: &Arc<Mutex<Option<Arc<WgNet>>>>) -> Result<Arc<WgNet>, DialError> {
    net.lock()
        .unwrap_or_else(PoisonError::into_inner)
        .clone()
        .ok_or_else(|| DialError::Bye("tunnel closed".into()))
}

/// The phone's WireGuard dial: its TURN allocation is `early` (started
/// beside the signaling reconnect or open) or one it starts now, beside
/// the STUN gather.
pub(super) fn dial_wireguard<'a>(
    signaling: &'a SignalingClient,
    mac: &'a str,
    session_id: &'a str,
    mut events: SessionEvents,
    options: &'a DialOptions,
    early: Option<EarlyTurn>,
) -> DialFuture<'a> {
    Box::pin(async move {
        // Debug "relay via cmux only": no TURN server, no plain UDP.
        let effective = effective_options(options);
        let options: &DialOptions = &effective;
        let socket = bind_udp().map_err(transport_error)?;
        let (gathered, allocated) = match early {
            Some(mut early) => {
                let stun_side = early.stun.take();
                tokio::join!(gather_endpoints(&socket, options, stun_side), early.carrier())
            }
            None => {
                let (stun_side, turn_side) = stun_turn_link();
                tokio::join!(
                    gather_endpoints(&socket, options, Some(stun_side)),
                    turn_beside(options, true, turn_side)
                )
            }
        };
        // A proxy refused TURN over TLS (sign-in the link cannot do, a policy).
        // With no UDP that works either (UDP off, STUN silent, or no STUN server
        // even resolved: a network whose DNS names only what its proxy may
        // reach) and no relay to try next, say the proxy's reason now instead
        // of a timeout. With a relay, it is the next way out (#53163), and the
        // diagnosis keeps the proxy's reason.
        let unresolved = gathered.stun.is_empty() && !stun_servers(&options.ice_servers).is_empty();
        let udp_useless = no_plain_udp(options) || gathered.udp_looks_blocked() || unresolved;
        if let Some(refusal) = allocated.refusal.as_ref().filter(|_| allocated.carrier.is_none()) {
            options.diagnosis.turn_refused_by_proxy(&refusal.to_string(), turn_host(options));
        }
        if options.relay.is_none()
            && let Some(error) = refused_by_proxy(udp_useless, &allocated)
        {
            return Err(error);
        }
        let turn = allocated.carrier;
        // The Mac's answer comes from addresses it answered from before, most
        // likely: permit them now, so its first datagram to our relayed
        // address is not dropped while our permission is still a round trip
        // away (the answer's own addresses get theirs in `start_tunnel`).
        if let Some(turn) = &turn {
            let early = peer_hints(mac, options);
            if !early.is_empty() {
                turn.permit(&early);
                options.timeline.mark("turn_early_permit");
            }
        }
        if no_plain_udp(options) && turn.is_none() && options.relay.is_none() {
            return Err(DialError::Transport("no TURN allocation, and plain UDP is off".into()));
        }
        let udp_blocked = gathered.udp_looks_blocked();
        diagnose_gather(options, udp_blocked, turn.as_ref(), true);
        let own_relay_now = only_the_relay(options, udp_blocked, turn.as_ref());
        let relay_offer =
            options.relay.as_ref().map(|_| (if own_relay_now { RELAY_NOW } else { RELAY_READY }).to_owned());
        let turn_missed = missed_turn(true, turn.as_ref(), options);
        let Gathered { mut endpoints, stun, .. } = gathered;
        let (relayed, relayed_tls) = relayed_of(turn.as_ref());
        endpoints.extend(relayed.iter().cloned());
        if let Some(turn) = &turn {
            options.timeline.mark(if turn.transport.is_stream() {
                "turn_tls_allocated"
            } else {
                "turn_allocated"
            });
        }
        options.timeline.mark("endpoints_gathered");
        let (private_key, public_key) = keypair();
        let own_endpoints = endpoints.clone();
        signaling
            .send_signal(
                mac,
                session_id,
                SignalPayload::WgInit {
                    public_key: b64(&public_key),
                    endpoints,
                    overlay_ip: DIALER_OVERLAY.to_string(),
                    lanes: {
                        let mut lanes =
                            super::offered_lanes(options, options.video_lane, options.webrtc_media);
                        lanes.push(crate::link::LIVENESS_LANE.to_owned());
                        lanes.extend(class_offer().lanes());
                        lanes
                    },
                    relayed,
                    relayed_tls,
                    version: WG_VERSION,
                    relay: relay_offer,
                    // A side with no path but the relay asks for its ticket now,
                    // so its join runs while the Mac gathers and answers.
                    ticket_early: own_relay_now,
                },
            )
            .map_err(|e| DialError::Signaling(e.to_string()))?;
        options.timeline.mark("wg_init_sent");
        let mut early_ticket: Option<String> = None;
        let mut early_join: Option<roam::EarlyJoin> = None;
        let agreed;
        let reliable;
        let video_agreed;
        let webrtc_media_agreed;
        let liveness_agreed;
        // This side's relay ticket comes stamped on the Mac's answer (`relayTicket`).
        let relay_ticket;
        let classes_agreed;
        let screen_agreed;
        let (peer_key, peer_endpoints, peer_ip, peer_relayed, peer_relayed_tls, peer_version, peer_relay) = loop {
            match events.next().await? {
                SessionEvent::Signal(envelope) => match envelope.payload {
                    SignalPayload::WgResp {
                        public_key,
                        endpoints,
                        overlay_ip,
                        lanes,
                        relayed,
                        relayed_tls,
                        version,
                        relay,
                    } => {
                        options.timeline.mark("wg_resp_received");
                        let ip: Ipv4Addr = overlay_ip
                            .parse()
                            .map_err(|_| DialError::Unexpected("wg-resp overlayIP is not IPv4".into()))?;
                        agreed = super::input_lane_agreed(options, &lanes);
                        liveness_agreed = lanes.iter().any(|lane| lane == crate::link::LIVENESS_LANE);
                        reliable = super::reliable_agreed(options, &lanes);
                        let class_lanes = class_offer().agreed(&lanes);
                        classes_agreed = class_lanes.classes;
                        screen_agreed = class_lanes.screen;
                        video_agreed = options.video_lane && super::video_lane_listed(&lanes);
                        webrtc_media_agreed =
                            video_agreed && options.webrtc_media && super::webrtc_media_listed(&lanes);
                        relay_ticket = envelope.relay_ticket;
                        break (parse_key(&public_key)?, endpoints, ip, relayed, relayed_tls, version, relay);
                    }
                    SignalPayload::Bye { reason } => {
                        abort_early(early_join.as_ref());
                        return Err(DialError::Bye(reason));
                    }
                    // A Mac that roamed before this side saw its answer:
                    // the tunnel learns its endpoints from inside.
                    SignalPayload::WgEndpoints { .. } => {}
                    // The Mac already joined the relay; so will this side.
                    SignalPayload::WgRelay {} => {}
                    // The service's answer to `ticketEarly`: this side's ticket,
                    // before the Mac's. The join starts now, off the wait.
                    SignalPayload::WgTicket {} => {
                        if let (true, None, Some(endpoint), Some(ticket)) =
                            (own_relay_now, &early_join, relay_endpoint(options), envelope.relay_ticket)
                        {
                            options.timeline.mark("relay_early_join");
                            let (session, peer, used) =
                                (session_id.to_owned(), mac.to_owned(), ticket.clone());
                            early_ticket = Some(ticket);
                            early_join = Some(Arc::new(Mutex::new(Some(tokio::spawn(async move {
                                RelayRung {
                                    endpoint: &endpoint,
                                    session_id: &session,
                                    peer_device: &peer,
                                    ticket: Some(&used),
                                }
                                .join()
                                .await
                            })))));
                        }
                    }
                    other => {
                        abort_early(early_join.as_ref());
                        return Err(DialError::Unexpected(format!("{other:?}")));
                    }
                },
                SessionEvent::Disconnected => {
                    abort_early(early_join.as_ref());
                    return Err(DialError::Signaling("disconnected".into()));
                }
            }
        };
        if peer_ip == DIALER_OVERLAY {
            abort_early(early_join.as_ref());
            return Err(DialError::Unexpected("peer overlay address collides".into()));
        }
        remember_peer_hints(mac, turn_targets(&peer_endpoints, options));
        let relay = relay_plan(
            options,
            own_relay_now,
            peer_relay.as_deref(),
            relay_ticket.or(early_ticket),
            early_join,
        );
        if relay.is_none() && no_plain_udp(options) && turn.is_none() {
            // The relay was this side's only way, and the Mac has none.
            return Err(options.diagnosis.blocked());
        }
        let tunnel_keys = super::TunnelKeys { dialer: b64(&public_key), answerer: b64(&peer_key) };
        let spec = TunnelSpec {
            session_id,
            peer_device: mac,
            socket,
            private_key,
            peer_key,
            own_ip: DIALER_OVERLAY,
            peer_ip,
            peer_endpoints: &peer_endpoints,
            peer_relayed: &peer_relayed,
            peer_relayed_tls: &peer_relayed_tls,
            peer_version,
            own_endpoints,
            turn,
            keeps_turn: true,
            dialer: true,
            stun,
            relay,
        };
        let tunnel = start_tunnel(signaling, spec, options)?;
        options.timeline.mark("tunnel_started");
        tunnel.session.follow(events.session);
        let keeper = dormant::Keeper::new(dormant::KeeperSpec {
            session: Arc::clone(&tunnel.session),
            dialer: true,
            peer_device: mac.to_owned(),
            from_user_id: None,
            peer_ip,
            input_lane: agreed,
            reliable,
            path: tunnel.path.clone(),
            peer: tunnel.peer.clone(),
            tunnel_keys: tunnel_keys.clone(),
        });
        let guard = dormant::Lease::new(&keeper);
        let net = tunnel.session.net()?;
        {
            let net = Arc::clone(&net);
            let timeline = options.timeline.clone();
            tokio::spawn(async move {
                for _ in 0..6000 {
                    match net.time_since_last_handshake().await {
                        Ok(Some(_)) => {
                            timeline.mark("wg_handshake_done");
                            return;
                        }
                        Ok(None) => tokio::time::sleep(std::time::Duration::from_millis(5)).await,
                        Err(_) => return,
                    }
                }
            });
        }
        tunnel.session.start_control(&net).await;
        options.timeline.mark("wg_control");
        if turn_missed {
            tunnel.session.retry_missing_turn();
        }
        // The media lane's port is bound before the link stream opens, so
        // the Mac's first frames (sent once a browser tab claims the lane)
        // find it.
        let media = if video_agreed {
            match crate::media::wireguard::WgCarrier::open(
                &net,
                IpAddr::V4(peer_ip),
                crate::media::wireguard::Direction::Receive,
                crate::media::wireguard::StreamSpec::h264_video(),
                tunnel.session.path_changes(),
                crate::media::wireguard::Impairment::default(),
            )
            .await
            {
                Ok(carrier) => {
                    options.timeline.mark("video_lane");
                    Some(super::PendingMedia::Receive(carrier))
                }
                Err(error) => {
                    tracing::info!(%error, "no media lane on this tunnel; video stays on the channel");
                    None
                }
            }
        } else {
            None
        };
        // The Mac listed the lane once its port was bound: it listens.
        let liveness = if liveness_agreed {
            open_liveness(&net, peer_ip, true, classes_agreed, classes_agreed && screen_agreed).await
        } else {
            None
        };
        options.timeline.mark("wg_liveness");
        let overlay = super::Overlay { net: Arc::clone(&net), peer_ip: IpAddr::V4(peer_ip) };
        let link_addr = SocketAddr::new(IpAddr::V4(peer_ip), LINK_PORT);
        let stream = net.connect(link_addr).await.map_err(transport_error)?;
        options.timeline.mark("tunnel_tcp_connected");
        // The input lane: a second TCP stream to the same port, opened
        // after the main one so the Mac tells them apart by order. Its
        // own socket buffers keep keystrokes out of the main stream's
        // 256 KiB send buffer.
        let lane = agreed.then(|| open_lane(Arc::clone(&net), link_addr));
        // A media session needs the tunnel's lane as its floor.
        let webrtc_media = webrtc_media_agreed && media.is_some();
        dormant::superseded(true, mac);
        Ok(Dialed {
            tunnel_keys: Some(tunnel_keys),
            stream: Box::new(stream),
            hold: Some(hold_hook(&tunnel.session)),
            on_link: Some(guard.on_link()),
            path: tunnel.path,
            peer: tunnel.peer,
            guard: Box::new(guard),
            lane,
            media,
            webrtc_media,
            liveness,
            overlay: Some(overlay),
            reliable,
        })
    })
}

impl Dialer for WireGuardDialer {
    fn kind(&self) -> TransportKind {
        TransportKind::WireGuard
    }

    fn dial<'a>(
        &'a self,
        signaling: &'a SignalingClient,
        mac: &'a str,
        session_id: &'a str,
        mut events: SessionEvents,
        options: &'a DialOptions,
    ) -> DialFuture<'a> {
        Box::pin(async move {
            // Debug "relay via cmux only": no TURN server, no plain UDP.
            let effective = effective_options(options);
            let options: &DialOptions = &effective;
            let socket = bind_udp().map_err(transport_error)?;
            let (stun_side, turn_side) = stun_turn_link();
            let (gathered, allocated) = tokio::join!(
                gather_endpoints(&socket, options, Some(stun_side)),
                turn_beside(options, true, turn_side)
            );
            // A proxy refused TURN over TLS (sign-in the link cannot do, a policy).
            // With no UDP that works either (UDP off, STUN silent, or no STUN server
            // even resolved: a network whose DNS names only what its proxy may
            // reach) and no relay to try next, say the proxy's reason now instead
            // of a timeout. With a relay, it is the next way out (#53163), and the
            // diagnosis keeps the proxy's reason.
            let unresolved = gathered.stun.is_empty() && !stun_servers(&options.ice_servers).is_empty();
            let udp_useless = no_plain_udp(options) || gathered.udp_looks_blocked() || unresolved;
            if let Some(refusal) = allocated.refusal.as_ref().filter(|_| allocated.carrier.is_none()) {
                options.diagnosis.turn_refused_by_proxy(&refusal.to_string(), turn_host(options));
            }
            if options.relay.is_none()
                && let Some(error) = refused_by_proxy(udp_useless, &allocated)
            {
                return Err(error);
            }
            let turn = allocated.carrier;
            if no_plain_udp(options) && turn.is_none() && options.relay.is_none() {
                return Err(DialError::Transport("no TURN allocation, and plain UDP is off".into()));
            }
            let udp_blocked = gathered.udp_looks_blocked();
            diagnose_gather(options, udp_blocked, turn.as_ref(), true);
            let own_relay_now = only_the_relay(options, udp_blocked, turn.as_ref());
            let relay_offer = options
                .relay
                .as_ref()
                .map(|_| (if own_relay_now { RELAY_NOW } else { RELAY_READY }).to_owned());
            let turn_missed = missed_turn(true, turn.as_ref(), options);
            let Gathered { mut endpoints, stun, .. } = gathered;
            let (relayed, relayed_tls) = relayed_of(turn.as_ref());
            endpoints.extend(relayed.iter().cloned());
            if let Some(turn) = &turn {
                options.timeline.mark(if turn.transport.is_stream() {
                    "turn_tls_allocated"
                } else {
                    "turn_allocated"
                });
            }
            options.timeline.mark("endpoints_gathered");
            let (private_key, public_key) = keypair();
            let own_endpoints = endpoints.clone();
            signaling
                .send_signal(
                    mac,
                    session_id,
                    SignalPayload::WgInit {
                        public_key: b64(&public_key),
                        endpoints,
                        overlay_ip: DIALER_OVERLAY.to_string(),
                        lanes: {
                            let mut lanes =
                                super::offered_lanes(options, options.video_lane, options.webrtc_media);
                            lanes.extend(super::offered_side_lanes(options));
                            lanes
                        },
                        relayed,
                        relayed_tls,
                        version: WG_VERSION,
                        relay: relay_offer,
                    },
                )
                .map_err(|e| DialError::Signaling(e.to_string()))?;
            options.timeline.mark("wg_init_sent");
            let agreed;
            let side_agreed;
            let video_agreed;
            let webrtc_media_agreed;
            // This side's relay ticket comes stamped on the Mac's answer (`relayTicket`).
            let relay_ticket;
            let (peer_key, peer_endpoints, peer_ip, peer_relayed, peer_relayed_tls, peer_version, peer_relay) = loop {
                match events.next().await? {
                    SessionEvent::Signal(envelope) => match envelope.payload {
                        SignalPayload::WgResp {
                            public_key,
                            endpoints,
                            overlay_ip,
                            lanes,
                            relayed,
                            relayed_tls,
                            version,
                            relay,
                        } => {
                            options.timeline.mark("wg_resp_received");
                            let ip: Ipv4Addr = overlay_ip
                                .parse()
                                .map_err(|_| DialError::Unexpected("wg-resp overlayIP is not IPv4".into()))?;
                            agreed = super::input_lane_agreed(options, &lanes);
                            side_agreed = super::side_lanes_agreed(options, &lanes);
                            video_agreed = options.video_lane && super::video_lane_listed(&lanes);
                            webrtc_media_agreed =
                                video_agreed && options.webrtc_media && super::webrtc_media_listed(&lanes);
                            relay_ticket = envelope.relay_ticket;
                            break (
                                parse_key(&public_key)?,
                                endpoints,
                                ip,
                                relayed,
                                relayed_tls,
                                version,
                                relay,
                            );
                        }
                        SignalPayload::Bye { reason } => return Err(DialError::Bye(reason)),
                        // A Mac that roamed before this side saw its answer:
                        // the tunnel learns its endpoints from inside.
                        SignalPayload::WgEndpoints { .. } => {}
                        // The Mac already joined the relay; so will this side.
                        SignalPayload::WgRelay {} => {}
                        other => return Err(DialError::Unexpected(format!("{other:?}"))),
                    },
                    SessionEvent::Disconnected => return Err(DialError::Signaling("disconnected".into())),
                }
            };
            if peer_ip == DIALER_OVERLAY {
                return Err(DialError::Unexpected("peer overlay address collides".into()));
            }
            let relay = relay_plan(options, own_relay_now, peer_relay.as_deref(), relay_ticket);
            if relay.is_none() && no_plain_udp(options) && turn.is_none() {
                // The relay was this side's only way, and the Mac has none.
                return Err(options.diagnosis.blocked());
            }
            let tunnel_keys = super::TunnelKeys { dialer: b64(&public_key), answerer: b64(&peer_key) };
            let spec = TunnelSpec {
                session_id,
                peer_device: mac,
                socket,
                private_key,
                peer_key,
                own_ip: DIALER_OVERLAY,
                peer_ip,
                peer_endpoints: &peer_endpoints,
                peer_relayed: &peer_relayed,
                peer_relayed_tls: &peer_relayed_tls,
                peer_version,
                own_endpoints,
                turn,
                keeps_turn: true,
                dialer: true,
                stun,
                relay,
            };
            let tunnel = start_tunnel(signaling, spec, options)?;
            tunnel.session.follow(events.session);
            let guard = Guard { session: Arc::clone(&tunnel.session) };
            let net = tunnel.session.net()?;
            tunnel.session.start_control(&net).await;
            if turn_missed {
                tunnel.session.retry_missing_turn();
            }
            // The media lane's port is bound before the link stream opens, so
            // the Mac's first frames (sent once a browser tab claims the lane)
            // find it.
            let media = if video_agreed {
                match crate::media::wireguard::WgCarrier::open(
                    &net,
                    IpAddr::V4(peer_ip),
                    crate::media::wireguard::Direction::Receive,
                    crate::media::wireguard::StreamSpec::h264_video(),
                    tunnel.session.path_changes(),
                    crate::media::wireguard::Impairment::default(),
                )
                .await
                {
                    Ok(carrier) => {
                        options.timeline.mark("video_lane");
                        Some(super::PendingMedia::Receive(carrier))
                    }
                    Err(error) => {
                        tracing::info!(%error, "no media lane on this tunnel; video stays on the channel");
                        None
                    }
                }
            } else {
                None
            };
            let link_addr = SocketAddr::new(IpAddr::V4(peer_ip), LINK_PORT);
            let stream = net.connect(link_addr).await.map_err(transport_error)?;
            // The input lane: a second TCP stream to the same port, opened
            // after the main one so the Mac tells them apart by order. Its
            // own socket buffers keep keystrokes out of the main stream's
            // 256 KiB send buffer.
            // The chat and body lanes: a stream each, to a port of its own,
            // so the Mac tells them apart whatever order they arrive in.
            let (input_tx, lane) = if agreed {
                let (tx, rx) = oneshot::channel();
                (Some(tx), Some(rx))
            } else {
                (None, None)
            };
            let mut side_txs = Vec::new();
            let mut side_lanes = Vec::new();
            for lane in side_agreed {
                if let Some(port) = side_port(lane) {
                    let (tx, rx) = oneshot::channel();
                    side_txs.push((lane, SocketAddr::new(IpAddr::V4(peer_ip), port), tx));
                    side_lanes.push((lane, rx));
                }
            }
            if input_tx.is_some() || !side_txs.is_empty() {
                tokio::spawn(async move {
                    let open =
                        |name: String, addr: SocketAddr, tx: oneshot::Sender<Box<dyn super::LinkStream>>| {
                            let net = &net;
                            async move {
                                match tokio::time::timeout(LANE_TIMEOUT, net.connect(addr)).await {
                                    Ok(Ok(stream)) => {
                                        if name == "input" && stream_ranks_on() {
                                            let _ = net.set_port_rank(stream.local_addr().port(), INPUT_RANK);
                                        }
                                        let _ = tx.send(Box::new(stream) as Box<dyn super::LinkStream>);
                                    }
                                    Ok(Err(error)) => {
                                        tracing::info!(%error, lane = %name, "lane did not connect");
                                    }
                                    Err(_) => tracing::info!(lane = %name, "lane did not connect in time"),
                                }
                            }
                        };
                    let input = async {
                        if let Some(tx) = input_tx {
                            open("input".to_owned(), link_addr, tx).await;
                        }
                    };
                    let sides = futures_util::future::join_all(
                        side_txs.into_iter().map(|(lane, addr, tx)| open(format!("{lane:?}"), addr, tx)),
                    );
                    tokio::join!(input, sides);
                });
            }
            // A media session needs the tunnel's lane as its floor.
            let webrtc_media = webrtc_media_agreed && media.is_some();
            Ok(Dialed {
                tunnel_keys: Some(tunnel_keys),
                stream: Box::new(stream),
                path: tunnel.path,
                peer: tunnel.peer,
                route: tunnel.route,
                guard: Box::new(guard),
                lane,
                side_lanes,
                media,
                webrtc_media,
            })
        })
    }

    fn answer<'a>(
        &'a self,
        signaling: &'a SignalingClient,
        first: SignalEnvelope,
        events: SessionEvents,
        options: &'a DialOptions,
    ) -> DialFuture<'a> {
        Box::pin(async move {
            let effective = effective_options(options);
            let options: &DialOptions = &effective;
            // This side's relay ticket comes stamped on the phone's `wg-init` (`relayTicket`).
            let relay_ticket = first.relay_ticket.clone();
            let SignalPayload::WgInit {
                public_key,
                endpoints: peer_endpoints,
                overlay_ip,
                lanes,
                relayed: peer_relayed,
                relayed_tls: peer_relayed_tls,
                version: peer_version,
                relay: peer_relay,
            } = first.payload
            else {
                return Err(DialError::Unexpected("expected wg-init".into()));
            };
            let agreed = super::input_lane_agreed(options, &lanes);
            let side_wanted = super::side_lanes_agreed(options, &lanes);
            let video_wanted = options.video_lane && super::video_lane_listed(&lanes);
            let webrtc_media_wanted =
                video_wanted && options.webrtc_media && super::webrtc_media_listed(&lanes);
            let peer_key = parse_key(&public_key)?;
            let peer_ip: Ipv4Addr = overlay_ip
                .parse()
                .map_err(|_| DialError::Unexpected("wg-init overlayIP is not IPv4".into()))?;
            let own_ip = if peer_ip == ANSWER_OVERLAY { DIALER_OVERLAY } else { ANSWER_OVERLAY };
            let socket = bind_udp().map_err(transport_error)?;
            // A Mac whose network answers no STUN (it drops UDP) takes its
            // own TURN allocation, over TLS when UDP to the server fails too.
            // It starts once STUN has been silent for STUN_SILENT, beside
            // the rest of the STUN wait, not after it.
            let (stun_side, turn_side) = stun_turn_link();
            let (gathered, allocated) = tokio::join!(
                gather_endpoints(&socket, options, Some(stun_side)),
                turn_beside(options, no_plain_udp(options), turn_side)
            );
            if let Some(refusal) = &allocated.refusal {
                tracing::warn!(%refusal, "this Mac's proxy refused TURN over TLS; a phone may not reach it");
            }
            let turn = allocated.carrier;
            let wants_turn = no_plain_udp(options) || gathered.udp_looks_blocked();
            // A STUN answer came after all: the early allocation is dropped
            // (released) unused.
            let turn = if wants_turn { turn } else { None };
            let relay_possible = options.relay.is_some() && peer_relay.is_some();
            if no_plain_udp(options) && turn.is_none() && !relay_possible {
                return Err(DialError::Transport("no TURN allocation, and plain UDP is off".into()));
            }
            let udp_blocked = gathered.udp_looks_blocked();
            diagnose_gather(options, udp_blocked, turn.as_ref(), wants_turn);
            let own_relay_now = only_the_relay(options, udp_blocked, turn.as_ref());
            let relay_offer = options
                .relay
                .as_ref()
                .map(|_| (if own_relay_now { RELAY_NOW } else { RELAY_READY }).to_owned());
            let relay = relay_plan(options, own_relay_now, peer_relay.as_deref(), relay_ticket);
            let turn_missed = missed_turn(wants_turn, turn.as_ref(), options);
            let Gathered { mut endpoints, stun, .. } = gathered;
            let (own_relayed, own_relayed_tls) = relayed_of(turn.as_ref());
            endpoints.extend(own_relayed.iter().cloned());
            let (private_key, own_public) = keypair();
            let tunnel_keys = super::TunnelKeys { dialer: b64(&peer_key), answerer: b64(&own_public) };
            let spec = TunnelSpec {
                session_id: &first.session_id,
                peer_device: &first.from,
                socket,
                private_key,
                peer_key,
                own_ip,
                peer_ip,
                peer_endpoints: &peer_endpoints,
                peer_relayed: &peer_relayed,
                peer_relayed_tls: &peer_relayed_tls,
                peer_version,
                own_endpoints: endpoints.clone(),
                keeps_turn: wants_turn,
                turn,
                dialer: false,
                stun,
                relay,
            };
            let tunnel = start_tunnel(signaling, spec, options)?;
            tunnel.session.follow(events.session);
            let guard = Guard { session: Arc::clone(&tunnel.session) };
            let net = tunnel.session.net()?;
            tunnel.session.start_control(&net).await;
            if turn_missed {
                tunnel.session.retry_missing_turn();
            }
            let mut listener = net.listen(LINK_PORT).await.map_err(transport_error)?;
            // The chat and body lanes: each listed back only once its port is
            // bound, as the media lane is.
            let mut side_listeners = Vec::new();
            for lane in side_wanted {
                let Some(port) = side_port(lane) else { continue };
                match net.listen(port).await {
                    Ok(listener) => side_listeners.push((lane, listener)),
                    Err(error) => tracing::info!(%error, ?lane, "lane port did not bind; lane left out"),
                }
            }
            // The media lane: listed back only once its port is bound, so a
            // phone never expects a lane this side cannot serve.
            let media = if video_wanted {
                let impairment = crate::media::wireguard::Impairment {
                    drop_permille: options.video_drop_permille,
                    cap_bps: options.video_cap_bps,
                    blackout: options.video_blackout,
                };
                match crate::media::wireguard::WgCarrier::open(
                    &net,
                    IpAddr::V4(peer_ip),
                    crate::media::wireguard::Direction::Send,
                    crate::media::wireguard::StreamSpec::h264_video(),
                    tunnel.session.path_changes(),
                    impairment,
                )
                .await
                {
                    Ok(carrier) => Some(carrier),
                    Err(error) => {
                        tracing::info!(%error, "no media lane on this tunnel; video stays on the channel");
                        None
                    }
                }
            } else {
                None
            };
            // Weak: the tunnel ends when the session lets its net go (the phone's `bye`, a dial it
            // gave up), and the accept below ends with it. A strong handle here kept the tunnel,
            // and this answer, alive after the phone had gone.
            let rank_net = stream_ranks_on().then(|| Arc::downgrade(&net));
            drop(net);
            signaling
                .send_signal(
                    &first.from,
                    &first.session_id,
                    SignalPayload::WgResp {
                        public_key: b64(&own_public),
                        endpoints,
                        overlay_ip: own_ip.to_string(),
                        lanes: {
                            let mut lanes =
                                super::offered_lanes(options, media.is_some(), webrtc_media_wanted);
                            lanes.extend(
                                side_listeners
                                    .iter()
                                    .filter_map(|(lane, _)| lane.signal_name())
                                    .map(str::to_owned),
                            );
                            lanes
                        },
                        relayed: own_relayed,
                        relayed_tls: own_relayed_tls,
                        version: WG_VERSION,
                        relay: relay_offer,
                    },
                )
                .map_err(|e| DialError::Signaling(e.to_string()))?;
            let stream =
                listener.accept().await.ok_or_else(|| DialError::Transport("tunnel closed".into()))?;
            // The phone's second connection is the input lane.
            let lane = agreed.then(|| {
                let (tx, rx) = oneshot::channel();
                tokio::spawn(async move {
                    let ranked = |stream: cmux_wg::WgStream| {
                        if let Some(net) = rank_net.and_then(|net| net.upgrade()) {
                            let _ = net.set_port_rank(stream.peer_addr().port(), INPUT_RANK);
                        }
                        Box::new(stream) as Box<dyn super::LinkStream>
                    };
                    let handed = lane_wait::hand_over(listener.accept(), LANE_TIMEOUT, tx, ranked).await;
                    if handed == Err(lane_wait::Missed::NotOpened) {
                        tracing::info!("input lane was not opened in time");
                    }
                });
                rx
            });
            let side_lanes = side_listeners
                .into_iter()
                .map(|(lane, mut listener)| {
                    let (tx, rx) = oneshot::channel();
                    tokio::spawn(async move {
                        let boxed =
                            |stream: cmux_wg::WgStream| Box::new(stream) as Box<dyn super::LinkStream>;
                        let handed = lane_wait::hand_over(listener.accept(), LANE_TIMEOUT, tx, boxed).await;
                        if handed == Err(lane_wait::Missed::NotOpened) {
                            tracing::info!(?lane, "lane was not opened in time");
                        }
                    });
                    (lane, rx)
                })
                .collect();
            let webrtc_media = webrtc_media_wanted && media.is_some();
            Ok(Dialed {
                tunnel_keys: Some(tunnel_keys),
                stream: Box::new(stream),
                path: tunnel.path,
                peer: tunnel.peer,
                route: tunnel.route,
                guard: Box::new(guard),
                lane,
                side_lanes,
                webrtc_media,
                media: media.map(|carrier| {
                    options.timeline.mark("video_lane");
                    super::PendingMedia::Send(carrier)
                }),
            })
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Version 3 (cell beside Wi-Fi) against a version-2 peer: the peer
    /// keeps the trickled answer and `reach` it had.
    #[test]
    fn a_version_2_peer_keeps_reach_and_trickle_beside_version_3() {
        const { assert!(WG_VERSION > WG_REACH_VERSION) };
        assert!(answer_trickles(&DialOptions::default(), 2));
        assert!(answer_trickles(&DialOptions::default(), WG_VERSION));
        assert!(!answer_trickles(&DialOptions::default(), 0));
    }

    /// "Join the relay now" is the braid carrier rule for plain UDP: a side
    /// with a relay and no TURN allocation joins at once exactly when UDP
    /// is off (relay only, UDP blocked, relay via cmux) or got no STUN answer.
    #[test]
    fn only_the_relay_is_the_carrier_rule_for_plain_udp() {
        let with_relay = |edit: fn(&mut DialOptions)| {
            let mut options = DialOptions {
                relay: Some(RelayEndpoint::with_token("https://relay.test", None, "dev", "t")),
                ..DialOptions::default()
            };
            edit(&mut options);
            options
        };
        let open = with_relay(|_| {});
        assert!(!only_the_relay(&open, false, None), "UDP may work: the relay waits its turn");
        assert!(only_the_relay(&open, true, None), "no STUN answer: relay now");
        for edit in [
            (|o: &mut DialOptions| o.block_udp = true) as fn(&mut DialOptions),
            |o| o.relay_only = true,
            |o| o.force_relay = true,
        ] {
            assert!(only_the_relay(&with_relay(edit), false, None));
        }
        assert!(!only_the_relay(&DialOptions { block_udp: true, ..DialOptions::default() }, true, None));
    }

    /// The next dial to a Mac permits its last answer's addresses (one per
    /// IP, the caller's hints first) before it answers; private ones never
    /// (a TURN server refuses them), and another Mac's never.
    #[test]
    fn a_macs_last_answer_is_permitted_ahead_of_its_next_one() {
        let mac = "mac-peer-hints-test";
        let public: SocketAddr = "203.0.113.9:41000".parse().unwrap();
        let same_ip: SocketAddr = "203.0.113.9:41001".parse().unwrap();
        let relayed: SocketAddr = "198.51.100.4:50000".parse().unwrap();
        let kept: SocketAddr = "192.0.2.1:9".parse().unwrap();
        let options = DialOptions::default();
        assert!(peer_hints(mac, &options).is_empty(), "nothing before a first answer");
        let endpoints: Vec<String> =
            ["192.168.1.20:41000", &public.to_string(), &same_ip.to_string(), &relayed.to_string()]
                .iter()
                .map(|s| s.to_string())
                .collect();
        remember_peer_hints(mac, turn_targets(&endpoints, &options));
        assert_eq!(peer_hints(mac, &options), vec![public, relayed]);
        assert!(peer_hints("another-mac-peer-hints-test", &options).is_empty());
        let with_kept = DialOptions { peer_addr_hints: vec![kept, public], ..DialOptions::default() };
        assert_eq!(peer_hints(mac, &with_kept), vec![kept, public, relayed]);
    }

    /// Ultra Mode is Auto by default, metered by the cellular flag.
    #[test]
    fn ultra_is_auto_by_default_and_metered_on_cellular() {
        assert_eq!(DialOptions::default().ultra, UltraSetting::Auto);
        let auto = UltraChoice::Auto { metered: Some(&CELLULAR_PATH) };
        assert_eq!(ultra_for_dial(UltraSetting::Auto), auto);
        assert_eq!(ultra_for_dial(UltraSetting::Off), UltraChoice::Off);
        assert_eq!(ultra_for_dial(UltraSetting::Always), UltraChoice::ALWAYS);
        assert_eq!(UltraSetting::parse("always"), UltraSetting::Always);
        assert_eq!(UltraSetting::parse("off"), UltraSetting::Off);
        assert_eq!(UltraSetting::parse(""), UltraSetting::Auto, "unset is Auto");
    }

    /// The app's last path report is what the next dial reads.
    #[test]
    fn the_cellular_path_is_the_last_one_reported() {
        set_cellular_path(true);
        assert!(cellular_path());
        set_cellular_path(false);
        assert!(!cellular_path());
    }

    /// The Mac reaches a relay-only phone by plain UDP to the phone's TURN
    /// relayed address: that path is TURN (or TURN over TLS when the phone's
    /// allocation rides TLS), not direct.
    #[test]
    fn udp_to_the_peers_relayed_address_is_a_turn_path() {
        let relayed: SocketAddr = "203.0.113.7:50000".parse().unwrap();
        let relayed_tls: SocketAddr = "203.0.113.8:50001".parse().unwrap();
        let lan: SocketAddr = "192.168.1.20:41000".parse().unwrap();
        let labels = Labels {
            peer_relayed: [relayed, relayed_tls].into_iter().collect(),
            peer_relayed_tls: [relayed_tls].into_iter().collect(),
        };
        let udp = |addr| Some(Route { carrier: Carrier::Udp, addr });
        let turn = Some(Route { carrier: Carrier::Turn, addr: lan });
        assert_eq!(path_of(udp(relayed), &labels, None), LinkPath::Turn);
        assert_eq!(path_of(udp(relayed_tls), &labels, None), LinkPath::TurnTls);
        assert_eq!(path_of(udp(lan), &labels, None), LinkPath::Direct);
        assert_eq!(path_of(turn, &labels, Some(TurnTransport::Udp)), LinkPath::Turn);
        assert_eq!(path_of(turn, &labels, Some(TurnTransport::Tls)), LinkPath::TurnTls);
        assert_eq!(path_of(turn, &labels, Some(TurnTransport::Tcp)), LinkPath::TurnTls);
        assert_eq!(path_of(None, &labels, None), LinkPath::NoPath);
        // An older phone lists no relayed addresses: the label stays as before.
        assert_eq!(path_of(udp(relayed), &Labels::default(), None), LinkPath::Direct);
    }

    /// What the tunnel's pacer knows decides the class, not the size: a
    /// full-size segment of an interactive connection (terminal output) is
    /// input, media is media, and handshakes and keepalives stay control.
    #[test]
    fn send_classes_follow_the_pacer() {
        use cmux_wg::Priority;
        let data = |len: usize| {
            let mut datagram = vec![0u8; len];
            datagram[0] = 4;
            datagram
        };
        assert_eq!(send_class_of(&data(1312), Priority::Interactive), SendClass::Input);
        assert_eq!(send_class_of(&data(1312), Priority::Media), SendClass::Media);
        assert_eq!(send_class_of(&data(1312), Priority::Bulk), SendClass::Bulk);
        assert_eq!(send_class_of(&data(96), Priority::Bulk), SendClass::Bulk);
        assert_eq!(send_class_of(&data(32), Priority::Media), SendClass::Control, "keepalive");
        let mut initiation = vec![0u8; 148];
        initiation[0] = 1;
        assert_eq!(send_class_of(&initiation, Priority::Bulk), SendClass::Control);
        let mut parity = vec![0u8; 400];
        parity[0] = 0xCF;
        assert!(cmux_wg::is_ultra_parity(&parity));
        assert_eq!(send_class_of(&parity, Priority::Bulk), SendClass::Bulk, "parity is not control");
        assert_eq!(send_class_of(&parity, Priority::Interactive), SendClass::Input);
    }

    /// The phone roams from one TURN allocation to another and announces its
    /// new relayed address. The Mac's route to the old one is dead, not a
    /// direct route: the phone's first datagram from the new relay takes the
    /// route at once, not after the 1 s guard that keeps relayed copies off a
    /// direct route that still delivers. (Holding the dead route stalled the
    /// Mac's output about 1 s on such a roam: the CI flake of
    /// `wireguard_roam_with_udp_blocked_takes_a_fresh_turn_tls_allocation`.)
    #[tokio::test]
    async fn a_route_to_the_peers_retired_relayed_address_gives_way_to_its_new_one() {
        let old: SocketAddr = "203.0.113.7:50000".parse().unwrap();
        let new: SocketAddr = "203.0.113.9:50002".parse().unwrap();
        let lan = "192.168.1.20:41000".to_owned();
        let (reach_out, _reaches) = mpsc::unbounded_channel();
        let (_control, control) = mpsc::unbounded_channel();
        let mut underlay = HybridUnderlay::new(
            UnderlaySpec {
                socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
                peer_endpoints: &[old.to_string(), lan.clone()],
                peer_relayed: &[old.to_string()],
                peer_relayed_tls: &[old.to_string()],
                peer_version: WG_VERSION,
                turn: None,
                reach_out,
                path: watch::channel(LinkPath::NoPath).0,
                control,
                relay_shared: Default::default(),
            },
            &DialOptions::default(),
        );
        let udp_from = |addr| Origin { path: UDP_PATH, addr: Some(addr) };
        underlay.authenticated(udp_from(old));
        assert_eq!(underlay.direct, Some(Route { carrier: Carrier::Udp, addr: old }));
        underlay.apply(Control::PeerEndpoints {
            endpoints: vec![new.to_string(), lan],
            relayed: vec![new.to_string()],
            relayed_tls: vec![new.to_string()],
        });
        underlay.authenticated(udp_from(new));
        assert_eq!(underlay.direct, Some(Route { carrier: Carrier::Udp, addr: new }));
    }

    /// The peer's datagrams come from a direct address no announcement named
    /// (a NAT whose mapping differs from the STUN answer). Once the selector
    /// holds the relay, only a learned path lets that address win: it is
    /// probed, it answers, and the selector moves direct.
    #[tokio::test]
    async fn a_direct_address_learned_from_arrivals_wins_over_the_held_relay() {
        let relayed: SocketAddr = "203.0.113.7:50000".parse().unwrap();
        let mapped: SocketAddr = "198.51.100.20:41000".parse().unwrap();
        let (reach_out, _reaches) = mpsc::unbounded_channel();
        let (_control, control) = mpsc::unbounded_channel();
        let mut underlay = HybridUnderlay::new(
            UnderlaySpec {
                socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
                peer_endpoints: &[relayed.to_string()],
                peer_relayed: &[relayed.to_string()],
                peer_relayed_tls: &[],
                peer_version: WG_VERSION,
                turn: None,
                reach_out,
                path: watch::channel(LinkPath::NoPath).0,
                control,
                relay_shared: Default::default(),
            },
            &DialOptions::default(),
        );
        let answer_all = |underlay: &mut HybridUnderlay, now: Instant| {
            for (path, probe) in underlay.poll_probes(now).pings {
                underlay.on_pong(path, probe, now + Duration::from_millis(5));
            }
        };
        let now = Instant::now();
        answer_all(&mut underlay, now);
        let relay = Route { carrier: Carrier::Udp, addr: relayed };
        assert_eq!(underlay.paths.current(), Some(relay), "the selector holds the relay");
        underlay.authenticated(Origin { path: UDP_PATH, addr: Some(mapped) });
        answer_all(&mut underlay, now + Duration::from_millis(10));
        assert_eq!(underlay.paths.current(), Some(Route { carrier: Carrier::Udp, addr: mapped }));
    }

    /// The selector holds a learned (peer-reflexive) address and it turns
    /// suspect: datagrams go on every route, the learned one among them, so
    /// a working route that missed one probe still carries the stream.
    #[tokio::test]
    async fn a_suspect_learned_route_still_gets_the_spray() {
        let relayed: SocketAddr = "203.0.113.7:50000".parse().unwrap();
        let peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let mapped = peer.local_addr().unwrap();
        let (reach_out, _reaches) = mpsc::unbounded_channel();
        let (_control, control) = mpsc::unbounded_channel();
        let mut underlay = HybridUnderlay::new(
            UnderlaySpec {
                socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
                peer_endpoints: &[relayed.to_string()],
                peer_relayed: &[relayed.to_string()],
                peer_relayed_tls: &[],
                peer_version: WG_VERSION,
                turn: None,
                reach_out,
                path: watch::channel(LinkPath::NoPath).0,
                control,
                relay_shared: Default::default(),
            },
            &DialOptions::default(),
        );
        let start = Instant::now();
        underlay.authenticated(Origin { path: UDP_PATH, addr: Some(mapped) });
        for (path, probe) in underlay.poll_probes(start).pings {
            underlay.on_pong(path, probe, start + Duration::from_millis(1));
        }
        let learned = Route { carrier: Carrier::Udp, addr: mapped };
        assert_eq!(underlay.paths.current(), Some(learned));
        // Sent on, nothing back, the probe unanswered: suspect.
        underlay.paths.sent(learned, start);
        let mut at = start;
        while !underlay.paths.suspect() && at < start + Duration::from_secs(2) {
            at += Duration::from_millis(20);
            let _ = underlay.poll_probes(at);
        }
        assert!(underlay.paths.suspect(), "the learned route turns suspect");
        // A new socket's sends would block until the reactor saw it writable.
        underlay.socket.writable().await.unwrap();
        underlay.transmit(b"stream datagram", SendClass::Bulk);
        let mut buffer = [0u8; 64];
        let (len, _) = tokio::time::timeout(Duration::from_secs(1), peer.recv_from(&mut buffer))
            .await
            .expect("the spray reaches the learned address")
            .unwrap();
        assert_eq!(&buffer[..len], b"stream datagram");
    }

    /// The tunnel is told when datagrams leave the route that carried the
    /// session, and again when the selector settles on another one
    /// (`Underlay::take_path_change`): its TCP then resends what is in flight
    /// at once instead of waiting out a timer that backed off while the old
    /// route lost it. The link did not answer the tunnel's question once (the
    /// trait's default says "never"), and a stream whose LAN was cut ran five
    /// seconds behind on a relay that carried datagrams within milliseconds.
    #[tokio::test]
    async fn the_tunnel_is_told_when_the_route_goes_quiet_and_when_it_moves() {
        // "Heard lately" reads the clock: it follows the test's steps.
        tokio::time::pause();
        let relay_peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let relayed = relay_peer.local_addr().unwrap();
        let peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let mapped = peer.local_addr().unwrap();
        let (reach_out, _reaches) = mpsc::unbounded_channel();
        let (_control, control) = mpsc::unbounded_channel();
        let mut underlay = HybridUnderlay::new(
            UnderlaySpec {
                socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
                peer_endpoints: &[relayed.to_string()],
                peer_relayed: &[relayed.to_string()],
                peer_relayed_tls: &[],
                peer_version: WG_VERSION,
                turn: None,
                reach_out,
                path: watch::channel(LinkPath::NoPath).0,
                control,
                relay_shared: Default::default(),
            },
            &DialOptions::default(),
        );
        let start = Instant::now();
        underlay.authenticated(Origin { path: UDP_PATH, addr: Some(mapped) });
        for (path, probe) in underlay.poll_probes(start).pings {
            underlay.on_pong(path, probe, start + Duration::from_millis(1));
        }
        let direct = Route { carrier: Carrier::Udp, addr: mapped };
        let relay = Route { carrier: Carrier::Udp, addr: relayed };
        assert_eq!(underlay.paths.current(), Some(direct));
        underlay.socket.writable().await.unwrap();
        underlay.transmit(b"first", SendClass::Bulk);
        // Finding the first route is a change too; nothing since.
        let _ = underlay.take_path_change();
        underlay.transmit(b"on the live route", SendClass::Bulk);
        assert!(!underlay.take_path_change(), "a send on a live route is no change");
        // Sent on, nothing back, the probe unanswered: suspect.
        underlay.paths.sent(direct, start);
        let mut at = start;
        while !underlay.paths.suspect() && at < start + Duration::from_secs(2) {
            tokio::time::advance(Duration::from_millis(20)).await;
            at += Duration::from_millis(20);
            let _ = underlay.poll_probes(at);
        }
        assert!(underlay.paths.suspect(), "the direct route turns suspect");
        underlay.transmit(b"sprayed", SendClass::Bulk);
        assert!(underlay.take_path_change(), "datagrams left the quiet route for every route");
        underlay.transmit(b"sprayed again", SendClass::Bulk);
        assert!(!underlay.take_path_change(), "told once per change");
        // Only the relayed route answers its probes: the selector moves there.
        let moved = at + Duration::from_secs(30);
        while underlay.paths.current() != Some(relay) && at < moved {
            tokio::time::advance(Duration::from_millis(20)).await;
            at += Duration::from_millis(20);
            for (path, probe) in underlay.poll_probes(at).pings {
                if underlay.paths.route_of(path) == Some(relay) {
                    underlay.on_pong(path, probe, at + Duration::from_millis(5));
                }
            }
        }
        assert_eq!(underlay.paths.current(), Some(relay), "the selector moves to the relayed route");
        underlay.transmit(b"on the relay", SendClass::Bulk);
        assert_eq!(underlay.direct, Some(relay));
        assert!(underlay.take_path_change(), "the route moved");
        assert!(underlay.moved_to_new_route(), "and the tunnel starts over on it");
        assert!(!underlay.take_path_change(), "told once per change");
    }

    /// A blip: the route goes quiet and answers again before the selector
    /// leaves it. The tunnel is told at both ends of it, the second time
    /// with no send of its own (it asks on every pass): what it resent into
    /// the cut goes again as soon as the route is back, not a retransmit
    /// timer later.
    #[tokio::test]
    async fn the_tunnel_is_told_when_a_quiet_route_answers_again() {
        tokio::time::pause();
        let relayed: SocketAddr = "203.0.113.7:50000".parse().unwrap();
        let peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let mapped = peer.local_addr().unwrap();
        let (reach_out, _reaches) = mpsc::unbounded_channel();
        let (_control, control) = mpsc::unbounded_channel();
        let mut underlay = HybridUnderlay::new(
            UnderlaySpec {
                socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
                peer_endpoints: &[relayed.to_string()],
                peer_relayed: &[relayed.to_string()],
                peer_relayed_tls: &[],
                peer_version: WG_VERSION,
                turn: None,
                reach_out,
                path: watch::channel(LinkPath::NoPath).0,
                control,
                relay_shared: Default::default(),
            },
            &DialOptions::default(),
        );
        let start = Instant::now();
        underlay.authenticated(Origin { path: UDP_PATH, addr: Some(mapped) });
        for (path, probe) in underlay.poll_probes(start).pings {
            underlay.on_pong(path, probe, start + Duration::from_millis(1));
        }
        let direct = Route { carrier: Carrier::Udp, addr: mapped };
        assert_eq!(underlay.paths.current(), Some(direct));
        underlay.socket.writable().await.unwrap();
        underlay.transmit(b"first", SendClass::Bulk);
        let _ = underlay.take_path_change();
        underlay.paths.sent(direct, start);
        let mut at = start;
        while !underlay.paths.suspect() && at < start + Duration::from_secs(2) {
            tokio::time::advance(Duration::from_millis(20)).await;
            at += Duration::from_millis(20);
            let _ = underlay.poll_probes(at);
        }
        assert!(underlay.paths.suspect(), "the direct route turns suspect");
        underlay.transmit(b"sprayed", SendClass::Bulk);
        assert!(underlay.take_path_change(), "the route went quiet");
        // The route answers its next probe: alive again, the same route.
        let back = at + Duration::from_secs(2);
        while underlay.paths.suspect() && at < back {
            tokio::time::advance(Duration::from_millis(20)).await;
            at += Duration::from_millis(20);
            for (path, probe) in underlay.poll_probes(at).pings {
                if underlay.paths.route_of(path) == Some(direct) {
                    underlay.on_pong(path, probe, at + Duration::from_millis(1));
                }
            }
        }
        assert_eq!(underlay.paths.current(), Some(direct), "the route is back");
        assert!(underlay.take_path_change(), "the quiet route answers again");
        assert!(!underlay.take_path_change(), "told once per change");
    }

    /// An underlay whose peer offered one relayed address, for the tests of
    /// what the tunnel is told. The channel ends come back so they stay open.
    async fn told_underlay(
        relayed: SocketAddr,
    ) -> (HybridUnderlay, mpsc::UnboundedReceiver<(SocketAddr, Carrier)>, mpsc::UnboundedSender<Control>)
    {
        let (reach_out, reaches) = mpsc::unbounded_channel();
        let (control_tx, control) = mpsc::unbounded_channel();
        let underlay = HybridUnderlay::new(
            UnderlaySpec {
                socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
                peer_endpoints: &[relayed.to_string()],
                peer_relayed: &[relayed.to_string()],
                peer_relayed_tls: &[],
                peer_version: WG_VERSION,
                turn: None,
                reach_out,
                path: watch::channel(LinkPath::NoPath).0,
                control,
                relay_shared: Default::default(),
            },
            &DialOptions::default(),
        );
        (underlay, reaches, control_tx)
    }

    /// Step 20 ms at a time until the chosen route is suspect, with the
    /// session's datagrams still arriving on it at every step and no probe
    /// answered: a probe stuck behind an upload's queue. Returns the probe
    /// that is out on the route.
    async fn suspect_while_delivering(underlay: &mut HybridUnderlay, route: Route) -> (PathId, u64) {
        let origin = Origin { path: UDP_PATH, addr: Some(route.addr) };
        let mut out = None;
        let end = Instant::now() + Duration::from_secs(60);
        while !underlay.paths.suspect() && Instant::now() < end {
            tokio::time::advance(Duration::from_millis(20)).await;
            underlay.authenticated(origin);
            for (path, probe) in underlay.poll_probes(Instant::now()).pings {
                if underlay.paths.route_of(path) == Some(route) {
                    out = Some((path, probe));
                }
            }
        }
        assert!(underlay.paths.suspect(), "a probe out for a silence window makes the route suspect");
        out.expect("a probe went out on the route")
    }

    /// A route turns suspect when one probe's answer takes longer than its
    /// silence window, also while the session's datagrams keep arriving on
    /// it: a probe queued behind an upload at the bottleneck. That is no
    /// route change, and nothing in flight was lost. A report makes the
    /// tunnel's TCP resend what is in flight and start its window over, and
    /// the route was reported twice per late probe (when it turned suspect
    /// and when the answer came), one probe every five seconds.
    #[tokio::test]
    async fn a_late_probe_on_a_route_that_still_delivers_is_no_route_change() {
        tokio::time::pause();
        let peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let mapped = peer.local_addr().unwrap();
        let (mut underlay, _reaches, _control) = told_underlay("203.0.113.7:50000".parse().unwrap()).await;
        let start = Instant::now();
        underlay.authenticated(Origin { path: UDP_PATH, addr: Some(mapped) });
        for (path, probe) in underlay.poll_probes(start).pings {
            underlay.on_pong(path, probe, start + Duration::from_millis(1));
        }
        let route = Route { carrier: Carrier::Udp, addr: mapped };
        assert_eq!(underlay.paths.current(), Some(route));
        underlay.socket.writable().await.unwrap();
        underlay.transmit(b"first", SendClass::Bulk);
        let _ = underlay.take_path_change();

        // The probe's answer is late; the upload's own datagrams are not.
        let (path, probe) = suspect_while_delivering(&mut underlay, route).await;
        underlay.transmit(b"sprayed", SendClass::Bulk);
        assert!(!underlay.take_path_change(), "the suspect route still delivers: no change");
        underlay.on_pong(path, probe, Instant::now());
        assert_eq!(underlay.paths.current(), Some(route), "the late answer came");
        underlay.transmit(b"on the route again", SendClass::Bulk);
        assert!(!underlay.take_path_change(), "the tunnel was told nothing, so nothing ended");

        // The next late probe is a real cut: the route delivers while it
        // turns suspect, then nothing more arrives. The tunnel is told once
        // the route has been silent for its window, with no send of its own.
        let (path, probe) = suspect_while_delivering(&mut underlay, route).await;
        underlay.transmit(b"sprayed", SendClass::Bulk);
        assert!(!underlay.take_path_change(), "still delivering");
        // The tunnel is woken when the route's silence window ends (four
        // round trips, at least 100 ms), not at its next send or timer.
        let wake = underlay.poll_probes(Instant::now()).next.expect("a wake is asked for");
        let wait = wake - Instant::now();
        assert!(
            wait >= Duration::from_millis(100) && wait <= Duration::from_millis(200),
            "woken in {wait:?}"
        );
        tokio::time::advance(wait - Duration::from_millis(1)).await;
        assert!(!underlay.take_path_change(), "a millisecond short of the window is not silence yet");
        tokio::time::advance(Duration::from_millis(1)).await;
        assert!(underlay.take_path_change(), "the suspect route fell silent");
        assert!(underlay.moved_to_new_route(), "datagrams now go on every route");
        assert!(!underlay.take_path_change(), "told once per change");
        underlay.on_pong(path, probe, Instant::now());
        assert_eq!(underlay.paths.current(), Some(route), "the route is back");
        assert!(underlay.take_path_change(), "told of the silence, so told of its end");
        assert!(!underlay.moved_to_new_route(), "the same route answers again: resend, keep the rest");
        assert!(!underlay.take_path_change(), "told once per change");
    }

    /// What only this link's carrier asks of the shared tunnel: repair that
    /// does not read every gap as a loss (small datagrams overtake large
    /// ones on its relayed routes), and, change by change, the restart on
    /// another route. The tunnel's own tests pin that a carrier that does
    /// not ask gets neither.
    #[tokio::test]
    async fn this_carrier_asks_the_tunnel_for_the_reorder_hold_and_names_real_moves() {
        let (mut underlay, _reaches, _control) = told_underlay("127.0.0.1:9".parse().unwrap()).await;
        assert!(underlay.reorders());
        let _ = underlay.take_path_change();
        // The peer's network changed: its datagrams come another way.
        underlay.apply(Control::PeerEndpoints {
            endpoints: Vec::new(),
            relayed: Vec::new(),
            relayed_tls: Vec::new(),
        });
        assert!(underlay.take_path_change());
        assert!(underlay.moved_to_new_route());
        // A report with no move leaves the next answer false.
        underlay.path_changed = true;
        assert!(underlay.take_path_change());
        assert!(!underlay.moved_to_new_route());
    }

    /// A roaming peer announces twice: its host addresses at once, then all
    /// of them once the rest are gathered, by when datagrams already take
    /// the new route. The second lists the route in use, so it is no move
    /// (the tunnel resends and keeps the round trip and window it has just
    /// measured there); an announcement that drops the route's address is.
    #[tokio::test]
    async fn an_announcement_that_still_lists_the_route_in_use_is_no_move() {
        let here: SocketAddr = "192.168.1.20:41000".parse().unwrap();
        let (mut underlay, _reaches, _control) = told_underlay(here).await;
        underlay.authenticated(Origin { path: UDP_PATH, addr: Some(here) });
        assert_eq!(underlay.direct, Some(Route { carrier: Carrier::Udp, addr: here }));
        let _ = underlay.take_path_change();
        let announce = |underlay: &mut HybridUnderlay, endpoints: Vec<String>| {
            underlay.apply(Control::PeerEndpoints {
                endpoints,
                relayed: Vec::new(),
                relayed_tls: Vec::new(),
            });
        };
        announce(&mut underlay, vec![here.to_string(), "203.0.113.9:50002".to_owned()]);
        assert!(underlay.take_path_change(), "what was sent lately goes again");
        assert!(!underlay.moved_to_new_route(), "the route in use is still the peer's");
        announce(&mut underlay, vec!["198.51.100.4:40000".to_owned()]);
        assert!(underlay.take_path_change());
        assert!(underlay.moved_to_new_route(), "the peer left the route's address");
    }

    /// The selector leaves a relayed route that works for a direct one that
    /// answers faster. No route was ever silent, and the tunnel is still
    /// told: datagrams now take another road, and what is in flight on the
    /// old one may arrive after what follows it.
    #[tokio::test]
    async fn the_tunnel_is_told_when_the_route_moves_with_no_silence() {
        tokio::time::pause();
        let relay_peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let relayed = relay_peer.local_addr().unwrap();
        let peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let mapped = peer.local_addr().unwrap();
        let (mut underlay, _reaches, _control) = told_underlay(relayed).await;
        let relay = Route { carrier: Carrier::Udp, addr: relayed };
        let direct = Route { carrier: Carrier::Udp, addr: mapped };
        // Only the relayed route answers at first.
        let start = Instant::now();
        underlay.authenticated(Origin { path: UDP_PATH, addr: Some(relayed) });
        for (path, probe) in underlay.poll_probes(start).pings {
            if underlay.paths.route_of(path) == Some(relay) {
                underlay.on_pong(path, probe, start + Duration::from_millis(40));
            }
        }
        assert_eq!(underlay.paths.current(), Some(relay));
        underlay.socket.writable().await.unwrap();
        underlay.transmit(b"first", SendClass::Bulk);
        let _ = underlay.take_path_change();
        underlay.transmit(b"on the relay", SendClass::Bulk);
        assert!(!underlay.take_path_change(), "a send on a live route is no change");
        // The peer reaches us directly, and from here both routes answer.
        underlay.authenticated(Origin { path: UDP_PATH, addr: Some(mapped) });
        let end = start + Duration::from_secs(120);
        while underlay.paths.current() != Some(direct) && Instant::now() < end {
            tokio::time::advance(Duration::from_millis(20)).await;
            let now = Instant::now();
            underlay.authenticated(Origin { path: UDP_PATH, addr: Some(relayed) });
            for (path, probe) in underlay.poll_probes(now).pings {
                let rtt = match underlay.paths.route_of(path) {
                    Some(route) if route == direct => Duration::from_millis(1),
                    Some(route) if route == relay => Duration::from_millis(40),
                    _ => continue,
                };
                underlay.on_pong(path, probe, now + rtt);
            }
            assert!(!underlay.paths.suspect(), "no route goes quiet in this test");
        }
        assert_eq!(underlay.paths.current(), Some(direct), "the selector moves to the direct route");
        assert!(!underlay.take_path_change(), "nothing changed before a datagram took the new route");
        underlay.transmit(b"on the direct route", SendClass::Bulk);
        assert_eq!(underlay.direct, Some(direct));
        assert!(underlay.take_path_change(), "the route moved");
        assert!(underlay.moved_to_new_route(), "and the tunnel starts over on it");
        assert!(!underlay.take_path_change(), "told once per change");
    }

    /// A Mac on Ethernet and Wi-Fi with Tailscale (the user's laptop: en7
    /// 172.20.21.166 primary, en0 10.88.184.154, utun 100.89.49.105) offered
    /// only its primary address, so a phone on the Wi-Fi or on Tailscale had
    /// no direct route, while WebRTC's host candidates cover every interface.
    /// Every usable IPv4 address is offered, the primary one first.
    #[test]
    fn host_endpoints_cover_every_interface_primary_first() {
        let ip = |text: &str| text.parse::<IpAddr>().unwrap();
        let interfaces = [
            ip("127.0.0.1"),
            ip("10.88.184.154"),
            ip("172.20.21.166"),
            ip("169.254.12.3"),
            ip("100.89.49.105"),
            ip("fe80::1"),
            ip("2001:db8::7"),
            ip("10.88.184.154"),
        ];
        let options = DialOptions::default();
        assert_eq!(
            host_ips(Some(ip("172.20.21.166")), &interfaces, &options),
            vec![ip("172.20.21.166"), ip("10.88.184.154"), ip("100.89.49.105")],
        );
        // Tailscale addresses stay out when CGNAT is excluded; no primary
        // (no default route) still offers the others.
        let no_cgnat = DialOptions { exclude_cgnat: true, ..DialOptions::default() };
        assert_eq!(host_ips(None, &interfaces, &no_cgnat), vec![ip("10.88.184.154"), ip("172.20.21.166")]);
    }

    /// I29: a Mac on the office Wi-Fi and wired into the same /22 offers only
    /// the address its kernel answers that subnet from, so the phone never
    /// probes an address whose answers come from the other one.
    #[test]
    fn a_dual_homed_mac_offers_one_address_per_subnet_the_one_it_answers_from() {
        let ip = |text: &str| text.parse::<IpAddr>().unwrap();
        // Wired en10 .222/22, Wi-Fi en0 .225/22, a tailnet utun /32, another LAN /24.
        let networks = [("172.20.20.222", 22u8), ("172.20.20.225", 22), ("100.70.1.2", 32), ("10.0.0.4", 24)];
        let networks =
            |target: IpAddr| networks.iter().find(|(address, _)| ip(address) == target).map(|(_, p)| *p);
        let ips = vec![ip("172.20.20.222"), ip("172.20.20.225"), ip("100.70.1.2"), ip("10.0.0.4")];
        // The kernel routes the /22 through the wired interface.
        let wired = |target: IpAddr| match target {
            IpAddr::V4(v4) if v4.octets()[..2] == [172, 20] => Some(ip("172.20.20.222")),
            _ => None,
        };
        assert_eq!(
            one_per_subnet(ips.clone(), networks, wired),
            vec![ip("172.20.20.222"), ip("100.70.1.2"), ip("10.0.0.4")],
        );
        // Through the Wi-Fi: that one, in its place.
        let wifi = |_: IpAddr| Some(ip("172.20.20.225"));
        assert_eq!(
            one_per_subnet(ips.clone(), networks, wifi),
            vec![ip("172.20.20.225"), ip("100.70.1.2"), ip("10.0.0.4")],
        );
        // The kernel will not say, or names an address not on the subnet: all stay.
        assert_eq!(one_per_subnet(ips.clone(), networks, |_| None), ips);
        assert_eq!(one_per_subnet(ips.clone(), networks, |_| Some(ip("10.0.0.4"))), ips);
        // The lookup aims at another address in the subnet, never one of ours.
        let asked = std::cell::RefCell::new(Vec::new());
        let _ = one_per_subnet(ips.clone(), networks, |target| {
            asked.borrow_mut().push(target);
            None
        });
        let asked = asked.into_inner();
        assert_eq!(asked.len(), 1);
        assert!(!ips.contains(&asked[0]) && asked[0].to_string().starts_with("172.20."));
    }

    /// The one wildcard socket answers a peer from the address the kernel picks
    /// toward it, which is what `kernel_source_toward` reports.
    #[test]
    fn the_kernel_source_toward_loopback_is_loopback() {
        let loopback: IpAddr = Ipv4Addr::LOCALHOST.into();
        assert_eq!(kernel_source_toward(loopback), Some(loopback));
    }

    /// The answering Mac's first handshake initiation goes out when its tunnel
    /// starts, before the phone has a TURN permission for the Mac (the phone
    /// has not seen `wg-resp` yet), so the phone's TURN server drops it. Behind
    /// a NAT whose mapping depends on the destination (the office NAT: one
    /// port toward the STUN server, another toward the relay), the phone's
    /// own initiation goes to the Mac's announced reflexive address and is
    /// dropped too. Nothing then reaches either side until boringtun's next
    /// initiation 5 s later: every TURN link came up in 5.1 to 6.1 s, right
    /// after the Mac logged `HANDSHAKE(REKEY_TIMEOUT)`. An unanswered
    /// initiation is sent again within the first seconds, until the peer
    /// answers.
    #[tokio::test(start_paused = true)]
    async fn an_unanswered_handshake_initiation_is_repeated_until_the_peer_answers() {
        // A plain socket: its reads see what loopback delivered at once
        // (a tokio socket's `try_recv` waits for the reactor to see it).
        let peer = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
        peer.set_nonblocking(true).unwrap();
        let relayed = peer.local_addr().unwrap();
        let (reach_out, _reaches) = mpsc::unbounded_channel();
        let (_control, control) = mpsc::unbounded_channel();
        let mut underlay = HybridUnderlay::new(
            UnderlaySpec {
                socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
                peer_endpoints: &[relayed.to_string()],
                peer_relayed: &[relayed.to_string()],
                peer_relayed_tls: &[],
                peer_version: WG_VERSION,
                turn: None,
                reach_out,
                path: watch::channel(LinkPath::NoPath).0,
                control,
                relay_shared: Default::default(),
            },
            &DialOptions::default(),
        );
        let mut initiation = vec![0u8; cmux_transport::classify::WG_INITIATION_LEN];
        initiation[0] = 1;
        let copies = |peer: &std::net::UdpSocket| {
            let mut buffer = [0u8; 256];
            std::iter::from_fn(|| peer.recv(&mut buffer).ok()).count()
        };
        underlay.send(&initiation);
        // Short of boringtun's own retry (REKEY_TIMEOUT, 5 s).
        drive(&mut underlay, Duration::from_millis(4500)).await;
        assert!(copies(&peer) >= 3, "the initiation went out once and was never repeated");
        // Answered: no more copies.
        underlay.send(&initiation);
        underlay.authenticated(Origin { path: UDP_PATH, addr: Some(relayed) });
        let _ = copies(&peer);
        drive(&mut underlay, Duration::from_millis(4500)).await;
        assert_eq!(copies(&peer), 0, "an answered initiation was repeated");
    }

    /// Poll the underlay's receive side (which runs its timers) for `wait`.
    async fn drive(underlay: &mut HybridUnderlay, wait: Duration) {
        let mut buffer = vec![0u8; 2048];
        let receive = std::future::poll_fn(|cx| underlay.poll_recv(cx, &mut buffer));
        let _ = tokio::time::timeout(wait, receive).await;
    }

    /// The phone roams to a new TURN allocation, and the Mac replays only
    /// the newest of what it sent recently that fits [`REPLAY_BYTES`],
    /// oldest first. What went into the dead route is the newest, and a
    /// whole replay overflowed the TURN server's relay socket (8 to 18 of
    /// its datagrams dropped in every round; Linux caps buffers at
    /// `rmem_max`, about 208 KB), which drops what arrives last: the
    /// datagram TCP inside the tunnel was missing, so it waited out its 1 s
    /// retransmission (the `stalled 1.0s` flake of
    /// `wireguard_roam_with_udp_blocked_takes_a_fresh_turn_tls_allocation`).
    /// Newest first instead would lose the newest in the TURN carrier's
    /// queue, which drops from the front.
    #[tokio::test]
    async fn a_roam_replays_the_newest_datagrams_that_fit_oldest_first() {
        let old_relay = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let new_relay = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let (old, new) = (old_relay.local_addr().unwrap(), new_relay.local_addr().unwrap());
        let (reach_out, _reaches) = mpsc::unbounded_channel();
        let (_control, control) = mpsc::unbounded_channel();
        let mut underlay = HybridUnderlay::new(
            UnderlaySpec {
                socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
                peer_endpoints: &[old.to_string()],
                peer_relayed: &[old.to_string()],
                peer_relayed_tls: &[old.to_string()],
                peer_version: WG_VERSION,
                turn: None,
                reach_out,
                path: watch::channel(LinkPath::NoPath).0,
                control,
                relay_shared: Default::default(),
            },
            &DialOptions::default(),
        );
        // A socket the runtime has not seen writable yet refuses `try_send_to`.
        underlay.socket.writable().await.unwrap();
        let udp_from = |addr| Origin { path: UDP_PATH, addr: Some(addr) };
        underlay.authenticated(udp_from(old));
        // Recent WireGuard data, each datagram distinct (its fifth byte),
        // more than a replay sends.
        const SIZE: usize = 1200;
        const SENT: u8 = 100;
        for n in 0..SENT {
            let mut datagram = vec![n; SIZE];
            datagram[..4].copy_from_slice(&[4, 0, 0, 0]);
            underlay.send(&datagram);
        }
        // The roam: the phone's network changed, its first datagram comes
        // from the new relay, then it announces that relay.
        underlay.apply(Control::PeerEndpoints {
            endpoints: Vec::new(),
            relayed: Vec::new(),
            relayed_tls: Vec::new(),
        });
        underlay.authenticated(udp_from(new));
        assert_eq!(underlay.direct, Some(Route { carrier: Carrier::Udp, addr: new }));
        underlay.apply(Control::PeerEndpoints {
            endpoints: vec![new.to_string()],
            relayed: vec![new.to_string()],
            relayed_tls: vec![new.to_string()],
        });
        let mut order = Vec::new();
        let mut buffer = [0u8; 2048];
        while let Ok(Ok((len, _))) =
            tokio::time::timeout(Duration::from_millis(200), new_relay.recv_from(&mut buffer)).await
        {
            if len == SIZE {
                order.push(buffer[4]);
            }
        }
        // The first replay on the new route (the route change's).
        let Some(&first) = order.first() else { panic!("nothing reached the new route") };
        let replay: Vec<u8> =
            order.iter().copied().take_while(|&n| n != SENT - 1).chain([SENT - 1]).collect();
        assert_eq!(replay, (first..SENT).collect::<Vec<_>>(), "the newest, oldest first: {order:?}");
        assert!(replay.len() * SIZE <= REPLAY_BYTES, "{} bytes replayed at once", replay.len() * SIZE);
        assert!(replay.len() * SIZE + SIZE > REPLAY_BYTES, "as many as fit: {replay:?}");
    }

    /// The roam's new TURN allocation can get the old one's relayed address
    /// (the server handed the port out again). A `reach` naming it then
    /// confirms the route: it is not one sent before the change. Ignored,
    /// the phone stayed unconfirmed for the rest of the roam (the flake's
    /// `no roam_turn`, about 1 round in 100 with the test server's 100 relay
    /// ports).
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_new_allocation_on_the_old_relayed_address_is_confirmed() {
        let turn = crate::testing::TestTurn::start().await;
        let options = DialOptions {
            ice_servers: vec![turn.ice.clone()],
            turn_tls_roots: Some(std::sync::Arc::clone(&turn.roots)),
            include_loopback: true,
            ..DialOptions::default()
        };
        let first = TurnCarrier::allocate(&options).await.expect("a TURN allocation");
        let relayed = first.relayed;
        let mut second = TurnCarrier::allocate(&options).await.expect("a second TURN allocation");
        second.relayed = relayed;
        let mac: SocketAddr = "127.0.0.1:9".parse().unwrap();
        let (reach_out, _reaches) = mpsc::unbounded_channel();
        let (_control, control) = mpsc::unbounded_channel();
        let mut underlay = HybridUnderlay::new(
            UnderlaySpec {
                socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
                peer_endpoints: &[mac.to_string()],
                peer_relayed: &[],
                peer_relayed_tls: &[],
                peer_version: WG_VERSION,
                turn: Some(first),
                reach_out,
                path: watch::channel(LinkPath::NoPath).0,
                control,
                relay_shared: Default::default(),
            },
            &options,
        );
        underlay.authenticated(Origin { path: TURN_PATH, addr: Some(mac) });
        assert_eq!(underlay.direct, Some(Route { carrier: Carrier::Turn, addr: mac }));
        underlay.apply(Control::Turn(second));
        assert!(!underlay.confirmed);
        underlay.apply(Control::Reached { from: Some(relayed), via_turn: false });
        assert!(underlay.confirmed, "a reach naming the new allocation confirms the route");
    }

    /// A local STUN server that answers every binding request with the
    /// sender's address.
    async fn answering_stun() -> SocketAddr {
        let server = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let addr = server.local_addr().unwrap();
        tokio::spawn(async move {
            let mut buffer = [0u8; 1500];
            while let Ok((len, from)) = server.recv_from(&mut buffer).await {
                if len < 20 {
                    continue;
                }
                let mut transaction = [0u8; 12];
                transaction.copy_from_slice(&buffer[8..20]);
                let reply = cmux_transport::stun::binding_success(transaction, from);
                let _ = server.send_to(&reply, from).await;
            }
        });
        addr
    }

    /// Cloudflare lists STUN on 3478 and on 53, and many cellular networks
    /// answer port 53 themselves (their DNS) or drop it. One silent server
    /// must not hold every dial and every roam for the whole STUN wait: once
    /// one answered, the others get a short grace.
    #[tokio::test]
    async fn a_silent_stun_server_does_not_hold_the_gather() {
        let answering = answering_stun().await;
        // Nothing listens there: no answer ever comes.
        let silent = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let silent_addr = silent.local_addr().unwrap();
        let options = DialOptions {
            include_loopback: true,
            ice_servers: vec![crate::api::IceServer {
                urls: vec![format!("stun:{answering}"), format!("stun:{silent_addr}")],
                username: None,
                credential: None,
            }],
            ..DialOptions::default()
        };
        let socket = bind_udp().unwrap();
        let started = Instant::now();
        let gathered = gather_endpoints(&socket, &options, None).await;
        let took = started.elapsed();
        assert_eq!(gathered.answered, 1, "{gathered:?}");
        assert!(took < Duration::from_millis(600), "gathering waited {took:?} for a silent STUN server");
        drop(silent);
    }

    /// The gather and the TURN allocation a dial (or a Mac's answer) runs
    /// side by side, as the dialers do.
    async fn gather_beside_turn(
        options: &DialOptions,
        eager: bool,
    ) -> (Gathered, Option<TurnCarrier>, Duration) {
        let socket = bind_udp().unwrap();
        let (stun_side, turn_side) = stun_turn_link();
        let started = Instant::now();
        let (gathered, turn) = tokio::join!(
            gather_endpoints(&socket, options, Some(stun_side)),
            turn_beside(options, eager, turn_side)
        );
        (gathered, turn.carrier, started.elapsed())
    }

    /// A network that drops UDP (a hotel, a guest network): STUN never
    /// answers and UDP to the TURN server goes nowhere. The dial must not
    /// wait out the STUN wait (1.5 s) nor the TLS stagger and UDP's grace
    /// before TURN over TLS carries it: it used to take about 1.5 s more
    /// than on a network that passes UDP.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_network_that_drops_udp_reaches_turn_over_tls_without_waiting_out_udp() {
        let turn = crate::testing::TestTurn::start().await;
        turn.set_udp_blocked(true);
        // Nothing listens there: no STUN answer ever comes.
        let silent = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let mut ice = turn.ice.clone();
        ice.urls.push(format!("stun:{}", silent.local_addr().unwrap()));
        let options = DialOptions {
            ice_servers: vec![ice],
            turn_tls_roots: Some(std::sync::Arc::clone(&turn.roots)),
            include_loopback: true,
            ..DialOptions::default()
        };
        for eager in [true, false] {
            let (gathered, carrier, took) = gather_beside_turn(&options, eager).await;
            let carrier = carrier.expect("a TURN allocation over TLS");
            assert!(carrier.transport.is_stream(), "eager {eager}: {:?}", carrier.transport);
            assert!(gathered.udp_looks_blocked(), "eager {eager}: {gathered:?}");
            // STUN_SILENT plus a loopback TLS allocation; the old order took
            // STUN_WAIT (1.5 s) at least.
            assert!(took < Duration::from_millis(900), "eager {eager}: UDP held the dial {took:?}");
        }
        drop(silent);
    }

    /// Where STUN answers, nothing changes: the allocation stays on UDP and
    /// no TLS connection opens; a Mac (not eager) takes no allocation.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_network_that_answers_stun_opens_no_tls_connection() {
        let turn = crate::testing::TestTurn::start().await;
        let answering = answering_stun().await;
        let mut ice = turn.ice.clone();
        ice.urls.push(format!("stun:{answering}"));
        let options = DialOptions {
            ice_servers: vec![ice],
            turn_tls_roots: Some(std::sync::Arc::clone(&turn.roots)),
            include_loopback: true,
            ..DialOptions::default()
        };
        let (gathered, carrier, _) = gather_beside_turn(&options, true).await;
        assert_eq!(gathered.answered, 1, "{gathered:?}");
        let carrier = carrier.expect("a TURN allocation over UDP");
        assert!(!carrier.transport.is_stream(), "{:?}", carrier.transport);
        let (gathered, carrier, _) = gather_beside_turn(&options, false).await;
        assert_eq!(gathered.answered, 1, "{gathered:?}");
        assert!(carrier.is_none(), "a Mac whose STUN answered took an allocation");
        assert_eq!(turn.stream_connections(), 0, "a network that passes UDP opened a TLS connection");
    }

    #[test]
    fn no_stun_answer_means_udp_looks_blocked() {
        let stun: SocketAddr = "198.51.100.1:3478".parse().unwrap();
        let blocked = Gathered { endpoints: vec!["192.168.1.2:4000".into()], stun: vec![stun], answered: 0 };
        assert!(blocked.udp_looks_blocked());
        assert!(!Gathered { answered: 1, ..blocked }.udp_looks_blocked());
        // No STUN server asked (tests, LAN only): no evidence either way.
        assert!(!Gathered { endpoints: Vec::new(), stun: Vec::new(), answered: 0 }.udp_looks_blocked());
    }
}
