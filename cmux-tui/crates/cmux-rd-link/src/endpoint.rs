//! One side of a session over every path to the peer
//! (plans/cmux-next/remote-desktop-mac-host.md section 7, rules 2 and 3).
//!
//! An [`Endpoint`] holds the [`Link`] and the candidate paths: a path is a
//! route a packet can take to the peer (a UDP address, or a relay's address
//! for the peer) with its kind. Nothing here prefers a carrier. Until the
//! handshake finishes, packets go out on every path; the route of the packet
//! that finished it carries the session at once (`Selector::on_opened`, no
//! round trip waiting for a probe). Probes sealed inside the link measure each
//! path and `cmux-transport`'s selector picks the current one (any live direct
//! path beats every relay, then the lower RTT, with hysteresis). A packet that authenticates from a route the endpoint does not
//! know adds that route as a path, as ICE learns peer-reflexive candidates, so
//! a mapping punched by the peer's own packets is used at once.
//!
//! With the machine's interface table ([`Endpoint::set_local_networks`]), a
//! UDP path also carries its [`Medium`], so a Thunderbolt Bridge beats the
//! office LAN at once. A current path that stops answering is caught within
//! a silence window ([`silence_us`]): traffic sent on it with nothing heard
//! back triggers a probe at once, and a probe unanswered for one window
//! makes the path suspect, so packets go on every path until it answers or
//! dies. When nothing authenticated arrived on any route for that window
//! either, the path is suspect at once: a dropped path costs one window, not
//! two, and not three probe timeouts.
//!
//! Pure like [`Link`]: the caller owns the sockets and relays, delivers what
//! arrives with the route it came from, and sends each [`Transmit`] on its
//! route.

use crate::{Event, KeyPair, Link, LinkError, Role};
use cmux_transport::selector::default_medium;
use cmux_transport::{
    LocalNetwork, Medium, PathId, PathKind, ProbeOutcome, Selector, SelectorConfig, medium_of,
};
use std::collections::{HashMap, HashSet};
use std::net::SocketAddr;

/// Probe interval of a path that has not answered yet.
pub const PROBE_FAST_US: u64 = 100_000;
/// Probe interval of a live path.
pub const PROBE_SLOW_US: u64 = 1_000_000;
/// A probe with no answer after this long counts as lost.
pub const PROBE_TIMEOUT_US: u64 = 1_000_000;
/// Most paths. Routes learned from unauthenticated handshake packets count,
/// so forged packets cannot make the endpoint answer to many addresses.
pub const MAX_PATHS: usize = 16;
/// The shortest silence window: below it, scheduling jitter alone would
/// look like a dead path.
pub const SILENCE_FLOOR_US: u64 = 100_000;
/// Session datagrams sent on the current path with nothing heard back on any
/// route before a link-wide silence makes it suspect at once: a lone probe
/// answer or keystroke on a still session is not a stream the peer answers.
pub const LINK_SILENT_DATAGRAMS: u64 = 3;

/// While a session is live, the longest the current path goes without a
/// packet from this side: with nothing else to send (a still screen, no
/// input), a sealed keep-awake packet goes out. A Wi-Fi station that hears
/// nothing for a few tens of milliseconds dozes, and the access point then
/// holds its packets until the next beacon (100 ms and more), so the first
/// key press after a pause waited for the radio. Both sides send their own,
/// so both radios stay up. 26 bytes sealed (54 with UDP/IPv4): at most
/// 2.7 KB/s each way, and none while media or input already flows.
pub const KEEP_AWAKE_US: u64 = 20_000;
/// Keep-awake stops once no session traffic (rd datagrams or control) went
/// either way for this long, and starts again with the next.
pub const KEEP_AWAKE_IDLE_US: u64 = 300_000_000;

/// How long the current path may stay silent (traffic out, nothing back),
/// and then leave a probe unanswered, before the endpoint acts: four
/// smoothed round trips, at least [`SILENCE_FLOOR_US`].
pub fn silence_us(rtt_us: Option<u64>) -> u64 {
    rtt_us.map_or(SILENCE_FLOOR_US, |rtt| rtt.saturating_mul(4)).max(SILENCE_FLOOR_US)
}

/// Where a packet goes: a UDP address, or a relay that forwards to the peer.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Route {
    Udp(SocketAddr),
    /// Relay `relay` (the caller's index) towards the peer's address as the
    /// relay sees it.
    Relay {
        relay: u16,
        peer: SocketAddr,
    },
}

/// One packet to send on one route.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Transmit {
    pub route: Route,
    pub packet: Vec<u8>,
}

/// What the endpoint tells its caller, besides link events.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EndpointEvent {
    Link(Event),
    /// The current path changed (`None`: no path answers; sending on all).
    PathChanged {
        route: Option<Route>,
        kind: Option<PathKind>,
        /// What the path rides (Thunderbolt, LAN, routed).
        medium: Option<Medium>,
        rtt_us: Option<u64>,
    },
}

struct PathEntry {
    route: Route,
    kind: PathKind,
    next_probe_us: u64,
    /// When an authenticated packet last arrived on this route.
    heard_us: u64,
    /// Packets sent on this route since then.
    unanswered_sends: u64,
    /// Session datagrams among them.
    unanswered_datagrams: u64,
}

pub struct Endpoint {
    link: Link,
    selector: Selector,
    paths: HashMap<PathId, PathEntry>,
    by_route: HashMap<Route, PathId>,
    next_path: u16,
    next_probe_id: u64,
    /// Probe id -> (path, sent at).
    probes: HashMap<u64, (PathId, u64)>,
    events: Vec<EndpointEvent>,
    /// This machine's interfaces, for each UDP path's medium (empty: the
    /// kind's default medium).
    networks: Vec<LocalNetwork>,
    /// Probes that already made their path suspect.
    flagged: HashSet<u64>,
    /// [`Endpoint::set_keep_awake`]: the longest gap between packets out.
    keep_awake_us: Option<u64>,
    /// The newest time the caller gave (`send_datagram` takes none).
    clock_us: u64,
    /// When this side last sent anything.
    sent_us: u64,
    /// When session traffic (datagrams, control) last went either way.
    traffic_us: u64,
    /// When an authenticated packet last arrived on any route: a current path
    /// that hears nothing while the whole link is silent is suspect at once.
    heard_any_us: u64,
    /// [`Endpoint::set_braid_paths`]: the handshake's route carries the
    /// session at once, and a link-wide silence makes the path suspect at once.
    braid_paths: bool,
    /// Routes added while the handshake runs: the next poll sends them the
    /// handshake message in flight at once instead of at its next retry.
    late_routes: Vec<Route>,
    /// A responder still in the handshake punches every path at this time
    /// ([`crate::TAG_PUNCH`]); a new path makes it due at once.
    next_punch_us: u64,
    /// When this endpoint was made: [`crate::SIGNALING_TIMEOUT_US`] counts from here.
    created_us: u64,
    /// Whether a route has arrived (a path from signaling, or a packet); the handshake's
    /// own timeout counts from then.
    routed: bool,
}

impl Endpoint {
    pub fn new(
        role: Role,
        session: &[u8],
        local: &KeyPair,
        expected_remote: [u8; 32],
        now_us: u64,
    ) -> Result<Self, LinkError> {
        Ok(Self {
            link: Link::new(role, session, local, expected_remote, now_us)?,
            selector: Selector::new(SelectorConfig::default()),
            paths: HashMap::new(),
            by_route: HashMap::new(),
            next_path: 0,
            next_probe_id: 1,
            probes: HashMap::new(),
            events: Vec::new(),
            networks: Vec::new(),
            flagged: HashSet::new(),
            keep_awake_us: None,
            clock_us: now_us,
            sent_us: now_us,
            traffic_us: now_us,
            heard_any_us: now_us,
            braid_paths: true,
            late_routes: Vec::new(),
            next_punch_us: now_us,
            created_us: now_us,
            routed: false,
        })
    }

    /// The first route to the peer arrived: the handshake's timeout starts now.
    fn route_arrived(&mut self, now_us: u64) {
        if !self.routed {
            self.routed = true;
            self.link.start_handshake_clock(now_us);
        }
    }

    /// A responder whose handshake has not finished: it punches its paths.
    fn punching(&self) -> bool {
        self.link.role() == Role::Responder && !self.link.is_established()
    }

    /// Sends a keep-awake packet on the current path whenever this side has
    /// sent nothing for `every_us` ([`KEEP_AWAKE_US`]) while the session has
    /// traffic; `None` (the default) sends none.
    pub fn set_keep_awake(&mut self, every_us: Option<u64>) {
        self.keep_awake_us = every_us.filter(|us| *us > 0);
    }

    /// RFD 0164 B10 (on by default): the route that finished the handshake
    /// carries the session at once, and a current path that hears nothing
    /// while the whole link is silent is suspect after one window. `false` is
    /// the path code before it (every path until a probe answers; two
    /// windows to failover), for one release and for before/after numbers
    /// (`CMUX_RD_BRAID_PATHS=0` in the UDP driver).
    pub fn set_braid_paths(&mut self, on: bool) {
        self.braid_paths = on;
    }

    /// Ends the established link once nothing from the peer arrived on any
    /// path for `after_us` ([`Link::set_peer_lost`]).
    pub fn set_peer_lost(&mut self, after_us: Option<u64>) {
        self.link.set_peer_lost(after_us);
    }

    /// When the next keep-awake packet is due: established, a path is
    /// current, and the session was not idle for [`KEEP_AWAKE_IDLE_US`].
    fn keep_awake_at(&self) -> Option<u64> {
        let every = self.keep_awake_us?;
        let active = self.link.is_established()
            && self.selector.current().is_some_and(|id| self.paths.contains_key(&id));
        let at = self.sent_us.saturating_add(every);
        (active && at < self.traffic_us.saturating_add(KEEP_AWAKE_IDLE_US)).then_some(at)
    }

    pub fn link(&self) -> &Link {
        &self.link
    }

    /// This machine's interface table (`cmux_transport::local_networks()`),
    /// read again on every network change. Paths added from now on carry
    /// the medium it gives them.
    pub fn set_local_networks(&mut self, networks: Vec<LocalNetwork>) {
        self.networks = networks;
        let media: Vec<(PathId, Medium)> =
            self.paths.iter().map(|(id, path)| (*id, self.medium(path.route, path.kind))).collect();
        for (id, medium) in media {
            let _ = self.selector.set_medium(id, medium);
        }
    }

    fn medium(&self, route: Route, kind: PathKind) -> Medium {
        match route {
            Route::Udp(addr) if !self.networks.is_empty() && kind.class().is_direct() => {
                medium_of(addr.ip(), &self.networks)
            }
            _ => default_medium(kind),
        }
    }

    /// Adds a candidate route to the peer (from signaling, or learned).
    pub fn add_path(&mut self, route: Route, kind: PathKind, now_us: u64) {
        if self.by_route.contains_key(&route) || self.paths.len() >= MAX_PATHS {
            return;
        }
        let id = PathId(self.next_path);
        self.next_path = self.next_path.wrapping_add(1);
        let medium = self.medium(route, kind);
        if self.selector.add_path_on(id, kind, medium).is_err() {
            return;
        }
        let entry = PathEntry {
            route,
            kind,
            next_probe_us: now_us,
            heard_us: now_us,
            unanswered_sends: 0,
            unanswered_datagrams: 0,
        };
        self.paths.insert(id, entry);
        self.by_route.insert(route, id);
        // A candidate trickled after the handshake started (the host's answer no
        // longer waits for its reflexive and relayed ones) is tried at once.
        if !self.link.is_established() {
            self.late_routes.push(route);
        }
        // A route to the peer means the peer has the answer and is dialing:
        // a responder's handshake clock starts now, not at its own start.
        self.link.peer_contact(now_us);
        self.route_arrived(now_us);
        if self.punching() {
            self.next_punch_us = self.next_punch_us.min(now_us);
        }
    }

    /// The current path's medium, when one is current.
    pub fn current_medium(&self) -> Option<Medium> {
        self.selector.current().and_then(|id| self.selector.path(id)).map(|view| view.medium)
    }

    /// The local network changed: every path is probed again from scratch.
    pub fn on_network_change(&mut self) {
        if let Some(switch) = self.selector.on_network_change() {
            self.report_switch(switch.to);
        }
        for path in self.paths.values_mut() {
            path.next_probe_us = 0;
        }
    }

    fn report_switch(&mut self, to: Option<PathId>) {
        let entry = to.and_then(|id| self.paths.get(&id));
        let rtt_us = to.and_then(|id| self.selector.path(id)).and_then(|view| view.rtt_us);
        self.events.push(EndpointEvent::PathChanged {
            route: entry.map(|e| e.route),
            kind: entry.map(|e| e.kind),
            medium: to.and_then(|id| self.selector.path(id)).map(|view| view.medium),
            rtt_us,
        });
    }

    /// Fills `out` with the routes a link packet goes out on now (the current path,
    /// or every path while none answers / the current one is suspect) and counts each
    /// send against its route's silence. Zero allocations when `out` has capacity.
    fn fill_routes(&mut self, out: &mut Vec<Route>) {
        out.clear();
        if let Some(id) = self.selector.current()
            && let Some(path) = self.paths.get_mut(&id)
        {
            path.unanswered_sends = path.unanswered_sends.saturating_add(1);
            out.push(path.route);
            return;
        }
        for path in self.paths.values_mut() {
            path.unanswered_sends = path.unanswered_sends.saturating_add(1);
            out.push(path.route);
        }
    }

    /// Feeds a packet that arrived on `route`. Returns the endpoint's events.
    pub fn on_packet(
        &mut self,
        route: Route,
        packet: &[u8],
        now_us: u64,
    ) -> Result<Vec<EndpointEvent>, LinkError> {
        let mut link_events = Vec::new();
        let mut out = Vec::new();
        self.on_packet_into(route, packet, now_us, &mut link_events, &mut out)?;
        Ok(out)
    }

    /// Feeds one packet that arrived on `route`, appending endpoint events into `out`
    /// while reusing `link_events` across calls (zero `Vec` allocations per packet).
    pub(crate) fn on_packet_into(
        &mut self,
        route: Route,
        packet: &[u8],
        now_us: u64,
        link_events: &mut Vec<Event>,
        out: &mut Vec<EndpointEvent>,
    ) -> Result<(), LinkError> {
        self.clock_us = self.clock_us.max(now_us);
        self.route_arrived(now_us);
        let was_established = self.link.is_established();
        link_events.clear();
        self.link.on_packet_into(packet, now_us, link_events)?;
        if link_events.iter().any(|e| matches!(e, Event::Datagram(_) | Event::Control(_))) {
            self.traffic_us = now_us;
        }
        // Learn the route once the packet authenticated: a sealed packet that
        // opened (any event), or the handshake moving on.
        let authenticated =
            !link_events.is_empty() || (!was_established && self.link.is_established());
        if authenticated
            && let Some(path) = self.by_route.get(&route).and_then(|id| self.paths.get_mut(id))
        {
            path.heard_us = now_us;
            path.unanswered_sends = 0;
            path.unanswered_datagrams = 0;
        }
        if authenticated {
            self.heard_any_us = now_us;
        }
        if authenticated && !self.by_route.contains_key(&route) {
            self.add_path(route, learned_kind(route), now_us);
        }
        // During the handshake the peer's packets also teach us where it is.
        // A host learns every route of a viewer this way (the viewer's
        // candidates come later, through signaling, if at all), so the kind
        // must come from the address: a wired viewer at 172.20.21.17 is a LAN
        // path, not `direct_wan` (cmux20/cmux17, 2026-11-22).
        if !self.link.is_established()
            && !self.by_route.contains_key(&route)
            && is_handshake(packet)
        {
            self.add_path(route, learned_kind(route), now_us);
        }
        for event in link_events.drain(..) {
            if let Event::ProbeReply(id) = event {
                self.on_probe_reply(id, now_us);
            } else {
                self.events.push(EndpointEvent::Link(event));
            }
        }
        // The packet that finished the handshake proved its route: it carries
        // the session from now (`Selector::on_opened`) instead of every path
        // getting every packet until a probe answers a round trip later.
        // Probes still measure every path, and a better class or medium, or a
        // faster path of the same rank, takes over as before.
        if self.braid_paths
            && !was_established
            && self.link.is_established()
            && let Some(&id) = self.by_route.get(&route)
            && let Ok(Some(switch)) = self.selector.on_opened(id)
        {
            self.report_switch(switch.to);
        }
        out.append(&mut self.events);
        Ok(())
    }

    fn on_probe_reply(&mut self, id: u64, now_us: u64) {
        let Some((path, sent)) = self.probes.remove(&id) else { return };
        self.flagged.remove(&id);
        // An answered probe proves the probed path, whichever route the
        // reply came back on (the peer may answer on its own choice), so
        // its silence starts over and it is not probed again at once.
        if let Some(entry) = self.paths.get_mut(&path) {
            entry.heard_us = now_us;
            entry.unanswered_sends = 0;
            entry.unanswered_datagrams = 0;
        }
        let had_rtt = self.selector.path(path).is_some_and(|view| view.rtt_us.is_some());
        let outcome = ProbeOutcome::Answered { rtt_us: now_us.saturating_sub(sent).max(1) };
        match self.selector.on_probe(path, outcome) {
            Ok(Some(switch)) => self.report_switch(switch.to),
            // The handshake's route became current with no RTT (`on_opened`,
            // braid paths): its first measured RTT is reported on the same
            // path, or callers that size by path RTT never learn it.
            Ok(None) if !had_rtt && self.selector.current() == Some(path) => {
                self.report_switch(Some(path));
            }
            _ => {}
        }
    }

    /// Seals one rd datagram directly into `packet_buf` and fills `routes_out`
    /// with the destination route(s). Zero heap allocations once caller buffers are warm.
    #[cfg(feature = "net")]
    pub(crate) fn send_datagram_into(
        &mut self,
        datagram: &[u8],
        packet_buf: &mut Vec<u8>,
        routes_out: &mut Vec<Route>,
    ) -> Result<(), LinkError> {
        self.link.seal_datagram_into(datagram, packet_buf)?;
        self.traffic_us = self.clock_us;
        self.sent_us = self.clock_us;
        routes_out.clear();
        if let Some(id) = self.selector.current()
            && let Some(path) = self.paths.get_mut(&id)
        {
            path.unanswered_datagrams = path.unanswered_datagrams.saturating_add(1);
            path.unanswered_sends = path.unanswered_sends.saturating_add(1);
            routes_out.push(path.route);
            return Ok(());
        }
        for path in self.paths.values_mut() {
            path.unanswered_sends = path.unanswered_sends.saturating_add(1);
            routes_out.push(path.route);
        }
        Ok(())
    }

    /// Seals one rd datagram for the current path (every path while none answers).
    pub fn send_datagram(&mut self, datagram: &[u8]) -> Result<Vec<Transmit>, LinkError> {
        let packet = self.link.seal_datagram(datagram)?;
        self.traffic_us = self.clock_us;
        self.sent_us = self.clock_us;
        // Fast path: single active route moves `packet` with zero extra clone or Vec.
        if let Some(id) = self.selector.current()
            && let Some(path) = self.paths.get_mut(&id)
        {
            path.unanswered_datagrams = path.unanswered_datagrams.saturating_add(1);
            path.unanswered_sends = path.unanswered_sends.saturating_add(1);
            return Ok(vec![Transmit { route: path.route, packet }]);
        }
        let mut routes = Vec::with_capacity(self.paths.len());
        self.fill_routes(&mut routes);
        Ok(fan_out(routes, packet))
    }

    /// Queues one control record (ordered, reliable).
    pub fn send_control(&mut self, record: Vec<u8>, now_us: u64) -> Result<(), LinkError> {
        self.clock_us = self.clock_us.max(now_us);
        self.traffic_us = now_us;
        self.link.send_control(record, now_us)
    }

    /// Packets to send now: link output on the chosen routes, and the probes
    /// that are due, each on its own path.
    pub fn poll_transmit(&mut self, now_us: u64) -> Result<Vec<Transmit>, LinkError> {
        // Keep handshake/control output queued until signaling has supplied at least one
        // route. The initiator starts Noise before the viewer's candidate command reaches the
        // network thread; draining `Link::out` while `routes()` is empty loses that first packet
        // and makes startup wait for the 250 ms handshake retry. A delayed candidate still gets
        // the original packet. The handshake's timeout counts from the first route
        // (route_arrived), so slow signaling does not spend it; a session that never gets one
        // ends at SIGNALING_TIMEOUT_US.
        self.clock_us = self.clock_us.max(now_us);
        if self.paths.is_empty() {
            if self.routed {
                self.link.poll_handshake_timers(now_us)?;
            } else if !self.link.is_established()
                && now_us.saturating_sub(self.created_us) > crate::SIGNALING_TIMEOUT_US
            {
                return Err(self.link.fail_no_route());
            } else {
                // The retry that fell due with nowhere to go moves on, so the next deadline
                // is not one already past (the network thread would wake for it at once,
                // again and again, until a route arrived).
                self.link.defer_handshake_retry(now_us);
            }
            return Ok(Vec::new());
        }
        // Probes that timed out are lost.
        if self.probes.values().any(|(_, sent)| now_us.saturating_sub(*sent) > PROBE_TIMEOUT_US) {
            let lost: Vec<(u64, PathId)> = self
                .probes
                .iter()
                .filter(|(_, (_, sent))| now_us.saturating_sub(*sent) > PROBE_TIMEOUT_US)
                .map(|(id, (path, _))| (*id, *path))
                .collect();
            for (id, path) in lost {
                self.probes.remove(&id);
                self.flagged.remove(&id);
                if let Ok(Some(switch)) = self.selector.on_probe(path, ProbeOutcome::Lost) {
                    self.report_switch(switch.to);
                }
            }
        }
        self.watch_silence(now_us);
        let mut out = Vec::new();
        // A responder that only listens never hears the initiator through its
        // own address-dependent NAT or a stateful firewall: punch every path,
        // as an ICE agent sends its own checks, until the handshake finishes.
        if self.punching() && self.next_punch_us <= now_us {
            self.next_punch_us = now_us.saturating_add(crate::HANDSHAKE_RETRY_US);
            for path in self.paths.values() {
                out.push(Transmit { route: path.route, packet: vec![crate::TAG_PUNCH] });
            }
        }
        let packets = self.link.poll_transmit(now_us)?;
        // Packets going out now reach every route anyway (no path answers yet).
        if !self.late_routes.is_empty() {
            let late = std::mem::take(&mut self.late_routes);
            if packets.is_empty()
                && let Some(handshake) = self.link.handshake_in_flight()
            {
                out.extend(
                    late.into_iter().map(|route| Transmit { route, packet: handshake.to_vec() }),
                );
            }
        }
        // Only a poll that sends counts against silence: an idle link
        // waiting for nothing is not a quiet path.
        if !packets.is_empty() {
            let mut routes = Vec::with_capacity(self.paths.len());
            self.fill_routes(&mut routes);
            if let [only] = routes.as_slice() {
                let route = *only;
                out.reserve(packets.len());
                for packet in packets {
                    out.push(Transmit { route, packet });
                }
            } else if let Some((&last, rest)) = routes.split_last() {
                for packet in packets {
                    for &route in rest {
                        out.push(Transmit { route, packet: packet.clone() });
                    }
                    out.push(Transmit { route: last, packet });
                }
            }
        }
        if self.link.is_established() && self.paths.values().any(|p| p.next_probe_us <= now_us) {
            let due: Vec<PathId> = self
                .paths
                .iter()
                .filter(|(_, p)| p.next_probe_us <= now_us)
                .map(|(id, _)| *id)
                .collect();
            for path in due {
                // Only an alive path is probed slowly. A suspect path is probed as fast as
                // a new one, so it proves itself alive (or dead) quickly, and so is a dead
                // one: it still has an RTT, and at the slow rate the link took up to a
                // second past an outage's end to hear it was back.
                let alive = self.selector.path(path).is_some_and(|v| {
                    v.rtt_us.is_some() && v.state == cmux_transport::PathState::Alive
                });
                let id = self.next_probe_id;
                self.next_probe_id += 1;
                let packet = self.link.probe(id)?;
                let Some(entry) = self.paths.get_mut(&path) else { continue };
                entry.next_probe_us = now_us + if alive { PROBE_SLOW_US } else { PROBE_FAST_US };
                self.probes.insert(id, (path, now_us));
                out.push(Transmit { route: entry.route, packet });
            }
        }
        if !out.is_empty() {
            self.sent_us = now_us;
        } else if self.keep_awake_at().is_some_and(|at| at <= now_us)
            && let Some(route) =
                self.selector.current().and_then(|id| self.paths.get(&id)).map(|p| p.route)
        {
            // Not counted against the path's silence: it asks for no answer.
            out.push(Transmit { route, packet: self.link.keep_awake()? });
            self.sent_us = now_us;
        }
        Ok(out)
    }

    /// The current path went quiet: traffic went out on it for a silence
    /// window with nothing authenticated back, so probe it now; a probe on
    /// it unanswered for a window makes it suspect (every path from then).
    /// When the whole link heard nothing for that window, it is suspect at
    /// once: one window to failover, not two.
    fn watch_silence(&mut self, now_us: u64) {
        if !self.link.is_established() {
            return;
        }
        let Some(current) = self.selector.chosen() else { return };
        let window = silence_us(self.selector.path(current).and_then(|view| view.rtt_us));
        let outstanding = self
            .probes
            .iter()
            .find(|(_, (path, _))| *path == current)
            .map(|(id, (_, s))| (*id, *s));
        let heard_any = self.heard_any_us;
        let Some(path) = self.paths.get_mut(&current) else { return };
        let quiet = path.unanswered_sends > 0 && now_us.saturating_sub(path.heard_us) > window;
        if quiet && outstanding.is_none() {
            path.next_probe_us = path.next_probe_us.min(now_us);
        }
        let probe_late = outstanding.is_some_and(|(id, sent)| {
            now_us.saturating_sub(sent) > window && self.flagged.insert(id)
        });
        // A stream of session datagrams went out and nothing authenticated
        // arrived on any route for a window either: the peer is not just
        // answering on another path, so spray now instead of after the probe's
        // own window too. A false alarm costs duplicates until the probe
        // answers.
        let link_silent = self.braid_paths
            && quiet
            && path.unanswered_datagrams >= LINK_SILENT_DATAGRAMS
            && now_us.saturating_sub(heard_any) > window;
        if (probe_late || link_silent)
            && let Ok(Some(switch)) = self.selector.on_silence(current)
        {
            self.report_switch(switch.to);
        }
    }

    /// The events produced outside `on_packet` (path changes from probe timeouts).
    pub fn take_events(&mut self) -> Vec<EndpointEvent> {
        std::mem::take(&mut self.events)
    }

    /// When to call [`Endpoint::poll_transmit`] next without input.
    pub fn next_deadline_us(&self) -> Option<u64> {
        let probe = if self.link.is_established() {
            self.paths.values().map(|p| p.next_probe_us).min()
        } else {
            None
        };
        let timeout = self.probes.values().map(|(_, sent)| sent + PROBE_TIMEOUT_US).min();
        let established = self.link.is_established();
        let silence = self.selector.chosen().filter(|_| established).and_then(|current| {
            let window = silence_us(self.selector.path(current).and_then(|view| view.rtt_us));
            let path = self.paths.get(&current)?;
            let probe = self.probes.iter().find(|(_, (p, _))| *p == current);
            match probe {
                Some((id, (_, sent))) if !self.flagged.contains(id) => Some(sent + window + 1),
                Some(_) => None,
                None if path.unanswered_sends > 0 => Some(path.heard_us + window + 1),
                None => None,
            }
        });
        // The link-wide silence that makes the current path suspect at once.
        let link_silence = self
            .selector
            .current()
            .filter(|_| established && self.braid_paths)
            .and_then(|current| {
                let window = silence_us(self.selector.path(current).and_then(|view| view.rtt_us));
                let path = self
                    .paths
                    .get(&current)
                    .filter(|path| path.unanswered_datagrams >= LINK_SILENT_DATAGRAMS)?;
                Some(path.heard_us.max(self.heard_any_us) + window + 1)
            });
        let punch = (self.punching() && !self.paths.is_empty()).then_some(self.next_punch_us);
        let signaling = (!self.routed && !established)
            .then_some(self.created_us + crate::SIGNALING_TIMEOUT_US + 1);
        [
            self.link.next_deadline_us(),
            probe,
            timeout,
            silence,
            link_silence,
            self.keep_awake_at(),
            punch,
            signaling,
        ]
        .into_iter()
        .flatten()
        .min()
    }

    /// Tells the peer the session ends, on the current routes.
    pub fn close(&mut self) -> Result<Vec<Transmit>, LinkError> {
        let packet = self.link.close()?;
        let mut routes = Vec::with_capacity(self.paths.len());
        self.fill_routes(&mut routes);
        Ok(fan_out(routes, packet))
    }
}

fn is_handshake(packet: &[u8]) -> bool {
    matches!(packet.first(), Some(&(crate::TAG_HANDSHAKE_1..=crate::TAG_HANDSHAKE_3)))
}

/// The kind of a route learned from the peer's own packets.
fn learned_kind(route: Route) -> PathKind {
    match route {
        Route::Udp(addr) if is_local(addr.ip()) => PathKind::DirectLan,
        Route::Udp(_) => PathKind::DirectWan,
        Route::Relay { .. } => PathKind::TurnRelay,
    }
}

/// Loopback, private (RFC 1918), link-local, or IPv6 unique-local: the same
/// network. A tailnet address (100.64.0.0/10) is not: it is a direct path that
/// the medium ([`cmux_transport::medium_of`]) ranks below the LAN.
pub(crate) fn is_local(ip: std::net::IpAddr) -> bool {
    match ip {
        std::net::IpAddr::V4(v4) => v4.is_loopback() || v4.is_private() || v4.is_link_local(),
        std::net::IpAddr::V6(v6) => {
            v6.is_loopback()
                || (v6.segments()[0] & 0xfe00) == 0xfc00
                || (v6.segments()[0] & 0xffc0) == 0xfe80
        }
    }
}

/// Moves `packet` into the last route instead of cloning for every route.
fn fan_out(routes: Vec<Route>, packet: Vec<u8>) -> Vec<Transmit> {
    let Some((&last, rest)) = routes.split_last() else {
        return Vec::new();
    };
    let mut out = Vec::with_capacity(routes.len());
    for &route in rest {
        out.push(Transmit { route, packet: packet.clone() });
    }
    out.push(Transmit { route: last, packet });
    out
}
