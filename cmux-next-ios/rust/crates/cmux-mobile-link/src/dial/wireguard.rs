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

use super::relay::{RELAY_PEER, RelayCarrier, RelayEndpoint};
use super::turn::{Allocated, TurnCarrier, TurnTransport};
use super::{
    DialError, DialFuture, DialOptions, Dialed, Dialer, LinkPath, SessionEvents, TransportKind, UltraSetting,
};
use crate::api::stun_servers;
use crate::class_queue::{SendClass, send_class};
use crate::signaling::{
    RELAY_FIRST, RELAY_NOW, RELAY_READY, SessionEvent, SignalEnvelope, SignalPayload, SignalingClient,
    WG_REACH_VERSION, WG_VERSION,
};
use crate::timing::Timeline;

#[path = "hop.rs"]
mod hop;
use hop::HopCarrier;
pub use hop::HopSender;
pub use roam::{hop_sender, hop_stats};

pub fn missing_turn(options: &DialOptions) -> Option<&'static str> {
    if hop::configured(options) { None } else { super::turn::missing_turn(options) }
}

#[path = "wireguard_roam.rs"]
mod roam;
use roam::{Control, Session};
#[path = "wireguard_dormant.rs"]
pub mod dormant;
#[path = "wireguard_multipath.rs"]
pub mod multipath;
#[path = "wireguard_paths.rs"]
mod paths;
#[path = "wireguard_reply_source.rs"]
mod reply_source;
pub use super::turn::{FAST_FAILOVER_ENV, fast_failover, set_fast_failover};
pub use multipath::{InterfaceKind, NetInterface, set_cellular_assist, set_interfaces};
pub use paths::{app_backgrounded, set_app_backgrounded};
#[cfg(feature = "testing")]
#[doc(hidden)]
pub use roam::RoamMessage;
use roam::apply_multipath_to_live_sessions;
pub use roam::{
    network_changed, portmap_use, rehome, relay_hold_port, resume_session, roam_timeline, route_destinations,
};
#[doc(hidden)]
pub use roam::{
    relay_held, roam_session, session_endpoints, simulate_blackout, simulate_network_loss,
    simulate_relay_loss, simulate_turn_loss,
};

/// The link's TCP port inside the tunnel (PROTOCOL.md).
pub const LINK_PORT: u16 = 7420;
/// Overlay UDP port of the link's liveness datagrams (its pings and pongs,
/// [`crate::link::LivenessDatagrams`]), next to the link's 7420, roaming's
/// 7421 and the media lane's 7422. 7424 is taken by the terminal viewport
/// diffs (lane ios-terminal-projection-parity, settled 2026-11-22).
pub const LIVENESS_PORT: u16 = 7423;
/// Liveness and class datagrams queued to the tunnel before new ones drop:
/// a 3.5 KB screen state is three datagrams, sent twice.
const LIVENESS_QUEUE: usize = 512;

/// Whether this side lists [`crate::classes::CLASSES_LANE`]: on unless
/// `CMUX_LINK_CLASSES=off` (benches measure the stream-only baseline with it).
fn classes_offered() -> bool {
    std::env::var("CMUX_LINK_CLASSES").map_or(true, |value| value != "off")
}

/// At most this many class 0 datagrams a second are copied onto a second
/// live path (RFD 0229 Next 2): fast typing and its echo are well under it,
/// a bulk download's TCP ACKs (also small) are capped there, so a relay
/// carries a few KB/s at most.
const INPUT_COPY_PER_SECOND: u32 = 120;

/// Copies of class 0 datagrams onto a second live path, beside the
/// selected one: on unless `CMUX_LINK_INPUT_COPY=off`.
struct InputCopy {
    enabled: bool,
    window: Option<Instant>,
    in_window: u32,
    copies: u64,
}

impl InputCopy {
    fn new() -> Self {
        Self {
            enabled: std::env::var("CMUX_LINK_INPUT_COPY").map_or(true, |value| value != "off"),
            window: None,
            in_window: 0,
            copies: 0,
        }
    }

    /// Whether one more copy fits this second's budget.
    fn take(&mut self, now: Instant) -> bool {
        if !self.enabled {
            return false;
        }
        if self.window.is_none_or(|at| now.duration_since(at) >= Duration::from_secs(1)) {
            self.window = Some(now);
            self.in_window = 0;
        }
        if self.in_window >= INPUT_COPY_PER_SECOND {
            return false;
        }
        self.in_window += 1;
        self.copies += 1;
        true
    }
}

/// Whether this side lists [`crate::classes::SCREEN_LANE`] beside `classes`:
/// on unless `CMUX_LINK_SCREEN=off` (benches measure the plain class path).
fn screen_offered() -> bool {
    classes_offered() && std::env::var("CMUX_LINK_SCREEN").map_or(true, |value| value != "off")
}

/// This side's class lanes, as both dial sides offer and agree them.
fn class_offer() -> crate::classes::ClassLanes {
    crate::classes::ClassLanes::offer(classes_offered(), screen_offered())
}

/// Bind the liveness port and carry its datagrams to and from the link:
/// to `peer_ip` only, in the tunnel's interactive class (ahead of the
/// link's TCP), and only datagrams from `peer_ip` back. `None` when the
/// port cannot be bound: the link's pings stay in its stream. With
/// `classes` (both sides listed [`crate::classes::CLASSES_LANE`]) the port
/// carries class datagrams too, queued in the interactive class like any
/// datagram (Ultra Mode's repair applies to them; pings skip it).
async fn open_liveness(
    net: &WgNet,
    peer_ip: Ipv4Addr,
    peer_listening: bool,
    classes: bool,
    screen: bool,
) -> Option<crate::link::LivenessDatagrams> {
    let mut socket = match net.bind_datagram(LIVENESS_PORT).await {
        Ok(socket) => socket,
        Err(error) => {
            tracing::info!(%error, "no liveness datagrams on this tunnel; pings stay in the stream");
            return None;
        }
    };
    let peer = SocketAddr::new(IpAddr::V4(peer_ip), LIVENESS_PORT);
    let (outgoing, mut out) = mpsc::channel::<Vec<u8>>(LIVENESS_QUEUE);
    let (inbound, incoming) = mpsc::channel(LIVENESS_QUEUE);
    tokio::spawn(async move {
        loop {
            tokio::select! {
                datagram = out.recv() => {
                    // The link closed.
                    let Some(datagram) = datagram else { return };
                    let class = match datagram.first() {
                        Some(&crate::classes::DATAGRAM_CLASS) => Some(cmux_wg::Priority::Interactive),
                        // Screen updates and their acknowledgements go ahead of
                        // every other datagram, the keys' class included.
                        Some(&crate::classes::DATAGRAM_SCREEN | &crate::classes::DATAGRAM_SCREEN_ACK) => {
                            Some(cmux_wg::Priority::Screen)
                        }
                        _ => None,
                    };
                    let sent = if let Some(class) = class {
                        socket.send_to(&datagram, peer, class).await
                    } else {
                        let answer = crate::link::is_liveness_answer(&datagram);
                        socket.send_liveness(&datagram, peer, answer).await
                    };
                    if let Err(cmux_wg::WgError::Shutdown) = sent {
                        return;
                    }
                }
                received = socket.recv_from() => {
                    // The tunnel is gone.
                    let Some((payload, from)) = received else { return };
                    if from.ip() == peer.ip() {
                        // Unreliable by design: a reader behind drops one.
                        let _ = inbound.try_send(payload);
                    }
                }
            }
        }
    });
    Some(crate::link::LivenessDatagrams { outgoing, incoming, peer_listening, classes, screen })
}

/// How long the input lane's second connection may take before input stays
/// on the main stream.
const LANE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);
/// How long the Mac takes the next connection on a link's listener as that
/// link's input lane: past the phone's own [`LANE_TIMEOUT`] by a slow round
/// trip, so a lane the phone opened in time is never taken for a resumed
/// link (which ends the live link it belongs to). The wait also ends as
/// soon as the link is gone ([`accept_lane`]).
const HOST_LANE_WAIT: std::time::Duration = std::time::Duration::from_secs(12);

/// Whether this tunnel's links take the input lane (a second TCP stream to
/// the link port): only when both sides offered it and the link is not the
/// reliable one. A reliable link's Mac never takes a lane (its answer drops
/// it, and its listener serves resumes at once), so a lane the phone opened
/// reached that listener as a resumed carrier and ended the live link it
/// belonged to ("peer closed the link" 0.06 s into a fresh reliable link,
/// 2026-11-27: `wireguard_reliable_link_resumes_over_a_new_transport` failed
/// 3 runs of 6 on main). Both sides decide it from the same offers.
pub(super) fn tunnel_input_lane(options: &DialOptions, peer_lanes: &[String], reliable: bool) -> bool {
    !reliable && super::input_lane_agreed(options, peer_lanes)
}

/// Mac: the next connection on `listener` is the input lane of the link that
/// holds `lane`'s receiver, while that link still waits for it. Returns
/// false when the listener closed. Pairing is by order (the phone opens the
/// lane right after the main stream), so the wait ends when the link ends:
/// what comes after it (the phone resuming the tunnel) is a resumed link,
/// not a lane for a link that is gone (2026-11-25: a resume taken for a
/// dead link's lane, and a late lane taken for a resume, lost the input of
/// a phone racing a fresh dial against a dormant resume).
pub(super) async fn accept_lane(
    listener: &mut cmux_wg::WgListener,
    mut lane: oneshot::Sender<Box<dyn super::LinkStream>>,
    what: &str,
) -> bool {
    let accepted = tokio::select! {
        accepted = tokio::time::timeout(HOST_LANE_WAIT, listener.accept()) => Some(accepted),
        () = lane.closed() => None,
    };
    match accepted {
        Some(Ok(Some(stream))) => {
            let _ = lane.send(Box::new(stream) as Box<dyn super::LinkStream>);
            true
        }
        Some(Ok(None)) => false,
        Some(Err(_)) => {
            tracing::info!(link = what, "input lane was not opened in time");
            true
        }
        None => {
            tracing::info!(link = what, "the link ended before its input lane opened");
            true
        }
    }
}

/// Phone: open the input lane, unless the link it is for is gone first (its
/// receiver dropped: the link closed, or a hedged dial it belonged to lost).
/// A lane opened for a link that is gone reaches the Mac as a resumed link
/// or as the lane of the next one.
pub(super) fn open_lane(
    net: Arc<WgNet>,
    link_addr: SocketAddr,
) -> oneshot::Receiver<Box<dyn super::LinkStream>> {
    let (mut tx, rx) = oneshot::channel();
    tokio::spawn(async move {
        let connected = tokio::select! {
            connected = tokio::time::timeout(LANE_TIMEOUT, net.connect(link_addr)) => connected,
            () = tx.closed() => return,
        };
        match connected {
            Ok(Ok(stream)) => {
                let _ = tx.send(Box::new(stream) as Box<dyn super::LinkStream>);
            }
            Ok(Err(error)) => tracing::info!(%error, "input lane did not connect"),
            Err(_) => tracing::info!("input lane did not connect in time"),
        }
    });
    rx
}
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
/// (`link::KEEPALIVE_TIMEOUT`, 45 s), so a route that dies in both
/// directions recovers on TURN before the link gives up.
const DIRECT_STALE: Duration = Duration::from_secs(14);
const STUN_WAIT: Duration = Duration::from_millis(1500);

/// Measurement only: answer as before the answer trickled its endpoints
/// (wg-resp waits out the STUN gather, up to [`STUN_WAIT`]). Off by
/// default; tests turn it on for their baseline.
static ANSWER_AFTER_GATHER: AtomicBool = AtomicBool::new(false);

/// Measurement only (see [`ANSWER_AFTER_GATHER`]).
pub fn set_answer_after_gather(on: bool) {
    ANSWER_AFTER_GATHER.store(on, Ordering::Relaxed);
}

/// Whether an answer sends `wg-resp` with its host endpoints at once and
/// announces its reflexive (and TURN) endpoints after it, through the
/// roaming messages (`wg-endpoints` and the in-tunnel announcement, resent
/// until acknowledged). A version-2 peer reads those; an older one, or a
/// side with no plain UDP (whose only endpoint is its TURN address), gets
/// the answer after the gather, as before.
fn answer_trickles(options: &DialOptions, peer_version: u32) -> bool {
    peer_version >= WG_REACH_VERSION && !no_plain_udp(options) && !ANSWER_AFTER_GATHER.load(Ordering::Relaxed)
}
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
    /// True while STUN was asked and nothing answered in [`STUN_SILENT`],
    /// or from the start when this network was found UDP-silent before
    /// ([`super::udp_memory`]) until STUN answers.
    udp_silent: watch::Sender<bool>,
    /// The network epoch the link was made in ([`super::udp_memory::epoch`]).
    epoch: u64,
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
///
/// On a network an earlier dial found UDP-silent, the link starts silent:
/// the allocation takes TCP or TLS as soon as it has it instead of giving
/// UDP [`STUN_SILENT`] first (STUN is still asked, and its answer clears it).
/// Only a dial with [`DialOptions::remember_udp`] (`remember`) reads the mark.
fn stun_turn_link(remember: bool) -> (StunSide, TurnSide) {
    let epoch = super::udp_memory::epoch();
    let silent = remember && super::udp_memory::udp_silent_here();
    let (silent_tx, silent_rx) = watch::channel(silent);
    let (ready_tx, ready_rx) = watch::channel(false);
    (
        StunSide { udp_silent: silent_tx, epoch, stream_ready: ready_rx },
        TurnSide { udp_silent: silent_rx, stream_ready: ready_tx },
    )
}

/// What this dial's gather taught about UDP on its network
/// ([`super::udp_memory`]): STUN asked and unanswered, with no TURN over UDP
/// either, marks it UDP-silent for the next dial; any UDP answer clears it.
fn remember_udp(options: &DialOptions, epoch: u64, gathered: &Gathered, turn: Option<&TurnCarrier>) {
    if !options.remember_udp {
        return;
    }
    let turn_over_udp = turn.is_some_and(|turn| !turn.transport.is_stream());
    if gathered.answered > 0 || turn_over_udp {
        super::udp_memory::udp_answered(epoch);
    } else if gathered.udp_looks_blocked() {
        super::udp_memory::udp_was_silent(epoch);
    }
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

/// The TURN allocation beside a [`StunClock`]: at once when `eager`, its
/// TCP or TLS attempt too (relay first, as the dial wants a relayed path
/// ready whatever UDP does), else only once UDP looks blocked. It tells the
/// clock when it took a TCP or TLS carrier.
async fn turn_beside(options: &DialOptions, eager: bool, side: TurnSide) -> Allocated {
    turn_beside_keeping(options, eager, side, None).await
}

/// [`turn_beside`], keeping in `late` (when given) each attempt that ran
/// past its bound, so a grant landing after the wait can still be taken.
async fn turn_beside_keeping(
    options: &DialOptions,
    eager: bool,
    side: TurnSide,
    late: Option<&super::turn::LateTurn>,
) -> Allocated {
    let TurnSide { mut udp_silent, stream_ready } = side;
    if !eager && udp_silent.wait_for(|silent| *silent).await.map(|_| ()).is_err() {
        // The STUN wait ended without UDP looking blocked.
        return Allocated::default();
    }
    let turn = TurnCarrier::allocate_with(options, Some(udp_silent), eager, late).await;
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

/// A dial's TURN allocation, started before the dial: a redial
/// ([`super::connect_after`]) starts it as the signaling reconnect starts,
/// and a cold dial as soon as `/v1/ice` answers, beside the signaling
/// socket's open ([`super::connect_with_early_turn`]), so the allocation's
/// round trips overlap the socket's instead of following them. Nothing is
/// held before the dial's ICE servers are known. It is the
/// dial's own allocation ([`turn_beside`], the same path and 437 handling),
/// and the dial takes it with the STUN wait's half of the link. Dropped
/// unused (the reconnect failed, the dial was abandoned or dropped), it
/// aborts the allocation: one under way releases what it opens
/// (`TurnCarrier::allocate_on`), and one done is dropped, which deallocates
/// (Refresh with LIFETIME 0).
pub struct EarlyTurn {
    task: Option<tokio::task::JoinHandle<Allocated>>,
    stun: Option<StunSide>,
}

impl EarlyTurn {
    /// The early allocation for a dial over `kind` on `options` (those the
    /// dial will use, ICE servers included): only a WireGuard dial takes one.
    /// Call it inside a Tokio runtime.
    pub fn for_dial(kind: super::TransportKind, options: &DialOptions) -> Option<Self> {
        (kind == super::TransportKind::WireGuard).then(|| Self::start(options))
    }

    /// Start the allocation `options` ask for (`turn_early_allocated` once
    /// it is in hand).
    pub(crate) fn start(options: &DialOptions) -> Self {
        let (stun, turn_side) = stun_turn_link(options.remember_udp);
        // Debug "relay via cmux only" takes no TURN allocation, early or not.
        let options = effective_options(options).into_owned();
        let task = tokio::spawn(async move {
            let turn = turn_beside(&options, true, turn_side).await;
            if turn.carrier.is_some() {
                options.timeline.mark("turn_early_allocated");
            }
            turn
        });
        Self { task: Some(task), stun: Some(stun) }
    }

    /// An allocation already in hand (a [`super::turn_hold::TurnHold`]'s).
    /// The dial's STUN wait runs on its own: nothing is allocated beside it.
    pub(crate) fn held(carrier: TurnCarrier) -> Self {
        Self {
            task: Some(tokio::spawn(async move { Allocated { carrier: Some(carrier), refusal: None } })),
            stun: None,
        }
    }

    /// The allocation a [`super::turn_hold::TurnHold`] is making, once it
    /// comes; when none comes (it failed, or the hold's allocation was
    /// dropped), the dial allocates itself with `options`, as it would
    /// without a hold.
    pub(crate) fn awaiting(held: oneshot::Receiver<Option<TurnCarrier>>, options: &DialOptions) -> Self {
        let options = options.clone();
        let task = tokio::spawn(async move {
            if let Ok(Some(carrier)) = held.await {
                // The dial took the hold's allocation, made while it waited.
                options.timeline.mark("turn_held");
                return Allocated { carrier: Some(carrier), refusal: None };
            }
            options.timeline.mark("turn_hold_missed");
            let turn = TurnCarrier::allocate_with(&options, None, true, None).await;
            if turn.carrier.is_some() {
                options.timeline.mark("turn_early_allocated");
            }
            turn
        });
        Self { task: Some(task), stun: None }
    }

    #[cfg(test)]
    pub(crate) async fn carrier_for_test(&mut self) -> Option<TurnCarrier> {
        self.carrier().await.carrier
    }

    /// The allocation, once done. Dropped while it waits, `self` still
    /// aborts it.
    async fn carrier(&mut self) -> Allocated {
        let turn = match self.task.as_mut() {
            Some(task) => task.await.unwrap_or_default(),
            None => Allocated::default(),
        };
        self.task = None;
        turn
    }
}

impl std::fmt::Debug for EarlyTurn {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("EarlyTurn").field("taken", &self.task.is_none()).finish()
    }
}

impl Drop for EarlyTurn {
    fn drop(&mut self) {
        if let Some(task) = self.task.take() {
            task.abort();
        }
    }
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
pub(crate) fn bind_udp() -> io::Result<UdpSocket> {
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

/// The reason of the quiet end of an answer that an early `wg-relay` opened and no
/// `wg-init` followed (`dial::answer` sends no bye for it).
pub(super) const EARLY_CUE_STALE: &str = "no wg-init after an early wg-relay";

/// This session's relay, when this side has one and the peer offered it
/// (`relay` in its `wg-init` / `wg-resp`); else the diagnosis says the peer
/// cannot relay.
fn relay_plan(
    options: &DialOptions,
    own_now: bool,
    peer: Option<&str>,
    ticket: Option<String>,
    early: Option<roam::EarlyJoin>,
) -> Option<roam::RelayPlan> {
    let endpoint = relay_endpoint(options)?;
    let Some(peer) = peer else {
        options.diagnosis.relay("peer_cannot", Some(endpoint.host()));
        abort_early(early.as_ref());
        return None;
    };
    let now = own_now || peer == RELAY_NOW;
    // Both sides join as the dial starts only when both said `first` (an older
    // peer says `ready` and keeps the 3 s rule; one with no other path, `now`).
    let first = !now && options.relay_first && peer == RELAY_FIRST;
    // A join begun at the dial's start serves only a side that joins as the tunnel
    // starts; for any other (an older peer: it keeps the 3 s rule) it ends unused.
    let early = early.filter(|_| now || first).map(Arc::new);
    Some(roam::RelayPlan { endpoint, now, first, ticket, early })
}

/// This side's `relay` in its `wg-init` / `wg-resp`: `now` with no other path,
/// else `first` (join as the dial starts) or, as an older build, `ready`.
fn relay_offer(options: &DialOptions, own_now: bool) -> Option<String> {
    options.relay.as_ref().map(|_| {
        (if own_now {
            RELAY_NOW
        } else if options.relay_first {
            RELAY_FIRST
        } else {
            RELAY_READY
        })
        .to_owned()
    })
}

/// This side's relay endpoint, leaving through this dial's egress (the
/// system proxy, "proxy only"): the one every join uses, early or not.
fn relay_endpoint(options: &DialOptions) -> Option<RelayEndpoint> {
    let mut endpoint = options.relay.clone()?;
    endpoint.egress = options.egress.clone();
    Some(crate::peer_relay::endpoint_for(endpoint, &options.relay_choice))
}

/// The phone's peer relay pick for this dial (RFD 0142 T-d, [`crate::peer_relay::pick_for_dial`]),
/// when the host chose none and the switch is on; `None` (nothing timed, the dial as before)
/// otherwise. Only with relay first: the early `wg-relay` cue is how the Mac learns the pick.
async fn picked_relay(
    signaling: &SignalingClient,
    mac: &str,
    options: &DialOptions,
) -> Option<crate::peer_relay::RelayChoice> {
    use crate::peer_relay::{self, RelayChoice};
    if !peer_relay::enabled() || options.relay_choice != RelayChoice::Pop || !options.relay_first {
        return None;
    }
    let pop = options.relay.as_ref()?.base_url.clone();
    let book = signaling.peer_relays();
    let egress = &options.egress;
    let choice = peer_relay::pick_for_dial(
        &book,
        signaling.device_id(),
        mac,
        &pop,
        peer_relay::now_ms(),
        |url| async move { peer_relay::connect_ms(&url, egress, peer_relay::PROBE_CAP).await },
    )
    .await;
    options.timeline.mark("peer_relay_picked");
    match choice {
        RelayChoice::Pop => None,
        peer => {
            tracing::info!(?peer, "peer relay picked for this dial");
            Some(peer)
        }
    }
}

/// The Mac's side: the peer relay the phone's early `wg-relay` named, when this device's own
/// book holds that offer ([`crate::peer_relay::adopt`]) and the host chose none.
fn adopted_relay(
    signaling: &SignalingClient,
    first: &SignalEnvelope,
    options: &DialOptions,
) -> Option<crate::peer_relay::RelayChoice> {
    use crate::peer_relay::{self, RelayChoice};
    let SignalPayload::WgRelay { peer_relay: Some(named) } = &first.payload else {
        return None;
    };
    if options.relay_choice != RelayChoice::Pop {
        return None;
    }
    let book = signaling.peer_relays();
    match peer_relay::adopt(&book, &first.from, signaling.device_id(), Some(named), peer_relay::now_ms()) {
        RelayChoice::Pop => {
            tracing::info!(named, "phone named a peer relay this Mac does not hold; joining the PoP");
            None
        }
        peer => Some(peer),
    }
}

/// Stops a join started on an early ticket that no plan will take.
fn abort_early(early: Option<&roam::EarlyJoin>) {
    if let Some(early) = early {
        early.abort();
    }
}

/// Whether a side with this gather has no way to the peer but the relay:
/// no TURN allocation, and plain UDP not usable on this network (off, or no
/// STUN answer), as the braid carrier rules say ([`cmux_braid_carrier::usable`]).
fn only_the_relay(options: &DialOptions, udp_blocked: bool, turn: Option<&TurnCarrier>) -> bool {
    let facts = cmux_braid_carrier::NetFacts {
        udp_blocked: no_plain_udp(options) || udp_blocked,
        ..cmux_braid_carrier::NetFacts::default()
    };
    let direct = cmux_braid_carrier::Endpoint {
        kind: cmux_braid_carrier::CarrierKind::Udp,
        address: String::new(),
        host: String::new(),
        login: None,
    };
    options.relay.is_some() && turn.is_none() && !cmux_braid_carrier::usable(&direct, facts)
}

/// The answer's gather before `wg-resp` (an older peer, or no plain UDP):
/// host and reflexive endpoints, and the TURN allocation of a Mac whose
/// network answers no STUN (it drops UDP), over TLS when UDP to the server
/// fails too. The allocation starts once STUN has been silent for
/// [`STUN_SILENT`], beside the rest of the STUN wait, not after it.
async fn gather_for_answer(socket: &UdpSocket, options: &DialOptions) -> (Gathered, Option<TurnCarrier>) {
    let (stun_side, turn_side) = stun_turn_link(false);
    let (gathered, allocated) = tokio::join!(
        gather_endpoints(socket, options, Some(stun_side)),
        turn_beside(options, no_plain_udp(options), turn_side)
    );
    if let Some(refusal) = &allocated.refusal {
        tracing::warn!(%refusal, "this Mac's proxy refused TURN over TLS; a phone may not reach it");
    }
    (gathered, allocated.carrier)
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
pub(crate) fn interface_ips() -> Vec<IpAddr> {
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
    for ip in host_ips(primary_local_ip(), &interface_ips(), options) {
        endpoints.push(SocketAddr::new(ip, port));
    }
    endpoints
}

/// The IPv4 addresses of the STUN servers in `options`, all looked up at once: DNS, or the
/// literals they last resolved to when DNS is down (`route_literals`).
async fn resolve_stun(options: &DialOptions) -> Vec<SocketAddr> {
    let servers = stun_servers(&options.ice_servers);
    let lookups = servers.iter().map(|server| options.routes.resolve(server, 3478));
    futures_util::future::join_all(lookups)
        .await
        .into_iter()
        .filter_map(|found| found.ok()?.into_iter().find(SocketAddr::is_ipv4))
        .collect()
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
            cmux_wg::Priority::Interactive | cmux_wg::Priority::Screen => SendClass::Input,
            cmux_wg::Priority::Bulk => SendClass::Bulk,
            cmux_wg::Priority::Media => SendClass::Media,
        },
    }
}

/// A hop/1 port is also an ordinary relayed endpoint for older Macs.
fn hop_address(
    hop: Option<&str>,
    relayed: &[String],
    endpoints: &[String],
    options: &DialOptions,
) -> Option<SocketAddr> {
    if options.block_udp {
        return None;
    }
    hop.filter(|address| endpoints.iter().any(|s| s == address) && relayed.iter().any(|s| s == address))
        .and_then(|s| s.parse::<SocketAddr>().ok())
        .filter(|addr| {
            // Both endpoints send UDP directly to the advertised relay port.
            let ip = addr.ip();
            !(addr.port() == 0
                || ip.is_unspecified()
                || ip.is_multicast()
                || (ip.is_loopback() && !options.include_loopback)
                || (options.exclude_cgnat && super::is_cgnat(ip)))
        })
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
    /// A connected hop/1 leg, identified by its advertised port.
    Hop,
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
        Some(Route { carrier: Carrier::Hop, .. }) => LinkPath::Hop,
        Some(Route { carrier: Carrier::Relay, .. }) => LinkPath::HttpsRelay,
        None => LinkPath::NoPath,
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
/// arrive. The link's old keepalive timeout; what a replay sends is
/// bounded by [`REPLAY_MAX`] and [`REPLAY_BYTES`] whatever the age.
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

/// How long the Mac keeps its own handshake initiations off a relay it just
/// joined, unless something authenticated arrives first. Both sides join at
/// the same moment when the phone dials the relay first (its early `wg-relay`),
/// and the Mac's initiations, sent toward the phone's endpoints since its tunnel
/// started, would cross the phone's in the relay: each side answers the other's
/// and drops the answer to its own (boringtun keeps one handshake state), sends
/// a new one, and the ping-pong runs into the peer's handshake rate limit
/// (cookie replies), after which the repeats, the same messages, never pass.
/// The phone's initiation makes the handshake; the Mac's own repeats go again
/// after this hold if nothing came (a rekey of its own after a rejoin).
const ANSWER_RELAY_INITIATION_HOLD: Duration = Duration::from_millis(300);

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
    socket: multipath::TunnelSocket,
    hop: Option<HopCarrier>,
    hop_sender: Arc<Mutex<Option<HopSender>>>,
    accept_peer_hop: bool,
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
    /// The direct path's peer address, beside `path` ([`super::route_name`]).
    peer: watch::Sender<Option<IpAddr>>,
    /// The peer address plain UDP on the current route goes to (none on
    /// this side's own TURN allocation): which local interface carries the
    /// session ([`route_destinations`]).
    route_to: Arc<watch::Sender<Option<SocketAddr>>>,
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
    /// The network is dark for now (debug and tests, [`Control::Dark`]):
    /// as `blackhole`, but the socket and the TURN allocation stay.
    dark: bool,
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
    /// The route moved (or was lost) since the tunnel last asked
    /// ([`Underlay::take_path_change`]): its TCP then resends what was in
    /// flight at once instead of waiting out a retransmit timer that backed
    /// off while the old route lost it (cmux#39121's resend, which this
    /// underlay never reported, so a Wi-Fi to cell handoff waited ~1.2 s).
    path_changed: bool,
    /// The tunnel's receive task, woken when a control message applied on
    /// the send side brings a new socket or TURN allocation: nothing would
    /// otherwise poll it until a timer fires (the old socket's readiness is
    /// what the task waits on).
    recv_waker: Option<std::task::Waker>,
    /// Our handshake initiation still waiting for an answer.
    handshake_repeat: Option<HandshakeRepeat>,
    /// The Mac just joined the relay: until then (or until anything
    /// authenticated arrives) its own handshake initiations stay off it
    /// ([`ANSWER_RELAY_INITIATION_HOLD`]).
    relay_initiations_after: Option<Instant>,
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
    /// The current direct route went quiet (`Paths::current_quiet`) and what
    /// it swallowed was replayed through the relays.
    quiet_replayed: bool,
    /// What is being sent answers the peer's liveness ping: nothing comes
    /// back for it, so it does not start the route's silence watch.
    answering: bool,
    /// Test support (`DialOptions::impair_inbound`): received datagrams
    /// held until their delivery time, and the timer for the first.
    delayed: std::collections::VecDeque<(Instant, Vec<u8>, Origin)>,
    delay_timer: Option<std::pin::Pin<Box<tokio::time::Sleep>>>,
    /// Asks the session to send the peer its endpoints again through
    /// signaling (`Session::nudge_peer`): our route to the peer's TURN
    /// relayed address went quiet.
    nudge: Option<mpsc::UnboundedSender<()>>,
    /// The second interface: the phone's socket on cell, or the Mac's view
    /// of the phone's metered addresses (`wireguard_multipath.rs`).
    assist: multipath::Assist,
    /// Class 0 copies onto a second live path (RFD 0229 Next 2).
    input_copy: InputCopy,
}

/// Peer-reflexive addresses kept as paths at once (newest win).
const MAX_LEARNED: usize = 4;
const UDP_PATH: PathId = PathId(0);
const TURN_PATH: PathId = PathId(2);
/// Datagrams that came through the hop/1 PoP.
const HOP_PATH: PathId = PathId(5);
/// Datagrams that came through cmux's relay.
const RELAY_PATH: PathId = PathId(3);
// Each receive origin is its own path: `pop_delayed` and `authenticated`
// tell them apart by id.
const _: () = {
    let ids = [UDP_PATH.0, TURN_PATH.0, RELAY_PATH.0, HOP_PATH.0, multipath::SECONDARY_PATH.0];
    let mut i = 0;
    while i < ids.len() {
        let mut j = i + 1;
        while j < ids.len() {
            assert!(ids[i] != ids[j], "two receive origins share a path id");
            j += 1;
        }
        assert!(ids[i] < 16, "receive origins stay below the selector's ids");
        i += 1;
    }
};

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
    route_to: Arc<watch::Sender<Option<SocketAddr>>>,
    control: mpsc::UnboundedReceiver<Control>,
    relay_shared: Arc<roam::RelayShared>,
}

fn addresses(texts: &[String]) -> HashSet<SocketAddr> {
    texts.iter().filter_map(|text| text.parse().ok()).collect()
}

impl HybridUnderlay {
    fn new(spec: UnderlaySpec<'_>, options: &DialOptions) -> Self {
        let mut underlay = Self {
            socket: multipath::TunnelSocket::new(spec.socket),
            hop: None,
            hop_sender: Arc::new(Mutex::new(None)),
            accept_peer_hop: false,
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
            peer_reaches: spec.peer_version >= WG_REACH_VERSION,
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
            route_to: spec.route_to,
            control: spec.control,
            stun: Vec::new(),
            reflexive: None,
            spray_until: None,
            next_spray: None,
            roam: None,
            blackhole: false,
            dark: false,
            sent_to: HashSet::new(),
            recent: std::collections::VecDeque::new(),
            last_replay: None,
            replay_pending: false,
            path_changed: false,
            recv_waker: None,
            handshake_repeat: None,
            relay_initiations_after: None,
            paths: paths::Paths::new(),
            selector_held: false,
            last_udp_source: None,
            last_turn_source: None,
            learned: Vec::new(),
            suspect_replayed: false,
            quiet_replayed: false,
            answering: false,
            delayed: std::collections::VecDeque::new(),
            delay_timer: None,
            nudge: None,
            assist: multipath::Assist::default(),
            input_copy: InputCopy::new(),
        };
        underlay.set_peer_endpoints(spec.peer_endpoints.to_vec());
        underlay.sync_paths();
        underlay
    }

    fn install_hop(&mut self, hop: Option<HopCarrier>) {
        self.paths.forget_carrier(Carrier::Hop);
        if self.direct.is_some_and(|route| route.carrier == Carrier::Hop) {
            self.direct = None;
            self.confirmed = false;
        }
        *self.hop_sender.lock().unwrap_or_else(PoisonError::into_inner) =
            hop.as_ref().map(|carrier| carrier.sender.clone());
        self.hop = hop;
        self.set_peer_endpoints(self.peer_endpoints.clone());
        self.sync_paths();
        self.publish_path();
        self.wake_receiver();
    }

    fn set_peer_hop(&mut self, hop: Option<&str>, relayed: &[String], endpoints: &[String]) {
        if !self.accept_peer_hop {
            return;
        }
        let address = hop_address(hop, relayed, endpoints, &self.options);
        if self.hop.as_ref().map(|h| h.relayed) != address {
            self.install_hop(address.and_then(|addr| HopCarrier::peer(addr).ok()));
        }
    }

    fn set_peer_endpoints(&mut self, endpoints: Vec<String>) {
        self.candidates =
            usable_endpoints(&endpoints, &self.options).iter().filter_map(|text| text.parse().ok()).collect();
        if let Some(peer_hop) = self.hop.as_ref().filter(|_| self.accept_peer_hop) {
            self.candidates.retain(|addr| *addr != peer_hop.relayed);
        }
        self.peer_endpoints = endpoints;
        self.retarget_turn();
    }

    fn retarget_turn(&mut self) {
        self.turn_targets =
            if self.turn.is_some() { turn_targets(&self.peer_endpoints, &self.options) } else { Vec::new() };
        // The peer's relayed addresses go first: they are the ones its
        // answer to us comes from, and the first to need a permission.
        if let Some(peer_hop) = self.hop.as_ref().filter(|_| self.accept_peer_hop) {
            self.turn_targets.retain(|addr| *addr != peer_hop.relayed);
        }
        let relayed = &self.labels.peer_relayed;
        self.turn_targets.sort_by_key(|addr| !relayed.contains(addr));
        if let Some(turn) = &self.turn {
            turn.permit(&self.turn_targets);
        }
    }

    /// Apply the roaming side's changes, then bring the selector's paths in
    /// line with the routes they leave.
    fn apply(&mut self, control: Control) {
        let control = match control {
            Control::Rebind { socket, stun, reflexive, timeline, new_hop_port }
                if self.rebind_after_promotion() =>
            {
                // The promoted socket is on the new network already; the hop
                // leg still moves onto it.
                drop(socket);
                if let Some(hop) = &self.hop {
                    hop.rebind(new_hop_port);
                }
                self.reassert(stun, reflexive, timeline);
                self.sync_paths();
                return;
            }
            control => control,
        };
        match &control {
            Control::Rebind { .. } => {
                // New mappings: what the old socket learned is stale.
                self.learned.clear();
                self.paths.forget_carrier(Carrier::Turn);
                self.paths.on_network_change();
            }
            Control::Turn(_) | Control::Blackhole => self.paths.forget_carrier(Carrier::Turn),
            Control::Promote => self.paths.forget_carrier(Carrier::Turn),
            Control::Relay { .. } => self.paths.forget_carrier(Carrier::Relay),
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
        if let Some(hop) = &self.hop {
            wanted.push(paths::Wanted {
                route: Route { carrier: Carrier::Hop, addr: hop.relayed },
                relayed: true,
            });
        }
        if !no_plain_udp(&self.options) {
            let mut relayed: Vec<SocketAddr> = self.labels.peer_relayed.iter().copied().collect();
            relayed.sort();
            for addr in self.candidates.iter().copied().chain(self.learned.iter().copied()).chain(relayed) {
                let route = Route { carrier: Carrier::Udp, addr };
                if self.hop.as_ref().is_none_or(|h| h.relayed != addr)
                    && !self.refused.contains(&addr)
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
            || self.is_metered(addr)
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

    /// The peer announced a new first endpoint: it moved onto a new socket
    /// and closed the old one. Addresses learned from its datagrams that the
    /// announcement does not list were the old socket's, even at the new
    /// network's address (a socket bound to every interface keeps sending,
    /// from the new address, until the peer notices the change). Their
    /// paths may have answered a probe before it closed, and the selector
    /// would move onto one when the old route's path goes away, and send
    /// into a closed socket until the silence watch gives up on it (200 to
    /// 650 ms, plus the tunnel's TCP waiting out its retransmit timer: the
    /// wificell tail). The new socket's own learned address comes back with
    /// its next datagram. A route to a dropped address ends too, so the
    /// replay that follows goes where the peer's datagrams arrive now.
    fn forget_moved_peer(&mut self) {
        let candidates = &self.candidates;
        let before = self.learned.len();
        self.learned.retain(|addr| candidates.contains(addr));
        if self.learned.len() != before {
            tracing::debug!(
                dropped = before - self.learned.len(),
                "WireGuard forgets the moved peer's old addresses"
            );
        }
        let gone = |addr: &SocketAddr, this: &Self| {
            !this.candidates.contains(addr)
                && !this.learned.contains(addr)
                && !this.labels.peer_relayed.contains(addr)
        };
        let now = Instant::now();
        if let Some(route) = self.direct
            && route.carrier == Carrier::Udp
            && gone(&route.addr, self)
        {
            // Where the peer's latest datagram came from, when the
            // announcement lists it (the new socket); else no route until
            // its next datagram (the replay waits for it).
            let next = self
                .last_udp_from
                .filter(|addr| self.candidates.contains(addr) && !self.refused.contains(addr))
                .map(|addr| Route { carrier: Carrier::Udp, addr });
            self.direct = next;
            self.route_since = now;
            self.last_on_route = next.map(|_| now);
            self.pinned_until = None;
            self.confirmed = false;
            self.last_fit = None;
            self.last_marker = None;
        }
        if self.last_udp_from.is_some_and(|addr| gone(&addr, self)) {
            self.last_udp_from = None;
        }
        // Before the replay: the selector must not hold a dropped path.
        self.sync_paths();
    }

    fn apply_one(&mut self, control: Control) {
        let now = Instant::now();
        match control {
            Control::Rebind { socket, stun, reflexive, timeline, new_hop_port } => {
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
                if let Some(hop) = &self.hop {
                    hop.rebind(new_hop_port);
                }
                self.socket = multipath::TunnelSocket::new(socket);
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
                self.replay_recent(true);
                self.wake_receiver();
            }
            Control::Gather { stun, reflexive } => {
                for server in stun {
                    let mut transaction = [0u8; 12];
                    getrandom::fill(&mut transaction).expect("operating system randomness");
                    let request = cmux_transport::stun::binding_request(transaction);
                    if self.socket.try_send_to(&request, server).is_ok() {
                        self.stun.push((transaction, server));
                    }
                }
                self.reflexive = Some(reflexive);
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
            Control::Hop(hop) => self.install_hop(Some(hop)),
            Control::HopRebound(addr) => {
                if let Some(mut hop) = self.hop.take() {
                    hop.relayed = addr;
                    self.install_hop(Some(hop));
                }
            }
            Control::PeerEndpoints { endpoints, relayed, relayed_tls, hop } => {
                if !endpoints.is_empty() {
                    self.set_peer_hop(hop.as_deref(), &relayed, &endpoints);
                }
                tracing::debug!(?endpoints, ?relayed, ?relayed_tls, "WireGuard peer announced new endpoints");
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
                    // A new first endpoint: the peer moved onto a new socket.
                    let moved = self.peer_endpoints.first() != endpoints.first();
                    self.set_peer_endpoints(endpoints);
                    if moved {
                        self.forget_moved_peer();
                    }
                    // A roaming phone announces its new TURN address; an
                    // older peer lists none, and the old ones stay (a stale
                    // entry only matters for a datagram from it).
                    if !relayed.is_empty() {
                        self.labels.peer_relayed = addresses(&relayed);
                        self.labels.peer_relayed_tls = addresses(&relayed_tls);
                        self.retarget_turn();
                    }
                    self.publish_path();
                }
                self.spray_until = Some(now + ROAM_SPRAY);
                self.next_spray = None;
                self.last_marker = None;
                // What we sent toward its old network may be lost.
                self.replay_recent(true);
                self.resend_initiation_now();
            }
            Control::Reached { from, via_turn } => self.reached(from, via_turn),
            Control::PeerQuiet => {
                if super::turn::fast_failover()
                    && let Some(turn) = self.turn.as_ref()
                {
                    let bound = turn.fast_server_bound();
                    tracing::debug!(
                        ?bound,
                        "the peer's route to us went quiet; checking our TURN server now"
                    );
                    turn.check_server(bound);
                }
            }
            Control::Blackhole => {
                self.blackhole = true;
                self.retire_turn();
                self.turn_targets.clear();
            }
            Control::Dark(dark) => self.dark = dark,
            Control::Secondary(socket) => self.attach_secondary(socket),
            Control::Promote => {
                self.promote();
                // The allocation rode the old network; the roam takes a new one.
                self.retire_turn();
                self.turn_targets.clear();
            }
            Control::PeerMetered(addresses) => self.set_peer_metered(&addresses),
            Control::KillTurn => {
                if let Some(turn) = &self.turn {
                    turn.kill();
                }
            }
            Control::Relay { carrier: relay, pending, answerer } => {
                tracing::info!("WireGuard joins cmux's relay");
                self.relay = Some(relay);
                self.relay_initiations_after =
                    answerer.then(|| Instant::now() + ANSWER_RELAY_INITIATION_HOLD);
                self.relay_elsewhere_since = None;
                self.relay_shared.set_held(true);
                self.wake_receiver();
                self.publish_path();
                // Relay first: the pending handshake initiation goes through the
                // relay at once, not at its next repeat. The same message (a copy
                // the peer already answered is dropped there, its timestamp is not
                // newer), so a direct answer in flight still completes it. A later
                // join reasserts instead ([`roam`]'s relay watch).
                if let Some((datagram, class)) = self
                    .handshake_repeat
                    .as_ref()
                    .filter(|_| pending)
                    .map(|repeat| (repeat.datagram.clone(), repeat.class))
                {
                    self.send_relay(&datagram, class);
                }
                // What went nowhere while nothing reached the peer goes again.
                if self.direct.is_none_or(|route| route.carrier != Carrier::Udp) {
                    self.replay_recent(true);
                }
            }
            Control::RelayPeerUp => {
                if let Some((datagram, class)) =
                    self.handshake_repeat.as_ref().map(|repeat| (repeat.datagram.clone(), repeat.class))
                {
                    self.send_relay(&datagram, class);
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
        if self.options.warm_relay && !self.another_fallback() {
            // The relay is the only way left if the direct path dies: it
            // stays warm (RFD 0229 Next 4).
            self.relay_elsewhere_since = None;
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

    /// A live TURN allocation or hop leg could carry the session if the
    /// direct path died, so the relay need not stay warm for it.
    fn another_fallback(&self) -> bool {
        self.turn.as_ref().is_some_and(|turn| !turn.is_dead()) || self.hop.is_some()
    }

    /// Through the relay, when this side has joined it.
    fn send_relay(&self, datagram: &[u8], class: SendClass) {
        if self.dark {
            return;
        }
        if self.relay_initiations_after.is_some_and(|after| Instant::now() < after)
            && cmux_transport::classify(datagram) == cmux_transport::DatagramClass::WireGuardInitiation
        {
            return;
        }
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
        if self.hop.as_ref().is_some_and(|hop| hop.relayed == from) {
            // Legacy Macs report the relayed port as the source of plain UDP.
            // Hop has one peer. The encrypted multipath probe confirms it.
            return;
        }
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
        let usable = |addr: &SocketAddr| {
            self.hop.as_ref().is_none_or(|hop| hop.relayed != *addr)
                && (carrier == Carrier::Turn || !self.refused.contains(addr))
        };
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
        if self.hop.is_none()
            && relayed.is_empty()
            && (self.turn.is_none() || self.turn_targets.is_empty())
            && self.relay.is_none()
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
            self.send_relay_targets(&datagram, class, None);
            self.send_relay(&datagram, class);
        }
    }

    /// Remember a handshake initiation we just sent, to repeat it until the
    /// peer answers (a newer one replaces it).
    fn note_initiation(&mut self, datagram: &[u8], class: SendClass) {
        if cmux_transport::classify(datagram) != cmux_transport::DatagramClass::WireGuardInitiation {
            return;
        }
        // A rig counts these against the answers below (flap rig, ask-7a463b923d).
        tracing::debug!("WireGuard sends a handshake initiation");
        self.handshake_repeat = Some(HandshakeRepeat {
            datagram: Bytes::copy_from_slice(datagram),
            class,
            sent: 0,
            timer: Box::pin(tokio::time::sleep(HANDSHAKE_REPEATS[0])),
        });
        // The receive task polls the timer: have it register this one.
        self.wake_receiver();
    }

    /// The pending initiation was answered (anything authenticated arrived):
    /// stop repeating it, and log it for a rig counting answers lost.
    fn note_answered(&mut self) {
        if let Some(repeat) = self.handshake_repeat.take() {
            tracing::debug!(repeats = repeat.sent, "WireGuard hears its handshake initiation answered");
        }
    }

    /// Send the unanswered handshake initiation again now, the peer having
    /// just named addresses it may not have reached before: a Mac behind NAT
    /// answers `wg-init` with private addresses only and trickles its public
    /// one after its STUN, so the first initiation through TURN had no target
    /// and would wait out [`HANDSHAKE_REPEATS`]`[0]` (netlab: link ready 117
    /// or 295 ms, by whether the trickle beat the first send). With a route
    /// already chosen, the replay above has sent it.
    fn resend_initiation_now(&mut self) {
        if self.direct.is_some() {
            return;
        }
        let Some(repeat) = &mut self.handshake_repeat else { return };
        let (datagram, class) = (repeat.datagram.clone(), repeat.class);
        repeat
            .timer
            .as_mut()
            .reset(Instant::now() + HANDSHAKE_REPEATS[repeat.sent.min(HANDSHAKE_REPEATS.len() - 1)]);
        tracing::debug!("WireGuard resends its handshake initiation to the peer's new addresses");
        self.send_on_relays(&datagram, class);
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

    /// A handshake response we just sent on a direct route goes through the
    /// relays too. It is the one copy of the answer: the initiator's repeats
    /// (and its relayed copies) carry the same timestamp, which boringtun
    /// refuses as a replay, so nothing answers them. The selector's route
    /// was chosen by probes up to a probe interval old; a direct path that
    /// flaps (Leo's phone, 2026-11-25: Direct and TURN every 2 to 5 s) drops
    /// the answer while it still holds the route, and the initiator waits
    /// out its REKEY_TIMEOUT (5 s) and starts over, every rekey. The copies
    /// cost one 92-byte datagram per relay per handshake, and the one that
    /// arrives second is refused by the initiator (no handshake waits on it).
    fn send_response_on_relays(&mut self, datagram: &[u8], class: SendClass) {
        if cmux_transport::classify(datagram) != cmux_transport::DatagramClass::WireGuardResponse {
            return;
        }
        if self.paths.suspect() || !self.direct.is_some_and(|route| self.is_direct(route)) {
            // Sprayed on every route already, or it went on a relay.
            return;
        }
        tracing::debug!("WireGuard sends its handshake response through the relays too");
        self.send_on_relays(datagram, class);
    }

    /// Through our TURN allocation, and plain UDP to the peer's relayed
    /// addresses (its TURN allocation).
    fn send_on_relays(&mut self, datagram: &[u8], class: SendClass) {
        self.send_relay_targets(datagram, class, None);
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
        // A negotiated hop port gets its frames solely from its dedicated
        // socket. Spraying raw WG here would teach the PoP a second Mac address.
        if self.accept_peer_hop && self.hop.as_ref().is_some_and(|hop| hop.relayed == target) {
            return true;
        }
        if self.options.refuse_udp_to.is_some_and(|refuse| refuse(&target)) {
            return false;
        }
        if self.options.drop_outbound_udp
            || self.options.block_udp
            || self.options.force_relay
            || self.blackhole
            || self.dark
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
        if let Some(on_sent) = self.options.on_udp_sent {
            on_sent(&target, datagram.len());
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

    /// Send on each relay carrier that has not already carried this copy.
    fn send_relay_targets(&self, datagram: &[u8], class: SendClass, sent: Option<Carrier>) {
        if self.dark {
            return;
        }
        if let Some(hop) = &self.hop
            && sent != Some(Carrier::Hop)
            && !self.blackhole
        {
            hop.sender.send(datagram, class);
        }
        if let Some(turn) = &self.turn
            && sent != Some(Carrier::Turn)
        {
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
            Carrier::Hop => self
                .hop
                .as_ref()
                .is_some_and(|hop| self.dark || self.blackhole || hop.sender.send(datagram, class)),
            Carrier::Turn => match &self.turn {
                Some(turn) if !turn.is_dead() => {
                    if !self.dark {
                        turn.send(datagram, route.addr, class);
                    }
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
        let to = self.direct.filter(|route| route.carrier == Carrier::Udp).map(|route| route.addr);
        self.route_to.send_if_modified(|current| std::mem::replace(current, to) != to);
        if self.direct_only()
            && let Some(roam) = self.roam.take()
        {
            roam.mark(match path {
                LinkPath::Hop => "roam_hop",
                LinkPath::Direct => "roam_direct",
                _ => "roam_turn",
            });
        }
        self.path.send_if_modified(|current| std::mem::replace(current, path) != path);
        self.relay_shared.set_on_relay(path == LinkPath::HttpsRelay || path == LinkPath::NoPath);
        self.relay_shared.set_confirmed_elsewhere(
            self.confirmed && self.direct.is_some_and(|route| route.carrier != Carrier::Relay),
        );
        let peer = self.direct.filter(|_| path == LinkPath::Direct).map(|route| route.addr.ip());
        self.peer.send_if_modified(|current| std::mem::replace(current, peer) != peer);
    }

    /// A roam onto the network the session already moved to
    /// ([`Self::promote`]): only the reflexive address and the TURN
    /// allocation are new.
    fn reassert(
        &mut self,
        stun: Vec<SocketAddr>,
        reflexive: mpsc::UnboundedSender<SocketAddr>,
        timeline: Timeline,
    ) {
        timeline.mark("roam_reasserted");
        self.retire_turn();
        self.turn_targets.clear();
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
        match impair(origin.path != UDP_PATH, &from, datagram.len()) {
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
            HOP_PATH => {}
            TURN_PATH => self.last_turn_source = origin.addr,
            multipath::SECONDARY_PATH => {}
            RELAY_PATH => {}
            _ => self.last_udp_source = origin.addr,
        }
        Some(Received { len, origin })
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
            self.demote("the path selector lost every route");
        }
        if !self.paths.suspect() {
            self.suspect_replayed = false;
        }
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
                self.replay_recent(false);
            }
            if !self.confirmed {
                // An answered probe proves both directions.
                self.confirmed = true;
                self.last_fit = Some(now);
            }
            self.publish_path();
            if self.send_route(route, datagram, class) {
                if !self.answering {
                    self.paths.sent(route, now);
                }
                if class != SendClass::Control {
                    self.paths.sent_data(now);
                }
                self.maybe_spray(datagram, route);
                if self.is_direct(route) && self.paths.current_quiet(now) {
                    // The direct route went quiet under a send: until it
                    // answers or the selector judges it, what goes out goes
                    // through the relays too, and once what it swallowed.
                    if !self.quiet_replayed {
                        self.quiet_replayed = true;
                        self.replay_on_relays();
                    }
                    self.send_on_relays(datagram, class);
                } else {
                    self.quiet_replayed = false;
                    self.copy_input(route, datagram, class, now);
                }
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
            if !self.answering {
                self.paths.sent_everywhere(now);
            }
            self.spray(datagram, None);
            self.send_relay_targets(datagram, class, None);
            self.send_relay(datagram, class);
            return true;
        }
        false
    }

    /// A keystroke, its echo or a small ACK goes a second time on another
    /// live path that leaves a different way (RFD 0229 Next 2: Wi-Fi plus
    /// relay, a direct path plus TURN), so a primary path that drops it
    /// costs no TCP retransmit. WireGuard drops whichever copy arrives
    /// second as a replay. Not copied: probe answers (they prove one
    /// route), and anything past [`INPUT_COPY_PER_SECOND`].
    fn copy_input(&mut self, route: Route, datagram: &[u8], class: SendClass, now: Instant) {
        if class != SendClass::Input || self.answering || self.dark {
            return;
        }
        let Some(second) = self.paths.second_live() else { return };
        if second == route || !self.input_copy.take(now) {
            return;
        }
        let _ = self.send_route(second, datagram, class);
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
                self.send_relay_targets(datagram, class, Some(route.carrier));
                if route.carrier != Carrier::Relay {
                    self.send_relay(datagram, class);
                }
                self.maybe_spray(datagram, route);
            }
            None => {
                self.spray(datagram, None);
                self.send_relay_targets(datagram, class, None);
                self.send_relay(datagram, class);
            }
        }
    }
}

impl HybridUnderlay {
    /// The next datagram from any socket or relay ([`Underlay::poll_recv`]
    /// notes it for the second interface's copy rule first).
    fn poll_recv_any(&mut self, cx: &mut Context<'_>, buffer: &mut [u8]) -> Poll<io::Result<Received>> {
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
        if self.assist.primary_streak >= multipath::PRIMARY_BURST {
            self.assist.primary_streak = 0;
            if let Some(received) = self.poll_secondary(cx, buffer) {
                return Poll::Ready(Ok(received));
            }
        }
        loop {
            let mut read = ReadBuf::new(buffer);
            match self.socket.poll_recv_from(cx, &mut read) {
                Poll::Ready(Ok(source)) => {
                    let len = read.filled().len();
                    if self.blackhole
                        || self.dark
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
                    self.note_arrival(source, &buffer[..len]);
                    let origin = Origin { path: UDP_PATH, addr: Some(source) };
                    if self.impaired(&buffer[..len], origin) {
                        continue;
                    }
                    self.last_udp_source = Some(source);
                    self.assist.primary_streak += 1;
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
                Poll::Pending => {
                    self.assist.primary_streak = 0;
                    break;
                }
            }
        }
        // A dark network is the primary one: the second socket's interface
        // stays up (Wi-Fi died, cell lives).
        if let Some(received) = self.poll_secondary(cx, buffer) {
            return Poll::Ready(Ok(received));
        }
        while let Some(hop) = &mut self.hop {
            match hop.inbound.poll_recv(cx) {
                Poll::Ready(Some(datagram)) => {
                    if self.dark || self.blackhole || datagram.len() > buffer.len() {
                        continue;
                    }
                    let len = datagram.len();
                    buffer[..len].copy_from_slice(&datagram);
                    return Poll::Ready(Ok(Received {
                        len,
                        origin: Origin { path: HOP_PATH, addr: Some(hop.relayed) },
                    }));
                }
                Poll::Ready(None) => self.install_hop(None),
                Poll::Pending => break,
            }
        }
        while let Some(turn) = &mut self.turn
            && let Poll::Ready(Some((datagram, from))) = turn.inbound.poll_recv(cx)
        {
            if self.dark {
                continue;
            }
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
                    if self.dark {
                        continue;
                    }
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
}

impl Underlay for HybridUnderlay {
    fn send(&mut self, datagram: &[u8]) {
        self.drain_control();
        let class = send_class(datagram);
        self.record(datagram, class);
        self.transmit(datagram, class);
        self.send_response_on_relays(datagram, class);
        self.assist_send(datagram, class);
        self.note_initiation(datagram, class);
    }

    fn send_classified(&mut self, datagram: &[u8], priority: cmux_wg::Priority) {
        self.drain_control();
        let class = send_class_of(datagram, priority);
        self.record(datagram, class);
        self.transmit(datagram, class);
        self.send_response_on_relays(datagram, class);
        self.assist_send(datagram, class);
        self.note_initiation(datagram, class);
    }

    /// A liveness ping or pong: on the routes data takes, but not kept for
    /// a replay (the link resends its pings), and a pong starts no
    /// silence watch.
    fn send_liveness(&mut self, datagram: &[u8], answer: bool) {
        self.drain_control();
        self.answering = answer;
        self.transmit(datagram, SendClass::Input);
        self.assist_send(datagram, SendClass::Input);
        self.answering = false;
    }

    /// A probe on one of the selector's paths goes on its route only. A
    /// probe's answer (`path` is where the probe arrived) goes back on the
    /// reverse of the route it came on, and nowhere else: an answered probe
    /// proves both directions of one route, so a route that works only one
    /// way (macOS Local Network privacy, a firewall) never becomes alive.
    fn send_on(&mut self, path: PathId, datagram: &[u8]) {
        self.drain_control();
        let class = send_class(datagram);
        if path == multipath::SECONDARY_PATH && self.send_secondary(datagram) {
            return;
        }
        if let Some(route) = self.paths.route_of(path) {
            let _ = self.send_route(route, datagram, class);
            return;
        }
        let reverse = match path {
            UDP_PATH => self.last_udp_source.map(|addr| Route { carrier: Carrier::Udp, addr }),
            TURN_PATH => self.last_turn_source.map(|addr| Route { carrier: Carrier::Turn, addr }),
            RELAY_PATH => Some(Route { carrier: Carrier::Relay, addr: RELAY_PEER }),
            HOP_PATH => self.hop.as_ref().map(|hop| Route { carrier: Carrier::Hop, addr: hop.relayed }),
            _ => None,
        };
        match reverse {
            Some(route) if route.carrier != Carrier::Udp || !no_plain_udp(&self.options) => {
                let _ = self.send_route(route, datagram, class);
            }
            _ => self.transmit(datagram, class),
        }
    }

    fn hold_routine_probes(&mut self, floor: Option<Instant>) {
        self.paths.hold_routine(floor);
    }

    fn poll_probes(&mut self, now: Instant) -> DueProbes {
        self.drain_control();
        let due = self.paths.poll(now);
        if let Some(route) = self.paths.take_chosen_quiet()
            && self.labels.peer_relayed.contains(&route.addr)
            && let Some(nudge) = &self.nudge
        {
            // We reach the peer through its TURN server and that route went
            // quiet: the server may be gone, and a peer with nothing to send
            // (idle) would not find out until its next probe, seconds away.
            // Signaling still reaches it; the announcement it answers inside
            // the tunnel starts its own silence watch on that route, and
            // with it its TURN server check.
            let _ = nudge.send(());
        }
        if let Some(rtt_us) = self.paths.take_turn_quiet()
            && let Some(turn) = self.turn.as_ref()
        {
            // Fast failover: the server's own round trip bounds the check,
            // not the peer's (`TurnCarrier::fast_server_bound`).
            let bound = if super::turn::fast_failover() {
                turn.fast_server_bound()
            } else {
                paths::Paths::turn_server_bound(rtt_us)
            };
            turn.check_server(bound);
        }
        due
    }

    fn on_pong(&mut self, path: PathId, id: u64, now: Instant) {
        self.paths.on_pong(path, id, now);
    }

    fn poll_recv(&mut self, cx: &mut Context<'_>, buffer: &mut [u8]) -> Poll<io::Result<Received>> {
        let polled = self.poll_recv_any(cx, buffer);
        if let Poll::Ready(Ok(received)) = &polled
            && let Some(datagram) = buffer.get(..received.len)
        {
            self.note_handed(datagram, received.origin);
        }
        polled
    }

    fn authenticated(&mut self, origin: Origin) {
        let now = Instant::now();
        if self.assist_heard(origin, now) {
            self.note_answered();
            return;
        }
        let carrier = match origin.path {
            UDP_PATH => Carrier::Udp,
            TURN_PATH => Carrier::Turn,
            HOP_PATH => Carrier::Hop,
            RELAY_PATH => Carrier::Relay,
            _ => return,
        };
        let Some(addr) = origin.addr else { return };
        // The peer answered (or sent anything authenticated): the path works.
        self.note_answered();
        self.relay_initiations_after = None;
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
                self.replay_recent(forced);
            } else {
                self.direct = Some(route);
                self.route_since = now;
                self.last_on_route = Some(now);
                if self.replay_pending {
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

    fn has_peer(&self) -> bool {
        true
    }

    fn peer_hint(&self) -> Option<SocketAddr> {
        self.direct.map(|route| route.addr)
    }

    fn take_path_change(&mut self) -> bool {
        std::mem::take(&mut self.path_changed)
    }
}

/// A parked link holds this tunnel ([`crate::link::HoldHook`]). Weak: the
/// link's guard owns the session, and the hook must not keep it open.
fn hold_hook(session: &Arc<Session>) -> crate::link::HoldHook {
    let session = Arc::downgrade(session);
    Arc::new(move |hold| -> futures_util::future::BoxFuture<'static, ()> {
        let session = session.clone();
        Box::pin(async move {
            let Some(net) = session.upgrade().and_then(|session| session.net().ok()) else {
                return;
            };
            if let Err(error) = net.hold(hold).await {
                tracing::debug!(%error, "tunnel hold not applied");
            }
        })
    })
}

struct Tunnel {
    session: Arc<Session>,
    path: watch::Receiver<LinkPath>,
    peer: super::PeerAddr,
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
    hop: Option<HopCarrier>,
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
    let route_to = Arc::new(watch::channel(None).0);
    let (control_tx, control_rx) = mpsc::unbounded_channel();
    let (reach_tx, reach_rx) = mpsc::unbounded_channel();
    let (relayed, relayed_tls) = relayed_of(spec.turn.as_ref());
    let turn_dead = spec.turn.as_ref().map(TurnCarrier::dead);
    let (nudge_tx, mut nudge_rx) = mpsc::unbounded_channel();
    let relay_shared = Arc::new(roam::RelayShared::default());
    let mut underlay = HybridUnderlay::new(
        UnderlaySpec {
            socket: spec.socket,
            peer_endpoints: spec.peer_endpoints,
            peer_relayed: spec.peer_relayed,
            peer_relayed_tls: spec.peer_relayed_tls,
            peer_version: spec.peer_version,
            turn: spec.turn,
            reach_out: reach_tx,
            path: path_tx,
            route_to: Arc::clone(&route_to),
            control: control_rx,
            relay_shared: Arc::clone(&relay_shared),
        },
        options,
    );
    let own_hop = spec.hop.as_ref().filter(|_| spec.dialer).map(|h| h.relayed);
    underlay.accept_peer_hop = !spec.dialer;
    if let Some(hop) = spec.hop {
        underlay.install_hop(Some(hop));
    }
    let hop_sender = underlay.hop_sender.clone();
    underlay.nudge = Some(nudge_tx);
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
    let net = Arc::new(WgNet::start_with_underlay(config, underlay).map_err(transport_error)?);
    if options.idle_air_gap.is_some() || options.air_floor.is_some() {
        let net = Arc::clone(&net);
        // The floor keeps the phone's radio awake: the Mac's has none to keep.
        let (gap, floor) = (options.idle_air_gap, options.air_floor.filter(|_| spec.dialer));
        tokio::spawn(async move {
            if let Err(error) = net.set_idle_air_gap(gap).await {
                tracing::debug!(%error, "idle air gap not set");
            }
            if let Err(error) = net.set_air_floor(floor).await {
                tracing::debug!(%error, "air floor not set");
            }
        });
    }
    let session = Session::register(roam::SessionParts {
        session_id: spec.session_id.to_owned(),
        peer: spec.peer_device.to_owned(),
        dialer: spec.dialer,
        peer_ip: spec.peer_ip,
        signaling: current,
        net: Arc::new(Mutex::new(Some(net))),
        control: control_tx,
        reach: reach_rx,
        options: options.clone(),
        stun: spec.stun,
        endpoints: spec.own_endpoints,
        relayed: (relayed, relayed_tls),
        keeps_turn: spec.keeps_turn,
        own_hop,
        hop_sender,
        turn_dead,
        route_to,
        peer_version: spec.peer_version,
        relay: spec.relay,
        relay_shared,
    });
    session.escalate_when_silent(
        path_rx.clone(),
        if spec.dialer { roam::SILENT_TUNNEL_DIALER } else { roam::SILENT_TUNNEL_ANSWER },
    );
    let weak = Arc::downgrade(&session);
    tokio::spawn(async move {
        while nudge_rx.recv().await.is_some() {
            let Some(session) = weak.upgrade() else { return };
            session.nudge_peer();
        }
    });
    Ok(Tunnel { session, path: path_rx, peer })
}

/// The running tunnel, unless `bye` already dropped it.
fn running(net: &Arc<Mutex<Option<Arc<WgNet>>>>) -> Result<Arc<WgNet>, DialError> {
    net.lock()
        .unwrap_or_else(PoisonError::into_inner)
        .clone()
        .ok_or_else(|| DialError::Bye("tunnel closed".into()))
}

/// The gather's result: endpoints, the TURN allocation, the hop allocation,
/// and the relay allocations still running.
type GatherDial = (Gathered, Allocated, Option<HopCarrier>, tokio::task::JoinSet<RelayAllocation>);

enum RelayAllocation {
    Hop(Option<HopCarrier>),
    Turn(Box<super::turn::Allocated>),
}

/// Start both relay protocols on the same gather clock. A usable allocation
/// goes straight into wg-init. The other can trickle into the live tunnel.
async fn gather_dial(socket: &UdpSocket, options: &DialOptions, early: Option<EarlyTurn>) -> GatherDial {
    let mut pending = tokio::task::JoinSet::new();
    if !hop::configured(options) {
        let (gathered, allocated) = match early {
            Some(mut early) => {
                let stun_side = early.stun.take();
                tokio::join!(gather_endpoints(socket, options, stun_side), early.carrier())
            }
            None => {
                let (stun_side, turn_side) = stun_turn_link(options.remember_udp);
                tokio::join!(
                    gather_endpoints(socket, options, Some(stun_side)),
                    turn_beside(options, true, turn_side)
                )
            }
        };
        return (gathered, allocated, None, pending);
    }
    let mut early = early.unwrap_or_else(|| EarlyTurn::start(options));
    let stun = early.stun.take();
    pending.spawn(async move { RelayAllocation::Turn(Box::new(early.carrier().await)) });
    let hop_options = options.clone();
    pending.spawn(async move { RelayAllocation::Hop(hop::allocate(&hop_options).await) });
    let gathered = gather_endpoints(socket, options, stun).await;
    let (mut allocated, mut hop) = (super::turn::Allocated::default(), None);
    let needs_relay = no_plain_udp(options) || gathered.endpoints.is_empty();
    loop {
        let result = if needs_relay && allocated.carrier.is_none() && hop.is_none() {
            pending.join_next().await
        } else {
            pending.try_join_next()
        };
        match result {
            Some(Ok(RelayAllocation::Turn(turn))) => allocated = *turn,
            Some(Ok(RelayAllocation::Hop(carrier))) => hop = carrier,
            Some(Err(_)) => {}
            None => break,
        }
    }
    (gathered, allocated, hop, pending)
}

/// Whether the phone sends `wg-init` before its STUN and TURN gather: it
/// dials the relay first (`relay: "first"`), so a relay ticket at dial start
/// and both sides' joins carry the link while the gather runs, and plain UDP
/// is on (with it off there is nothing to gather but TURN, which the offer
/// needs). Measurement baselines turn it off with
/// [`DialOptions::init_after_gather`].
fn init_before_gather(options: &DialOptions) -> bool {
    options.relay_first
        && relay_endpoint(options).is_some()
        && !no_plain_udp(options)
        && !options.init_after_gather
}

/// What the phone's `wg-init` offers.
struct InitOffer {
    endpoints: Vec<String>,
    relayed: Vec<String>,
    relayed_tls: Vec<String>,
    relay_offer: Option<String>,
    ticket_early: bool,
    /// The hop/1 PoP's relayed address, when its allocation came in time.
    hop: Option<String>,
}

impl InitOffer {
    /// Before the gather ([`init_before_gather`]): host endpoints of the
    /// socket on `port`, relay first, and the relay ticket asked for now.
    fn first(options: &DialOptions, port: u16) -> Self {
        let relay_offer = relay_offer(options, false);
        Self {
            endpoints: offered(host_endpoints(port, options), options),
            relayed: Vec::new(),
            relayed_tls: Vec::new(),
            ticket_early: relay_offer.is_some(),
            relay_offer,
            hop: None,
        }
    }
}

/// The phone's gather, checked and ready for the offer and the tunnel.
struct Prepared {
    /// Host, reflexive and TURN relayed endpoints.
    own_endpoints: Vec<String>,
    stun: Vec<SocketAddr>,
    turn: Option<TurnCarrier>,
    hop: Option<HopCarrier>,
    /// The relay allocations still running; the live tunnel takes them.
    pending: tokio::task::JoinSet<RelayAllocation>,
    own_relay_now: bool,
    turn_missed: bool,
}

impl Prepared {
    /// The `wg-init` of a dial that gathered first.
    fn init(&self, options: &DialOptions) -> InitOffer {
        let relay_offer = relay_offer(options, self.own_relay_now);
        let (mut relayed, relayed_tls) = relayed_of(self.turn.as_ref());
        let hop = self.hop.as_ref().map(|h| h.relayed.to_string());
        relayed.extend(hop.clone());
        // A side with no path but the relay (`now`), or one that dials the
        // relay first (`first`), asks for its ticket in its `wg-init`, so its
        // join runs while the Mac gathers and answers instead of after
        // `wg-resp` (PROTOCOL.md "Early relay ticket"). An older hub ignores it.
        let ticket_early = self.own_relay_now || relay_offer.as_deref() == Some(RELAY_FIRST);
        InitOffer {
            endpoints: self.own_endpoints.clone(),
            relayed,
            relayed_tls,
            relay_offer,
            ticket_early,
            hop,
        }
    }
}

/// Check the phone's gather: a proxy's refusal with no other way out is the
/// dial's error, and the diagnosis records what plain UDP and TURN did.
fn prepare_gathered(
    options: &DialOptions,
    epoch: u64,
    (gathered, allocated, hop, pending): GatherDial,
) -> Result<Prepared, DialError> {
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
        && hop.is_none()
        && let Some(error) = refused_by_proxy(udp_useless, &allocated)
    {
        return Err(error);
    }
    let turn = allocated.carrier;
    remember_udp(options, epoch, &gathered, turn.as_ref());
    if no_plain_udp(options) && turn.is_none() && hop.is_none() && options.relay.is_none() {
        let reason = if hop::configured(options) {
            "no hop or TURN allocation, and plain UDP is off"
        } else {
            "no TURN allocation, and plain UDP is off"
        };
        return Err(DialError::Transport(reason.into()));
    }
    let udp_blocked = gathered.udp_looks_blocked();
    diagnose_gather(options, udp_blocked, turn.as_ref(), true);
    let own_relay_now = only_the_relay(options, udp_blocked, turn.as_ref());
    let turn_missed = missed_turn(true, turn.as_ref(), options);
    let Gathered { mut endpoints, stun, .. } = gathered;
    let (relayed, _) = relayed_of(turn.as_ref());
    endpoints.extend(relayed);
    if let Some(hop) = &hop {
        options.timeline.mark("hop_allocated");
        endpoints.push(hop.relayed.to_string());
    }
    if let Some(turn) = &turn {
        options.timeline.mark(if turn.transport.is_stream() {
            "turn_tls_allocated"
        } else {
            "turn_allocated"
        });
    }
    options.timeline.mark("endpoints_gathered");
    Ok(Prepared { own_endpoints: endpoints, stun, turn, hop, pending, own_relay_now, turn_missed })
}

/// Relay first ([`init_before_gather`]): the relay allocations (TURN, and
/// the hop PoP when one is configured) start now as tasks of their own,
/// beside the STUN gather on the other half of the link, so a tunnel that
/// starts before they land takes them over
/// ([`roam::Session::finish_allocations`]).
fn start_allocations(
    options: &DialOptions,
    early: Option<EarlyTurn>,
) -> (Option<StunSide>, tokio::task::JoinSet<RelayAllocation>) {
    let mut pending = tokio::task::JoinSet::new();
    let mut early = early.unwrap_or_else(|| EarlyTurn::start(options));
    let stun = early.stun.take();
    pending.spawn(async move { RelayAllocation::Turn(Box::new(early.carrier().await)) });
    if hop::configured(options) {
        let hop_options = options.clone();
        pending.spawn(async move { RelayAllocation::Hop(hop::allocate(&hop_options).await) });
    }
    (stun, pending)
}

/// Keep a relay allocation that landed during the gather.
fn take_allocation(
    result: Result<RelayAllocation, tokio::task::JoinError>,
    turn: &mut Allocated,
    hop: &mut Option<HopCarrier>,
) {
    match result {
        Ok(RelayAllocation::Turn(allocated)) => *turn = *allocated,
        Ok(RelayAllocation::Hop(carrier)) => *hop = carrier,
        Err(_) => {}
    }
}

/// Relay first: whether the gather beside the answer is done, as
/// [`gather_dial`] ends it. STUN is done (`gathered`) and every allocation
/// is in; with a hop PoP, once the dial has the relay it needs, the rest
/// left to the live tunnel.
fn gather_done(
    options: &DialOptions,
    gathered: &Gathered,
    turn: &Allocated,
    hop: Option<&HopCarrier>,
    pending: &tokio::task::JoinSet<RelayAllocation>,
) -> bool {
    if pending.is_empty() {
        return true;
    }
    if !hop::configured(options) {
        return false;
    }
    let needs_relay = no_plain_udp(options) || gathered.endpoints.is_empty();
    !(needs_relay && turn.carrier.is_none() && hop.is_none())
}

/// Relay first, an answer before the gather ended: what the tunnel starts
/// on. Host endpoints (or the STUN gather's, if it ended) and the relay
/// allocations that landed; the rest follows from the session
/// ([`roam::Session::gather_after_offer`],
/// [`roam::Session::finish_allocations`]). No proxy refusal ends the dial
/// here: relay first has the relay to fall back on.
fn prepare_partial(
    options: &DialOptions,
    port: u16,
    gathered: Option<Gathered>,
    (allocated, hop, pending): (Allocated, Option<HopCarrier>, tokio::task::JoinSet<RelayAllocation>),
) -> Prepared {
    let (mut endpoints, stun) = match gathered {
        Some(Gathered { endpoints, stun, .. }) => (endpoints, stun),
        None => (offered(host_endpoints(port, options), options), Vec::new()),
    };
    if let Some(refusal) = allocated.refusal.as_ref().filter(|_| allocated.carrier.is_none()) {
        options.diagnosis.turn_refused_by_proxy(&refusal.to_string(), turn_host(options));
    }
    let turn = allocated.carrier;
    let (relayed, _) = relayed_of(turn.as_ref());
    endpoints.extend(relayed);
    if let Some(hop) = &hop {
        options.timeline.mark("hop_allocated");
        endpoints.push(hop.relayed.to_string());
    }
    let turn_missed = missed_turn(true, turn.as_ref(), options);
    Prepared { own_endpoints: endpoints, stun, turn, hop, pending, own_relay_now: false, turn_missed }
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
        let mut effective = effective_options(options);
        if let Some(choice) = picked_relay(signaling, mac, &effective).await {
            effective.to_mut().relay_choice = choice;
        }
        let options: &DialOptions = &effective;
        // The network this link is made on, for what the gather teaches about UDP
        // ([`super::udp_memory`]): the early allocation's, when one started first.
        let epoch = early
            .as_ref()
            .and_then(|early| early.stun.as_ref().map(|side| side.epoch))
            .unwrap_or_else(super::udp_memory::epoch);
        // Relay first: tell the Mac now, before the gather that `wg-init` waits
        // for, so it joins the relay meanwhile (an older Mac ignores the kind).
        // That signal binds the session, so this side joins the relay right after it with
        // its Bearer token (PROTOCOL.md "Early join"), beside the gather and the signaling
        // round trip: the relay is up when the Mac's answer arrives.
        let mut early_join: Option<roam::EarlyJoin> = None;
        if let Some(endpoint) = relay_endpoint(options).filter(|_| options.relay_first) {
            let cue = SignalPayload::WgRelay { peer_relay: crate::peer_relay::named(&options.relay_choice) };
            let sent = signaling.send_signal(mac, session_id, cue).is_ok();
            options.timeline.mark("early_wg_relay_sent");
            if sent && options.relay_join_early {
                early_join =
                    Some(roam::EarlyJoin::start(endpoint, session_id.to_owned(), mac.to_owned(), None));
            }
        }
        let socket = bind_udp().map_err(transport_error)?;
        let port = socket.local_addr().map_err(transport_error)?.port();
        // Relay first (RFD 0142 R1, disco over the relay): `wg-init` goes now
        // with this side's host endpoints, and STUN and TURN run beside the
        // Mac's answer instead of before it. What they find follows as the
        // trickled `wg-endpoints` and the in-tunnel announcement (sealed by
        // WireGuard, riding the relay once it is joined), as the Mac's own
        // answer already does ([`answer_trickles`]).
        let init_first = init_before_gather(options);
        // The relay allocations run beside the STUN gather. Relay first keeps
        // them tasks of their own, so a tunnel that starts before they land
        // takes them over; the dial that gathers first waits for them all
        // ([`gather_dial`]).
        let (mut done, stun_side, mut pending) = if init_first {
            let (stun_side, pending) = start_allocations(options, early);
            (None, stun_side, pending)
        } else {
            (Some(gather_dial(&socket, options, early).await), None, tokio::task::JoinSet::new())
        };
        let mut gather = init_first.then(|| Box::pin(gather_endpoints(&socket, options, stun_side)));
        let (private_key, public_key) = keypair();
        let (init, prepared) = match done.take() {
            Some(done) => {
                let prepared = prepare_gathered(options, epoch, done)?;
                (prepared.init(options), Some(prepared))
            }
            None => {
                options.timeline.mark("wg_init_before_gather");
                (InitOffer::first(options, port), None)
            }
        };
        let InitOffer {
            endpoints,
            relayed,
            relayed_tls,
            relay_offer,
            ticket_early: ask_ticket_early,
            hop: hop_address,
        } = init;
        let mut prepared = prepared;
        // A proxy refused TURN over TLS (sign-in the link cannot do, a policy).
        // With no UDP that works either (UDP off, STUN silent, or no STUN server
        // even resolved: a network whose DNS names only what its proxy may
        // reach) and no relay to try next, say the proxy's reason now instead
        // of a timeout. With a relay, it is the next way out (#53163), and the
        // diagnosis keeps the proxy's reason.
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
                    hop: hop_address,
                    version: WG_VERSION,
                    relay: relay_offer,
                    ticket_early: ask_ticket_early,
                },
            )
            .map_err(|e| DialError::Signaling(e.to_string()))?;
        options.timeline.mark("wg_init_sent");
        let mut early_ticket: Option<String> = None;
        let agreed;
        let reliable;
        let video_agreed;
        let webrtc_media_agreed;
        let liveness_agreed;
        // This side's relay ticket, if the service stamps one on the Mac's answer (`relayTicket`).
        let relay_ticket;
        let classes_agreed;
        let screen_agreed;
        // Relay first: what the gather beside the answer has found so far.
        let mut stun_done: Option<Gathered> = None;
        let (mut turn_done, mut hop_done) = (Allocated::default(), None::<HopCarrier>);
        let (peer_key, peer_endpoints, peer_ip, peer_relayed, peer_relayed_tls, peer_version, peer_relay) = loop {
            if prepared.is_none()
                && let Some(gathered) = stun_done.take_if(|gathered| {
                    gather_done(options, gathered, &turn_done, hop_done.as_ref(), &pending)
                })
            {
                let (turn, hop) = (std::mem::take(&mut turn_done), hop_done.take());
                let done = (gathered, turn, hop, std::mem::take(&mut pending));
                prepared = Some(prepare_gathered(options, epoch, done)?);
            }
            let gathering = init_first && prepared.is_none();
            let event = tokio::select! {
                event = events.next() => event,
                // Relay first: the gather that runs beside the answer.
                gathered = async { gather.as_mut().expect("relay first's STUN gather").await },
                    if gathering && stun_done.is_none() =>
                {
                    stun_done = Some(gathered);
                    continue;
                }
                Some(result) = pending.join_next(), if gathering && !pending.is_empty() => {
                    take_allocation(result, &mut turn_done, &mut hop_done);
                    continue;
                }
            };
            match event? {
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
                        liveness_agreed = lanes.iter().any(|lane| lane == crate::link::LIVENESS_LANE);
                        reliable = super::reliable_agreed(options, &lanes);
                        agreed = tunnel_input_lane(options, &lanes, reliable);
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
                    SignalPayload::WgRelay { .. } => {}
                    // The service's answer to `ticketEarly`: this side's ticket,
                    // before the Mac's. The join starts now, off the wait.
                    SignalPayload::WgTicket {} => {
                        if let (true, None, Some(endpoint), Some(ticket)) =
                            (ask_ticket_early, &early_join, relay_endpoint(options), envelope.relay_ticket)
                        {
                            options.timeline.mark("relay_early_join");
                            early_join = Some(roam::EarlyJoin::start(
                                endpoint,
                                session_id.to_owned(),
                                mac.to_owned(),
                                Some(ticket.clone()),
                            ));
                            early_ticket = Some(ticket);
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
        // The answer came before the gather beside it ended. Relay first
        // starts the tunnel now, on what is in: the tunnel's socket asks STUN
        // again and the TURN allocation lands in the session, both announced
        // as they come ([`roam::Session::gather_after_offer`],
        // [`roam::Session::finish_allocations`]), so the link
        // waits on the join, not the gather. The measurement baseline takes
        // the socket only once STUN is done with it (bounded by its clock).
        let tunnel_first = init_first && prepared.is_none() && !options.tunnel_after_gather;
        let mut stun_late = false;
        let prepared = match prepared {
            Some(prepared) => prepared,
            None if tunnel_first => {
                options.timeline.mark("tunnel_before_gather");
                stun_late = stun_done.is_none();
                prepare_partial(options, port, stun_done.take(), (turn_done, hop_done, pending))
            }
            None => {
                let gathered = match stun_done.take() {
                    Some(gathered) => gathered,
                    None => gather.as_mut().expect("relay first's STUN gather").await,
                };
                while !gather_done(options, &gathered, &turn_done, hop_done.as_ref(), &pending) {
                    let Some(result) = pending.join_next().await else { break };
                    take_allocation(result, &mut turn_done, &mut hop_done);
                }
                prepare_gathered(options, epoch, (gathered, turn_done, hop_done, pending))?
            }
        };
        drop(gather);
        let Prepared { own_endpoints, stun, turn, hop, pending, own_relay_now, turn_missed } = prepared;
        let relay = relay_plan(
            options,
            own_relay_now,
            peer_relay.as_deref(),
            relay_ticket.or(early_ticket),
            early_join,
        );
        if relay.is_none() && no_plain_udp(options) && turn.is_none() && hop.is_none() {
            // The relay was this side's only way (no TURN, no hop), and the
            // Mac has none.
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
            hop,
            keeps_turn: true,
            dialer: true,
            stun,
            relay,
        };
        let tunnel = start_tunnel(signaling, spec, options)?;
        options.timeline.mark("tunnel_started");
        tunnel.session.follow(events.session);
        if stun_late {
            // STUN had not answered yet: the tunnel's socket asks again, and
            // what it finds follows (the relay allocations follow on their
            // own, below).
            tunnel.session.gather_after_offer(options.timeline.clone());
        } else if init_first {
            // `wg-init` carried host endpoints only: the reflexive and TURN
            // ones go now, through signaling and inside the tunnel.
            options.timeline.mark("endpoints_trickled");
            tunnel.session.announce_gathered();
        }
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
        tunnel.session.finish_allocations(pending, turn_missed, 0);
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
        // 256 KiB send buffer. A reliable link carries input on its main
        // carrier and drops the lane; one opened anyway would reach the Mac
        // as a resumed link and end the live one, so it is never opened.
        let lane = (agreed && !reliable).then(|| open_lane(Arc::clone(&net), link_addr));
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
        events: SessionEvents,
        options: &'a DialOptions,
    ) -> DialFuture<'a> {
        dial_wireguard(signaling, mac, session_id, events, options, None)
    }

    fn answer<'a>(
        &'a self,
        signaling: &'a SignalingClient,
        mut first: SignalEnvelope,
        mut events: SessionEvents,
        options: &'a DialOptions,
    ) -> DialFuture<'a> {
        Box::pin(async move {
            if let SignalPayload::WgResumed { ticket } = first.payload {
                options.timeline.mark("dormant_resumed");
                return dormant::resumed(ticket);
            }
            let from_user_id = first.from_user_id.clone();
            let mut effective = effective_options(options);
            if let Some(choice) = adopted_relay(signaling, &first, &effective) {
                effective.to_mut().relay_choice = choice;
            }
            let options: &DialOptions = &effective;
            // The phone's early `wg-relay` came first (relay first): join the relay now,
            // while its `wg-init` is still being gathered, then wait for that. The cue bound
            // the session, so the Bearer token admits the join (with the ticket, if the
            // service stamped one).
            let mut early_join = None;
            if matches!(first.payload, SignalPayload::WgRelay { .. }) {
                if let Some(endpoint) = relay_endpoint(options).filter(|_| options.relay_first) {
                    options.timeline.mark("relay_early_join_started");
                    early_join = Some(roam::EarlyJoin::start(
                        endpoint,
                        first.session_id.clone(),
                        first.from.clone(),
                        first.relay_ticket.clone(),
                    ));
                }
                // No `wg-init` within the dial timeout (a little under it, so this
                // ends first): a stale cue. End quietly: a bye could end something the
                // phone still holds. Dropping `early_join` closes the join.
                let wait = async {
                    loop {
                        match events.next().await? {
                            SessionEvent::Signal(envelope) => match envelope.payload {
                                SignalPayload::WgInit { .. } => return Ok(envelope),
                                SignalPayload::Bye { reason } => return Err(DialError::Bye(reason)),
                                _ => {}
                            },
                            SessionEvent::Disconnected => {
                                return Err(DialError::Signaling("disconnected".into()));
                            }
                        }
                    }
                };
                first = match tokio::time::timeout(options.timeout.mul_f32(0.9), wait).await {
                    Ok(envelope) => envelope?,
                    Err(_) => return Err(DialError::Bye(EARLY_CUE_STALE.into())),
                };
            }
            // This side's relay ticket, if the service stamps one on the phone's `wg-init` (`relayTicket`).
            let relay_ticket = first.relay_ticket.clone();
            let SignalPayload::WgInit {
                public_key,
                endpoints: peer_endpoints,
                overlay_ip,
                lanes,
                relayed: peer_relayed,
                hop: peer_hop,
                relayed_tls: peer_relayed_tls,
                version: peer_version,
                relay: peer_relay,
                ticket_early: _,
            } = first.payload
            else {
                return Err(DialError::Unexpected("expected wg-init".into()));
            };
            let reliable = super::reliable_agreed(options, &lanes);
            let agreed = tunnel_input_lane(options, &lanes, reliable);
            let video_wanted = options.video_lane && super::video_lane_listed(&lanes);
            let webrtc_media_wanted =
                video_wanted && options.webrtc_media && super::webrtc_media_listed(&lanes);
            let peer_key = parse_key(&public_key)?;
            let peer_ip: Ipv4Addr = overlay_ip
                .parse()
                .map_err(|_| DialError::Unexpected("wg-init overlayIP is not IPv4".into()))?;
            let own_ip = if peer_ip == ANSWER_OVERLAY { DIALER_OVERLAY } else { ANSWER_OVERLAY };
            let socket = bind_udp().map_err(transport_error)?;
            let port = socket.local_addr().map_err(transport_error)?.port();
            let trickle = answer_trickles(options, peer_version);
            let (gathered, turn) = if trickle {
                // Host endpoints now; the STUN (and TURN) gather runs after
                // `wg-resp`, on the tunnel's socket (gather_after_answer).
                let endpoints = offered(host_endpoints(port, options), options);
                options.timeline.mark("answer_host_endpoints");
                (Gathered { endpoints, stun: Vec::new(), answered: 0 }, None)
            } else {
                let gathered = gather_for_answer(&socket, options).await;
                // `wg-resp` waited for this gather (STUN, maybe TURN).
                options.timeline.mark("answer_gathered");
                gathered
            };
            let wants_turn = !trickle && (no_plain_udp(options) || gathered.udp_looks_blocked());
            // A STUN answer came after all: the early allocation is dropped
            // (released) unused.
            let turn = if wants_turn { turn } else { None };
            let hop = hop_address(peer_hop.as_deref(), &peer_relayed, &peer_endpoints, options)
                .and_then(|addr| HopCarrier::peer(addr).ok());
            let relay_possible = options.relay.is_some() && peer_relay.is_some();
            if no_plain_udp(options) && turn.is_none() && hop.is_none() && !relay_possible {
                return Err(DialError::Transport("no TURN allocation, and plain UDP is off".into()));
            }
            let udp_blocked = !trickle && gathered.udp_looks_blocked();
            diagnose_gather(options, udp_blocked, turn.as_ref(), wants_turn);
            let own_relay_now = only_the_relay(options, udp_blocked, turn.as_ref());
            let relay_offer = relay_offer(options, own_relay_now);
            let relay = relay_plan(options, own_relay_now, peer_relay.as_deref(), relay_ticket, early_join);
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
                hop,
                stun,
                relay,
            };
            let tunnel = start_tunnel(signaling, spec, options)?;
            tunnel.session.follow(events.session);
            let keeper = dormant::Keeper::new(dormant::KeeperSpec {
                session: Arc::clone(&tunnel.session),
                dialer: false,
                peer_device: first.from.clone(),
                from_user_id,
                peer_ip,
                input_lane: agreed,
                reliable,
                path: tunnel.path.clone(),
                peer: tunnel.peer.clone(),
                tunnel_keys: tunnel_keys.clone(),
            });
            let guard = dormant::Lease::new(&keeper);
            let net = tunnel.session.net()?;
            tunnel.session.start_control(&net).await;
            if turn_missed {
                tunnel.session.retry_missing_turn();
            }
            let mut listener = net.listen(LINK_PORT).await.map_err(transport_error)?;
            // Listed back only once bound. The phone binds its end after this
            // answer, so this side's pings switch over on its first datagram.
            let class_lanes = class_offer().agreed(&lanes);
            let (classes_wanted, screen_wanted) = (class_lanes.classes, class_lanes.screen);
            let liveness = if lanes.iter().any(|lane| lane == crate::link::LIVENESS_LANE) {
                open_liveness(&net, peer_ip, false, classes_wanted, screen_wanted).await
            } else {
                None
            };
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
            let overlay = super::Overlay { net: Arc::clone(&net), peer_ip: IpAddr::V4(peer_ip) };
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
                            let mut lanes = super::answered_lanes(
                                options,
                                media.is_some(),
                                webrtc_media_wanted,
                                reliable,
                            );
                            if liveness.is_some() {
                                lanes.push(crate::link::LIVENESS_LANE.to_owned());
                                lanes.extend(class_lanes.lanes());
                            }
                            lanes
                        },
                        relayed: own_relayed,
                        relayed_tls: own_relayed_tls,
                        version: WG_VERSION,
                        relay: relay_offer,
                    },
                )
                .map_err(|e| DialError::Signaling(e.to_string()))?;
            options.timeline.mark("wg_resp_sent");
            if trickle {
                tunnel.session.gather_after_answer(port, options.timeline.clone());
            }
            // The router's mapping of this socket's port (a Mac with a mapper),
            // offered when it comes; the link never waits for it.
            tunnel.session.map_port(port);
            let stream =
                listener.accept().await.ok_or_else(|| DialError::Transport("tunnel closed".into()))?;
            // The phone's second connection is the input lane. Then the
            // listener serves resumed links on this tunnel (dormant).
            let resumes = Arc::downgrade(&keeper);
            // A reliable link has no input lane (the phone opens none): the
            // listener serves resumed links at once.
            let lane = if agreed && !reliable {
                let (tx, rx) = oneshot::channel();
                tokio::spawn(async move {
                    if accept_lane(&mut listener, tx, "dialed").await
                        && let Some(keeper) = resumes.upgrade()
                    {
                        keeper.serve_resumes(listener);
                    }
                });
                Some(rx)
            } else {
                keeper.serve_resumes(listener);
                None
            };
            drop(keeper);
            let webrtc_media = webrtc_media_wanted && media.is_some();
            dormant::superseded(false, &first.from);
            Ok(Dialed {
                tunnel_keys: Some(tunnel_keys),
                stream: Box::new(stream),
                hold: Some(hold_hook(&tunnel.session)),
                on_link: Some(guard.on_link()),
                path: tunnel.path,
                peer: tunnel.peer,
                guard: Box::new(guard),
                lane,
                webrtc_media,
                liveness,
                overlay: Some(overlay),
                reliable,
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

    /// A reliable link takes no input lane on either side: the Mac's
    /// listener would take the phone's lane for a resumed carrier.
    #[test]
    fn a_reliable_link_takes_no_input_lane_on_either_side() {
        let on = DialOptions { reliable: true, input_lane: true, ..DialOptions::default() };
        let lanes = vec![crate::link::INPUT_LANE.to_owned(), crate::RELIABLE_LANE.to_owned()];
        let reliable = super::super::reliable_agreed(&on, &lanes);
        assert!(reliable);
        assert!(!tunnel_input_lane(&on, &lanes, reliable));
        let plain = DialOptions { reliable: false, ..on };
        let reliable = super::super::reliable_agreed(&plain, &lanes);
        assert!(tunnel_input_lane(&plain, &lanes, reliable), "a plain link keeps its lane");
    }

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
        assert_eq!(send_class_of(&data(1312), Priority::Screen), SendClass::Input);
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
                route_to: Arc::new(watch::channel(None).0),
                control,
                relay_shared: Default::default(),
            },
            &DialOptions::default(),
        );
        let udp_from = |addr| Origin { path: UDP_PATH, addr: Some(addr) };
        underlay.authenticated(udp_from(old));
        assert_eq!(underlay.direct, Some(Route { carrier: Carrier::Udp, addr: old }));
        underlay.apply(Control::PeerEndpoints {
            hop: None,
            endpoints: vec![new.to_string(), lan],
            relayed: vec![new.to_string()],
            relayed_tls: vec![new.to_string()],
        });
        underlay.authenticated(udp_from(new));
        assert_eq!(underlay.direct, Some(Route { carrier: Carrier::Udp, addr: new }));
    }

    /// The phone moves networks: its old socket, bound to every interface,
    /// sends a few datagrams from the new network's address before the phone
    /// notices and opens a new socket, so the old socket's address there is
    /// learned and answers a probe. The phone's announcement (a new first
    /// endpoint) must drop it: a selector holding it sends into a closed
    /// socket until the silence watch gives up (the wificell tail).
    #[tokio::test]
    async fn a_moved_peer_announcement_forgets_the_old_sockets_learned_address() {
        let relayed_old: SocketAddr = "203.0.113.7:50000".parse().unwrap();
        let relayed_new: SocketAddr = "203.0.113.7:50001".parse().unwrap();
        let wifi_old: SocketAddr = "192.168.1.20:41000".parse().unwrap();
        let cell_old: SocketAddr = "10.97.0.11:41000".parse().unwrap();
        let cell_new: SocketAddr = "10.97.0.11:42000".parse().unwrap();
        let (reach_out, _reaches) = mpsc::unbounded_channel();
        let (_control, control) = mpsc::unbounded_channel();
        let mut underlay = HybridUnderlay::new(
            UnderlaySpec {
                socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
                peer_endpoints: &[wifi_old.to_string(), relayed_old.to_string()],
                peer_relayed: &[relayed_old.to_string()],
                peer_relayed_tls: &[],
                peer_version: WG_VERSION,
                turn: None,
                reach_out,
                path: watch::channel(LinkPath::NoPath).0,
                route_to: Arc::new(watch::channel(None).0),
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
        let udp_from = |addr| Origin { path: UDP_PATH, addr: Some(addr) };
        let now = Instant::now();
        underlay.authenticated(udp_from(wifi_old));
        answer_all(&mut underlay, now);
        // The swap: the old socket's datagrams now arrive from cell.
        underlay.authenticated(udp_from(cell_old));
        answer_all(&mut underlay, now + Duration::from_millis(10));
        assert!(underlay.learned.contains(&cell_old), "the old socket's cell address is learned");
        // The phone's new socket announces itself.
        underlay.apply(Control::PeerEndpoints {
            hop: None,
            endpoints: vec![cell_new.to_string(), relayed_new.to_string()],
            relayed: vec![relayed_new.to_string()],
            relayed_tls: vec![],
        });
        let stale = |route: Option<Route>| route.is_some_and(|r| r.addr == cell_old || r.addr == wifi_old);
        assert!(!underlay.learned.contains(&cell_old), "the old socket's learned address is gone");
        assert!(
            !stale(underlay.paths.current()),
            "the selector holds no old-socket path: {:?}",
            underlay.paths.current()
        );
        assert!(!stale(underlay.direct), "the route is not the old socket: {:?}", underlay.direct);
        // The new socket's first datagram takes the route.
        underlay.authenticated(udp_from(cell_new));
        assert_eq!(underlay.direct, Some(Route { carrier: Carrier::Udp, addr: cell_new }));
    }

    /// A repeated announcement (same first endpoint: the peer did not move)
    /// keeps what was learned from its datagrams: a NAT-mapped address no
    /// announcement names must stay a path.
    #[tokio::test]
    async fn an_unmoved_peer_announcement_keeps_learned_addresses() {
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
                route_to: Arc::new(watch::channel(None).0),
                control,
                relay_shared: Default::default(),
            },
            &DialOptions::default(),
        );
        underlay.authenticated(Origin { path: UDP_PATH, addr: Some(mapped) });
        assert!(underlay.learned.contains(&mapped));
        underlay.apply(Control::PeerEndpoints {
            hop: None,
            endpoints: vec![relayed.to_string(), "198.51.100.30:9".to_string()],
            relayed: vec![relayed.to_string()],
            relayed_tls: vec![],
        });
        assert!(underlay.learned.contains(&mapped), "an unmoved peer's learned address stays");
        assert_eq!(underlay.direct, Some(Route { carrier: Carrier::Udp, addr: mapped }));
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
                route_to: Arc::new(watch::channel(None).0),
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
                route_to: Arc::new(watch::channel(None).0),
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

    /// Leo's Mac and phone (2026-11-25, "so between mac and ios connections
    /// something broke"): the path flipped between Direct and TURN every 2
    /// to 5 s and WireGuard died with REKEY_TIMEOUT. The selector holds a
    /// direct path its probes proved, the peer's handshake initiation
    /// arrives through TURN (the direct path just dropped), and the answer
    /// went on the direct route alone. The initiator's repeats carry the
    /// same timestamp, which boringtun refuses, so that lost answer cost a
    /// 5 s REKEY_TIMEOUT per try. The answer also goes through the relays.
    #[tokio::test]
    async fn a_handshake_response_on_a_direct_route_also_goes_through_the_relays() {
        let direct = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
        let relay = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
        direct.set_nonblocking(true).unwrap();
        relay.set_nonblocking(true).unwrap();
        let (direct_addr, relay_addr) = (direct.local_addr().unwrap(), relay.local_addr().unwrap());
        let (reach_out, _reaches) = mpsc::unbounded_channel();
        let (_control, control) = mpsc::unbounded_channel();
        let mut underlay = HybridUnderlay::new(
            UnderlaySpec {
                socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
                peer_endpoints: &[direct_addr.to_string(), relay_addr.to_string()],
                peer_relayed: &[relay_addr.to_string()],
                peer_relayed_tls: &[],
                peer_version: WG_VERSION,
                turn: None,
                reach_out,
                path: watch::channel(LinkPath::NoPath).0,
                route_to: Arc::new(watch::channel(None).0),
                control,
                relay_shared: Default::default(),
            },
            &DialOptions::default(),
        );
        underlay.socket.writable().await.unwrap();
        let start = Instant::now();
        for (path, probe) in underlay.poll_probes(start).pings {
            underlay.on_pong(path, probe, start + Duration::from_millis(1));
        }
        let direct_route = Route { carrier: Carrier::Udp, addr: direct_addr };
        assert_eq!(underlay.paths.current(), Some(direct_route), "the selector holds the direct path");
        underlay.transmit(b"settle", SendClass::Bulk);
        assert_eq!(underlay.direct, Some(direct_route));
        let response = {
            let mut response = vec![0u8; cmux_transport::classify::WG_RESPONSE_LEN];
            response[0] = 2;
            response
        };
        let got = |socket: &std::net::UdpSocket| {
            let mut buffer = [0u8; 2048];
            std::iter::from_fn(|| socket.recv(&mut buffer).ok().map(|len| buffer[..len].to_vec()))
                .filter(|datagram| *datagram == response)
                .count()
        };
        let _ = (got(&direct), got(&relay));
        // The initiation came through the peer's TURN relay; boringtun answers it.
        underlay.authenticated(Origin { path: UDP_PATH, addr: Some(relay_addr) });
        underlay.send(&response);
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(got(&direct), 1, "the selected direct route carries the answer");
        assert!(got(&relay) >= 1, "the answer went on the direct route alone; a flap loses it");
        // Data keeps to the selected route: no relay copy.
        underlay.send(&[4, 0, 0, 0, 9, 9, 9, 9]);
        tokio::time::sleep(Duration::from_millis(50)).await;
        let mut buffer = [0u8; 2048];
        assert!(relay.recv(&mut buffer).is_err(), "data went through the relay too");
    }

    /// RFD 0229 Next 2, one harness for before and after: the selector holds
    /// a direct path and the peer's TURN relayed address is a second live
    /// path. For 20 s a person types 50 keys a second; the direct path loses
    /// 20% of them (a seeded pattern). Each lost key waits a TCP retransmit
    /// (200 ms or more) unless a copy rides the second path.
    async fn keystrokes_under_primary_loss(copy: bool) -> (usize, usize, u64) {
        let direct = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
        let relay = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
        direct.set_nonblocking(true).unwrap();
        relay.set_nonblocking(true).unwrap();
        let (direct_addr, relay_addr) = (direct.local_addr().unwrap(), relay.local_addr().unwrap());
        let (reach_out, _reaches) = mpsc::unbounded_channel();
        let (_control, control) = mpsc::unbounded_channel();
        let mut underlay = HybridUnderlay::new(
            UnderlaySpec {
                socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
                peer_endpoints: &[direct_addr.to_string(), relay_addr.to_string()],
                peer_relayed: &[relay_addr.to_string()],
                peer_relayed_tls: &[],
                peer_version: WG_VERSION,
                turn: None,
                reach_out,
                path: watch::channel(LinkPath::NoPath).0,
                route_to: Arc::new(watch::channel(None).0),
                control,
                relay_shared: Default::default(),
            },
            &DialOptions::default(),
        );
        underlay.input_copy.enabled = copy;
        underlay.socket.writable().await.unwrap();
        let direct_route = Route { carrier: Carrier::Udp, addr: direct_addr };
        let keys = 1000u32;
        let mut seen = HashSet::new();
        let mut lost_on_direct = 0usize;
        let mut buffer = [0u8; 2048];
        let mut seed = 0x2229_u32;
        for key in 0..keys {
            let now = Instant::now();
            for (path, probe) in underlay.poll_probes(now).pings {
                let on_direct = underlay.paths.route_of(path) == Some(direct_route);
                let rtt = if on_direct { 5 } else { 40 };
                underlay.on_pong(path, probe, now + Duration::from_millis(rtt));
            }
            // The Mac's echo arrives on the direct path: it is not quiet.
            underlay.paths.heard(direct_route, now);
            let mut keystroke = vec![0u8; 64];
            keystroke[0] = 4;
            keystroke[8..12].copy_from_slice(&key.to_le_bytes());
            underlay.send(&keystroke);
            seed = seed.wrapping_mul(1_103_515_245).wrapping_add(12_345);
            let dropped = (seed >> 16) % 100 < 20;
            while let Ok(len) = direct.recv(&mut buffer) {
                if len == 64 && buffer[0] == 4 {
                    if dropped {
                        lost_on_direct += 1;
                    } else {
                        seen.insert(u32::from_le_bytes(buffer[8..12].try_into().unwrap()));
                    }
                }
            }
            while let Ok(len) = relay.recv(&mut buffer) {
                if len == 64 && buffer[0] == 4 {
                    seen.insert(u32::from_le_bytes(buffer[8..12].try_into().unwrap()));
                }
            }
            tokio::time::advance(Duration::from_millis(20)).await;
        }
        assert_eq!(underlay.paths.current(), Some(direct_route), "the direct path stays the selected one");
        (keys as usize - seen.len(), lost_on_direct, underlay.input_copy.copies)
    }

    #[tokio::test(start_paused = true)]
    async fn a_keystroke_lost_on_the_direct_path_arrives_on_the_second_live_path() {
        let (missing_before, lost_before, copies_before) = keystrokes_under_primary_loss(false).await;
        let (missing_after, lost_after, copies_after) = keystrokes_under_primary_loss(true).await;
        eprintln!(
            "KEYSTROKE_SECOND_PATH primary_loss=20% keys=1000 missing_before={missing_before} (lost on direct {lost_before}, copies {copies_before}) missing_after={missing_after} (lost on direct {lost_after}, copies {copies_after})"
        );
        assert!(missing_before >= 150, "the harness drops about 20% on the direct path: {missing_before}");
        assert_eq!(missing_after, 0, "{missing_after} keystrokes reached the peer on no path");
        // Every keystroke, plus the odd Input-sized liveness ping the link sends.
        assert!(
            (1000..1010).contains(&copies_after),
            "every keystroke rode the second path once: {copies_after}"
        );
    }

    /// A bulk download's ACKs are small too: the copy budget keeps them to
    /// [`INPUT_COPY_PER_SECOND`] a second on the second path.
    #[tokio::test(start_paused = true)]
    async fn input_copies_are_capped_each_second() {
        let mut copy = InputCopy { enabled: true, window: None, in_window: 0, copies: 0 };
        let start = Instant::now();
        let taken = (0..1000).filter(|_| copy.take(start)).count();
        assert_eq!(taken, INPUT_COPY_PER_SECOND as usize);
        tokio::time::advance(Duration::from_secs(1)).await;
        assert!(copy.take(Instant::now()), "a new second has a new budget");
        copy.enabled = false;
        assert!(!copy.take(Instant::now()), "CMUX_LINK_INPUT_COPY=off copies nothing");
    }

    /// The flap itself, in paused time: for two minutes the direct path
    /// answers for 1 s and drops everything for the next 1.5 s, the relay
    /// carries every datagram, and the session sends data every 10 ms. A
    /// handshake initiation arrives through the relay every 1.7 s (a rekey
    /// lands anywhere in the flap). Each answer that reaches the peer on no
    /// route is a handshake the initiator restarts after REKEY_TIMEOUT
    /// (5 s), since its repeats are refused as replays. None may be lost.
    #[tokio::test(start_paused = true)]
    async fn a_flapping_direct_path_loses_no_handshake_response() {
        let direct = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
        let relay = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
        direct.set_nonblocking(true).unwrap();
        relay.set_nonblocking(true).unwrap();
        let (direct_addr, relay_addr) = (direct.local_addr().unwrap(), relay.local_addr().unwrap());
        let (reach_out, _reaches) = mpsc::unbounded_channel();
        let (_control, control) = mpsc::unbounded_channel();
        let mut underlay = HybridUnderlay::new(
            UnderlaySpec {
                socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
                peer_endpoints: &[direct_addr.to_string(), relay_addr.to_string()],
                peer_relayed: &[relay_addr.to_string()],
                peer_relayed_tls: &[],
                peer_version: WG_VERSION,
                turn: None,
                reach_out,
                path: watch::channel(LinkPath::NoPath).0,
                route_to: Arc::new(watch::channel(None).0),
                control,
                relay_shared: Default::default(),
            },
            &DialOptions::default(),
        );
        underlay.socket.writable().await.unwrap();
        let mut response = vec![0u8; cmux_transport::classify::WG_RESPONSE_LEN];
        response[0] = 2;
        let delivered = |socket: &std::net::UdpSocket, up: bool| {
            let mut buffer = [0u8; 2048];
            let mut count = 0;
            while let Ok(len) = socket.recv(&mut buffer) {
                count += usize::from(up && buffer[..len] == response[..]);
            }
            count
        };
        let step = Duration::from_millis(10);
        let start = Instant::now();
        let (mut handshakes, mut lost, mut direct_held_at_loss) = (0, 0, 0);
        let mut next_handshake = start + Duration::from_millis(3000);
        while Instant::now() < start + Duration::from_secs(120) {
            let now = Instant::now();
            let up = (now - start).as_millis() % 2500 < 1000;
            let due = underlay.poll_probes(now).pings;
            for (path, probe) in due {
                let on_direct = underlay.paths.route_of(path).is_some_and(|route| route.addr == direct_addr);
                if up || !on_direct {
                    underlay.on_pong(path, probe, now + Duration::from_millis(300));
                }
            }
            underlay.send(&[4, 0, 0, 0, 1, 2, 3, 4]);
            let _ = (delivered(&direct, false), delivered(&relay, false));
            if now >= next_handshake {
                next_handshake = now + Duration::from_millis(370);
                handshakes += 1;
                let held = underlay.direct;
                underlay.authenticated(Origin { path: UDP_PATH, addr: Some(relay_addr) });
                underlay.send(&response);
                if delivered(&direct, up) + delivered(&relay, true) == 0 {
                    lost += 1;
                    direct_held_at_loss += usize::from(held.is_some_and(|route| route.addr == direct_addr));
                }
            }
            tokio::time::advance(step).await;
        }
        eprintln!(
            "flap: {handshakes} handshakes, {lost} answers lost ({direct_held_at_loss} on the held direct route)"
        );
        assert!(handshakes >= 60);
        assert_eq!(
            lost, 0,
            "{lost} of {handshakes} handshake answers lost: each a 5 s REKEY_TIMEOUT restart"
        );
    }

    /// A liveness pong expects nothing back, so the quiet after it does not
    /// make the route suspect; a ping, like data, does.
    #[tokio::test]
    async fn a_liveness_answer_arms_no_silence_watch() {
        let peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let mapped = peer.local_addr().unwrap();
        let (reach_out, _reaches) = mpsc::unbounded_channel();
        let (_control, control) = mpsc::unbounded_channel();
        let mut underlay = HybridUnderlay::new(
            UnderlaySpec {
                socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
                peer_endpoints: &[mapped.to_string()],
                peer_relayed: &[],
                peer_relayed_tls: &[],
                peer_version: WG_VERSION,
                turn: None,
                reach_out,
                path: watch::channel(LinkPath::NoPath).0,
                route_to: Arc::new(watch::channel(None).0),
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
        assert_eq!(underlay.paths.current(), Some(Route { carrier: Carrier::Udp, addr: mapped }));
        // Settle the route: every probe answered, so its next one is an
        // interval away.
        let mut at = start;
        for _ in 0..40 {
            at += Duration::from_millis(100);
            for (path, probe) in underlay.poll_probes(at).pings {
                underlay.on_pong(path, probe, at + Duration::from_millis(1));
            }
        }
        underlay.socket.writable().await.unwrap();
        underlay.send_liveness(b"pong", true);
        let due = underlay.poll_probes(at + Duration::from_millis(300)).pings;
        assert!(due.is_empty(), "a pong starts no silence watch: {due:?}");
        underlay.send_liveness(b"ping", false);
        let due = underlay.poll_probes(at + Duration::from_millis(600)).pings;
        assert!(!due.is_empty(), "the quiet after a ping probes the route at once");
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
                route_to: Arc::new(watch::channel(None).0),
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

    /// A Mac behind NAT answers `wg-init` with private addresses only and
    /// trickles its relayed one after its STUN. The phone's initiation,
    /// sent before that, reached none of them; the trickle sends it again
    /// at once to the new relayed address instead of after
    /// [`HANDSHAKE_REPEATS`]`[0]` (netlab: link ready 117 or 295 ms by
    /// whether the trickle beat the first send).
    #[tokio::test(start_paused = true)]
    async fn a_trickled_relayed_address_gets_the_pending_initiation_at_once() {
        let private = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
        let relay = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
        for socket in [&private, &relay] {
            socket.set_nonblocking(true).unwrap();
        }
        let (private_addr, relayed) = (private.local_addr().unwrap(), relay.local_addr().unwrap());
        let (reach_out, _reaches) = mpsc::unbounded_channel();
        let (_control, control) = mpsc::unbounded_channel();
        let mut underlay = HybridUnderlay::new(
            UnderlaySpec {
                socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
                peer_endpoints: &[private_addr.to_string()],
                peer_relayed: &[],
                peer_relayed_tls: &[],
                peer_version: WG_VERSION,
                turn: None,
                reach_out,
                path: watch::channel(LinkPath::NoPath).0,
                route_to: Arc::new(watch::channel(None).0),
                control,
                relay_shared: Default::default(),
            },
            &DialOptions::default(),
        );
        underlay.socket.writable().await.unwrap();
        let copies = |peer: &std::net::UdpSocket| {
            let mut buffer = [0u8; 256];
            std::iter::from_fn(|| peer.recv(&mut buffer).ok()).count()
        };
        let mut initiation = vec![0u8; cmux_transport::classify::WG_INITIATION_LEN];
        initiation[0] = 1;
        underlay.send(&initiation);
        let _ = copies(&private);
        assert_eq!(copies(&relay), 0, "the relayed address was not known yet");
        // The trickle; no time passes (the clock is paused).
        underlay.apply(Control::PeerEndpoints {
            endpoints: vec![private_addr.to_string(), relayed.to_string()],
            relayed: vec![relayed.to_string()],
            relayed_tls: Vec::new(),
            hop: None,
        });
        assert!(copies(&relay) >= 1, "the pending initiation waited for its repeat timer");
        // Once answered, a trickle sends no initiation again.
        underlay.authenticated(Origin { path: UDP_PATH, addr: Some(relayed) });
        let _ = copies(&relay);
        let _ = copies(&private);
        underlay.apply(Control::PeerEndpoints {
            endpoints: vec![private_addr.to_string(), relayed.to_string()],
            relayed: vec![relayed.to_string()],
            relayed_tls: Vec::new(),
            hop: None,
        });
        let mut buffer = [0u8; 256];
        let resent = std::iter::from_fn(|| relay.recv(&mut buffer).ok().map(|len| (len, buffer[0])))
            .filter(|&(len, kind)| len == cmux_transport::classify::WG_INITIATION_LEN && kind == 1)
            .count();
        assert_eq!(resent, 0, "an answered initiation was sent again");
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
                route_to: Arc::new(watch::channel(None).0),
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
            hop: None,
            endpoints: Vec::new(),
            relayed: Vec::new(),
            relayed_tls: Vec::new(),
        });
        underlay.authenticated(udp_from(new));
        assert_eq!(underlay.direct, Some(Route { carrier: Carrier::Udp, addr: new }));
        underlay.apply(Control::PeerEndpoints {
            hop: None,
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

    #[test]
    fn hop_endpoint_requires_an_offered_relay_and_udp() {
        let addr = "192.0.2.10:8421";
        let offer = vec![addr.to_owned()];
        let mut options = DialOptions { relay_only: true, ..Default::default() };
        assert_eq!(hop_address(Some(addr), &offer, &offer, &options), Some(addr.parse().unwrap()));
        assert_eq!(hop_address(None, &offer, &offer, &options), None);
        assert_eq!(hop_address(Some(addr), &[], &offer, &options), None);
        assert_eq!(hop_address(Some(addr), &offer, &[], &options), None);
        options.block_udp = true;
        assert_eq!(hop_address(Some(addr), &offer, &offer, &options), None);
    }

    #[tokio::test]
    async fn ready_turn_can_start_the_session_while_hop_bind_is_pending() {
        let server = crate::testing::TestTurn::start().await;
        let silent = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let options = DialOptions {
            ice_servers: vec![
                server.udp_only(),
                crate::api::IceServer::hop(format!("hop://{}", silent.local_addr().unwrap()), "test"),
            ],
            relay_only: true,
            ..DialOptions::default()
        };
        // The PoP never answers. TURN must finish the gather independently.
        let (_, turn, hop, pending) = gather_dial(&bind_udp().unwrap(), &options, None).await;
        assert!(turn.carrier.is_some());
        assert!(hop.is_none());
        assert_eq!(pending.len(), 1);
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
                route_to: Arc::new(watch::channel(None).0),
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
        let (stun_side, turn_side) = stun_turn_link(false);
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

    /// A dial's gather and allocation as `dial_wireguard` runs them, with what
    /// it teaches the network (`udp_memory`); the allocation's own time.
    async fn dial_gather(options: &DialOptions) -> (Gathered, Option<TurnCarrier>, Duration) {
        let socket = bind_udp().unwrap();
        let (stun_side, turn_side) = stun_turn_link(options.remember_udp);
        let epoch = stun_side.epoch;
        let started = Instant::now();
        let allocation = async {
            let turn = turn_beside(options, true, turn_side).await;
            (turn, started.elapsed())
        };
        let (gathered, (turn, took)) =
            tokio::join!(gather_endpoints(&socket, options, Some(stun_side)), allocation);
        remember_udp(options, epoch, &gathered, turn.carrier.as_ref());
        (gathered, turn.carrier, took)
    }

    /// Ledger row 6h: a network an earlier dial found UDP-silent (a hotel)
    /// costs the next dial no UDP wait: its allocation takes TLS at once
    /// instead of after STUN_SILENT. A dial without `remember_udp` (the Mac,
    /// tools) neither learns nor uses it, a new network starts unknown, and a
    /// network whose STUN answers clears the mark.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn the_next_dial_on_a_udp_silent_network_takes_tls_at_once() {
        let _one =
            super::super::udp_memory::tests::SERIAL.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        super::super::udp_memory::reset_for_test();
        let turn = crate::testing::TestTurn::start().await;
        turn.set_udp_blocked(true);
        let silent = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let mut ice = turn.ice.clone();
        ice.urls.push(format!("stun:{}", silent.local_addr().unwrap()));
        let forgetful = DialOptions {
            ice_servers: vec![ice],
            turn_tls_roots: Some(std::sync::Arc::clone(&turn.roots)),
            include_loopback: true,
            ..DialOptions::default()
        };
        let phone = DialOptions { remember_udp: true, ..forgetful.clone() };

        let (_, carrier, took) = dial_gather(&forgetful).await;
        assert!(carrier.expect("TURN over TLS").transport.is_stream());
        assert!(took >= STUN_SILENT, "no memory yet: UDP had its {STUN_SILENT:?} ({took:?})");
        assert!(!super::super::udp_memory::udp_silent_here(), "a dial without remember_udp taught nothing");

        let (_, _, took) = dial_gather(&phone).await;
        assert!(took >= STUN_SILENT, "the first phone dial learns ({took:?})");
        assert!(super::super::udp_memory::udp_silent_here());
        let (gathered, carrier, took) = dial_gather(&phone).await;
        assert!(carrier.expect("TURN over TLS").transport.is_stream());
        assert!(gathered.udp_looks_blocked(), "STUN is still asked: {gathered:?}");
        assert!(took < STUN_SILENT, "the second took TLS at once ({took:?})");
        let (_, _, took) = dial_gather(&forgetful).await;
        assert!(took >= STUN_SILENT, "a dial without remember_udp ignores the mark ({took:?})");

        super::super::udp_memory::network_changed();
        let (_, _, took) = dial_gather(&phone).await;
        assert!(took >= STUN_SILENT, "a new network starts unknown ({took:?})");

        // The same network passing UDP now: STUN answers, the mark goes.
        let answering = answering_stun().await;
        let mut open = turn.ice.clone();
        open.urls.push(format!("stun:{answering}"));
        turn.set_udp_blocked(false);
        let (gathered, _, _) = dial_gather(&DialOptions { ice_servers: vec![open], ..phone.clone() }).await;
        assert!(gathered.answered > 0, "{gathered:?}");
        assert!(!super::super::udp_memory::udp_silent_here(), "a STUN answer clears the mark");
        drop(silent);
    }

    /// Relay first: the dial's TLS attempt starts with the gather, not once
    /// STUN has been silent for STUN_SILENT, so on a network that drops UDP
    /// the TLS connection and the silence overlap instead of adding up
    /// (the hotel row of the connectivity lab, about 506 ms before). A Mac
    /// answering still waits for the silence.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_dial_opens_its_tls_attempt_before_stun_goes_silent() {
        let turn = crate::testing::TestTurn::start().await;
        turn.set_udp_blocked(true);
        let silent = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let mut ice = turn.ice.clone();
        ice.urls.push(format!("stun:{}", silent.local_addr().unwrap()));
        let options = DialOptions {
            ice_servers: vec![ice],
            turn_tls_roots: Some(std::sync::Arc::clone(&turn.roots)),
            include_loopback: true,
            ..DialOptions::default()
        };
        for (eager, want) in [(false, 0), (true, 1)] {
            let before = turn.stream_connections();
            let options = options.clone();
            let gather = tokio::spawn(async move { gather_beside_turn(&options, eager).await });
            tokio::time::sleep(STUN_SILENT / 2).await;
            let opened = turn.stream_connections() - before;
            assert_eq!(opened, want, "eager {eager}: {opened} TLS connections before STUN went silent");
            let (_, carrier, took) = gather.await.unwrap();
            assert!(carrier.expect("a TURN allocation over TLS").transport.is_stream(), "eager {eager}");
            assert!(
                took >= STUN_SILENT,
                "eager {eager}: the gather ended before STUN went silent ({took:?})"
            );
        }
        drop(silent);
    }

    /// Where STUN answers, the allocation stays on UDP. The dial (eager)
    /// opens its TLS attempt beside UDP from the start (relay first) and
    /// drops it when UDP wins; a Mac (not eager) takes no allocation and
    /// opens no TLS connection.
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
        let (gathered, carrier, _) = gather_beside_turn(&options, false).await;
        assert_eq!(gathered.answered, 1, "{gathered:?}");
        assert!(carrier.is_none(), "a Mac whose STUN answered took an allocation");
        assert_eq!(
            turn.stream_connections(),
            0,
            "a Mac on a network that passes UDP opened a TLS connection"
        );
        let (gathered, carrier, _) = gather_beside_turn(&options, true).await;
        assert_eq!(gathered.answered, 1, "{gathered:?}");
        let carrier = carrier.expect("a TURN allocation over UDP");
        assert!(!carrier.transport.is_stream(), "{:?}", carrier.transport);
        assert!(
            turn.stream_connections() <= 1,
            "a dial opened {} TLS connections",
            turn.stream_connections()
        );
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
