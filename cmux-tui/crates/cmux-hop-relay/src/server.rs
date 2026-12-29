//! The PoP: BIND allocations on one control port, one relayed UDP port each.
//!
//! ```text
//! phone ==hop/1 Leg (control port)==> PoP ==relayed port: plain WireGuard, or hop/1==> Mac
//! ```
//!
//! Each allocation is a task that owns its relayed socket and both legs. The
//! phone leg's egress drains through a token bucket at `leg_rate_kbit`, so a
//! backlog builds in the leg's class queue (where R5 supersedes stale class-1
//! records and coalesces the rest) and not in a router's FIFO downstream.
//!
//! With `handoff_socket` set (off by default), a successor process can take
//! the PoP over without closing a socket: see [`crate::handoff`] (RFD 0142 M3).

use std::collections::{BTreeMap, HashMap};
use std::net::{IpAddr, SocketAddr};
#[cfg(unix)]
use std::os::fd::{AsFd, OwnedFd};
#[cfg(unix)]
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use cmux_scope::Scope;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, UdpSocket};
use tokio::sync::mpsc;
#[cfg(unix)]
use tokio::sync::oneshot;
use tokio::time::Instant;

#[cfg(unix)]
use crate::handoff::{self, AllocationState};
use crate::leg::{HopLeg, LegStats, MTU, T_PING, T_PONG};
use crate::ticket::TicketAuthority;
use crate::wire;

#[derive(Clone)]
pub struct PopConfig {
    /// The control port phones BIND to and their leg runs on.
    pub bind: SocketAddr,
    /// The address BIND_OK reports for relayed ports, and the one they bind on
    /// unless `relay_bind_ip` names another.
    pub public_ip: IpAddr,
    /// The local address relayed ports bind on when the public one is not on
    /// the box (a cloud VM behind 1:1 NAT: bind 0.0.0.0, report the public IP).
    pub relay_bind_ip: Option<IpAddr>,
    pub authority: TicketAuthority,
    /// Phone-leg egress rate; 0 sends as fast as the leg offers.
    pub leg_rate_kbit: u64,
    /// An allocation with no traffic for this long is released.
    pub lifetime: Duration,
    pub max_allocations: usize,
    /// How often each live allocation logs its stats line (0: never).
    pub stats_every: Duration,
    /// RFD 0142 M3: where this PoP listens for a successor to hand its
    /// sockets and allocations to. None (the default): no handoff; an upgrade
    /// restarts the PoP and drops every allocation.
    #[cfg(unix)]
    pub handoff_socket: Option<PathBuf>,
}

impl PopConfig {
    pub fn lab(bind: SocketAddr) -> Self {
        Self {
            bind,
            public_ip: bind.ip(),
            relay_bind_ip: None,
            authority: TicketAuthority::open(),
            leg_rate_kbit: 0,
            lifetime: Duration::from_secs(600),
            max_allocations: 1024,
            stats_every: Duration::ZERO,
            #[cfg(unix)]
            handoff_socket: None,
        }
    }
}

enum ToAlloc {
    Phone(Vec<u8>),
    Rebind(SocketAddr),
    /// Stop, and give back this allocation's state and a duplicate of its
    /// relayed socket for the successor.
    #[cfg(unix)]
    Handoff(oneshot::Sender<std::io::Result<(AllocationState, OwnedFd)>>),
}

/// How long the old PoP waits on each step of a handoff.
#[cfg(unix)]
const HANDOFF_STEP: Duration = Duration::from_secs(5);

struct Handle {
    tx: mpsc::Sender<ToAlloc>,
    phone: SocketAddr,
    relayed: SocketAddr,
    generation: u64,
}

#[derive(Default)]
struct Registry {
    by_addr: HashMap<SocketAddr, mpsc::Sender<ToAlloc>>,
    by_session: HashMap<Vec<u8>, Handle>,
    next_generation: u64,
}

/// Every live allocation's last report, by relayed port.
pub type Reports = Arc<Mutex<BTreeMap<u16, Value>>>;

pub struct Pop {
    control: Arc<UdpSocket>,
    config: PopConfig,
    registry: Arc<Mutex<Registry>>,
    reports: Reports,
    /// Owns every allocation task; dropped with the PoP.
    scope: Scope,
    /// Where a successor connects to take over (RFD 0142 M3); None: off.
    #[cfg(unix)]
    handoff: Option<tokio::net::UnixListener>,
}

impl Pop {
    pub async fn bind(config: PopConfig) -> std::io::Result<Self> {
        let control = Arc::new(UdpSocket::bind(config.bind).await?);
        Self::with_control(config, control)
    }

    fn with_control(config: PopConfig, control: Arc<UdpSocket>) -> std::io::Result<Self> {
        Ok(Self {
            control,
            #[cfg(unix)]
            handoff: match &config.handoff_socket {
                Some(path) => Some(listen(path)?),
                None => None,
            },
            config,
            registry: Arc::default(),
            reports: Arc::default(),
            scope: Scope::new("cmux-hop-relay pop"),
        })
    }

    /// RFD 0142 M3: take over the PoP listening for a successor at `from`:
    /// its control socket, and every allocation with its relayed socket and
    /// leg state. The old PoP stops reading once this connects and exits when
    /// it has sent everything; this one reads both sockets from where it
    /// stopped. `config.bind` is not used: the control socket is the old one.
    /// With `config.handoff_socket` set, this PoP listens there for its own
    /// successor once it holds everything.
    #[cfg(unix)]
    pub async fn take_over(config: PopConfig, from: &Path) -> std::io::Result<Self> {
        let from = from.to_path_buf();
        let (control, allocations) = tokio::task::spawn_blocking(move || receive_all(&from))
            .await
            .map_err(std::io::Error::other)??;
        let control = Arc::new(UdpSocket::from_std(udp_from(control)?)?);
        let listen_at = config.handoff_socket.clone();
        let mut pop = Self::with_control(PopConfig { handoff_socket: None, ..config }, control)?;
        for (state, relayed) in allocations {
            match udp_from(relayed).and_then(UdpSocket::from_std) {
                Ok(relayed) => pop.adopt(state, relayed),
                Err(e) => eprintln!("cmux-hop-relay: could not adopt an allocation: {e}"),
            }
        }
        // Listen for the next successor only once every session is served
        // here, and serve them whether or not that works.
        if let Some(path) = listen_at {
            match listen(&path) {
                Ok(listener) => pop.handoff = Some(listener),
                Err(e) => eprintln!(
                    "cmux-hop-relay: no handoff socket at {}: {e}; the next upgrade restarts",
                    path.display()
                ),
            }
            pop.config.handoff_socket = Some(path);
        }
        Ok(pop)
    }

    /// Serves one allocation a predecessor handed over.
    #[cfg(unix)]
    fn adopt(&self, state: AllocationState, relayed: UdpSocket) {
        let now = Instant::now();
        let (tx, rx) = mpsc::channel(4096);
        {
            let mut registry = self.registry.lock().unwrap_or_else(PoisonError::into_inner);
            registry.next_generation = registry.next_generation.max(state.generation);
            registry.by_addr.insert(state.phone, tx.clone());
            registry.by_session.insert(
                state.session.clone(),
                Handle {
                    tx,
                    phone: state.phone,
                    relayed: state.relayed,
                    generation: state.generation,
                },
            );
        }
        let alloc = Allocation {
            session: state.session,
            generation: state.generation,
            phone: state.phone,
            mac: state.mac,
            control: Arc::clone(&self.control),
            relayed: Arc::new(relayed),
            relayed_addr: state.relayed,
            phone_leg: HopLeg::resumed(now, state.phone_leg),
            mac_leg: state.mac_leg.map(|r| HopLeg::resumed(now, r)),
            bucket: Bucket::new(self.config.leg_rate_kbit),
            counters: Counters::default(),
            config: self.config.clone(),
            registry: Arc::clone(&self.registry),
            reports: Arc::clone(&self.reports),
        };
        self.scope.spawn_until_cancelled("hop-relay allocation", alloc.run(rx));
    }

    pub fn local_addr(&self) -> std::io::Result<SocketAddr> {
        self.control.local_addr()
    }

    pub fn reports(&self) -> Reports {
        Arc::clone(&self.reports)
    }

    /// Serves until the control socket fails or, with `handoff_socket` set, a
    /// successor has taken over (then Ok: the caller exits).
    pub async fn run(self) -> std::io::Result<()> {
        let mut buf = vec![0_u8; 65_536];
        loop {
            #[cfg(unix)]
            let got = tokio::select! {
                got = self.control.recv_from(&mut buf) => Ok(got?),
                accepted = accept(self.handoff.as_ref()) => Err(accepted?),
            };
            // A successor connected: hand everything over and end.
            #[cfg(unix)]
            let got = match got {
                Ok(got) => got,
                Err(successor) => return self.hand_off(successor).await,
            };
            #[cfg(not(unix))]
            let got = self.control.recv_from(&mut buf).await?;
            let (n, from) = got;
            let Some(datagram) = buf.get(..n) else { continue };
            // A STUN binding request gets its sender's public address back
            // (RFD 0223's regional broker: each PoP is the reflexive-address
            // server for its region, so a direct race needs no third-party
            // STUN). No ticket: the answer is what the sender's own packet
            // shows, and at 32 or 44 bytes against a request of at least 20
            // it is no amplifier worth having.
            if let Some(transaction) = cmux_transport::stun::parse_binding_request(datagram) {
                let reply = cmux_transport::stun::binding_success(transaction, from);
                let _ = self.control.send_to(&reply, from).await;
                continue;
            }
            if let Some(ticket) = wire::decode_bind(datagram) {
                let reply = self.bind_allocation(ticket, from).await;
                let _ = self.control.send_to(&reply, from).await;
                continue;
            }
            let routed = {
                let registry = self.registry.lock().unwrap_or_else(PoisonError::into_inner);
                if let Some(tx) = registry.by_addr.get(&from) {
                    // A full channel drops: the leg repairs it like any loss.
                    let _ = tx.try_send(ToAlloc::Phone(datagram.to_vec()));
                    true
                } else {
                    false
                }
            };
            if !routed && wire::is_hop(datagram) {
                let _ =
                    self.control.send_to(&wire::encode_error(wire::E_NO_ALLOCATION), from).await;
            }
        }
    }

    /// The old side of a handoff: stop every allocation, then send the
    /// control socket and each allocation to the successor on `stream`.
    #[cfg(unix)]
    async fn hand_off(self, stream: tokio::net::UnixStream) -> std::io::Result<()> {
        let started = Instant::now();
        if let Some(path) = &self.config.handoff_socket {
            // The successor binds this path for its own successor.
            let _ = std::fs::remove_file(path);
        }
        let senders: Vec<_> = {
            let registry = self.registry.lock().unwrap_or_else(PoisonError::into_inner);
            registry.by_session.values().map(|h| h.tx.clone()).collect()
        };
        let mut replies = Vec::with_capacity(senders.len());
        for tx in senders {
            let (reply, answer) = oneshot::channel();
            // An allocation that ended meanwhile has nothing to hand over.
            if tokio::time::timeout(HANDOFF_STEP, tx.send(ToAlloc::Handoff(reply)))
                .await
                .is_ok_and(|sent| sent.is_ok())
            {
                replies.push(answer);
            }
        }
        let mut allocations = Vec::with_capacity(replies.len());
        for answer in replies {
            match tokio::time::timeout(HANDOFF_STEP, answer).await {
                Ok(Ok(handed)) => allocations.push(handed?),
                // Ended before it read the request.
                Ok(Err(_)) => {}
                Err(_) => return Err(std::io::Error::other("handoff: an allocation did not stop")),
            }
        }
        let control = self.control.as_fd().try_clone_to_owned()?;
        let stream = stream.into_std()?;
        stream.set_nonblocking(false)?;
        stream.set_write_timeout(Some(HANDOFF_STEP))?;
        let count = allocations.len();
        tokio::task::spawn_blocking(move || -> std::io::Result<()> {
            handoff::send_frame(&stream, &handoff::header(allocations.len()), &control)?;
            for (state, relayed) in &allocations {
                handoff::send_frame(&stream, &state.to_json(), relayed)?;
            }
            Ok(())
        })
        .await
        .map_err(std::io::Error::other)??;
        eprintln!(
            "cmux-hop-relay handed {count} allocations to a successor in {} ms",
            started.elapsed().as_millis()
        );
        Ok(())
    }

    async fn bind_allocation(&self, ticket: &[u8], from: SocketAddr) -> Vec<u8> {
        let Ok(session) = self.config.authority.verify(ticket) else {
            return wire::encode_error(wire::E_BAD_TICKET);
        };
        let lifetime = u32::try_from(self.config.lifetime.as_secs()).unwrap_or(u32::MAX);
        {
            let mut guard = self.registry.lock().unwrap_or_else(PoisonError::into_inner);
            let registry = &mut *guard;
            if let Some(handle) = registry.by_session.get_mut(&session) {
                // Same ticket: the same allocation, possibly from a new address (roam).
                if handle.phone != from {
                    if registry
                        .by_addr
                        .get(&handle.phone)
                        .is_some_and(|tx| tx.same_channel(&handle.tx))
                    {
                        registry.by_addr.remove(&handle.phone);
                    }
                    handle.phone = from;
                    registry.by_addr.insert(from, handle.tx.clone());
                    let _ = handle.tx.try_send(ToAlloc::Rebind(from));
                }
                return wire::encode_bind_ok(handle.relayed, lifetime);
            }
            if registry.by_session.len() >= self.config.max_allocations {
                return wire::encode_error(wire::E_CAPACITY);
            }
        }
        let local_ip = self.config.relay_bind_ip.unwrap_or(self.config.public_ip);
        let relayed = match UdpSocket::bind(SocketAddr::new(local_ip, 0)).await {
            Ok(s) => s,
            Err(_) => return wire::encode_error(wire::E_CAPACITY),
        };
        let Ok(relayed_addr) = relayed.local_addr() else {
            return wire::encode_error(wire::E_CAPACITY);
        };
        // What the phone advertises: the public address, at the port bound here.
        let relayed_addr = SocketAddr::new(self.config.public_ip, relayed_addr.port());
        let (tx, rx) = mpsc::channel(4096);
        let generation = {
            let mut registry = self.registry.lock().unwrap_or_else(PoisonError::into_inner);
            // A second BIND for the session raced this one: answer with the winner.
            if let Some(handle) = registry.by_session.get(&session) {
                return wire::encode_bind_ok(handle.relayed, lifetime);
            }
            registry.next_generation = registry.next_generation.saturating_add(1);
            let generation = registry.next_generation;
            registry.by_addr.insert(from, tx.clone());
            registry.by_session.insert(
                session.clone(),
                Handle { tx, phone: from, relayed: relayed_addr, generation },
            );
            generation
        };
        let alloc = Allocation {
            session,
            generation,
            phone: from,
            mac: None,
            control: Arc::clone(&self.control),
            relayed: Arc::new(relayed),
            relayed_addr,
            phone_leg: HopLeg::new(Instant::now()),
            mac_leg: None,
            bucket: Bucket::new(self.config.leg_rate_kbit),
            counters: Counters::default(),
            config: self.config.clone(),
            registry: Arc::clone(&self.registry),
            reports: Arc::clone(&self.reports),
        };
        self.scope.spawn_until_cancelled("hop-relay allocation", alloc.run(rx));
        wire::encode_bind_ok(relayed_addr, lifetime)
    }
}

/// Binds the handoff listener at `path`, replacing a socket file no PoP
/// answers on (a predecessor that crashed), never a live one.
#[cfg(unix)]
fn listen(path: &Path) -> std::io::Result<tokio::net::UnixListener> {
    match tokio::net::UnixListener::bind(path) {
        Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => {
            if std::os::unix::net::UnixStream::connect(path).is_ok() {
                return Err(e);
            }
            std::fs::remove_file(path)?;
            tokio::net::UnixListener::bind(path)
        }
        other => other,
    }
}

#[cfg(unix)]
async fn accept(
    listener: Option<&tokio::net::UnixListener>,
) -> std::io::Result<tokio::net::UnixStream> {
    match listener {
        Some(l) => l.accept().await.map(|(stream, _)| stream),
        None => std::future::pending().await,
    }
}

#[cfg(unix)]
fn udp_from(fd: OwnedFd) -> std::io::Result<std::net::UdpSocket> {
    let socket = std::net::UdpSocket::from(fd);
    socket.set_nonblocking(true)?;
    Ok(socket)
}

/// The successor's side: connect to `from` and read every frame.
#[cfg(unix)]
#[allow(clippy::type_complexity)]
fn receive_all(from: &Path) -> std::io::Result<(OwnedFd, Vec<(AllocationState, OwnedFd)>)> {
    let stream = std::os::unix::net::UnixStream::connect(from)?;
    stream.set_read_timeout(Some(HANDOFF_STEP))?;
    let (header, control) = handoff::receive_frame(&stream)?;
    let count = handoff::read_header(&header)?;
    let mut allocations = Vec::with_capacity(count.min(65_536));
    for _ in 0..count {
        let (state, relayed) = handoff::receive_frame(&stream)?;
        allocations.push((AllocationState::from_json(&state)?, relayed));
    }
    Ok((control, allocations))
}

/// Serves the reports as JSON on every connection (any request, one answer).
pub async fn serve_health(listener: TcpListener, reports: Reports) {
    let scope = Scope::new("cmux-hop-relay health");
    loop {
        let Ok((mut stream, _)) = listener.accept().await else { continue };
        let reports = Arc::clone(&reports);
        scope.spawn_until_cancelled("hop-relay health answer", async move {
            let mut scratch = [0_u8; 1024];
            let _ =
                tokio::time::timeout(Duration::from_millis(200), stream.read(&mut scratch)).await;
            let body = {
                let reports = reports.lock().unwrap_or_else(PoisonError::into_inner);
                json!({"ok": true, "allocations": reports.values().cloned().collect::<Vec<_>>()})
                    .to_string()
            };
            let response = format!(
                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(response.as_bytes()).await;
        });
    }
}

/// Token bucket for the phone leg's egress. Tokens may go negative by one
/// datagram; the leg is polled again once they are back to zero.
struct Bucket {
    bytes_per_sec: f64,
    tokens: f64,
    burst: f64,
    at: Instant,
}

impl Bucket {
    fn new(rate_kbit: u64) -> Self {
        let bytes_per_sec = rate_kbit as f64 * 1000.0 / 8.0;
        // 5 ms of the rate, at least two full datagrams.
        let burst = (bytes_per_sec * 0.005).max(3000.0);
        Self { bytes_per_sec, tokens: burst, burst, at: Instant::now() }
    }

    fn unlimited(&self) -> bool {
        self.bytes_per_sec <= 0.0
    }

    fn refill(&mut self, now: Instant) {
        if self.unlimited() {
            return;
        }
        let dt = now.saturating_duration_since(self.at).as_secs_f64();
        self.tokens = (self.tokens + dt * self.bytes_per_sec).min(self.burst);
        self.at = now;
    }

    fn ready(&self) -> bool {
        self.unlimited() || self.tokens >= 0.0
    }

    fn spend(&mut self, bytes: usize) {
        if !self.unlimited() {
            self.tokens -= bytes as f64;
        }
    }

    /// When the tokens are back to zero.
    fn ready_at(&self, now: Instant) -> Instant {
        if self.ready() {
            return now;
        }
        let wait = Duration::from_secs_f64(-self.tokens / self.bytes_per_sec);
        now.checked_add(wait).unwrap_or(now)
    }
}

#[derive(Default)]
struct Counters {
    plain_from_mac: u64,
    plain_to_mac: u64,
    phone_datagrams: u64,
    rebinds: u64,
}

struct Allocation {
    session: Vec<u8>,
    generation: u64,
    phone: SocketAddr,
    mac: Option<SocketAddr>,
    control: Arc<UdpSocket>,
    relayed: Arc<UdpSocket>,
    relayed_addr: SocketAddr,
    phone_leg: HopLeg,
    /// Set once the Mac sends hop/1 to the relayed port.
    mac_leg: Option<HopLeg>,
    bucket: Bucket,
    counters: Counters,
    config: PopConfig,
    registry: Arc<Mutex<Registry>>,
    reports: Reports,
}

impl Allocation {
    async fn run(mut self, mut rx: mpsc::Receiver<ToAlloc>) {
        let mut buf = vec![0_u8; 65_536];
        let mut tx_buf = Vec::with_capacity(MTU + 16);
        let mut last_heard = Instant::now();
        let mut now = last_heard;
        let mut next_report = last_heard.checked_add(self.report_every()).unwrap_or(last_heard);
        let mut report_dirty = true;
        let initial_wake = self.compute_wake(now, last_heard, next_report, report_dirty);
        let timer = tokio::time::sleep_until(initial_wake);
        tokio::pin!(timer);
        let mut armed_wake = initial_wake;
        let mut timer_fired = false;
        loop {
            let wake = self.compute_wake(now, last_heard, next_report, report_dirty);
            if wake != armed_wake || timer_fired {
                timer.as_mut().reset(wake);
                armed_wake = wake;
                timer_fired = false;
            }
            tokio::select! {
                msg = rx.recv() => {
                    let Some(msg) = msg else { break };
                    now = Instant::now();
                    last_heard = now;
                    report_dirty = true;
                    if !self.handle_phone_msg(msg, now, &mut tx_buf).await {
                        return;
                    }
                    // Coalesce burst arrivals already queued in `rx` before flushing.
                    for _ in 0..15 {
                        match rx.try_recv() {
                            Ok(extra) => {
                                if !self.handle_phone_msg(extra, now, &mut tx_buf).await {
                                    return;
                                }
                            }
                            Err(_) => break,
                        }
                    }
                }
                got = self.relayed.recv_from(&mut buf) => {
                    now = Instant::now();
                    if let Ok((n, from)) = got && let Some(datagram) = buf.get(..n) {
                        last_heard = now;
                        self.mac = Some(from);
                        report_dirty = true;
                        self.on_mac(datagram, now);
                        // Coalesce immediately-ready UDP datagrams before flushing.
                        for _ in 0..15 {
                            match self.relayed.try_recv_from(&mut buf) {
                                Ok((n, from)) => {
                                    if let Some(datagram) = buf.get(..n) {
                                        self.mac = Some(from);
                                        self.on_mac(datagram, now);
                                    }
                                }
                                Err(_) => break,
                            }
                        }
                    }
                }
                () = &mut timer => {
                    now = Instant::now();
                    timer_fired = true;
                }
            }
            if now >= last_heard.checked_add(self.config.lifetime).unwrap_or(last_heard) {
                break;
            }
            if self.flush(now, &mut tx_buf).await {
                report_dirty = true;
            }
            if now >= next_report && (report_dirty || !self.config.stats_every.is_zero()) {
                self.report(true);
                report_dirty = false;
                next_report = now.checked_add(self.report_every()).unwrap_or(now);
            }
        }
        self.release();
    }

    /// Processes one message from `Pop::run`. Returns `false` after handing off to a successor.
    async fn handle_phone_msg(&mut self, msg: ToAlloc, now: Instant, tx_buf: &mut Vec<u8>) -> bool {
        match msg {
            ToAlloc::Phone(datagram) => {
                self.on_phone(&datagram, now);
                true
            }
            ToAlloc::Rebind(addr) => {
                self.phone = addr;
                self.counters.rebinds = self.counters.rebinds.saturating_add(1);
                true
            }
            #[cfg(unix)]
            ToAlloc::Handoff(reply) => {
                // Send what the legs can, so less is left behind.
                self.flush(now, tx_buf).await;
                let _ = reply.send(self.handed());
                // No release: the successor serves this session now.
                false
            }
        }
    }

    fn compute_wake(
        &self,
        now: Instant,
        last_heard: Instant,
        next_report: Instant,
        report_dirty: bool,
    ) -> Instant {
        let mut wake = self
            .next_wake(now)
            .min(last_heard.checked_add(self.config.lifetime).unwrap_or(last_heard));
        if report_dirty || !self.config.stats_every.is_zero() {
            wake = wake.min(next_report);
        }
        wake
    }

    #[cfg(unix)]
    fn handed(&self) -> std::io::Result<(AllocationState, OwnedFd)> {
        let now = Instant::now();
        let state = AllocationState {
            session: self.session.clone(),
            generation: self.generation,
            phone: self.phone,
            mac: self.mac,
            relayed: self.relayed_addr,
            phone_leg: self.phone_leg.resume_point(now),
            mac_leg: self.mac_leg.as_ref().map(|l| l.resume_point(now)),
        };
        Ok((state, self.relayed.as_fd().try_clone_to_owned()?))
    }

    fn report_every(&self) -> Duration {
        if self.config.stats_every.is_zero() {
            Duration::from_secs(1)
        } else {
            self.config.stats_every
        }
    }

    fn on_phone(&mut self, datagram: &[u8], now: Instant) {
        self.counters.phone_datagrams = self.counters.phone_datagrams.saturating_add(1);
        for record in self.phone_leg.handle(datagram, now) {
            match &mut self.mac_leg {
                Some(leg) => leg.push_record(record, now),
                None => {
                    if let Some(mac) = self.mac {
                        // Plain Mac: the record is a WireGuard datagram as the phone sent it.
                        let _ = self.relayed.try_send_to(&record.bytes, mac);
                        self.counters.plain_to_mac = self.counters.plain_to_mac.saturating_add(1);
                    }
                }
            }
        }
    }

    fn on_mac(&mut self, datagram: &[u8], now: Instant) {
        if wire::is_hop(datagram) {
            let leg = self.mac_leg.get_or_insert_with(|| HopLeg::new(now));
            for record in leg.handle(datagram, now) {
                self.phone_leg.push_record(record, now);
            }
        } else {
            self.counters.plain_from_mac = self.counters.plain_from_mac.saturating_add(1);
            self.phone_leg.push(wire::plain_class(datagram), None, datagram, now);
        }
    }

    fn next_wake(&self, now: Instant) -> Instant {
        let far = now.checked_add(Duration::from_secs(3600)).unwrap_or(now);
        let mut wake = self.phone_leg.poll_timeout().unwrap_or(far);
        if let Some(leg) = &self.mac_leg {
            wake = wake.min(leg.poll_timeout().unwrap_or(far));
        }
        if self.phone_leg.has_pending() {
            wake = wake.min(self.bucket.ready_at(now));
        }
        wake
    }

    async fn flush(&mut self, now: Instant, tx_buf: &mut Vec<u8>) -> bool {
        let mut stats_changed = false;
        if let (Some(leg), Some(mac)) = (&mut self.mac_leg, self.mac) {
            leg.on_timeout(now);
            while leg.poll_transmit_into(now, tx_buf) {
                if !matches!(wire::hop_type(tx_buf), Some(T_PING | T_PONG)) {
                    stats_changed = true;
                }
                let _ = self.relayed.send_to(tx_buf, mac).await;
            }
        }
        self.phone_leg.on_timeout(now);
        self.bucket.refill(now);
        while self.bucket.ready() {
            if !self.phone_leg.poll_transmit_into(now, tx_buf) {
                break;
            }
            if !matches!(wire::hop_type(tx_buf), Some(T_PING | T_PONG)) {
                stats_changed = true;
            }
            self.bucket.spend(tx_buf.len().saturating_add(28));
            let _ = self.control.send_to(tx_buf, self.phone).await;
        }
        stats_changed
    }

    fn report(&self, log: bool) {
        let report = json!({
            "relayed": self.relayed_addr.to_string(),
            "phone": self.phone.to_string(),
            "mac": self.mac.map(|m| m.to_string()),
            "mac_mode": if self.mac_leg.is_some() { "hop" } else { "plain" },
            "leg_rate_kbit": self.config.leg_rate_kbit,
            "phone_leg": stats_json(&self.phone_leg.stats()),
            "mac_leg": self.mac_leg.as_ref().map(|l| stats_json(&l.stats())),
            "plain_from_mac": self.counters.plain_from_mac,
            "plain_to_mac": self.counters.plain_to_mac,
            "phone_datagrams": self.counters.phone_datagrams,
            "rebinds": self.counters.rebinds,
        });
        if log && !self.config.stats_every.is_zero() {
            eprintln!("hop-relay stats {report}");
        }
        self.reports
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(self.relayed_addr.port(), report);
    }

    fn release(&self) {
        self.report(true);
        self.reports
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&self.relayed_addr.port());
        let mut registry = self.registry.lock().unwrap_or_else(PoisonError::into_inner);
        if registry.by_session.get(&self.session).is_some_and(|h| h.generation == self.generation)
            && let Some(handle) = registry.by_session.remove(&self.session)
            && registry.by_addr.get(&handle.phone).is_some_and(|tx| tx.same_channel(&handle.tx))
        {
            registry.by_addr.remove(&handle.phone);
        }
    }
}

/// RFD 0142 Phase 0's link_stat fields for one leg.
pub fn stats_json(s: &LegStats) -> Value {
    json!({
        "rtt_ms": s.rtt_ms,
        "loss_permille": s.loss_permille,
        "peer_loss_permille": s.peer_loss_permille,
        "sent": s.sent,
        "resent": s.resent,
        "repaired": s.repaired,
        "received": s.received,
        "nacks_sent": s.nacks_sent,
        "parity_sent": s.parity_sent,
        "fec_recovered": s.fec_recovered,
        "superseded": s.superseded,
        "coalesced": s.coalesced,
        "dropped": s.dropped,
        "queued_bytes": s.queued_bytes,
    })
}
