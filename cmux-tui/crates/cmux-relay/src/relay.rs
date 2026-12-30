use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Weak};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use axum::body::Bytes;
use axum::extract::ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Request, State};
use axum::http::header::{CONNECTION, ORIGIN, RETRY_AFTER};
use axum::http::{HeaderMap, HeaderValue, StatusCode};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use cmux_remote_protocol::{
    CircuitId, LaneToken, ProtocolRange, RelayControl, RelayPermission, RelayRole,
    RelayTicketClaims,
};
use futures_util::{Sink, SinkExt, Stream, StreamExt};
use serde::Serialize;
use tokio::net::TcpListener;
use tokio::sync::{Mutex, mpsc, watch};
use tokio::task::JoinHandle;
use uuid::Uuid;

use crate::AdmissionListener;
use crate::config::RelayConfig;
use crate::ticket::{TicketAuthority, TicketExpectation, tickets_equal};

#[path = "relay_inline.rs"]
mod inline;
#[path = "relay_wake.rs"]
mod wake;

#[path = "relay_mux.rs"]
mod mux;

use inline::{Allocation, InlineLimits, StandbyRegistration};

#[cfg(test)]
#[path = "relay_forward_bench.rs"]
mod forward_bench;

const MAX_SLOT_BYTES: usize = 256;
const MAX_LANE_TOKEN_BYTES: usize = 256;
const MAX_TICKET_BYTES: usize = 4 * 1024;
const WRITER_SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(1);
const ALLOCATION_RATE_WINDOW: Duration = Duration::from_secs(1);

type ConnectionId = u64;

/// What a relay connection reads: a WebSocket's read half, or one stream of a mux socket
/// (`relay_mux.rs`), which yields the same messages.
pub(crate) trait SocketReader:
    Stream<Item = Result<Message, axum::Error>> + Unpin + Send
{
}
impl<T> SocketReader for T where T: Stream<Item = Result<Message, axum::Error>> + Unpin + Send {}

/// What a relay connection writes to: a WebSocket's write half, or one stream of a mux socket.
pub(crate) trait SocketWriter: Sink<Message> + Unpin + Send + 'static {}
impl<T> SocketWriter for T where T: Sink<Message> + Unpin + Send + 'static {}

#[derive(Clone)]
pub struct Relay {
    inner: Arc<RelayInner>,
}

struct RelayInner {
    config: RelayConfig,
    tickets: TicketAuthority,
    state: Mutex<RelayState>,
    next_connection_id: AtomicU64,
    active_connections: AtomicUsize,
    /// Asks the platform to resume a paused machine (`CMUX_RELAY_WAKE_URL`); None: never.
    waker: Option<Arc<dyn wake::Waker>>,
    /// Woken each time a daemon registers, for Connects waiting on a wake.
    registered: tokio::sync::Notify,
    /// Woken when expirable relay state is added or the relay drops (`spawn_cleanup`).
    cleanup_wake: Arc<tokio::sync::Notify>,
    #[cfg(test)]
    cleanup_ticks: AtomicU64,
    /// Mux sockets open now, and the streams they carry (`relay_mux.rs`), for `/healthz`.
    mux_sockets: AtomicUsize,
    mux_streams: AtomicUsize,
}

impl Drop for RelayInner {
    fn drop(&mut self) {
        self.cleanup_wake.notify_waiters();
    }
}

struct UpgradedConnectionPermit {
    inner: Arc<RelayInner>,
}

impl Drop for UpgradedConnectionPermit {
    fn drop(&mut self) {
        self.inner.active_connections.fetch_sub(1, Ordering::AcqRel);
    }
}

#[derive(Default)]
struct RelayState {
    controls: HashMap<String, ControlRegistration>,
    circuits: HashMap<CircuitId, Circuit>,
    attachments: HashMap<ConnectionId, Attachment>,
    slot_usage: HashMap<String, SlotUsage>,
    /// Each slot's daemon standby sockets waiting for an inline Connect (`inline`).
    standbys: HashMap<String, Vec<StandbyRegistration>>,
    /// Slots whose daemon's registration ended because its ticket ran out while the daemon was
    /// still answering (it kept pinging, and no renewal came): the daemon's relay credential is
    /// unavailable, usually its ticket mint is down. Kept, with when it lapsed, until the slot
    /// registers again or [`LAPSE_REMEMBERED`] passes, so a Connect to the slot says why it is
    /// offline instead of a bare `slot-offline` (design `remote-cloud-durability.md`, F2).
    lapsed: HashMap<String, Instant>,
    /// Slots whose registration ended while not lapsed (the machine may be paused), and when.
    /// Recorded only when wake is on; a Connect with `wake` may ask the platform to resume them.
    gone: HashMap<String, Instant>,
    /// When the relay last asked to wake each slot, so concurrent Connects send one request.
    wake_sent: HashMap<String, Instant>,
    /// Daemon control and standby sockets whose lease or ticket ran out while silent (for example,
    /// a paused VM): detached from `controls`/`standbys` so Connects see the slot offline, but kept
    /// open without sending a close/error frame that would wake a paused VM. Bounded FIFO; drained
    /// when the slot registers again or when the peer speaks/closes.
    silent_peers: VecDeque<(String, Peer)>,
}

enum CleanupSchedule {
    /// Active controls, circuits, or standbys: sweep on the steady 1 s cadence.
    Active,
    /// Only passive TTL maps (`lapsed`, `gone`, `wake_sent`, `slot_usage`) hold entries: sleep
    /// until the earliest expiry or wake early when active work arrives or the relay drops.
    Passive(Duration),
    /// Nothing in `RelayState` can expire: park with zero wakeups until work arrives or drop.
    Idle,
}

impl RelayState {
    fn cleanup_schedule(&self, now: Instant, wake_wait: Duration) -> CleanupSchedule {
        if !self.controls.is_empty() || !self.circuits.is_empty() || !self.standbys.is_empty() {
            return CleanupSchedule::Active;
        }
        let mut earliest: Option<Instant> = None;
        let mut consider = |deadline: Option<Instant>| {
            if let Some(deadline) = deadline {
                earliest = Some(earliest.map_or(deadline, |current| current.min(deadline)));
            }
        };
        for at in self.lapsed.values() {
            consider(at.checked_add(LAPSE_REMEMBERED));
        }
        for at in self.gone.values() {
            consider(at.checked_add(wake::GONE_REMEMBERED));
        }
        for at in self.wake_sent.values() {
            consider(at.checked_add(wake_wait));
        }
        for usage in self.slot_usage.values() {
            if let Some(oldest) = usage.recent_allocations.front() {
                consider(oldest.checked_add(ALLOCATION_RATE_WINDOW));
            } else if usage.control_sockets == 0
                && usage.pending_circuits == 0
                && usage.active_circuits == 0
            {
                consider(Some(now));
            }
        }
        match earliest {
            Some(deadline) => CleanupSchedule::Passive(deadline.saturating_duration_since(now)),
            None => CleanupSchedule::Idle,
        }
    }
}

/// How long a daemon control socket stays open after a Ping that says its VM pauses
/// (`RelayControl::Ping::pausing`): its daemon sends nothing until the resume, and an idle
/// close is a packet that resumes the VM.
pub(crate) const PAUSED_CONTROL_IDLE_TIMEOUT: Duration = Duration::from_secs(60 * 60);
/// How long a slot's lapsed registration is remembered (see [`RelayState::lapsed`]).
const LAPSE_REMEMBERED: Duration = Duration::from_secs(60 * 60);

/// The Connect refusal for a slot whose daemon's ticket ran out with no renewal. Retryable: the
/// daemon registers again on its own once its mint answers. The code is the offline reason a
/// client's link reports (`credential-unavailable`, with the action Reconnect).
fn credential_unavailable() -> RelayError {
    RelayError::policy(
        "credential-unavailable",
        "the machine's relay ticket expired and was not renewed",
        true,
    )
}

#[derive(Default)]
struct SlotUsage {
    control_sockets: usize,
    pending_circuits: usize,
    active_circuits: usize,
    recent_allocations: VecDeque<Instant>,
}

struct ControlRegistration {
    peer: Peer,
    provider_ticket: String,
    deadline: Instant,
    provider_expiry: Option<Instant>,
    provider_expires_at_unix: Option<u64>,
}

impl ControlRegistration {
    /// Whether this registration ends (at `deadline`) because its ticket runs out, not because
    /// the daemon went silent: the ticket's expiry came before the lease its last ping renewed.
    fn ends_with_its_ticket(&self) -> bool {
        self.provider_expiry.is_some_and(|expiry| expiry <= self.deadline)
    }
}

struct Circuit {
    slot: String,
    lane: LaneToken,
    generation: u64,
    client_join_ticket: String,
    daemon_join_ticket: String,
    created_at: Instant,
    route: Arc<CircuitRoute>,
    client: Option<Peer>,
    daemon: Option<Peer>,
    ready: bool,
}

/// What a circuit's socket loops share with the relay so a binary frame does not take the
/// relay-wide lock: whether the circuit still stands, and when it last carried a frame. The
/// lock is taken once per socket to find the other end ([`CachedRoute`]); after that each frame
/// is two atomics and a queue send, so 20 streaming chats do not queue on one mutex behind each
/// other, the sweep, and 1,100 daemons' pings.
struct CircuitRoute {
    live: AtomicBool,
    since: Instant,
    /// Nanoseconds from `since` to the newest frame.
    last_activity_nanos: AtomicU64,
}

impl CircuitRoute {
    fn new(now: Instant) -> Self {
        Self { live: AtomicBool::new(true), since: now, last_activity_nanos: AtomicU64::new(0) }
    }

    fn touch(&self, now: Instant) {
        let nanos =
            u64::try_from(now.saturating_duration_since(self.since).as_nanos()).unwrap_or(u64::MAX);
        self.last_activity_nanos.fetch_max(nanos, Ordering::Relaxed);
    }

    fn last_activity(&self) -> Instant {
        let nanos = Duration::from_nanos(self.last_activity_nanos.load(Ordering::Relaxed));
        self.since.checked_add(nanos).unwrap_or(self.since)
    }

    fn is_live(&self) -> bool {
        self.live.load(Ordering::Acquire)
    }
}

/// A circuit socket's other end, found once under the lock and kept while the circuit stands.
/// A ready circuit's two peers never change, and [`remove_circuit`] clears `live` before it
/// detaches them, so a frame after removal falls back to the locked lookup and gets its refusal.
struct CachedRoute {
    recipient: Peer,
    route: Arc<CircuitRoute>,
}

struct JoinRequest {
    protocol: u8,
    slot: String,
    circuit: CircuitId,
    lane: LaneToken,
    generation: u64,
    ticket: String,
    role: RelayRole,
}

#[derive(Debug, Clone)]
enum Attachment {
    Control { slot: String },
    ClientControl { slot: String },
    Circuit { circuit: CircuitId, role: RelayRole },
    Standby { slot: String },
}

#[derive(Clone)]
struct Peer {
    id: ConnectionId,
    outbound: OutboundSender,
    shutdown: watch::Sender<Option<CloseNotice>>,
    silent_expiry: watch::Sender<bool>,
}

#[derive(Clone)]
struct OutboundSender {
    sender: mpsc::Sender<Outbound>,
    queued_bytes: Arc<AtomicUsize>,
    maximum_queue_bytes: usize,
}

enum Outbound {
    Control(RelayControl),
    Binary(Bytes, QueuedBytesGuard),
    Pong(Bytes),
}

struct QueuedBytesGuard {
    len: usize,
    queued_bytes: Arc<AtomicUsize>,
}

impl Drop for QueuedBytesGuard {
    fn drop(&mut self) {
        self.queued_bytes.fetch_sub(self.len, Ordering::AcqRel);
    }
}

#[derive(Debug, Clone)]
struct CloseNotice {
    code: u16,
    reason: String,
    error: Option<RelayControl>,
}

impl CloseNotice {
    fn normal(reason: impl Into<String>) -> Self {
        Self { code: 1000, reason: reason.into(), error: None }
    }

    fn error(error: RelayError) -> Self {
        Self { code: error.close_code, reason: error.code.clone(), error: Some(error.control()) }
    }
}

#[derive(Debug, Clone)]
struct RelayError {
    code: String,
    message: String,
    retryable: bool,
    close_code: u16,
}

impl RelayError {
    fn protocol(code: &str, message: impl Into<String>) -> Self {
        Self { code: code.into(), message: message.into(), retryable: false, close_code: 1002 }
    }

    fn policy(code: &str, message: impl Into<String>, retryable: bool) -> Self {
        Self { code: code.into(), message: message.into(), retryable, close_code: 1008 }
    }

    fn capacity(code: &str, message: impl Into<String>) -> Self {
        Self { code: code.into(), message: message.into(), retryable: true, close_code: 1013 }
    }

    fn control(&self) -> RelayControl {
        RelayControl::Error {
            code: self.code.clone(),
            message: self.message.clone(),
            retryable: self.retryable,
        }
    }

    fn internal(code: &str, message: impl Into<String>) -> Self {
        Self { code: code.into(), message: message.into(), retryable: true, close_code: 1011 }
    }
}

enum ConnectionEnd {
    Closed,
    Failed(RelayError),
}

type ConnectionResult<T = ()> = Result<T, ConnectionEnd>;

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[cfg_attr(test, derive(Default))]
pub struct HealthSnapshot {
    pub status: &'static str,
    pub daemon_slots: usize,
    pub pending_circuits: usize,
    pub ready_circuits: usize,
    /// Client sockets on `/v1/relay/mux`, each carrying many connections (`relay_mux.rs`).
    pub mux_sockets: usize,
    /// Connections carried as streams of those sockets. Each also counts toward the relay's
    /// concurrent WebSocket limit, as the socket it replaces would.
    pub mux_streams: usize,
}

impl Relay {
    pub fn new(config: RelayConfig) -> anyhow::Result<Self> {
        config.validate()?;
        let waker = wake::build(&config)?;
        Self::with_waker(config, waker)
    }

    fn with_waker(
        config: RelayConfig,
        waker: Option<Arc<dyn wake::Waker>>,
    ) -> anyhow::Result<Self> {
        let tickets = TicketAuthority::from_optional_secret(
            config.ticket_secret.clone(),
            config.ticket_issuer.clone(),
        )?;
        Ok(Self {
            inner: Arc::new(RelayInner {
                config,
                tickets,
                state: Mutex::new(RelayState::default()),
                next_connection_id: AtomicU64::new(1),
                active_connections: AtomicUsize::new(0),
                waker,
                registered: tokio::sync::Notify::new(),
                cleanup_wake: Arc::new(tokio::sync::Notify::new()),
                #[cfg(test)]
                cleanup_ticks: AtomicU64::new(0),
                mux_sockets: AtomicUsize::new(0),
                mux_streams: AtomicUsize::new(0),
            }),
        })
    }

    pub fn config(&self) -> &RelayConfig {
        &self.inner.config
    }

    /// Returns the only supported server pairing. The listener enforces raw
    /// TCP and HTTP admission before requests can reach the WebSocket router.
    pub fn server_parts(&self, listener: TcpListener) -> (AdmissionListener, Router) {
        (AdmissionListener::new(listener, &self.inner.config), self.router())
    }

    fn router(&self) -> Router {
        Router::new()
            .route("/healthz", get(Self::health_handler))
            .route("/v1/relay", get(Self::websocket_handler))
            .route("/ws", get(Self::websocket_handler))
            .route(mux::MUX_PATH, get(Self::mux_handler))
            .with_state(self.clone())
            .layer(middleware::from_fn(Self::close_non_upgraded_keepalive))
    }

    pub fn spawn_cleanup(&self) -> JoinHandle<()> {
        self.spawn_cleanup_with_tick(Duration::from_secs(1))
    }

    fn spawn_cleanup_with_tick(&self, tick: Duration) -> JoinHandle<()> {
        let weak = Arc::downgrade(&self.inner);
        let wake = Arc::clone(&self.inner.cleanup_wake);
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(tick);
            interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                let notified = wake.notified();
                tokio::pin!(notified);
                notified.as_mut().enable();
                let schedule = {
                    let Some(inner) = Weak::upgrade(&weak) else {
                        return;
                    };
                    let state = inner.state.lock().await;
                    state.cleanup_schedule(Instant::now(), inner.config.wake_wait)
                };
                match schedule {
                    CleanupSchedule::Idle => {
                        notified.await;
                        interval.reset();
                        continue;
                    }
                    CleanupSchedule::Passive(delay) => {
                        if !delay.is_zero() {
                            let sleep = tokio::time::sleep(delay);
                            tokio::pin!(sleep);
                            tokio::select! {
                                () = &mut sleep => {}
                                () = &mut notified => {
                                    interval.reset();
                                    continue;
                                }
                            }
                        }
                    }
                    CleanupSchedule::Active => {
                        interval.tick().await;
                    }
                }
                let Some(inner) = Weak::upgrade(&weak) else {
                    return;
                };
                #[cfg(test)]
                inner.cleanup_ticks.fetch_add(1, Ordering::Relaxed);
                Self { inner }.cleanup_expired(Instant::now()).await;
            }
        })
    }

    pub async fn health(&self) -> HealthSnapshot {
        let state = self.inner.state.lock().await;
        let ready_circuits = state.circuits.values().filter(|circuit| circuit.ready).count();
        HealthSnapshot {
            status: "ok",
            daemon_slots: state.controls.len(),
            pending_circuits: state.circuits.len().saturating_sub(ready_circuits),
            ready_circuits,
            mux_sockets: self.inner.mux_sockets.load(Ordering::Relaxed),
            mux_streams: self.inner.mux_streams.load(Ordering::Relaxed),
        }
    }

    async fn health_handler(State(relay): State<Self>) -> impl IntoResponse {
        (StatusCode::OK, Json(relay.health().await))
    }

    async fn websocket_handler(
        State(relay): State<Self>,
        headers: HeaderMap,
        upgrade: WebSocketUpgrade,
    ) -> Response {
        if headers.contains_key(ORIGIN) {
            return StatusCode::FORBIDDEN.into_response();
        }
        let Some(permit) = relay.try_admit_upgraded_socket() else {
            let mut response =
                (StatusCode::SERVICE_UNAVAILABLE, "relay concurrent WebSocket limit was reached")
                    .into_response();
            response.headers_mut().insert(RETRY_AFTER, HeaderValue::from_static("1"));
            return response;
        };
        let maximum = relay.inner.config.max_control_bytes.max(relay.inner.config.max_frame_bytes);
        upgrade
            .max_message_size(maximum)
            .max_frame_size(maximum)
            .on_upgrade(move |socket| async move { relay.handle_socket(socket, permit).await })
            .into_response()
    }

    async fn close_non_upgraded_keepalive(request: Request, next: Next) -> Response {
        let mut response = next.run(request).await;
        if response.status() != StatusCode::SWITCHING_PROTOCOLS {
            response.headers_mut().insert(CONNECTION, HeaderValue::from_static("close"));
        }
        response
    }

    fn try_admit_upgraded_socket(&self) -> Option<UpgradedConnectionPermit> {
        if self
            .inner
            .active_connections
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |active| {
                (active < self.inner.config.max_connections)
                    .then_some(active)
                    .and_then(|n| n.checked_add(1))
            })
            .is_err()
        {
            return None;
        }
        Some(UpgradedConnectionPermit { inner: self.inner.clone() })
    }

    async fn handle_socket(&self, socket: WebSocket, _permit: UpgradedConnectionPermit) {
        let (socket_writer, mut socket_reader) = socket.split();
        self.serve(socket_writer, &mut socket_reader).await;
    }

    /// One relay connection, a WebSocket's or a mux stream's: its first control attaches it
    /// (register, standby, connect, join), then it runs until either end closes.
    async fn serve(&self, socket_writer: impl SocketWriter, socket_reader: &mut impl SocketReader) {
        let peer_id = self.inner.next_connection_id.fetch_add(1, Ordering::Relaxed);
        let (outbound_sender, outbound_receiver) =
            mpsc::channel(self.inner.config.max_queue_frames);
        let (shutdown_sender, shutdown_receiver) = watch::channel(None);
        let (silent_expiry, _) = watch::channel(false);
        let peer = Peer {
            id: peer_id,
            outbound: OutboundSender {
                sender: outbound_sender,
                queued_bytes: Arc::new(AtomicUsize::new(0)),
                maximum_queue_bytes: self.inner.config.max_queue_bytes,
            },
            shutdown: shutdown_sender,
            silent_expiry,
        };
        let mut writer =
            tokio::spawn(Self::write_socket(socket_writer, outbound_receiver, shutdown_receiver));

        let result = match self.read_attaching_control(socket_reader, &peer).await {
            Ok(control) => self.dispatch_connection(control, socket_reader, &peer).await,
            Err(end) => Err(end),
        };

        self.disconnect(peer.id).await;
        match result {
            Ok(()) | Err(ConnectionEnd::Closed) => {
                peer.shutdown_if_open(CloseNotice::normal("connection closed"));
            }
            Err(ConnectionEnd::Failed(error)) => {
                peer.shutdown_if_open(CloseNotice::error(error));
            }
        }

        if tokio::time::timeout(WRITER_SHUTDOWN_TIMEOUT, &mut writer).await.is_err() {
            // `abort` only schedules cancellation. Await the handle so the
            // writer task is not detached while it still owns the socket.
            writer.abort();
            let _ = tokio::time::timeout(WRITER_SHUTDOWN_TIMEOUT, writer).await;
        }
    }

    async fn dispatch_connection(
        &self,
        control: RelayControl,
        reader: &mut impl SocketReader,
        peer: &Peer,
    ) -> ConnectionResult {
        match control {
            RelayControl::Register { protocol, slot, ticket } => {
                self.register(peer.clone(), protocol, slot.clone(), ticket)
                    .await
                    .map_err(ConnectionEnd::Failed)?;
                self.run_daemon_control(reader, peer, &slot).await
            }
            RelayControl::Standby { protocol, slot, ticket } => {
                self.hold_standby(reader, peer, protocol, slot, ticket).await
            }
            RelayControl::Connect {
                protocol,
                slot,
                ticket,
                lane,
                generation,
                inline,
                wake,
                ..
            } => {
                let allocation = self
                    .allocate(peer, protocol, slot.clone(), ticket, lane, generation, inline, wake)
                    .await
                    .map_err(ConnectionEnd::Failed)?;
                match allocation {
                    Allocation::Classic => self.run_client_control(reader, peer, &slot).await,
                    Allocation::Inline(circuit) => self.run_circuit(reader, peer, circuit).await,
                }
            }
            RelayControl::Join { protocol, slot, circuit, lane, generation, ticket, role } => {
                self.join(
                    peer.clone(),
                    JoinRequest {
                        protocol,
                        slot,
                        circuit: circuit.clone(),
                        lane,
                        generation,
                        ticket,
                        role,
                    },
                )
                .await
                .map_err(ConnectionEnd::Failed)?;
                self.run_circuit(reader, peer, circuit).await
            }
            RelayControl::Ping { nonce, .. } => {
                peer.send_control(RelayControl::Pong { nonce }).map_err(ConnectionEnd::Failed)?;
                Err(ConnectionEnd::Failed(RelayError::protocol(
                    "missing-attachment",
                    "first relay control message must register, connect, or join",
                )))
            }
            _ => Err(ConnectionEnd::Failed(RelayError::protocol(
                "unexpected-control",
                "first relay control message must register, connect, or join",
            ))),
        }
    }

    async fn run_daemon_control(
        &self,
        reader: &mut impl SocketReader,
        peer: &Peer,
        slot: &str,
    ) -> ConnectionResult {
        let mut silent = peer.silent_expiry.subscribe();
        // After a Ping that says its VM pauses, the daemon sends nothing until it resumes: the
        // next read waits `PAUSED_CONTROL_IDLE_TIMEOUT`, so no idle close resumes the VM.
        let mut idle = self.inner.config.control_idle_timeout;
        loop {
            if *silent.borrow() {
                return self
                    .park_silent_daemon(reader, peer, "daemon registration lease expired")
                    .await;
            }
            let control = tokio::select! {
                biased;
                changed = silent.changed() => {
                    if changed.is_ok() && *silent.borrow() {
                        return self
                            .park_silent_daemon(reader, peer, "daemon registration lease expired")
                            .await;
                    }
                    continue;
                }
                control = self.read_authenticated_control_within(reader, peer, idle) => control?,
            };
            match control {
                RelayControl::Ping { nonce, pausing } => {
                    if peer.is_silently_expired() {
                        return Err(ConnectionEnd::Failed(RelayError::policy(
                            "lease-expired",
                            "daemon registration lease expired",
                            true,
                        )));
                    }
                    idle = if pausing {
                        PAUSED_CONTROL_IDLE_TIMEOUT.max(self.inner.config.control_idle_timeout)
                    } else {
                        self.inner.config.control_idle_timeout
                    };
                    self.touch_control(peer.id, slot).await?;
                    peer.send_control(RelayControl::Pong { nonce })
                        .map_err(ConnectionEnd::Failed)?;
                }
                _ => {
                    peer.send_control(
                        RelayError::protocol(
                            "unexpected-control",
                            "daemon control sockets accept only ping after registration",
                        )
                        .control(),
                    )
                    .map_err(ConnectionEnd::Failed)?;
                }
            }
        }
    }

    /// Holds a silently-expired daemon socket open without sending any frame or close (so a paused
    /// VM is not woken by an inbound packet). The moment the daemon wakes and sends any control
    /// message, answers `lease-expired` and closes so it re-registers cleanly.
    async fn park_silent_daemon(
        &self,
        reader: &mut impl SocketReader,
        peer: &Peer,
        reason: &'static str,
    ) -> ConnectionResult {
        match self.read_control_or_shutdown(reader, peer).await {
            Ok(_) => Err(ConnectionEnd::Failed(RelayError::policy("lease-expired", reason, true))),
            Err(end) => Err(end),
        }
    }

    async fn run_client_control(
        &self,
        reader: &mut impl SocketReader,
        peer: &Peer,
        attached_slot: &str,
    ) -> ConnectionResult {
        loop {
            match self.read_authenticated_control(reader, peer).await? {
                RelayControl::Connect {
                    protocol,
                    slot,
                    ticket,
                    lane,
                    generation,
                    inline,
                    wake,
                    ..
                } => {
                    let allocation = if slot == attached_slot {
                        self.allocate(peer, protocol, slot, ticket, lane, generation, inline, wake)
                            .await
                    } else {
                        Err(RelayError::policy(
                            "control-slot-mismatch",
                            "a client control socket may allocate circuits only for its authenticated slot",
                            false,
                        ))
                    };
                    match allocation {
                        Ok(Allocation::Classic) => {}
                        Ok(Allocation::Inline(circuit)) => {
                            return self.run_circuit(reader, peer, circuit).await;
                        }
                        Err(error) => {
                            peer.send_control(error.control()).map_err(ConnectionEnd::Failed)?;
                        }
                    }
                }
                RelayControl::Ping { nonce, .. } => {
                    peer.send_control(RelayControl::Pong { nonce })
                        .map_err(ConnectionEnd::Failed)?;
                }
                _ => {
                    peer.send_control(
                        RelayError::protocol(
                            "unexpected-control",
                            "client control sockets accept only connect or ping",
                        )
                        .control(),
                    )
                    .map_err(ConnectionEnd::Failed)?;
                }
            }
        }
    }

    async fn run_circuit(
        &self,
        reader: &mut impl SocketReader,
        peer: &Peer,
        circuit: CircuitId,
    ) -> ConnectionResult {
        let mut shutdown = peer.shutdown.subscribe();
        if shutdown.borrow().is_some() {
            return Err(ConnectionEnd::Closed);
        }
        let mut route = None;
        loop {
            tokio::select! {
                changed = shutdown.changed() => {
                    if changed.is_err() || shutdown.borrow().is_some() {
                        return Err(ConnectionEnd::Closed);
                    }
                }
                message = reader.next() => {
                    match message {
                        Some(Ok(Message::Binary(bytes))) => {
                            if bytes.len() > self.inner.config.max_frame_bytes {
                                return Err(ConnectionEnd::Failed(RelayError {
                                    code: "frame-too-large".into(),
                                    message: format!(
                                        "binary frame is {} bytes, maximum is {}",
                                        bytes.len(),
                                        self.inner.config.max_frame_bytes,
                                    ),
                                    retryable: false,
                                    close_code: 1009,
                                }));
                            }
                            self.forward_cached(&mut route, peer.id, &circuit, bytes)
                                .await
                                .map_err(ConnectionEnd::Failed)?;
                        }
                        Some(Ok(Message::Ping(bytes))) => {
                            peer.send_pong(bytes).map_err(ConnectionEnd::Failed)?;
                        }
                        Some(Ok(Message::Pong(_))) => {}
                        Some(Ok(Message::Close(_))) | None => return Err(ConnectionEnd::Closed),
                        Some(Ok(Message::Text(_))) => {
                            return Err(ConnectionEnd::Failed(RelayError::protocol(
                                "text-on-circuit",
                                "paired relay circuit sockets accept only binary messages",
                            )));
                        }
                        Some(Err(error)) => {
                            return Err(ConnectionEnd::Failed(RelayError::protocol(
                                "websocket-read",
                                format!("WebSocket read failed: {error}"),
                            )));
                        }
                    }
                }
            }
        }
    }

    async fn read_control_or_shutdown(
        &self,
        reader: &mut impl SocketReader,
        peer: &Peer,
    ) -> ConnectionResult<RelayControl> {
        let mut shutdown = peer.shutdown.subscribe();
        if shutdown.borrow().is_some() {
            return Err(ConnectionEnd::Closed);
        }
        tokio::select! {
            changed = shutdown.changed() => {
                let _ = changed;
                Err(ConnectionEnd::Closed)
            }
            control = self.read_control(reader, peer) => control,
        }
    }

    /// The socket's first attaching control (register, connect, join), each read bounded by
    /// `handshake_timeout`. While `preattach_hold` lasts, a `Ping` before it is answered and
    /// the socket keeps waiting: a dialer's standby socket, opened before it knows its
    /// circuit. Past the hold, or with it off, a `Ping` is a first message like any other
    /// (`missing-attachment`).
    async fn read_attaching_control(
        &self,
        reader: &mut impl SocketReader,
        peer: &Peer,
    ) -> ConnectionResult<RelayControl> {
        let hold_until = Instant::now().checked_add(self.inner.config.preattach_hold);
        loop {
            let control = tokio::time::timeout(
                self.inner.config.handshake_timeout,
                self.read_control(reader, peer),
            )
            .await
            .map_err(|_| {
                ConnectionEnd::Failed(RelayError::policy(
                    "handshake-timeout",
                    "first relay control message was not received before the deadline",
                    true,
                ))
            })??;
            match control {
                RelayControl::Ping { nonce, .. }
                    if hold_until.is_some_and(|until| Instant::now() < until) =>
                {
                    peer.send_control(RelayControl::Pong { nonce })
                        .map_err(ConnectionEnd::Failed)?;
                }
                control => return Ok(control),
            }
        }
    }

    async fn read_authenticated_control(
        &self,
        reader: &mut impl SocketReader,
        peer: &Peer,
    ) -> ConnectionResult<RelayControl> {
        self.read_authenticated_control_within(reader, peer, self.inner.config.control_idle_timeout)
            .await
    }

    async fn read_authenticated_control_within(
        &self,
        reader: &mut impl SocketReader,
        peer: &Peer,
        idle: Duration,
    ) -> ConnectionResult<RelayControl> {
        tokio::time::timeout(idle, self.read_control_or_shutdown(reader, peer)).await.map_err(
            |_| {
                ConnectionEnd::Failed(RelayError::policy(
                    "control-idle-timeout",
                    "authenticated relay control socket exceeded its idle deadline",
                    true,
                ))
            },
        )?
    }

    async fn read_control(
        &self,
        reader: &mut impl SocketReader,
        peer: &Peer,
    ) -> ConnectionResult<RelayControl> {
        loop {
            match reader.next().await {
                Some(Ok(Message::Text(text))) => {
                    if text.len() > self.inner.config.max_control_bytes {
                        return Err(ConnectionEnd::Failed(RelayError {
                            code: "control-too-large".into(),
                            message: format!(
                                "control message is {} bytes, maximum is {}",
                                text.len(),
                                self.inner.config.max_control_bytes,
                            ),
                            retryable: false,
                            close_code: 1009,
                        }));
                    }
                    return serde_json::from_str(&text).map_err(|error| {
                        ConnectionEnd::Failed(RelayError::protocol(
                            "invalid-control-json",
                            format!("invalid relay control message: {error}"),
                        ))
                    });
                }
                Some(Ok(Message::Ping(bytes))) => {
                    peer.send_pong(bytes).map_err(ConnectionEnd::Failed)?;
                }
                Some(Ok(Message::Pong(_))) => {}
                Some(Ok(Message::Close(_))) | None => return Err(ConnectionEnd::Closed),
                Some(Ok(Message::Binary(_))) => {
                    return Err(ConnectionEnd::Failed(RelayError::protocol(
                        "binary-before-join",
                        "relay socket must join a circuit before sending binary messages",
                    )));
                }
                Some(Err(error)) => {
                    return Err(ConnectionEnd::Failed(RelayError::protocol(
                        "websocket-read",
                        format!("WebSocket read failed: {error}"),
                    )));
                }
            }
        }
    }

    async fn register(
        &self,
        peer: Peer,
        protocol: u8,
        slot: String,
        ticket: String,
    ) -> Result<(), RelayError> {
        validate_protocol(protocol)?;
        validate_slot(&slot)?;
        validate_ticket_size(&ticket)?;
        let system_now = SystemTime::now();
        let instant_now = Instant::now();
        let provider_claims = self
            .inner
            .tickets
            .verify_provider(
                &ticket,
                TicketExpectation {
                    permission: RelayPermission::Register,
                    role: RelayRole::Daemon,
                    slot: &slot,
                    circuit: None,
                    lane: None,
                    generation: None,
                    require_route_binding: false,
                },
                system_now,
            )
            .map_err(|error| RelayError::policy("invalid-ticket", error.to_string(), false))?;
        let provider_expiry = provider_claims
            .as_ref()
            .map(|claims| expiry_as_instant(claims.expires_at_unix, system_now, instant_now))
            .transpose()?;
        let provider_expires_at_unix =
            provider_claims.as_ref().map(|claims| claims.expires_at_unix);
        let lease_deadline =
            instant_now.checked_add(self.inner.config.lease_duration).ok_or_else(|| {
                RelayError::internal(
                    "lease-overflow",
                    "relay lease deadline exceeded monotonic time",
                )
            })?;
        let deadline = provider_expiry.map_or(lease_deadline, |expiry| expiry.min(lease_deadline));

        let mut replaced = None;
        let mut stale_silent = Vec::new();
        {
            let mut state = self.inner.state.lock().await;
            if let Some(existing) = state.controls.get(&slot) {
                if !self.inner.tickets.uses_hmac()
                    && !tickets_equal(&existing.provider_ticket, &ticket)
                {
                    return Err(RelayError::policy(
                        "slot-in-use",
                        "slot already has a daemon registered with a different ticket",
                        true,
                    ));
                }
                let existing_peer = existing.peer.clone();
                state.attachments.remove(&existing_peer.id);
                replaced = Some(existing_peer);
            } else if state.controls.len() >= self.inner.config.max_slots {
                return Err(RelayError::capacity(
                    "slot-limit",
                    "relay daemon slot limit was reached",
                ));
            } else {
                let usage = state.slot_usage.entry(slot.clone()).or_default();
                if usage.control_sockets >= self.inner.config.max_control_sockets_per_slot {
                    return Err(RelayError::capacity(
                        "slot-control-limit",
                        "relay control socket limit for this slot was reached",
                    ));
                }
                usage.control_sockets = usage.control_sockets.saturating_add(1);
            }
            state.lapsed.remove(&slot);
            state.gone.remove(&slot);
            state.wake_sent.remove(&slot);
            state.silent_peers.retain(|(s, p)| {
                let keep = s != &slot;
                if !keep {
                    stale_silent.push(p.clone());
                }
                keep
            });
            state.controls.insert(
                slot.clone(),
                ControlRegistration {
                    peer: peer.clone(),
                    provider_ticket: ticket,
                    deadline,
                    provider_expiry,
                    provider_expires_at_unix,
                },
            );
            state.attachments.insert(peer.id, Attachment::Control { slot: slot.clone() });
        }

        self.inner.cleanup_wake.notify_one();
        if self.inner.waker.is_some() {
            self.inner.registered.notify_waiters();
        }
        if let Some(replaced) = replaced {
            replaced.shutdown(CloseNotice::normal("daemon registration replaced"));
        }
        for stale in stale_silent {
            stale.shutdown(CloseNotice::normal("daemon registration replaced"));
        }
        let lease_seconds =
            u32::try_from(deadline.saturating_duration_since(instant_now).as_secs())
                .unwrap_or(u32::MAX);
        if let Err(error) = peer.send_control(RelayControl::Registered { lease_seconds }) {
            self.disconnect(peer.id).await;
            return Err(error);
        }
        Ok(())
    }

    /// For a Connect that asked for a wake: when its slot is gone (registered here before, now
    /// not), ask the platform to resume the machine (once per `wake_wait` across Connects) and
    /// wait up to `wake_wait` for the slot to register again. Returns at once when wake is off,
    /// the slot is online, or it never registered here; the allocation that follows refuses an
    /// offline slot as before.
    async fn wake_and_wait(&self, slot: &str, ticket: &str) {
        let Some(waker) = self.inner.waker.as_ref() else {
            return;
        };
        let wait = self.inner.config.wake_wait;
        let Some(deadline) = tokio::time::Instant::now().checked_add(wait) else { return };
        let decision = {
            let mut state = self.inner.state.lock().await;
            wake::claim_wake(&mut state, slot, Instant::now(), wait)
        };
        match decision {
            wake::WakeDecision::Online | wake::WakeDecision::NotWakeable => return,
            wake::WakeDecision::Send => {
                self.inner.cleanup_wake.notify_one();
                waker.wake(slot, ticket);
            }
            wake::WakeDecision::Waiting => {}
        }
        loop {
            let notified = self.inner.registered.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            {
                let state = self.inner.state.lock().await;
                let now = Instant::now();
                if state.controls.get(slot).is_some_and(|control| control.deadline > now) {
                    return;
                }
            }
            if tokio::time::timeout_at(deadline, notified).await.is_err() {
                return;
            }
        }
    }

    async fn touch_control(&self, peer_id: ConnectionId, slot: &str) -> ConnectionResult {
        let mut state = self.inner.state.lock().await;
        let Some(control) = state.controls.get_mut(slot) else {
            return Err(ConnectionEnd::Closed);
        };
        if control.peer.id != peer_id {
            return Err(ConnectionEnd::Closed);
        }
        if let Some(lease_deadline) = Instant::now().checked_add(self.inner.config.lease_duration) {
            control.deadline =
                control.provider_expiry.map_or(lease_deadline, |e| e.min(lease_deadline));
        }
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    async fn allocate(
        &self,
        client_control: &Peer,
        protocol: u8,
        slot: String,
        ticket: String,
        lane: LaneToken,
        generation: u64,
        inline: bool,
        wake: bool,
    ) -> Result<Allocation, RelayError> {
        validate_protocol(protocol)?;
        validate_slot(&slot)?;
        validate_lane(&lane)?;
        validate_ticket_size(&ticket)?;
        let system_now = SystemTime::now();
        let provider_claims = self
            .inner
            .tickets
            .verify_provider(
                &ticket,
                TicketExpectation {
                    permission: RelayPermission::Connect,
                    role: RelayRole::Client,
                    slot: &slot,
                    circuit: None,
                    lane: Some(&lane),
                    generation: Some(generation),
                    require_route_binding: false,
                },
                system_now,
            )
            .map_err(|error| RelayError::policy("invalid-ticket", error.to_string(), false))?;
        let issued_at_unix = unix_timestamp(system_now)?;
        let configured_expires_at_unix =
            issued_at_unix.checked_add(self.inner.config.join_ticket_ttl.as_secs()).ok_or_else(
                || RelayError::internal("ticket-expiry", "relay join ticket expiry overflowed"),
            )?;
        let client_expires_at_unix = provider_claims.as_ref().map(|claims| claims.expires_at_unix);
        if wake {
            self.wake_and_wait(&slot, &ticket).await;
        }

        let (circuit, daemon, client_join_ticket, daemon_join_ticket) = {
            let mut state = self.inner.state.lock().await;
            let Some((daemon, control_deadline, daemon_expires_at_unix, ticket_ran_out)) =
                state.controls.get(&slot).map(|control| {
                    (
                        control.peer.clone(),
                        control.deadline,
                        control.provider_expires_at_unix,
                        control.ends_with_its_ticket(),
                    )
                })
            else {
                if state.lapsed.contains_key(&slot) {
                    return Err(credential_unavailable());
                }
                return Err(RelayError::policy(
                    "slot-offline",
                    "no daemon is registered for the requested slot",
                    true,
                ));
            };
            let now = Instant::now();
            if control_deadline <= now {
                if ticket_ran_out {
                    return Err(credential_unavailable());
                }
                return Err(RelayError::policy(
                    "slot-offline",
                    "daemon registration lease has expired",
                    true,
                ));
            }
            if inline {
                let limits = InlineLimits {
                    signed: self.inner.tickets.uses_hmac(),
                    max_circuits: self.inner.config.max_circuits,
                    max_active_circuits: self.inner.config.max_active_circuits_per_slot,
                    max_allocations_per_second: self
                        .inner
                        .config
                        .max_allocations_per_second_per_slot,
                };
                if let Some(paired) = inline::pair_inline(
                    &mut state,
                    limits,
                    client_control,
                    &slot,
                    &lane,
                    generation,
                    now,
                )? {
                    drop(state);
                    self.inner.cleanup_wake.notify_one();
                    return self.answer_inline(client_control, paired, lane, generation).await;
                }
            }
            admit_client_control(
                &mut state,
                client_control.id,
                &slot,
                self.inner.config.max_control_sockets_per_slot,
            )?;
            admit_slot_allocation(
                &mut state,
                &slot,
                now,
                self.inner.config.max_pending_circuits_per_slot,
                self.inner.config.max_allocations_per_second_per_slot,
            )?;
            if state.circuits.len() >= self.inner.config.max_circuits {
                return Err(RelayError::capacity(
                    "circuit-limit",
                    "relay circuit limit was reached",
                ));
            }
            let expires_at_unix = configured_expires_at_unix
                .min(client_expires_at_unix.unwrap_or(u64::MAX))
                .min(daemon_expires_at_unix.unwrap_or(u64::MAX));
            let circuit = CircuitId(Uuid::new_v4().simple().to_string());
            let client_claims = join_claims(
                self.inner.tickets.issuer(),
                RelayRole::Client,
                &slot,
                &circuit,
                &lane,
                generation,
                (issued_at_unix, expires_at_unix),
            );
            let daemon_claims = join_claims(
                self.inner.tickets.issuer(),
                RelayRole::Daemon,
                &slot,
                &circuit,
                &lane,
                generation,
                (issued_at_unix, expires_at_unix),
            );
            let client_join_ticket =
                self.inner.tickets.issue_join_capability(&client_claims).map_err(|_| {
                    RelayError::internal(
                        "ticket-mint-failed",
                        "relay could not mint client join capability",
                    )
                })?;
            let daemon_join_ticket =
                self.inner.tickets.issue_join_capability(&daemon_claims).map_err(|_| {
                    RelayError::internal(
                        "ticket-mint-failed",
                        "relay could not mint daemon join capability",
                    )
                })?;
            let Some(usage) = state.slot_usage.get_mut(&slot) else {
                return Err(RelayError::internal(
                    "slot-usage-missing",
                    "relay slot usage disappeared during circuit allocation",
                ));
            };
            usage.pending_circuits = usage.pending_circuits.saturating_add(1);
            state.circuits.insert(
                circuit.clone(),
                Circuit {
                    slot: slot.clone(),
                    lane: lane.clone(),
                    generation,
                    client_join_ticket: client_join_ticket.clone(),
                    daemon_join_ticket: daemon_join_ticket.clone(),
                    created_at: now,
                    route: Arc::new(CircuitRoute::new(now)),
                    client: None,
                    daemon: None,
                    ready: false,
                },
            );
            (circuit, daemon, client_join_ticket, daemon_join_ticket)
        };
        self.inner.cleanup_wake.notify_one();

        let incoming = RelayControl::Incoming {
            circuit: circuit.clone(),
            lane: lane.clone(),
            generation,
            join_ticket: daemon_join_ticket,
        };
        if let Err(error) = daemon.send_control(incoming) {
            self.terminate_circuit(&circuit, error.clone()).await;
            return Err(error);
        }
        let allocated = RelayControl::Allocated {
            circuit: circuit.clone(),
            lane,
            generation,
            join_ticket: client_join_ticket,
        };
        if let Err(error) = client_control.send_control(allocated) {
            self.terminate_circuit(&circuit, error.clone()).await;
            return Err(error);
        }
        Ok(Allocation::Classic)
    }

    /// `Ready` to the client, then to the standby it was paired with (`inline::pair_inline`).
    async fn answer_inline(
        &self,
        client: &Peer,
        (circuit, standby): (CircuitId, Peer),
        lane: LaneToken,
        generation: u64,
    ) -> Result<Allocation, RelayError> {
        let ready = RelayControl::Ready { circuit: circuit.clone(), lane, generation };
        if let Err(error) = client.send_control(ready.clone()) {
            self.terminate_circuit(&circuit, error.clone()).await;
            return Err(error);
        }
        if let Err(error) = standby.send_control(ready) {
            self.terminate_circuit(&circuit, error.clone()).await;
            return Err(error);
        }
        Ok(Allocation::Inline(circuit))
    }

    async fn join(&self, peer: Peer, request: JoinRequest) -> Result<(), RelayError> {
        let JoinRequest { protocol, slot, circuit: circuit_id, lane, generation, ticket, role } =
            request;
        validate_protocol(protocol)?;
        validate_slot(&slot)?;
        validate_lane(&lane)?;
        validate_ticket_size(&ticket)?;

        let ready_peers = {
            let mut state = self.inner.state.lock().await;
            let becomes_ready = {
                let circuit = state.circuits.get(&circuit_id).ok_or_else(|| {
                    // A circuit of a slot whose registration lapsed was failed with the reason
                    // (cleanup_expired); a late Join reads that reason too, not a bare not-found.
                    if state.lapsed.contains_key(&slot) {
                        return credential_unavailable();
                    }
                    RelayError::policy("circuit-not-found", "relay circuit does not exist", true)
                })?;
                if circuit.slot != slot {
                    return Err(RelayError::policy(
                        "circuit-slot-mismatch",
                        "relay circuit belongs to a different slot",
                        false,
                    ));
                }
                if circuit.lane != lane || circuit.generation != generation {
                    return Err(RelayError::policy(
                        "circuit-route-mismatch",
                        "relay join lane or generation does not match the allocation",
                        false,
                    ));
                }
                let (expected_ticket, target_joined, other_joined) = match role {
                    RelayRole::Daemon => (
                        &circuit.daemon_join_ticket,
                        circuit.daemon.is_some(),
                        circuit.client.is_some(),
                    ),
                    RelayRole::Client => (
                        &circuit.client_join_ticket,
                        circuit.client.is_some(),
                        circuit.daemon.is_some(),
                    ),
                };
                if !tickets_equal(expected_ticket, &ticket) {
                    return Err(RelayError::policy(
                        "circuit-ticket-mismatch",
                        "relay join ticket does not match the circuit allocation",
                        false,
                    ));
                }
                if target_joined {
                    return Err(RelayError::policy(
                        "role-already-joined",
                        "this circuit role already has an attached socket",
                        false,
                    ));
                }
                other_joined
            };
            self.inner
                .tickets
                .verify_join(
                    &ticket,
                    TicketExpectation {
                        permission: RelayPermission::Join,
                        role,
                        slot: &slot,
                        circuit: Some(&circuit_id),
                        lane: Some(&lane),
                        generation: Some(generation),
                        require_route_binding: true,
                    },
                    SystemTime::now(),
                )
                .map_err(|error| {
                    RelayError::policy("invalid-join-ticket", error.to_string(), false)
                })?;
            if becomes_ready
                && state.slot_usage.get(&slot).is_some_and(|usage| {
                    usage.active_circuits >= self.inner.config.max_active_circuits_per_slot
                })
            {
                return Err(RelayError::capacity(
                    "slot-active-circuit-limit",
                    "relay active circuit limit for this slot was reached",
                ));
            }
            let pending_before_ready = if becomes_ready {
                let Some(usage) = state.slot_usage.get(&slot) else {
                    return Err(RelayError::internal(
                        "slot-usage-missing",
                        "relay slot usage disappeared during circuit join",
                    ));
                };
                usage.pending_circuits.checked_sub(1).ok_or_else(|| {
                    RelayError::internal(
                        "slot-usage-inconsistent",
                        "ready circuit was not counted as pending",
                    )
                })?
            } else {
                0
            };
            let Some(circuit) = state.circuits.get_mut(&circuit_id) else {
                return Err(RelayError::internal(
                    "circuit-state-missing",
                    "relay circuit disappeared during join",
                ));
            };
            match role {
                RelayRole::Daemon => circuit.daemon = Some(peer.clone()),
                RelayRole::Client => circuit.client = Some(peer.clone()),
            }
            if becomes_ready {
                circuit.ready = true;
            }
            let ready = circuit
                .client
                .as_ref()
                .zip(circuit.daemon.as_ref())
                .map(|(c, d)| (c.clone(), d.clone(), circuit.lane.clone(), circuit.generation));
            state
                .attachments
                .insert(peer.id, Attachment::Circuit { circuit: circuit_id.clone(), role });
            if becomes_ready {
                let Some(usage) = state.slot_usage.get_mut(&slot) else {
                    return Err(RelayError::internal(
                        "slot-usage-missing",
                        "relay slot usage disappeared during circuit join",
                    ));
                };
                usage.pending_circuits = pending_before_ready;
                usage.active_circuits = usage.active_circuits.saturating_add(1);
            }
            ready
        };

        if let Some((client, daemon, lane, generation)) = ready_peers {
            let ready = RelayControl::Ready { circuit: circuit_id.clone(), lane, generation };
            if let Err(error) = client.send_control(ready.clone()) {
                self.terminate_circuit(&circuit_id, error.clone()).await;
                return Err(error);
            }
            if let Err(error) = daemon.send_control(ready) {
                self.terminate_circuit(&circuit_id, error.clone()).await;
                return Err(error);
            }
        }
        Ok(())
    }

    /// Forwards one frame from a circuit socket, through `cached` once the first frame found the
    /// other end ([`CachedRoute`]); the relay-wide lock is taken only for that first frame, or
    /// again once the circuit is gone so the refusal matches the locked lookup's.
    async fn forward_cached(
        &self,
        cached: &mut Option<CachedRoute>,
        sender_id: ConnectionId,
        circuit_id: &CircuitId,
        bytes: Bytes,
    ) -> Result<(), RelayError> {
        if let Some(hit) = cached.as_ref().filter(|hit| hit.route.is_live()) {
            hit.route.touch(Instant::now());
            return self.deliver(&hit.recipient, circuit_id, bytes).await;
        }
        *cached = None;
        let hit = self.route_locked(sender_id, circuit_id).await?;
        let result = self.deliver(&hit.recipient, circuit_id, bytes).await;
        *cached = Some(hit);
        result
    }

    /// Forwards one frame with a lookup under the relay-wide lock (what every frame paid before
    /// [`CachedRoute`]); the oracle `relay_forward_bench.rs` checks the cached path against.
    #[cfg(test)]
    async fn forward(
        &self,
        sender_id: ConnectionId,
        circuit_id: &CircuitId,
        bytes: Bytes,
    ) -> Result<(), RelayError> {
        let hit = self.route_locked(sender_id, circuit_id).await?;
        self.deliver(&hit.recipient, circuit_id, bytes).await
    }

    async fn route_locked(
        &self,
        sender_id: ConnectionId,
        circuit_id: &CircuitId,
    ) -> Result<CachedRoute, RelayError> {
        let mut state = self.inner.state.lock().await;
        let Some(attachment) = state.attachments.get(&sender_id) else {
            return Err(RelayError::policy(
                "circuit-detached",
                "socket is no longer attached",
                true,
            ));
        };
        let Attachment::Circuit { circuit, role } = attachment else {
            return Err(RelayError::protocol(
                "not-a-circuit",
                "only joined circuit sockets may forward binary frames",
            ));
        };
        if circuit != circuit_id {
            return Err(RelayError::protocol(
                "circuit-mismatch",
                "socket attachment does not match its circuit handler",
            ));
        }
        let role = *role;
        let circuit = state.circuits.get_mut(circuit_id).ok_or_else(|| {
            RelayError::policy("circuit-not-found", "relay circuit no longer exists", true)
        })?;
        if !circuit.ready {
            return Err(RelayError::protocol(
                "circuit-not-ready",
                "wait for ready before sending binary frames",
            ));
        }
        circuit.route.touch(Instant::now());
        let recipient = match role {
            RelayRole::Daemon => circuit.client.clone(),
            RelayRole::Client => circuit.daemon.clone(),
        }
        .ok_or_else(|| {
            RelayError::policy("peer-detached", "circuit peer is no longer attached", true)
        })?;
        Ok(CachedRoute { recipient, route: circuit.route.clone() })
    }

    async fn deliver(
        &self,
        recipient: &Peer,
        circuit_id: &CircuitId,
        bytes: Bytes,
    ) -> Result<(), RelayError> {
        if let Err(error) = recipient.send_binary(bytes) {
            self.terminate_circuit(circuit_id, error.clone()).await;
            return Err(error);
        }
        Ok(())
    }

    async fn disconnect(&self, peer_id: ConnectionId) {
        let peers = {
            let mut state = self.inner.state.lock().await;
            state.silent_peers.retain(|(_, peer)| peer.id != peer_id);
            let Some(attachment) = state.attachments.remove(&peer_id) else {
                return;
            };
            match attachment {
                Attachment::Control { slot } => {
                    if state.controls.get(&slot).is_some_and(|control| control.peer.id == peer_id) {
                        // A daemon that closes its socket once its ticket ran out, before the
                        // sweep saw it, lapsed all the same.
                        let lapsed = state.controls.remove(&slot).is_some_and(|control| {
                            control.ends_with_its_ticket() && control.deadline <= Instant::now()
                        });
                        release_control_socket(&mut state, &slot);
                        let max_slots = self.inner.config.max_slots;
                        if lapsed {
                            remember_lapse(&mut state, slot.clone(), Instant::now(), max_slots);
                        } else if self.inner.waker.is_some() {
                            wake::remember_gone(
                                &mut state,
                                slot.clone(),
                                Instant::now(),
                                max_slots,
                            );
                        }
                    }
                    remove_unjoined_circuits(&mut state, &slot)
                }
                Attachment::ClientControl { slot } => {
                    release_control_socket(&mut state, &slot);
                    Vec::new()
                }
                Attachment::Circuit { circuit, .. } => remove_circuit(&mut state, &circuit),
                Attachment::Standby { slot } => {
                    inline::remove_standby(&mut state, &slot, peer_id);
                    Vec::new()
                }
            }
        };
        for peer in peers {
            if peer.id != peer_id {
                peer.shutdown(CloseNotice::error(RelayError::policy(
                    "peer-disconnected",
                    "relay circuit peer disconnected",
                    true,
                )));
            }
        }
    }

    async fn terminate_circuit(&self, circuit_id: &CircuitId, error: RelayError) {
        let peers = {
            let mut state = self.inner.state.lock().await;
            remove_circuit(&mut state, circuit_id)
        };
        for peer in peers {
            peer.shutdown(CloseNotice::error(error.clone()));
        }
    }

    async fn cleanup_expired(&self, now: Instant) {
        let max_silent = (self.inner.config.max_connections / 2).max(16);
        let (expired_controls, expired_circuits, expired_standbys, evicted_silent, lapsed_circuits) = {
            let mut state = self.inner.state.lock().await;
            let control_slots = state
                .controls
                .iter()
                .filter(|(_, control)| control.deadline <= now)
                .map(|(slot, _)| slot.clone())
                .collect::<Vec<_>>();
            let mut expired_controls = Vec::new();
            let mut evicted_silent = Vec::new();
            let mut lapsed_circuits = Vec::new();
            for slot in control_slots {
                if let Some(control) = state.controls.remove(&slot) {
                    state.attachments.remove(&control.peer.id);
                    release_control_socket(&mut state, &slot);
                    if control.ends_with_its_ticket() {
                        // Its circuits still waiting for the daemon can never be joined now (their
                        // join tickets end with its ticket), and the daemon's socket closing later
                        // finds no attachment to fail them by: fail them here, with the reason.
                        // Left alone, a dial made just before the lapse hung until join_timeout.
                        lapsed_circuits.extend(remove_unjoined_circuits(&mut state, &slot));
                        remember_lapse(&mut state, slot, now, self.inner.config.max_slots);
                        expired_controls.push(control.peer);
                    } else {
                        if self.inner.waker.is_some() {
                            wake::remember_gone(
                                &mut state,
                                slot.clone(),
                                now,
                                self.inner.config.max_slots,
                            );
                        }
                        // Daemon went silent (e.g. paused VM): park its control and standby sockets
                        // without writing a close/error frame that would auto-wake a paused VM.
                        park_silent_peer(
                            &mut state,
                            slot.clone(),
                            control.peer,
                            max_silent,
                            &mut evicted_silent,
                        );
                        for standby in inline::detach_slot_standbys(&mut state, &slot) {
                            park_silent_peer(
                                &mut state,
                                slot.clone(),
                                standby,
                                max_silent,
                                &mut evicted_silent,
                            );
                        }
                    }
                }
            }
            let (expired_standbys, silent_standbys) =
                inline::expire_standbys(&mut state, now, self.inner.config.lease_duration);
            for (slot, standby) in silent_standbys {
                park_silent_peer(&mut state, slot, standby, max_silent, &mut evicted_silent);
            }
            state.lapsed.retain(|_, at| now.saturating_duration_since(*at) < LAPSE_REMEMBERED);
            wake::expire(&mut state, now, self.inner.config.wake_wait);

            let circuit_ids = state
                .circuits
                .iter()
                .filter(|(_, circuit)| {
                    if circuit.ready {
                        now.saturating_duration_since(circuit.route.last_activity())
                            >= self.inner.config.idle_timeout
                    } else {
                        now.saturating_duration_since(circuit.created_at)
                            >= self.inner.config.join_timeout
                    }
                })
                .map(|(id, _)| id.clone())
                .collect::<Vec<_>>();
            let expired_circuits = circuit_ids
                .into_iter()
                .flat_map(|id| remove_circuit(&mut state, &id))
                .collect::<Vec<_>>();
            prune_inactive_slot_usage(&mut state, now);
            (expired_controls, expired_circuits, expired_standbys, evicted_silent, lapsed_circuits)
        };
        inline::close_expired_standbys(expired_standbys);

        for peer in expired_controls {
            peer.shutdown(CloseNotice::error(RelayError::policy(
                "lease-expired",
                "daemon registration lease expired",
                true,
            )));
        }
        for peer in lapsed_circuits {
            peer.shutdown(CloseNotice::error(credential_unavailable()));
        }
        for peer in evicted_silent {
            peer.shutdown(CloseNotice::error(RelayError::policy(
                "lease-expired",
                "daemon registration lease expired",
                true,
            )));
        }
        for peer in expired_circuits {
            peer.shutdown(CloseNotice::error(RelayError::policy(
                "circuit-timeout",
                "relay circuit timed out",
                true,
            )));
        }
    }

    async fn write_socket(
        mut socket: impl SocketWriter,
        mut outbound: mpsc::Receiver<Outbound>,
        mut shutdown: watch::Receiver<Option<CloseNotice>>,
    ) {
        loop {
            tokio::select! {
                biased;
                changed = shutdown.changed() => {
                    if changed.is_ok() {
                        let notice = shutdown.borrow().clone();
                        if let Some(notice) = notice {
                            // Closing a circuit is ordered after every frame
                            // the peer already accepted for forwarding. Stop
                            // new producers, then flush the bounded FIFO so a
                            // final protocol response cannot be overtaken by
                            // the peer-disconnected control message.
                            outbound.close();
                            while let Some(message) = outbound.recv().await {
                                if !Self::write_outbound(&mut socket, message).await {
                                    return;
                                }
                            }
                            if let Some(error) = notice.error
                                && let Ok(text) = serde_json::to_string(&error)
                            {
                                let _ = socket.send(Message::Text(text.into())).await;
                            }
                            let _ = socket
                                .send(Message::Close(Some(CloseFrame {
                                    code: notice.code,
                                    reason: notice.reason.into(),
                                })))
                                .await;
                        }
                    }
                    return;
                }
                message = outbound.recv() => {
                    let Some(message) = message else {
                        let _ = socket.send(Message::Close(None)).await;
                        return;
                    };
                    if !Self::write_outbound(&mut socket, message).await {
                        return;
                    }
                }
            }
        }
    }

    async fn write_outbound(socket: &mut impl SocketWriter, message: Outbound) -> bool {
        match message {
            Outbound::Control(control) => match serde_json::to_string(&control) {
                Ok(text) => socket.send(Message::Text(text.into())).await.is_ok(),
                Err(_) => false,
            },
            Outbound::Binary(bytes, _guard) => socket.send(Message::Binary(bytes)).await.is_ok(),
            Outbound::Pong(bytes) => socket.send(Message::Pong(bytes)).await.is_ok(),
        }
    }
}

impl Peer {
    fn send_control(&self, control: RelayControl) -> Result<(), RelayError> {
        self.outbound.send_control(control)
    }

    fn send_binary(&self, bytes: Bytes) -> Result<(), RelayError> {
        self.outbound.send_binary(bytes)
    }

    fn send_pong(&self, bytes: Bytes) -> Result<(), RelayError> {
        self.outbound
            .sender
            .try_send(Outbound::Pong(bytes))
            .map_err(|_| RelayError::capacity("queue-full", "relay socket queue is full or closed"))
    }

    fn shutdown(&self, notice: CloseNotice) {
        self.shutdown.send_replace(Some(notice));
    }

    fn shutdown_if_open(&self, notice: CloseNotice) {
        if self.shutdown.borrow().is_none() {
            self.shutdown(notice);
        }
    }

    pub(super) fn mark_silently_expired(&self) {
        self.silent_expiry.send_replace(true);
    }

    pub(super) fn is_silently_expired(&self) -> bool {
        *self.silent_expiry.borrow()
    }
}

fn park_silent_peer(
    state: &mut RelayState,
    slot: String,
    peer: Peer,
    max_silent: usize,
    evicted: &mut Vec<Peer>,
) {
    peer.mark_silently_expired();
    state.silent_peers.retain(|(_, p)| p.shutdown.borrow().is_none());
    state.silent_peers.push_back((slot, peer));
    while state.silent_peers.len() > max_silent {
        if let Some((_, oldest)) = state.silent_peers.pop_front() {
            evicted.push(oldest);
        }
    }
}

impl OutboundSender {
    fn send_control(&self, control: RelayControl) -> Result<(), RelayError> {
        self.sender
            .try_send(Outbound::Control(control))
            .map_err(|_| RelayError::capacity("queue-full", "relay socket queue is full or closed"))
    }

    fn send_binary(&self, bytes: Bytes) -> Result<(), RelayError> {
        let size = bytes.len();
        self.queued_bytes
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |queued| {
                queued.checked_add(size).filter(|next| *next <= self.maximum_queue_bytes)
            })
            .map_err(|_| {
                RelayError::capacity(
                    "queue-bytes-exceeded",
                    "relay socket queued-byte limit was exceeded",
                )
            })?;
        let guard = QueuedBytesGuard { len: size, queued_bytes: self.queued_bytes.clone() };
        self.sender.try_send(Outbound::Binary(bytes, guard)).map_err(|_| {
            RelayError::capacity("queue-full", "relay socket frame queue is full or closed")
        })
    }
}

fn join_claims(
    issuer: &str,
    role: RelayRole,
    slot: &str,
    circuit: &CircuitId,
    lane: &LaneToken,
    generation: u64,
    validity: (u64, u64),
) -> RelayTicketClaims {
    RelayTicketClaims {
        version: RelayTicketClaims::VERSION,
        issuer: issuer.into(),
        permission: RelayPermission::Join,
        role,
        slot: slot.into(),
        circuit: Some(circuit.clone()),
        lane: Some(lane.clone()),
        generation: Some(generation),
        issued_at_unix: validity.0,
        expires_at_unix: validity.1,
        grant: None,
        region: None,
        home: None,
    }
}

fn unix_timestamp(now: SystemTime) -> Result<u64, RelayError> {
    now.duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_secs())
        .map_err(|_| RelayError::internal("invalid-clock", "system clock is before Unix epoch"))
}

fn expiry_as_instant(
    expires_at_unix: u64,
    system_now: SystemTime,
    instant_now: Instant,
) -> Result<Instant, RelayError> {
    let remaining = expires_at_unix
        .checked_sub(unix_timestamp(system_now)?)
        .ok_or_else(|| RelayError::policy("expired-ticket", "relay ticket has expired", false))?;
    instant_now.checked_add(Duration::from_secs(remaining)).ok_or_else(|| {
        RelayError::internal("ticket-expiry", "relay ticket expiry exceeded monotonic time")
    })
}

fn admit_client_control(
    state: &mut RelayState,
    peer_id: ConnectionId,
    slot: &str,
    maximum_control_sockets: usize,
) -> Result<(), RelayError> {
    match state.attachments.get(&peer_id) {
        Some(Attachment::ClientControl { slot: attached_slot }) if attached_slot == slot => {
            return Ok(());
        }
        Some(_) => {
            return Err(RelayError::policy(
                "invalid-control-attachment",
                "relay socket already has a different attachment",
                false,
            ));
        }
        None => {}
    }
    let usage = state.slot_usage.entry(slot.to_owned()).or_default();
    if usage.control_sockets >= maximum_control_sockets {
        return Err(RelayError::capacity(
            "slot-control-limit",
            "relay control socket limit for this slot was reached",
        ));
    }
    usage.control_sockets = usage.control_sockets.saturating_add(1);
    state.attachments.insert(peer_id, Attachment::ClientControl { slot: slot.to_owned() });
    Ok(())
}

fn admit_slot_allocation(
    state: &mut RelayState,
    slot: &str,
    now: Instant,
    maximum_pending_circuits: usize,
    maximum_allocations_per_second: usize,
) -> Result<(), RelayError> {
    let usage = state.slot_usage.entry(slot.to_owned()).or_default();
    while usage.recent_allocations.front().is_some_and(|allocation| {
        now.saturating_duration_since(*allocation) >= ALLOCATION_RATE_WINDOW
    }) {
        usage.recent_allocations.pop_front();
    }
    if usage.recent_allocations.len() >= maximum_allocations_per_second {
        return Err(RelayError::capacity(
            "slot-allocation-rate-limit",
            "relay allocation rate limit for this slot was reached",
        ));
    }
    usage.recent_allocations.push_back(now);
    if usage.pending_circuits >= maximum_pending_circuits {
        return Err(RelayError::capacity(
            "slot-pending-circuit-limit",
            "relay pending circuit limit for this slot was reached",
        ));
    }
    Ok(())
}

/// Records that `slot`'s registration lapsed at `now` ([`RelayState::lapsed`]), holding at most
/// `max_slots` such records: the oldest goes first.
fn remember_lapse(state: &mut RelayState, slot: String, now: Instant, max_slots: usize) {
    if !state.lapsed.contains_key(&slot)
        && state.lapsed.len() >= max_slots.max(1)
        && let Some(oldest) =
            state.lapsed.iter().min_by_key(|(_, at)| **at).map(|(slot, _)| slot.clone())
    {
        state.lapsed.remove(&oldest);
    }
    state.lapsed.insert(slot, now);
}

fn release_control_socket(state: &mut RelayState, slot: &str) {
    if let Some(usage) = state.slot_usage.get_mut(slot) {
        usage.control_sockets = usage.control_sockets.saturating_sub(1);
    }
    prune_slot_usage(state, slot);
}

fn prune_slot_usage(state: &mut RelayState, slot: &str) {
    if state.slot_usage.get(slot).is_some_and(|usage| {
        usage.control_sockets == 0
            && usage.pending_circuits == 0
            && usage.active_circuits == 0
            && usage.recent_allocations.is_empty()
    }) {
        state.slot_usage.remove(slot);
    }
}

fn prune_inactive_slot_usage(state: &mut RelayState, now: Instant) {
    state.slot_usage.retain(|_, usage| {
        while usage.recent_allocations.front().is_some_and(|allocation| {
            now.saturating_duration_since(*allocation) >= ALLOCATION_RATE_WINDOW
        }) {
            usage.recent_allocations.pop_front();
        }
        usage.control_sockets != 0
            || usage.pending_circuits != 0
            || usage.active_circuits != 0
            || !usage.recent_allocations.is_empty()
    });
}

/// Removes `slot`'s circuits the daemon has not joined yet (it never will once its registration
/// is gone) and returns the peers to close.
fn remove_unjoined_circuits(state: &mut RelayState, slot: &str) -> Vec<Peer> {
    let pending = state
        .circuits
        .iter()
        .filter(|(_, circuit)| circuit.slot == slot && !circuit.ready && circuit.daemon.is_none())
        .map(|(id, _)| id.clone())
        .collect::<Vec<_>>();
    pending.into_iter().flat_map(|id| remove_circuit(state, &id)).collect()
}

fn remove_circuit(state: &mut RelayState, circuit_id: &CircuitId) -> Vec<Peer> {
    let Some(circuit) = state.circuits.remove(circuit_id) else {
        return Vec::new();
    };
    circuit.route.live.store(false, Ordering::Release);
    if let Some(usage) = state.slot_usage.get_mut(&circuit.slot) {
        let count =
            if circuit.ready { &mut usage.active_circuits } else { &mut usage.pending_circuits };
        *count = count.saturating_sub(1);
    }
    prune_slot_usage(state, &circuit.slot);
    let mut peers = Vec::with_capacity(2);
    if let Some(peer) = circuit.client {
        state.attachments.remove(&peer.id);
        peers.push(peer);
    }
    if let Some(peer) = circuit.daemon {
        state.attachments.remove(&peer.id);
        peers.push(peer);
    }
    peers
}

/// A peer names the one remote protocol it speaks; the relay serves any inside its range and
/// refuses the rest with the typed `version.incompatible`, naming the side to update (hq RFD 0224).
fn validate_protocol(protocol: u8) -> Result<(), RelayError> {
    ProtocolRange::ours().negotiate(ProtocolRange::exactly(protocol)).map(|_| ()).map_err(
        |refusal| RelayError::protocol(refusal.code(), refusal.message("the peer", "the relay")),
    )
}

fn validate_slot(slot: &str) -> Result<(), RelayError> {
    if slot.is_empty()
        || slot.len() > MAX_SLOT_BYTES
        || slot.bytes().any(|byte| matches!(byte, b'\n' | b'\r'))
    {
        Err(RelayError::policy(
            "invalid-slot",
            format!("slot must contain 1 to {MAX_SLOT_BYTES} bytes"),
            false,
        ))
    } else {
        Ok(())
    }
}

fn validate_lane(lane: &LaneToken) -> Result<(), RelayError> {
    if lane.0.is_empty()
        || lane.0.len() > MAX_LANE_TOKEN_BYTES
        || lane.0.bytes().any(|byte| matches!(byte, b'\n' | b'\r'))
    {
        Err(RelayError::policy(
            "invalid-lane",
            format!("lane token must contain 1 to {MAX_LANE_TOKEN_BYTES} bytes"),
            false,
        ))
    } else {
        Ok(())
    }
}

fn validate_ticket_size(ticket: &str) -> Result<(), RelayError> {
    if ticket.is_empty() || ticket.len() > MAX_TICKET_BYTES {
        Err(RelayError::policy(
            "invalid-ticket",
            format!("ticket must contain 1 to {MAX_TICKET_BYTES} bytes"),
            false,
        ))
    } else {
        Ok(())
    }
}

#[cfg(test)]
#[path = "relay_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "relay_cleanup_tests.rs"]
mod cleanup_tests;
