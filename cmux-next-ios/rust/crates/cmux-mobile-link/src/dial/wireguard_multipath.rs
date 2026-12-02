//! Wi-Fi and cell together (ultra-connectivity P3, RFD 0164 B6).
//!
//! The platform tells the link which interfaces are up ([`set_interfaces`],
//! from iOS `NWPathMonitor`, one entry per interface); the policy is here.
//! When the primary interface is not cellular and a cellular interface is
//! up too, every live session that the peer can take it on
//! ([`MULTIPATH_VERSION`]) gets a second UDP socket bound to the cellular
//! interface. Its routes are probed like the primary socket's, but kept
//! out of the session's path selector: they never carry bulk while a path
//! on the primary interface lives. What they do carry:
//!
//! - every [`crate::class_queue::SendClass::Input`] datagram (keystrokes,
//!   small echo, TCP ACKs, class 0 and 1 datagrams) a second time, so a
//!   Wi-Fi that stalls or dies loses no keystroke and no echo;
//! - everything, while no primary path is alive (the selector holds none or
//!   suspects its route): the session rides cell from the first unanswered
//!   probe, not after a roam;
//! - the session itself once Wi-Fi is gone: [`set_interfaces`] without the
//!   primary promotes the warm socket (its NAT mapping is open and the peer
//!   already probes it), so the move costs no handshake and no new mapping.
//!
//! The peer learns which of the phone's addresses are cellular from the
//! roam announcement's `metered` list and keeps them out of its own
//! selector the same way: it duplicates its echo onto them, and moves bulk
//! there only when nothing else is alive.
//!
//! Off when the person turned it off ([`set_cellular_assist`]), in Low Data
//! Mode (a constrained interface), and while the app is backgrounded.

use std::collections::{HashSet, VecDeque};
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::ops::Deref;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::task::{Context, Poll};
use std::time::Duration;

use cmux_transport::{DatagramClass, PathId, classify};
use cmux_wg::{Origin, Received};
use serde::{Deserialize, Serialize};
use tokio::io::ReadBuf;
use tokio::net::UdpSocket;
use tokio::sync::mpsc;
use tokio::time::Instant;

use super::{Carrier, HybridUnderlay, Route, UDP_PATH, no_plain_udp};
use crate::class_queue::{INPUT_MAX, SendClass};

/// The `wg-offer` / `wg-answer` protocol version at which a side takes a
/// second socket's datagrams and the `metered` announcement list.
pub const MULTIPATH_VERSION: u32 = 3;

/// What an interface is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum InterfaceKind {
    Wifi,
    Cellular,
    Wired,
    Other,
}

/// One network interface that is up, as the platform sees it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NetInterface {
    /// The BSD name (`en0`, `pdp_ip0`; Linux `wlan0`, `wwan0`).
    pub name: String,
    pub kind: InterfaceKind,
    /// The OS marks it expensive (cellular, a personal hotspot).
    pub expensive: bool,
    /// Low Data Mode is on for it.
    pub constrained: bool,
    /// The OS's preferred interface (the default route).
    pub primary: bool,
}

/// The interfaces up now, as the platform last said.
static INTERFACES: Mutex<Vec<NetInterface>> = Mutex::new(Vec::new());
/// The person allows cell beside Wi-Fi (on unless they turn it off).
static CELLULAR_ASSIST: AtomicBool = AtomicBool::new(true);

/// The platform's interfaces changed. Every live session gets or drops its
/// second socket at once, and one whose primary interface went away moves
/// onto its warm second socket.
pub fn set_interfaces(interfaces: Vec<NetInterface>) {
    // One report of the path: the primary's kind is also the cellular flag
    // Ultra's repair cap reads ([`super::set_cellular_path`]). An empty list
    // says nothing about the path and leaves the flag as it was.
    if let Some(primary) = interfaces.iter().find(|interface| interface.primary) {
        super::set_cellular_path(primary.kind == InterfaceKind::Cellular);
    }
    *INTERFACES.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = interfaces;
    super::apply_multipath_to_live_sessions();
}

/// The interfaces [`set_interfaces`] stored last.
pub fn interfaces() -> Vec<NetInterface> {
    INTERFACES.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone()
}

/// The person's setting: cell carries a second copy of keystrokes and echo
/// while Wi-Fi is up.
pub fn set_cellular_assist(allowed: bool) {
    CELLULAR_ASSIST.store(allowed, Ordering::Relaxed);
    super::apply_multipath_to_live_sessions();
}

pub fn cellular_assist() -> bool {
    CELLULAR_ASSIST.load(Ordering::Relaxed)
}

/// The interface a second socket should be bound to, if any: a cellular
/// interface beside a primary that is not cellular, with nothing in Low
/// Data Mode, the person's consent and the app in the foreground.
pub fn secondary_interface(
    interfaces: &[NetInterface],
    allowed: bool,
    backgrounded: bool,
) -> Option<NetInterface> {
    if !allowed || backgrounded || interfaces.iter().any(|interface| interface.constrained) {
        return None;
    }
    let primary = interfaces.iter().find(|interface| interface.primary)?;
    if primary.kind == InterfaceKind::Cellular {
        return None;
    }
    interfaces
        .iter()
        .find(|interface| interface.kind == InterfaceKind::Cellular && !interface.primary)
        .cloned()
}

/// Datagrams from the second socket (beside `UDP_PATH`, `TURN_PATH` and
/// `RELAY_PATH`, which is 3).
pub(super) const SECONDARY_PATH: PathId = PathId(4);

/// A peer address heard within this long is where copies go.
const HEARD_RECENT: Duration = Duration::from_secs(14);
/// A roam this soon after a promotion keeps the promoted socket: the OS
/// reports the network change after the promotion already moved the
/// session, and a fresh socket would only throw the warm mapping away.
const PROMOTED_KEEP: Duration = Duration::from_secs(5);
/// Peer addresses a copy goes to before one answered on the second socket.
const MAX_SPRAY: usize = 6;
/// After the second socket's address went to the peer (as metered), copies
/// wait this long before they go to an address not heard on it: a peer
/// that sees them first takes the address for an ordinary path.
const ANNOUNCE_GRACE: Duration = Duration::from_millis(300);
/// Receive errors in a row on the second socket before it waits.
const MAX_ERRORS: usize = 8;
/// The second socket's first STUN retry; each later one waits twice as
/// long, up to [`STUN_RETRY_MAX`]. One request lost on a lossy carrier link
/// (or in a carrier NAT's first-packet race) must not leave the peer without
/// the metered address: then no copy goes out before Wi-Fi dies.
const STUN_RETRY_FIRST: Duration = Duration::from_millis(200);
const STUN_RETRY_MAX: Duration = Duration::from_secs(2);
/// Small data datagrams that authenticated, kept so a copy that lost the
/// race (WireGuard's replay window drops it unread) can still be told from
/// a stranger's: at most this many, for at most [`AUTHENTIC_KEEP`].
const AUTHENTIC_MAX: usize = 128;
const AUTHENTIC_KEEP: Duration = Duration::from_secs(2);

/// A small WireGuard data datagram's identity: receiver index and counter
/// (bytes 4..16) and its Poly1305 tag (the last 16 bytes). The tag is a MAC
/// under the session key over that header and the ciphertext, so nobody
/// without the key makes a datagram with the key of one that authenticated
/// except by copying it whole.
type CopyKey = [u8; 28];

fn copy_key(datagram: &[u8]) -> Option<CopyKey> {
    if datagram.len() > INPUT_MAX || classify(datagram) != DatagramClass::WireGuardData {
        return None;
    }
    let mut key = [0u8; 28];
    key[..12].copy_from_slice(&datagram[4..16]);
    key[12..].copy_from_slice(&datagram[datagram.len() - 16..]);
    Some(key)
}

/// A tunnel UDP socket: IPv4, or dual-stack IPv6 (a second socket on an
/// IPv6-only cellular network, 464XLAT or NAT64). On a dual-stack one an
/// IPv4 target leaves as `::ffff:a.b.c.d` (Darwin refuses an IPv4 sockaddr
/// on an IPv6 socket) and an IPv4 source comes back as plain IPv4, so the
/// addresses it sees compare equal to the peer's and STUN servers'.
///
/// An IPv4 one answers each peer address from the local address its
/// datagrams arrive at ([`super::reply_source`]), not the default route's:
/// a Mac on one subnet over Wi-Fi and Ethernet at once otherwise answers a
/// phone from an address it never dialed.
pub(super) struct TunnelSocket {
    socket: UdpSocket,
    v6: bool,
    reply: Option<super::reply_source::ReplySource>,
}

impl TunnelSocket {
    pub(super) fn new(socket: UdpSocket) -> Self {
        let v6 = socket.local_addr().is_ok_and(|addr| addr.is_ipv6());
        let reply = if v6 { None } else { super::reply_source::ReplySource::enable(&socket) };
        Self { socket, v6, reply }
    }

    fn wire(&self, target: SocketAddr) -> SocketAddr {
        match target {
            SocketAddr::V4(v4) if self.v6 => SocketAddr::from((v4.ip().to_ipv6_mapped(), v4.port())),
            _ => target,
        }
    }

    pub(super) fn try_send_to(&self, datagram: &[u8], target: SocketAddr) -> io::Result<usize> {
        if let Some(reply) = &self.reply
            && let SocketAddr::V4(v4) = target
            && let Some(local) = reply.source_for(target)
        {
            let sent = self.socket.try_io(tokio::io::Interest::WRITABLE, || {
                super::reply_source::send_from(&self.socket, datagram, v4, local)
            });
            match sent {
                // The address left this machine (a roam): let the OS choose again.
                Err(error) if matches!(error.raw_os_error(), Some(libc::EADDRNOTAVAIL | libc::EINVAL)) => {
                    reply.forget(target);
                }
                other => return other,
            }
        }
        self.socket.try_send_to(datagram, self.wire(target))
    }

    pub(super) fn poll_recv_from(
        &self,
        cx: &mut Context<'_>,
        buffer: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<SocketAddr>> {
        let Some(reply) = &self.reply else {
            return self
                .socket
                .poll_recv_from(cx, buffer)
                .map_ok(|source| if self.v6 { canonical(source) } else { source });
        };
        loop {
            std::task::ready!(self.socket.poll_recv_ready(cx))?;
            let received = self.socket.try_io(tokio::io::Interest::READABLE, || {
                super::reply_source::recv(&self.socket, buffer.initialize_unfilled())
            });
            match received {
                Ok((len, source, local)) => {
                    buffer.advance(len);
                    if let Some(local) = local {
                        reply.note(source, local, std::time::Instant::now());
                    }
                    return Poll::Ready(Ok(source));
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => continue,
                Err(error) => return Poll::Ready(Err(error)),
            }
        }
    }
}

impl Deref for TunnelSocket {
    type Target = UdpSocket;
    fn deref(&self) -> &UdpSocket {
        &self.socket
    }
}

/// `::ffff:a.b.c.d` as `a.b.c.d`.
fn canonical(addr: SocketAddr) -> SocketAddr {
    SocketAddr::new(addr.ip().to_canonical(), addr.port())
}

/// A socket bound to the second interface, as the session hands it over.
pub(super) struct SecondarySocket {
    /// Not yet registered with the runtime: the platform's call that binds
    /// it may come on any thread; the tunnel task takes it on its own.
    pub socket: std::net::UdpSocket,
    pub interface: String,
    /// Where to ask its reflexive address, and where the answer goes (the
    /// session announces it as metered).
    pub stun: Vec<SocketAddr>,
    pub reflexive: mpsc::UnboundedSender<Option<SocketAddr>>,
}

pub(super) struct Secondary {
    socket: TunnelSocket,
    interface: String,
    /// The peer address its datagrams last came from on this socket.
    peer: Option<SocketAddr>,
    last_heard: Option<Instant>,
    stun: Vec<([u8; 12], SocketAddr)>,
    reflexive: mpsc::UnboundedSender<Option<SocketAddr>>,
    /// When its reflexive address went to the session for the peer.
    announced: Option<Instant>,
    /// When the unanswered STUN requests go again, and the wait after that.
    stun_retry: (Instant, Duration),
}

impl Secondary {
    fn heard_peer(&self, now: Instant) -> Option<SocketAddr> {
        self.peer.filter(|_| self.last_heard.is_some_and(|at| now.duration_since(at) <= HEARD_RECENT))
    }

    fn stun_answer(&mut self, datagram: &[u8], source: SocketAddr) -> bool {
        let Some(index) = self.stun.iter().position(|(_, server)| *server == source) else { return false };
        let Ok(reflexive) = cmux_transport::stun::parse_binding_success(datagram, &self.stun[index].0) else {
            return false;
        };
        self.stun.swap_remove(index);
        tracing::debug!(%reflexive, interface = self.interface, "the second socket's address, announced as metered");
        let _ = self.reflexive.send(Some(reflexive));
        self.announced.get_or_insert_with(Instant::now);
        true
    }

    /// Send the unanswered STUN requests again when their wait is over.
    fn retry_stun(&mut self, now: Instant) {
        if self.stun.is_empty() || now < self.stun_retry.0 {
            return;
        }
        let gap = self.stun_retry.1;
        self.stun_retry = (now + gap, (gap * 2).min(STUN_RETRY_MAX));
        for (transaction, server) in &self.stun {
            let _ = self.socket.try_send_to(&cmux_transport::stun::binding_request(*transaction), *server);
        }
        tracing::debug!(
            interface = self.interface,
            pending = self.stun.len(),
            "the second socket asks STUN again"
        );
    }
}

/// An underlay's second-interface state, on either side.
#[derive(Default)]
pub(super) struct Assist {
    /// The phone: its socket on the cellular interface.
    secondary: Option<Secondary>,
    /// The Mac: the phone's addresses on its metered interface, as it
    /// announced them ([`HybridUnderlay::is_metered`]).
    peer_metered: HashSet<SocketAddr>,
    /// The Mac: the metered address the phone's authenticated datagrams
    /// last came from.
    metered_from: Option<(SocketAddr, Instant)>,
    /// The Mac: the small data datagram last handed to WireGuard, and where
    /// from; it joins [`Assist::authentic`] if WireGuard authenticates it.
    handed: Option<(Origin, CopyKey)>,
    /// The Mac: small data datagrams that authenticated lately (newest
    /// last). A byte-for-byte copy of one, arriving from a metered address,
    /// is the phone's losing copy: authenticated by the tag it shares.
    authentic: VecDeque<(CopyKey, Instant)>,
    /// When a promotion moved the session onto the warm socket.
    promoted: Option<Instant>,
    /// Copies sent on the second interface (telemetry and tests).
    pub(super) copies: u64,
    /// Datagrams the primary socket returned in a row: past
    /// [`PRIMARY_BURST`] the second socket is read first once, so a busy
    /// Wi-Fi socket never starves the cell one.
    pub(super) primary_streak: usize,
}

/// See [`Assist::primary_streak`].
pub(super) const PRIMARY_BURST: usize = 16;

impl HybridUnderlay {
    /// A path on the primary interface answers and the selector trusts it.
    fn primary_alive(&self) -> bool {
        self.paths.drives() && !self.paths.suspect()
    }

    /// Compared by IP (a carrier NAT may map another port toward us than
    /// toward the STUN server), unless the phone's current route shares
    /// that IP (both interfaces behind one NAT, or loopback): then only the
    /// exact address.
    pub(super) fn is_metered(&self, addr: SocketAddr) -> bool {
        let metered = &self.assist.peer_metered;
        if metered.contains(&addr) {
            return true;
        }
        let shared = self.direct.is_some_and(|route| route.addr.ip() == addr.ip());
        !shared && metered.iter().any(|metered| metered.ip() == addr.ip())
    }

    /// Take (`Some`) or drop the second socket.
    pub(super) fn attach_secondary(&mut self, socket: Option<SecondarySocket>) {
        if let Some(old) = self.assist.secondary.take() {
            tracing::debug!(interface = old.interface, "WireGuard drops its second socket");
        }
        let Some(SecondarySocket { socket, interface, stun, reflexive }) = socket else { return };
        let socket = match UdpSocket::from_std(socket) {
            Ok(socket) => TunnelSocket::new(socket),
            Err(error) => {
                tracing::debug!(%error, interface, "second socket not taken");
                return;
            }
        };
        tracing::debug!(
            interface,
            local = ?socket.local_addr().ok(),
            stun = stun.len(),
            "WireGuard takes a second socket"
        );
        // Every transaction is kept, sent or not: a socket the runtime just
        // took may refuse its first send, and a request that never left must
        // be asked again like one lost on the way.
        let mut transactions = Vec::new();
        let mut unsent = false;
        for server in stun {
            let mut transaction = [0u8; 12];
            getrandom::fill(&mut transaction).expect("operating system randomness");
            let request = cmux_transport::stun::binding_request(transaction);
            unsent |= socket.try_send_to(&request, server).is_err();
            transactions.push((transaction, server));
        }
        let first_retry = if unsent { Duration::ZERO } else { STUN_RETRY_FIRST };
        self.assist.secondary = Some(Secondary {
            socket,
            interface,
            peer: None,
            last_heard: None,
            stun: transactions,
            reflexive,
            announced: None,
            stun_retry: (Instant::now() + first_retry, STUN_RETRY_FIRST),
        });
        self.wake_receiver();
    }

    /// The peer named its metered addresses (none: it has no second
    /// interface now). They leave the selector's paths.
    pub(super) fn set_peer_metered(&mut self, addresses: &[String]) {
        self.assist.peer_metered =
            addresses.iter().filter_map(|text| text.parse::<SocketAddr>().ok()).collect();
        tracing::debug!(metered = ?self.assist.peer_metered, "the peer's metered addresses");
        let learned = std::mem::take(&mut self.learned);
        self.learned = learned.into_iter().filter(|addr| !self.is_metered(*addr)).collect();
        // A cellular route learned before the announcement arrived must not
        // keep carrying bulk: demote it, and the selector picks again.
        if self.direct.is_some_and(|route| {
            route.carrier == Carrier::Udp && self.assist.peer_metered.contains(&route.addr)
        }) {
            self.direct = None;
            self.pinned_until = None;
            self.demote("the route's address is metered");
        }
        if self.assist.metered_from.is_some_and(|(addr, _)| !self.is_metered(addr)) {
            self.assist.metered_from = None;
        }
        if self.assist.peer_metered.is_empty() {
            self.assist.handed = None;
            self.assist.authentic.clear();
        }
    }

    /// After `transmit`: a second copy of a keystroke, echo or ACK on the
    /// second interface, and of everything while no primary path is alive.
    pub(super) fn assist_send(&mut self, datagram: &[u8], class: SendClass) {
        if self.assist.secondary.is_none() && self.assist.metered_from.is_none() {
            return;
        }
        let now = Instant::now();
        if let Some(secondary) = &mut self.assist.secondary {
            secondary.retry_stun(now);
        }
        let alive = self.primary_alive();
        if alive && !matches!(class, SendClass::Input | SendClass::Control) {
            return;
        }
        if let Some(secondary) = &self.assist.secondary {
            let targets: Vec<SocketAddr> = match secondary.heard_peer(now) {
                Some(peer) => vec![peer],
                // While the primary lives the peer must know the address is
                // metered first; once it is dead, any way in will do.
                None if alive
                    && secondary.announced.is_none_or(|at| now.duration_since(at) < ANNOUNCE_GRACE) =>
                {
                    return;
                }
                None => {
                    // Nothing heard on it yet: the peer's addresses, public
                    // ones first (a carrier network reaches no LAN).
                    let mut relayed: Vec<SocketAddr> = self.labels.peer_relayed.iter().copied().collect();
                    relayed.sort();
                    let mut targets: Vec<SocketAddr> = Vec::new();
                    for addr in self.candidates.iter().chain(self.learned.iter()).chain(relayed.iter()) {
                        if !targets.contains(addr) {
                            targets.push(*addr);
                        }
                    }
                    targets.sort_by_key(|addr| !is_public(addr.ip()));
                    targets.truncate(MAX_SPRAY);
                    targets
                }
            };
            if self.options.block_udp || self.options.drop_outbound_udp {
                return;
            }
            for target in targets {
                if self.options.drop_udp_to.is_some_and(|drop| drop(&target)) {
                    continue;
                }
                if self.options.restrict_inbound_udp {
                    self.sent_to.insert(target);
                }
                if secondary.socket.try_send_to(datagram, target).is_ok() {
                    self.assist.copies += 1;
                }
            }
            return;
        }
        if let Some((addr, at)) = self.assist.metered_from
            && now.duration_since(at) <= HEARD_RECENT
            && self.direct.is_none_or(|route| route.addr != addr)
            && !no_plain_udp(&self.options)
            && self.send_udp(datagram, addr)
        {
            self.assist.copies += 1;
        }
    }

    /// The second socket's next datagram (`None`: nothing now).
    pub(super) fn poll_secondary(&mut self, cx: &mut Context<'_>, buffer: &mut [u8]) -> Option<Received> {
        for _ in 0..MAX_ERRORS {
            let secondary = self.assist.secondary.as_mut()?;
            let mut read = ReadBuf::new(buffer);
            match secondary.socket.poll_recv_from(cx, &mut read) {
                Poll::Ready(Ok(source)) => {
                    let len = read.filled().len();
                    if secondary.stun_answer(&buffer[..len], source)
                        || self.options.block_udp
                        || (self.options.restrict_inbound_udp && !self.sent_to.contains(&source))
                    {
                        continue;
                    }
                    // A copy that lost the race to the primary interface
                    // never authenticates (WireGuard's replay window drops
                    // it), so a known peer address counts as heard here.
                    if self.candidates.contains(&source)
                        || self.learned.contains(&source)
                        || self.labels.peer_relayed.contains(&source)
                    {
                        secondary.peer = Some(source);
                        secondary.last_heard = Some(Instant::now());
                    }
                    let origin = Origin { path: SECONDARY_PATH, addr: Some(source) };
                    if self.impaired(&buffer[..len], origin) {
                        continue;
                    }
                    return Some(Received { len, origin });
                }
                Poll::Ready(Err(error)) => tracing::trace!(%error, "second socket receive error"),
                Poll::Pending => return None,
            }
        }
        // Ready every time, so no waker is registered: ask to be polled
        // again, or what is left on the socket waits for the primary's.
        cx.waker().wake_by_ref();
        None
    }

    /// On the primary socket, before authentication: a datagram from one
    /// of the phone's metered addresses moves where copies go only if it
    /// is a copy of one that authenticated (a copy that lost the race to
    /// Wi-Fi fails WireGuard's replay check unread). Anything else from a
    /// metered IP (another subscriber behind the carrier NAT, a spoofer)
    /// waits for WireGuard ([`Self::assist_heard`]).
    pub(super) fn note_arrival(&mut self, source: SocketAddr, datagram: &[u8]) {
        if self.assist.peer_metered.is_empty() || !self.is_metered(source) {
            return;
        }
        let Some(key) = copy_key(datagram) else { return };
        let now = Instant::now();
        if self
            .assist
            .authentic
            .iter()
            .any(|(seen, at)| *seen == key && now.duration_since(*at) <= AUTHENTIC_KEEP)
        {
            self.assist.metered_from = Some((source, now));
        }
    }

    /// The Mac, as a datagram goes to WireGuard: remember it, in case it
    /// authenticates.
    pub(super) fn note_handed(&mut self, datagram: &[u8], origin: Origin) {
        self.assist.handed = if self.assist.peer_metered.is_empty() {
            None
        } else {
            copy_key(datagram).map(|key| (origin, key))
        };
    }

    /// `true`: an authenticated datagram the route rules must not see (it
    /// came on the second interface, or from the phone's metered one while
    /// a primary path lives).
    pub(super) fn assist_heard(&mut self, origin: Origin, now: Instant) -> bool {
        if let Some((handed, key)) = self.assist.handed.take()
            && handed == origin
        {
            let authentic = &mut self.assist.authentic;
            while authentic.len() >= AUTHENTIC_MAX
                || authentic.front().is_some_and(|(_, at)| now.duration_since(*at) > AUTHENTIC_KEEP)
            {
                authentic.pop_front();
            }
            authentic.push_back((key, now));
        }
        let Some(addr) = origin.addr else { return false };
        if origin.path == SECONDARY_PATH {
            if let Some(secondary) = &mut self.assist.secondary {
                secondary.peer = Some(addr);
                secondary.last_heard = Some(now);
            }
            return true;
        }
        if origin.path == UDP_PATH && self.is_metered(addr) {
            self.assist.metered_from = Some((addr, now));
            return self.primary_alive();
        }
        false
    }

    /// A probe's answer for a probe that came on the second socket.
    pub(super) fn send_secondary(&mut self, datagram: &[u8]) -> bool {
        let Some(secondary) = &self.assist.secondary else { return false };
        if let Some(peer) = secondary.peer {
            let _ = secondary.socket.try_send_to(datagram, peer);
        }
        true
    }

    /// The second interface became the primary one (Wi-Fi is gone): the
    /// warm socket carries the session from now on, to the peer address
    /// that answered on it.
    pub(super) fn promote(&mut self) {
        let Some(secondary) = self.assist.secondary.take() else { return };
        let now = Instant::now();
        let heard = secondary.heard_peer(now);
        tracing::debug!(interface = secondary.interface, ?heard, "WireGuard moves onto its second socket");
        if let Some(route) = self.direct.take()
            && route.carrier == Carrier::Udp
            && !no_plain_udp(&self.options)
            && !self.candidates.contains(&route.addr)
        {
            self.candidates.push(route.addr);
        }
        self.socket = secondary.socket;
        self.blackhole = false;
        self.dark = false;
        self.learned.clear();
        self.refused.clear();
        self.sent_to.clear();
        self.paths.on_network_change();
        self.route_since = now;
        self.last_on_route = None;
        self.pinned_until = None;
        self.last_fit = None;
        self.last_marker = None;
        self.confirmed = false;
        self.direct = heard.map(|addr| Route { carrier: Carrier::Udp, addr });
        if let Some(addr) = heard {
            self.last_direct = Some(now);
            self.last_udp = Some(now);
            self.last_udp_from = Some(addr);
            if !self.candidates.contains(&addr) {
                self.learned.push(addr);
            }
        }
        self.spray_until = Some(now + super::ROAM_SPRAY);
        self.next_spray = None;
        self.assist.promoted = Some(now);
        let _ = secondary.reflexive.send(None);
        self.publish_path();
        self.replay_recent(true);
        self.wake_receiver();
    }

    /// A roam right after a promotion: the promoted socket is on the new
    /// network already. Ask its reflexive address again and keep the route.
    pub(super) fn rebind_after_promotion(&mut self) -> bool {
        let Some(at) = self.assist.promoted.take() else { return false };
        at.elapsed() <= PROMOTED_KEEP
    }
}

/// An address a cellular interface can reach (the peer's LAN addresses
/// cannot be, from a carrier network).
fn is_public(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => !(v4.is_private() || v4.is_loopback() || v4.is_link_local() || is_cgnat(v4)),
        IpAddr::V6(v6) => !(v6.is_loopback() || v6.is_unicast_link_local() || v6.is_unique_local()),
    }
}

fn is_cgnat(ip: Ipv4Addr) -> bool {
    let [a, b, ..] = ip.octets();
    a == 100 && (64..128).contains(&b)
}

/// Bind a tunnel socket to `interface` (iOS `IP_BOUND_IF`/`IPV6_BOUND_IF`,
/// Linux `SO_BINDTODEVICE`), so what it sends leaves there whatever the
/// default route is. Dual-stack IPv6 where the system has it (an IPv6-only
/// cellular network reaches the peer's IPv6 candidates, and its IPv4 ones
/// through 464XLAT), else IPv4.
pub(super) fn bind_udp_on(interface: &str) -> io::Result<std::net::UdpSocket> {
    let index = interface_index(interface)?;
    bind_dual_stack(Some(index)).or_else(|error| {
        tracing::debug!(%error, interface, "no dual-stack second socket; IPv4 only");
        bind_v4(Some(index))
    })
}

fn tunnel_socket(domain: socket2::Domain) -> io::Result<socket2::Socket> {
    let socket = socket2::Socket::new(domain, socket2::Type::DGRAM, Some(socket2::Protocol::UDP))?;
    let _ = socket.set_recv_buffer_size(super::UDP_BUFFER);
    let _ = socket.set_send_buffer_size(super::UDP_BUFFER);
    socket.set_nonblocking(true)?;
    Ok(socket)
}

fn bind_dual_stack(index: Option<std::num::NonZeroU32>) -> io::Result<std::net::UdpSocket> {
    let socket = tunnel_socket(socket2::Domain::IPV6)?;
    socket.set_only_v6(false)?;
    if index.is_some() {
        bind_device_v6(&socket, index)?;
    }
    socket.bind(&SocketAddr::from((Ipv6Addr::UNSPECIFIED, 0)).into())?;
    Ok(socket.into())
}

fn bind_v4(index: Option<std::num::NonZeroU32>) -> io::Result<std::net::UdpSocket> {
    let socket = tunnel_socket(socket2::Domain::IPV4)?;
    if index.is_some() {
        bind_device_v4(&socket, index)?;
    }
    socket.bind(&SocketAddr::from((Ipv4Addr::UNSPECIFIED, 0)).into())?;
    Ok(socket.into())
}

#[cfg(any(target_os = "ios", target_os = "macos", target_os = "linux", target_os = "android"))]
fn interface_index(interface: &str) -> io::Result<std::num::NonZeroU32> {
    let name = std::ffi::CString::new(interface).map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
    // SAFETY: `name` is a valid NUL-terminated string for the call.
    let index = unsafe { libc::if_nametoindex(name.as_ptr()) };
    std::num::NonZeroU32::new(index).ok_or_else(|| io::Error::from(io::ErrorKind::NotFound))
}

#[cfg(any(target_os = "ios", target_os = "macos", target_os = "linux", target_os = "android"))]
fn bind_device_v4(socket: &socket2::Socket, index: Option<std::num::NonZeroU32>) -> io::Result<()> {
    socket.bind_device_by_index_v4(index)
}

#[cfg(any(target_os = "ios", target_os = "macos", target_os = "linux", target_os = "android"))]
fn bind_device_v6(socket: &socket2::Socket, index: Option<std::num::NonZeroU32>) -> io::Result<()> {
    socket.bind_device_by_index_v6(index)
}

#[cfg(not(any(target_os = "ios", target_os = "macos", target_os = "linux", target_os = "android")))]
fn interface_index(_interface: &str) -> io::Result<std::num::NonZeroU32> {
    Err(io::Error::from(io::ErrorKind::Unsupported))
}

#[cfg(not(any(target_os = "ios", target_os = "macos", target_os = "linux", target_os = "android")))]
fn bind_device_v4(_socket: &socket2::Socket, _index: Option<std::num::NonZeroU32>) -> io::Result<()> {
    Err(io::Error::from(io::ErrorKind::Unsupported))
}

#[cfg(not(any(target_os = "ios", target_os = "macos", target_os = "linux", target_os = "android")))]
fn bind_device_v6(_socket: &socket2::Socket, _index: Option<std::num::NonZeroU32>) -> io::Result<()> {
    Err(io::Error::from(io::ErrorKind::Unsupported))
}

#[cfg(test)]
#[path = "wireguard_multipath_tests.rs"]
mod tests;

/// Allocations made on this thread inside [`counting::allocations`] (the
/// test binary's allocator; every other allocation passes straight on).
#[cfg(test)]
mod counting {
    use std::alloc::{GlobalAlloc, Layout, System};
    use std::cell::Cell;

    struct Counting;

    thread_local! {
        static ON: Cell<bool> = const { Cell::new(false) };
        static COUNT: Cell<usize> = const { Cell::new(0) };
    }

    // SAFETY: every call goes to `System` unchanged; the count is a
    // const-initialized thread local, which never allocates.
    unsafe impl GlobalAlloc for Counting {
        unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
            if ON.with(Cell::get) {
                COUNT.with(|count| count.set(count.get() + 1));
            }
            // SAFETY: the caller's contract, passed on.
            unsafe { System.alloc(layout) }
        }
        unsafe fn dealloc(&self, pointer: *mut u8, layout: Layout) {
            // SAFETY: the caller's contract, passed on.
            unsafe { System.dealloc(pointer, layout) }
        }
        unsafe fn realloc(&self, pointer: *mut u8, layout: Layout, size: usize) -> *mut u8 {
            if ON.with(Cell::get) {
                COUNT.with(|count| count.set(count.get() + 1));
            }
            // SAFETY: the caller's contract, passed on.
            unsafe { System.realloc(pointer, layout, size) }
        }
    }

    #[global_allocator]
    static ALLOCATOR: Counting = Counting;

    pub(super) fn allocations<T>(run: impl FnOnce() -> T) -> (T, usize) {
        COUNT.with(|count| count.set(0));
        ON.with(|on| on.set(true));
        let value = run();
        ON.with(|on| on.set(false));
        (value, COUNT.with(Cell::get))
    }
}
