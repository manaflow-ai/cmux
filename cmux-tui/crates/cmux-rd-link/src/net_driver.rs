//! Driver loop for [`super::Net`]: socket I/O, STUN/TURN relays, and coalesced wakes.

use super::*;

/// One TURN server's allocation.
pub(super) struct Relay {
    server: SocketAddr,
    client: TurnClient,
    /// Allocated or failed: `CandidatesDone` no longer waits for it.
    settled: bool,
    /// TCP or TLS to the server; `None`: datagrams from the driver's socket.
    stream: Option<StreamRelay>,
    /// The stream failed or ended: nothing goes through this relay again.
    dead: bool,
}

impl Relay {
    /// The TURN client may send: UDP always, a stream once connected (and TLS shaken hands).
    fn live(&self) -> bool {
        !self.dead && self.stream.as_ref().is_none_or(StreamRelay::is_ready)
    }

    /// One TURN message to the server, on the stream or as a datagram.
    fn transmit(
        &mut self,
        socket: &UdpSocket,
        refused: &mut BTreeMap<i32, u64>,
        packet: &[u8],
    ) -> Option<(u64, usize)> {
        if self.dead {
            return None;
        }
        match self.stream.as_mut() {
            None => send_counted(socket, refused, packet, self.server),
            Some(stream) => {
                let wire = stream.send(packet)?;
                Some((socket::monotonic_us()?, wire))
            }
        }
    }
}

pub(super) struct StunQuery {
    pub(super) server: SocketAddr,
    pub(super) transaction: TransactionId,
    pub(super) attempts: u32,
    pub(super) next_us: u64,
    pub(super) done: bool,
}

pub(super) struct Driver {
    pub(super) media: mpsc::Receiver<QueuedMedia>,
    pub(super) barriers: Vec<mpsc::Sender<()>>,
    pub(super) departures: mpsc::SyncSender<DatagramDeparture>,
    pub(super) departure_overflows: Arc<AtomicU64>,
    pub(super) departure_wake: bool,
    pub(super) event_wake_pending: std::cell::Cell<bool>,
    pub(super) in_serve: bool,
    pub(super) socket: UdpSocket,
    pub(super) endpoint: Endpoint,
    pub(super) commands: mpsc::Receiver<Command>,
    pub(super) media_queue: Arc<Mutex<MediaQueue>>,
    /// Protected one-datagram sends received before the Noise link is ready.
    pub(super) pending_datagrams: VecDeque<Vec<u8>>,
    pub(super) command_wake: Arc<Wake>,
    pub(super) events: mpsc::Sender<NetEvent>,
    pub(super) event_wake: Arc<Wake>,
    pub(super) stun: Vec<StunQuery>,
    /// `Net::add_stun_later`'s servers, until they resolve.
    pub(super) stun_later: Option<Later<SocketAddr>>,
    /// `Net::add_turn_later`'s servers, until they resolve.
    pub(super) turn_later: Option<Later<TurnServer>>,
    pub(super) relays: Vec<Relay>,
    /// The peer's candidates, for the relayed paths of allocations that finish later.
    pub(super) remote: Vec<Candidate>,
    /// `NetConfig::relay_only`.
    pub(super) relay_only: bool,
    pub(super) candidates_done: bool,
    pub(super) start: Instant,
    /// Local candidates reported, by kind (host, srflx, relay), for a failure's reason.
    pub(super) gathered: std::cell::Cell<[u32; 3]>,
    /// Packets from anywhere but a STUN or TURN server, handed to the link.
    pub(super) heard: u64,
    /// A sleep or an address change re-checks every path ([`crate::wake`]).
    pub(super) sleep_watch: SleepWatch,
    pub(super) address_watch: AddressWatch<IpAddr>,
    /// The [`ConnectPhase`]s already reported, one bit each.
    pub(super) phases: std::cell::Cell<u8>,
    /// Sends the system refused, by OS error (`-1`: none given), for a failure's reason.
    pub(super) refused: BTreeMap<i32, u64>,
    /// Reusable hot-path scratch buffers (zero per-datagram heap allocations).
    pub(super) tx_buf: Vec<u8>,
    pub(super) relay_buf: Vec<u8>,
    pub(super) tx_routes: Vec<Route>,
    pub(super) link_events: Vec<crate::Event>,
    pub(super) ep_events: Vec<EndpointEvent>,
}

/// Sends `packet` to `to`, counting a refusal in `refused`. A refused send is not an error
/// of the session (another path may work), but one that is never named reads as a silent
/// network: a Mac app without Local Network access sees every LAN send fail with
/// `EHOSTUNREACH` while the peer hears nothing (cmuxterm-hq CMUX-572).
fn send_counted(
    socket: &UdpSocket,
    refused: &mut BTreeMap<i32, u64>,
    packet: &[u8],
    to: SocketAddr,
) -> Option<(u64, usize)> {
    send_to_observed(socket, refused, packet, to)
}

/// `; sends refused: <error> xN, ..`, or nothing when every send went out.
fn refused_text(refused: &BTreeMap<i32, u64>) -> String {
    if refused.is_empty() {
        return String::new();
    }
    let each: Vec<String> = refused
        .iter()
        .map(|(code, n)| {
            let error = if *code < 0 {
                "unknown error".to_owned()
            } else {
                io::Error::from_raw_os_error(*code).to_string()
            };
            format!("{error} x{n}")
        })
        .collect();
    format!("; sends refused: {}", each.join(", "))
}

impl Driver {
    /// The machine slept, or its addresses changed, since the last turn: the
    /// path chosen before may be gone, so the next sends go on every path
    /// while every path is probed at once ([`crate::wake`]). Runs before any
    /// queued frame goes out.
    fn watch_wake(&mut self, now: u64) {
        let slept = self.sleep_watch.observe(now, with_sleep_us());
        let moved =
            self.address_watch.due(now) && self.address_watch.observe(interface_addresses(), now);
        if slept || moved {
            self.endpoint.set_local_networks(cmux_transport::local_networks());
            self.endpoint.on_network_change();
        }
    }

    fn drain_media(&mut self, now: u64) -> Result<(), LinkError> {
        if !self.endpoint.link().is_established() {
            return Ok(());
        }
        let frame = self.media_queue.lock().ok().and_then(|mut queue| queue.pop());
        let Some(frame) = frame else { return Ok(()) };
        for datagram in frame.datagrams {
            self.send_media_datagram(&datagram, now)?;
        }
        Ok(())
    }

    fn drain_pending_datagrams(&mut self, now: u64) -> Result<(), LinkError> {
        if !self.endpoint.link().is_established() {
            return Ok(());
        }
        while let Some(datagram) = self.pending_datagrams.pop_front() {
            self.send_media_datagram(&datagram, now)?;
        }
        Ok(())
    }

    pub(super) fn emit(&self, event: NetEvent) {
        if let NetEvent::Candidate(c) = &event {
            let mut gathered = self.gathered.get();
            if let Some(n) = gathered.get_mut(kind_index(c.kind)) {
                *n += 1;
            }
            self.gathered.set(gathered);
        }
        let phase = match &event {
            NetEvent::CandidatesDone => Some((ConnectPhase::GatherDone, None)),
            NetEvent::Endpoint(EndpointEvent::Link(crate::Event::Established)) => {
                Some((ConnectPhase::HandshakeDone, None))
            }
            NetEvent::Endpoint(EndpointEvent::PathChanged { route: Some(route), .. }) => {
                Some((ConnectPhase::Nominated, Some(*route)))
            }
            _ => None,
        };
        self.send_event(event);
        if let Some((phase, route)) = phase {
            self.phase(phase, route);
        }
    }

    /// Reports `phase` the first time it happens.
    fn phase(&self, phase: ConnectPhase, route: Option<Route>) {
        let seen = self.phases.get();
        if seen & phase.bit() != 0 {
            return;
        }
        self.phases.set(seen | phase.bit());
        self.send_event(NetEvent::Phase { phase, at_us: now_us(self.start), route });
    }

    fn send_event(&self, event: NetEvent) {
        if self.events.send(event).is_ok() {
            if self.in_serve {
                self.event_wake_pending.set(true);
            } else {
                self.event_wake.wake();
            }
        }
    }

    #[inline]
    fn flush_event_wake(&mut self) {
        if self.event_wake_pending.replace(false) | std::mem::take(&mut self.departure_wake) {
            self.event_wake.wake();
        }
    }

    fn send_media_datagram(&mut self, datagram: &[u8], now: u64) -> Result<(), LinkError> {
        // Preserve identity before sealing; never infer departure from enqueue.
        let header =
            DatagramHeader::decode(datagram).ok().map(|(header, _)| header).filter(|header| {
                matches!(
                    header.kind,
                    cmux_rd_proto::DatagramKind::Video
                        | cmux_rd_proto::DatagramKind::Fec
                        | cmux_rd_proto::DatagramKind::UpMedia
                )
            });
        self.endpoint.send_datagram_into(datagram, &mut self.tx_buf, &mut self.tx_routes)?;
        for idx in 0..self.tx_routes.len() {
            let Some(&route) = self.tx_routes.get(idx) else { break };
            let result = match route {
                Route::Udp(addr) => {
                    send_counted(&self.socket, &mut self.refused, &self.tx_buf, addr)
                }
                Route::Relay { relay, peer } => {
                    let Some(r) = self.relays.get_mut(usize::from(relay)) else { continue };
                    if !r.live()
                        || !r.client.send_into(peer, &self.tx_buf, now, &mut self.relay_buf)
                    {
                        continue;
                    }
                    r.transmit(&self.socket, &mut self.refused, &self.relay_buf)
                }
            };
            if let Some((departed_us, wire_bytes)) = result
                && let Some(header) = header
            {
                let receipt = DatagramDeparture { header, departed_us, wire_bytes };
                if self.departures.try_send(receipt).is_ok() {
                    self.departure_wake = true;
                } else {
                    self.departure_overflows.fetch_add(1, Ordering::Relaxed);
                }
            }
        }
        Ok(())
    }

    fn send(&mut self, route: Route, packet: &[u8], now: u64) -> Option<(u64, usize)> {
        match route {
            Route::Udp(addr) => send_counted(&self.socket, &mut self.refused, packet, addr),
            Route::Relay { relay, peer } => {
                let r = self.relays.get_mut(usize::from(relay))?;
                if !r.live() {
                    return None;
                }
                if !r.client.send_into(peer, packet, now, &mut self.relay_buf) {
                    return None;
                }
                r.transmit(&self.socket, &mut self.refused, &self.relay_buf)
            }
        }
    }

    fn flush(&mut self, now: u64) -> Result<(), LinkError> {
        for t in self.endpoint.poll_transmit(now)? {
            if self.send(t.route, &t.packet, now).is_some() {
                self.phase(ConnectPhase::FirstCheckSent, Some(t.route));
                if is_handshake(&t.packet) {
                    self.phase(ConnectPhase::HandshakeStart, Some(t.route));
                }
            }
        }
        for event in self.endpoint.take_events() {
            self.emit(NetEvent::Endpoint(event));
        }
        Ok(())
    }

    /// Takes the late servers once they resolved; their queries and allocations start now.
    fn later_tick(&mut self) {
        if let Some(found) = self.stun_later.as_mut().and_then(|later| later()) {
            self.stun_later = None;
            for server in found {
                self.add_stun(server);
            }
        }
        if let Some(found) = self.turn_later.as_mut().and_then(|later| later()) {
            self.turn_later = None;
            for server in found {
                self.add_turn(server);
            }
        }
    }

    pub(super) fn add_turn(&mut self, server: TurnServer) {
        let stream = server.transport != TurnTransport::Udp;
        // One server may take UDP and TCP on one port: a UDP and a stream relay to it are two.
        if self.relays.len() >= MAX_TURN_SERVERS
            || self.relays.iter().any(|r| r.server == server.addr && r.stream.is_some() == stream)
        {
            return;
        }
        let now = now_us(self.start);
        let connected = match &server.transport {
            TurnTransport::Udp => Ok(None),
            TurnTransport::Tcp => StreamRelay::connect(server.addr, None, now).map(Some),
            TurnTransport::Tls { server_name } => {
                StreamRelay::connect(server.addr, Some(server_name), now).map(Some)
            }
        };
        let (stream, failed) = match connected {
            Ok(stream) => (stream, None),
            Err(e) => (None, Some(format!("connect: {e}"))),
        };
        self.relays.push(Relay {
            server: server.addr,
            client: TurnClient::new(&server.username, &server.password, seed()),
            settled: false,
            stream,
            dead: false,
        });
        if let Some(reason) = failed {
            self.relay_failed(self.relays.len() - 1, reason, now);
        }
    }

    /// A stream relay's connection failed or ended: it is settled and stays out of every path.
    fn relay_failed(&mut self, index: usize, reason: String, now: u64) {
        let Some(r) = self.relays.get_mut(index) else { return };
        if r.dead {
            return;
        }
        r.dead = true;
        r.settled = true;
        r.stream = None;
        let server = r.server;
        self.emit(NetEvent::RelayFailed { server, reason });
        self.maybe_done(now);
    }

    /// Reads every stream relay and feeds its messages to the relay's TURN client, as the
    /// UDP loop does for datagrams from a server. True when the peer closed the session.
    fn read_streams(&mut self, now: u64) -> Result<bool, LinkError> {
        for index in 0..self.relays.len() {
            let Some(stream) = self.relays.get_mut(index).and_then(|r| r.stream.as_mut()) else {
                continue;
            };
            let mut messages = Vec::new();
            let ended = stream.read(|m| messages.push(m.to_vec())).err();
            for message in messages {
                let Some(r) = self.relays.get_mut(index) else { break };
                match r.client.on_packet(&message, now) {
                    TurnReceive::Data { peer, payload } => {
                        self.heard += 1;
                        let relay = u16::try_from(index).unwrap_or(u16::MAX);
                        if self.deliver(Route::Relay { relay, peer }, payload, now)? {
                            return Ok(true);
                        }
                    }
                    TurnReceive::Handled => self.turn_events(now),
                    TurnReceive::Ignored => {}
                }
            }
            if let Some(reason) = ended {
                self.relay_failed(index, reason, now);
            }
        }
        Ok(false)
    }

    fn add_stun(&mut self, server: SocketAddr) {
        if self.relay_only
            || self.stun.len() >= MAX_STUN_SERVERS
            || self.stun.iter().any(|q| q.server == server)
        {
            return;
        }
        self.stun.push(StunQuery {
            server,
            transaction: transaction(self.stun.len()),
            attempts: 0,
            next_us: 0,
            done: false,
        });
    }

    fn stun_tick(&mut self, now: u64) {
        for q in self.stun.iter_mut().filter(|q| !q.done && q.next_us <= now) {
            if q.attempts >= STUN_ATTEMPTS {
                q.done = true;
                continue;
            }
            q.attempts += 1;
            q.next_us = now + STUN_RETRY_US;
            send_counted(
                &self.socket,
                &mut self.refused,
                &binding_request(q.transaction),
                q.server,
            );
        }
        self.maybe_done(now);
    }

    /// `CandidatesDone` once every STUN query ended and every TURN allocation
    /// settled, or the relay gathering time ran out.
    fn maybe_done(&mut self, now: u64) {
        if !self.candidates_done
            && self.stun.iter().all(|q| q.done)
            && (self.relays.iter().all(|r| r.settled) || now >= RELAY_GATHER_US)
        {
            self.candidates_done = true;
            self.emit(NetEvent::CandidatesDone);
        }
    }

    fn turn_tick(&mut self, now: u64) {
        for index in 0..self.relays.len() {
            let Some(r) = self.relays.get_mut(index) else { continue };
            if let Some(Err(reason)) = r.stream.as_mut().map(|stream| stream.poll(now)) {
                self.relay_failed(index, reason, now);
                continue;
            }
            if !r.live() {
                continue;
            }
            for packet in r.client.poll_transmit(now) {
                r.transmit(&self.socket, &mut self.refused, &packet);
            }
        }
        self.turn_events(now);
    }

    fn turn_events(&mut self, now: u64) {
        for index in 0..self.relays.len() {
            let Some(relay) = self.relays.get_mut(index) else { continue };
            if relay.dead {
                continue;
            }
            let events = relay.client.take_events();
            if !events.is_empty() {
                relay.settled = true;
            }
            for event in events {
                match event {
                    TurnEvent::Allocated { relayed, .. } => {
                        self.emit(NetEvent::Candidate(Candidate {
                            kind: CandidateKind::Relay,
                            addr: relayed,
                        }));
                        let peers: Vec<SocketAddr> = self.remote.iter().map(|c| c.addr).collect();
                        for peer in peers {
                            self.relay_path(index, peer, now);
                        }
                    }
                    TurnEvent::Failed(error) => {
                        if let Some(server) = self.relays.get(index).map(|r| r.server) {
                            self.emit(NetEvent::RelayFailed { server, reason: error.to_string() });
                        }
                    }
                }
            }
        }
        self.maybe_done(now);
    }

    /// A path to `peer` through allocation `index` (permission and channel included).
    fn relay_path(&mut self, index: usize, peer: SocketAddr, now: u64) {
        let (Ok(relay), Some(r)) = (u16::try_from(index), self.relays.get_mut(index)) else {
            return;
        };
        if r.live() && r.client.relayed().is_some() && r.client.add_peer(peer, now) {
            self.endpoint.add_path(Route::Relay { relay, peer }, PathKind::TurnRelay, now);
        }
    }

    fn on_remote_candidate(&mut self, c: Candidate, now: u64) {
        if !self.relay_only {
            self.endpoint.add_path(Route::Udp(c.addr), c.path_kind(), now);
        }
        if self.remote.contains(&c) || self.remote.len() >= MAX_PATHS {
            return;
        }
        self.remote.push(c);
        for index in 0..self.relays.len() {
            self.relay_path(index, c.addr, now);
        }
    }

    /// Feeds one link packet to the endpoint. True when the peer closed the session.
    fn deliver(&mut self, route: Route, packet: &[u8], now: u64) -> Result<bool, LinkError> {
        if self.phases.get() & ConnectPhase::HandshakeDone.bit() == 0 {
            self.phase(ConnectPhase::FirstCheckAnswered, Some(route));
            if is_handshake(packet) {
                self.phase(ConnectPhase::HandshakeStart, Some(route));
            }
        }
        let mut ep_events = std::mem::take(&mut self.ep_events);
        ep_events.clear();
        let res =
            self.endpoint.on_packet_into(route, packet, now, &mut self.link_events, &mut ep_events);
        if let Err(e) = res {
            self.ep_events = ep_events;
            return Err(e);
        }
        let mut closed = false;
        for event in ep_events.drain(..) {
            if matches!(event, EndpointEvent::Link(crate::Event::Closed)) {
                closed = true;
            }
            self.emit(NetEvent::Endpoint(event));
            if closed {
                break;
            }
        }
        ep_events.clear();
        self.ep_events = ep_events;
        Ok(closed)
    }

    fn on_stun(&mut self, packet: &[u8]) {
        let mut found = None;
        for q in self.stun.iter_mut().filter(|q| !q.done) {
            if let Ok(addr) = parse_binding_success(packet, &q.transaction) {
                q.done = true;
                found = Some(addr);
            }
        }
        if let Some(addr) = found {
            self.emit(NetEvent::Candidate(Candidate {
                kind: CandidateKind::ServerReflexive,
                addr,
            }));
        }
        self.maybe_done(now_us(self.start));
    }

    fn deadline_ms(&self, now: u64) -> i32 {
        if self.endpoint.link().is_established()
            && (self.media_queue.lock().is_ok_and(|queue| !queue.frames.is_empty())
                || !self.pending_datagrams.is_empty())
        {
            return 0;
        }
        let stun = self.stun.iter().filter(|q| !q.done).map(|q| q.next_us).min();
        let later =
            (self.stun_later.is_some() || self.turn_later.is_some()).then_some(now + LATER_POLL_US);
        // A stream still connecting: its give-up time, not the client's (it has not started).
        let turn = self
            .relays
            .iter()
            .filter(|r| !r.dead)
            .filter_map(|r| match &r.stream {
                Some(stream) if !stream.is_ready() => stream.deadline_us(),
                _ => r.client.next_deadline_us(),
            })
            .min();
        let gather = (!self.candidates_done && now < RELAY_GATHER_US).then_some(RELAY_GATHER_US);
        match [self.endpoint.next_deadline_us(), stun, later, turn, gather]
            .into_iter()
            .flatten()
            .min()
        {
            Some(at) => i32::try_from(at.saturating_sub(now).div_ceil(1000)).unwrap_or(i32::MAX),
            None => 1000,
        }
    }

    /// What this side gathered and what the peer sent, by kind, for a failure's reason
    /// ([`no_path`]): whether the handshake ever reached this side and which routes each
    /// side had (the sends the system refused follow it, [`refused_text`]). Counts only, never an address.
    fn candidate_counts(&self) -> (no_path::Counts, no_path::Counts) {
        let mut peer = [0u32; 3];
        for c in &self.remote {
            if let Some(n) = peer.get_mut(kind_index(c.kind)) {
                *n += 1;
            }
        }
        (self.gathered.get(), peer)
    }

    pub(super) fn run(&mut self) {
        let result = self.serve();
        self.in_serve = false;
        self.flush_event_wake();
        let Err(error) = result else { return };
        // Counted after the run: what was gathered and heard by the time it failed.
        let (local, peer) = self.candidate_counts();
        let why = match error {
            // No path at all: say so in words the viewer's failed card can show.
            LinkError::HandshakeTimeout => no_path::handshake_timeout(local, peer, self.heard),
            e => format!("{e} ({})", no_path::counts(local, peer, self.heard)),
        };
        let why = format!("{why}{}", refused_text(&self.refused));
        self.emit(NetEvent::Failed(why));
    }

    fn serve(&mut self) -> Result<(), LinkError> {
        self.in_serve = true;
        let mut buf = vec![0u8; MAX_PACKET];
        loop {
            let now = now_us(self.start);
            self.watch_wake(now);
            self.later_tick();
            self.stun_tick(now);
            self.turn_tick(now);
            self.flush(now)?;
            if self.endpoint.link().controls_acknowledged() {
                for barrier in self.barriers.drain(..) {
                    let _ = barrier.send(());
                }
            }
            self.flush_event_wake();
            let timeout = self.deadline_ms(now);
            let mut wait = [(sys::raw(&self.socket), false); 2 + MAX_TURN_SERVERS];
            let mut wait_len = 2usize;
            if let Some(slot) = wait.get_mut(1) {
                *slot = (self.command_wake.raw(), false);
            }
            for stream in self.relays.iter().filter_map(|r| r.stream.as_ref()) {
                if let Some(slot) = wait.get_mut(wait_len) {
                    *slot = (stream.raw(), stream.wants_write());
                    wait_len = wait_len.saturating_add(1);
                }
            }
            let ready = wait_ready(wait.get(..wait_len).unwrap_or_default(), timeout);
            if (ready & (1 << 1)) != 0 {
                self.command_wake.drain();
            }
            let now = now_us(self.start);
            self.watch_wake(now);
            while let Ok(command) = self.commands.try_recv() {
                match command {
                    Command::RemoteCandidate(c) => self.on_remote_candidate(c, now),
                    Command::StunLater(later) => {
                        self.stun_later = (!self.relay_only).then_some(later);
                    }
                    Command::TurnLater(later) => self.turn_later = Some(later),
                    Command::Control(r) => self.endpoint.send_control(r, now)?,
                    Command::ControlBarrier(reply) => self.barriers.push(reply),
                    Command::Datagram(datagram) => {
                        // Input, cursor and repair traffic never replaces queued video.
                        if self.endpoint.link().is_established() {
                            self.send_media_datagram(&datagram, now)?;
                        } else {
                            self.pending_datagrams.push_back(datagram);
                        }
                    }
                    Command::NetworkChange => {
                        self.endpoint.set_local_networks(cmux_transport::local_networks());
                        self.endpoint.on_network_change();
                    }
                    Command::PeerLost(us) => self.endpoint.set_peer_lost(us),
                    Command::Close => {
                        // What was queued before the close goes out first: a host's `ended`
                        // reason sent just before it drops the link (`failed: <why>`) must reach
                        // the viewer, not vanish behind the close packet.
                        self.flush(now)?;
                        if self.endpoint.link().is_established() {
                            for t in self.endpoint.close()? {
                                let _ = self.send(t.route, &t.packet, now);
                            }
                        }
                        for r in &mut self.relays {
                            if !r.live() {
                                continue;
                            }
                            let packets = r.client.close();
                            match r.stream.as_mut() {
                                Some(stream) => stream.close(packets),
                                None => {
                                    for packet in packets {
                                        send_counted(
                                            &self.socket,
                                            &mut self.refused,
                                            &packet,
                                            r.server,
                                        );
                                    }
                                }
                            }
                        }
                        return Ok(());
                    }
                }
            }
            if (ready & 1) != 0 {
                loop {
                    match self.socket.recv_from(&mut buf) {
                        Ok((n, from)) => {
                            let packet = buf.get(..n).unwrap_or_default();
                            if let Some((index, server)) = self
                                .relays
                                .iter_mut()
                                .enumerate()
                                .find(|(_, r)| r.server == from && r.stream.is_none())
                            {
                                match server.client.on_packet(packet, now) {
                                    TurnReceive::Data { peer, payload } => {
                                        self.heard += 1;
                                        let relay = u16::try_from(index).unwrap_or(u16::MAX);
                                        if self.deliver(
                                            Route::Relay { relay, peer },
                                            payload,
                                            now,
                                        )? {
                                            return Ok(());
                                        }
                                        continue;
                                    }
                                    TurnReceive::Handled => {
                                        self.turn_events(now);
                                        continue;
                                    }
                                    // A STUN binding answer from the same server, say.
                                    TurnReceive::Ignored => {}
                                }
                            }
                            // Relay only: nothing but the TURN servers may reach this side.
                            if self.relay_only {
                                continue;
                            }
                            if packet.first().is_some_and(|b| *b < 4) {
                                self.on_stun(packet);
                                continue;
                            }
                            self.heard += 1;
                            if self.deliver(Route::Udp(from), packet, now)? {
                                return Ok(());
                            }
                        }
                        Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                        // ICMP errors (port unreachable on a dead candidate) surface here; keep going.
                        Err(_) => break,
                    }
                }
            }
            if wait_len > 2 && (ready & !0b11) != 0 && self.read_streams(now)? {
                return Ok(());
            }
            if let Ok(first) = self.media.try_recv() {
                let wall_now = Instant::now();
                let established = self.endpoint.link().is_established();
                if established && let Some(datagram) = first.take_payload_if_fresh(wall_now) {
                    self.send_media_datagram(&datagram, now)?;
                }
                for _ in 1..256 {
                    let Ok(queued) = self.media.try_recv() else { break };
                    if established && let Some(datagram) = queued.take_payload_if_fresh(wall_now) {
                        self.send_media_datagram(&datagram, now)?;
                    }
                }
            }
            self.flush(now)?;
            self.drain_pending_datagrams(now)?;
            self.drain_media(now)?;
            // One wake per driver turn, not a syscall per event or media datagram.
            self.flush_event_wake();
        }
    }
}

/// A Noise handshake message (msg1, msg2 or msg3).
fn is_handshake(packet: &[u8]) -> bool {
    matches!(packet.first(), Some(&(crate::TAG_HANDSHAKE_1..=crate::TAG_HANDSHAKE_3)))
}
