use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::fmt;
use std::sync::Arc;
use std::sync::Mutex as StdMutex;
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU64, Ordering};
use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use cmux_remote_protocol::{FrameFlags, Lane, MAX_FRAME_PAYLOAD, Service, ServiceControl};
use tokio::sync::{Mutex, OwnedSemaphorePermit, Semaphore, mpsc, watch};

use crate::connection::{ClientConnection, ConnectionError};
use crate::daemon::{DaemonError, ServerConnection};
use crate::service_window::StreamWindow;
use crate::session::{ReceivedFrame, TunnelReplay};

const MAX_OPEN_STREAMS: usize = 256;
const REPLAY_FRAMES_PER_LANE: usize = 4_096;
// Tombstones track stream IDs, not queued frames. Keep one ID per replay
// budget on every lane, including generation-scoped Tunnel, preserving the
// protocol's bounded aggregate replay window while allowing delayed frames.
const TOMBSTONES_PER_LANE: usize = REPLAY_FRAMES_PER_LANE;
// The shared receive budget of the Interactive, Control and Bulk lanes. Tunnel-lane frames never
// take it: a stream of one forwarded connection must not reset or hold a terminal.
const MAX_BUFFERED_STREAM_BYTES: usize = 32 * 1024 * 1024;
const MAX_BUFFERED_NON_INTERACTIVE_BYTES: usize = 28 * 1024 * 1024;
const MAX_BUFFERED_BULK_BYTES: usize = 20 * 1024 * 1024;
// The Tunnel lane's own budget, for the tunnel streams of a session without
// `tunnel-resume-v1` (a peer from before it): those streams have no window. A resumable tunnel
// stream takes no shared budget; its window bounds it (`crate::service_window`).
const MAX_BUFFERED_TUNNEL_BYTES: usize = 24 * 1024 * 1024;
const MIN_BUFFERED_FRAME_ACCOUNTING_BYTES: usize = 1024;
// Keep the queue bounded even when frames are smaller than the accounting
// floor.  The byte budget remains the primary limit; this cap prevents a
// stalled consumer from accumulating an unbounded number of tiny frames.
const STREAM_CHUNK_CHANNEL_CAPACITY: usize =
    MAX_BUFFERED_STREAM_BYTES / MIN_BUFFERED_FRAME_ACCOUNTING_BYTES;
const _: () = assert!(MAX_BUFFERED_NON_INTERACTIVE_BYTES == MAX_BUFFERED_STREAM_BYTES * 7 / 8);
const _: () = assert!(MAX_BUFFERED_TUNNEL_BYTES == MAX_BUFFERED_STREAM_BYTES * 3 / 4);
const _: () = assert!(MAX_BUFFERED_BULK_BYTES == MAX_BUFFERED_STREAM_BYTES * 5 / 8);
const STREAM_LOCAL_FIN: u8 = 1 << 0;
const STREAM_REMOTE_FIN: u8 = 1 << 1;
const STREAM_RESET: u8 = 1 << 2;
const LANE_INTERACTIVE_BIT: u8 = 1 << 0;
const LANE_CONTROL_BIT: u8 = 1 << 1;
const LANE_BULK_BIT: u8 = 1 << 2;
const LANE_TUNNEL_BIT: u8 = 1 << 3;
const MULTI_LANE_TERMINAL_MASK: u8 = LANE_INTERACTIVE_BIT | LANE_CONTROL_BIT | LANE_BULK_BIT;
const TERMINAL_RESET_DEADLINE: Duration = Duration::from_secs(2);
/// How long a terminal RESET waits on a carrier the endpoint is recovering
/// before the session is closed instead ([`SessionEndpoint::carrier_recovering`]):
/// past any resume window (the carrier's is 25 s with an ssh route), so the
/// recovery's own end decides, and still bounded.
const TERMINAL_RESET_RECOVERY_DEADLINE: Duration = Duration::from_secs(60);
const MAX_TERMINAL_CLEANUPS: usize = 64;

#[async_trait]
pub trait SessionEndpoint: Send + Sync {
    async fn send_frame(
        &self,
        expected_generation: Option<u64>,
        lane: Lane,
        stream: u64,
        payload: Bytes,
        flags: FrameFlags,
    ) -> Result<u64, ServiceError>;
    async fn receive_frame(&self) -> Result<Option<ReceivedFrame>, ServiceError>;
    fn subscribe_generation(&self) -> watch::Receiver<u64>;
    async fn close_session(&self) -> Result<(), ServiceError>;
    /// True while the endpoint redials a carrier it lost: a send waits for the
    /// resume, which is not a wedged peer. A terminal RESET held up by it is
    /// not escalated to [`Self::close_session`]: that close would end the very
    /// session the resume is bringing back (a stream dropped while the relay
    /// failed over onto ssh closed the session 2 s into the failover).
    fn carrier_recovering(&self) -> bool {
        false
    }
    /// Whether the session runs `tunnel-resume-v1` (`crate::tunnel_resume`): tunnel streams
    /// then outlive a generation and each has its own receive window. Fixed for the session.
    fn tunnel_resumes(&self) -> bool {
        false
    }
}

#[async_trait]
impl SessionEndpoint for ClientConnection {
    async fn send_frame(
        &self,
        expected_generation: Option<u64>,
        lane: Lane,
        stream: u64,
        payload: Bytes,
        flags: FrameFlags,
    ) -> Result<u64, ServiceError> {
        self.send_in_generation(expected_generation, lane, stream, payload, flags)
            .await
            .map_err(Into::into)
    }

    async fn receive_frame(&self) -> Result<Option<ReceivedFrame>, ServiceError> {
        self.receive().await.map_err(Into::into)
    }

    fn subscribe_generation(&self) -> watch::Receiver<u64> {
        ClientConnection::subscribe_generation(self)
    }

    async fn close_session(&self) -> Result<(), ServiceError> {
        self.close().await.map_err(Into::into)
    }

    fn carrier_recovering(&self) -> bool {
        ClientConnection::carrier_recovering(self)
    }

    fn tunnel_resumes(&self) -> bool {
        self.tunnel_replay() == TunnelReplay::On
    }
}

#[async_trait]
impl SessionEndpoint for ServerConnection {
    async fn send_frame(
        &self,
        expected_generation: Option<u64>,
        lane: Lane,
        stream: u64,
        payload: Bytes,
        flags: FrameFlags,
    ) -> Result<u64, ServiceError> {
        self.send_in_generation(expected_generation, lane, stream, payload, flags)
            .await
            .map_err(Into::into)
    }

    async fn receive_frame(&self) -> Result<Option<ReceivedFrame>, ServiceError> {
        self.receive().await.map_err(Into::into)
    }

    fn subscribe_generation(&self) -> watch::Receiver<u64> {
        ServerConnection::subscribe_generation(self)
    }

    async fn close_session(&self) -> Result<(), ServiceError> {
        self.close().await.map_err(Into::into)
    }

    fn tunnel_resumes(&self) -> bool {
        self.tunnel_replay() == TunnelReplay::On
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EndpointRole {
    Client,
    Daemon,
}

pub struct ServiceMultiplexer {
    endpoint: Arc<dyn SessionEndpoint>,
    streams: Arc<Mutex<HashMap<u64, StreamRegistration>>>,
    closed: Arc<Mutex<ClosedStreams>>,
    accepted: Mutex<mpsc::Receiver<IncomingStream>>,
    next_stream: AtomicU64,
    generation: watch::Receiver<u64>,
    fatal: watch::Receiver<Option<String>>,
    /// Set (before `fatal`) when the reader stopped because the daemon no
    /// longer has the session, so every failure reports that typed end.
    session_unavailable: Arc<AtomicBool>,
    reader: ReaderTask,
    cleanup: Arc<TerminalCleanup>,
    /// [`SessionEndpoint::tunnel_resumes`], read once.
    tunnel_resume: bool,
}

struct ClosedStreams {
    ids: HashSet<u64>,
    lanes: HashMap<u64, u8>,
    order: [VecDeque<u64>; 4],
}

impl Default for ClosedStreams {
    fn default() -> Self {
        Self {
            ids: HashSet::new(),
            lanes: HashMap::new(),
            order: std::array::from_fn(|_| VecDeque::new()),
        }
    }
}

impl ClosedStreams {
    fn contains_on(&self, stream: u64, lane: Lane) -> bool {
        self.lanes.get(&stream).is_some_and(|lane_mask| lane_mask & lane_bit(lane) != 0)
    }

    fn insert_on(&mut self, stream: u64, lane_mask: u8) -> bool {
        if lane_mask == 0 {
            return false;
        }
        let previous = match self.lanes.get(&stream) {
            Some(previous) => *previous,
            None => {
                self.ids.insert(stream);
                0
            }
        };
        let new_lanes = lane_mask & !previous;
        if new_lanes == 0 {
            return false;
        }
        self.lanes.insert(stream, previous | new_lanes);
        for lane in Lane::ALL {
            let bit = lane_bit(lane);
            if new_lanes & bit == 0 {
                continue;
            }
            let queue = &mut self.order[lane as usize];
            queue.push_back(stream);
            while queue.len() > TOMBSTONES_PER_LANE {
                let Some(expired) = queue.pop_front() else { break };
                if let Some(mask) = self.lanes.get_mut(&expired) {
                    *mask &= !bit;
                    if *mask == 0 {
                        self.lanes.remove(&expired);
                        self.ids.remove(&expired);
                    }
                }
            }
        }
        true
    }
}

struct TerminalCleanup {
    slots: Arc<Semaphore>,
    escalating: AtomicBool,
    deadline: Duration,
}

impl TerminalCleanup {
    fn new() -> Arc<Self> {
        Self::with_deadline(TERMINAL_RESET_DEADLINE)
    }

    fn with_deadline(deadline: Duration) -> Arc<Self> {
        Arc::new(Self {
            slots: Arc::new(Semaphore::new(MAX_TERMINAL_CLEANUPS)),
            escalating: AtomicBool::new(false),
            deadline,
        })
    }

    fn spawn(
        self: &Arc<Self>,
        endpoint: Arc<dyn SessionEndpoint>,
        generation: Option<u64>,
        lane: Lane,
        stream: u64,
        completion: Option<(Arc<AtomicU8>, Service)>,
    ) {
        if self.escalating.load(Ordering::Acquire) {
            return;
        }
        match self.slots.clone().try_acquire_owned() {
            Ok(permit) => {
                let cleanup = self.clone();
                tokio::spawn(async move {
                    let _permit = permit;
                    send_reset_or_close_session(
                        endpoint,
                        generation,
                        lane,
                        stream,
                        completion,
                        &cleanup.escalating,
                        cleanup.deadline,
                    )
                    .await;
                });
            }
            Err(_) if !self.escalating.swap(true, Ordering::AcqRel) => {
                tokio::spawn(async move {
                    let _ = endpoint.close_session().await;
                });
            }
            Err(_) => {}
        }
    }
}

struct StreamRegistration {
    service: Service,
    generation: Option<u64>,
    chunks: mpsc::Sender<StreamChunk>,
    failure: watch::Sender<Option<StreamFailure>>,
    state: Arc<AtomicU8>,
    terminal: Arc<LaneTerminalState>,
    /// A resumable tunnel stream's receive window; `None` for every other stream.
    window: Option<Arc<StreamWindow>>,
}

struct LaneTerminalState {
    required: u8,
    local: AtomicU8,
    remote: AtomicU8,
    closing: AtomicBool,
}

impl LaneTerminalState {
    fn new(service: Service) -> Arc<Self> {
        Arc::new(Self {
            required: terminal_lane_mask(service),
            local: AtomicU8::new(0),
            remote: AtomicU8::new(0),
            closing: AtomicBool::new(false),
        })
    }
}

struct ReaderTask {
    shutdown: watch::Sender<bool>,
    handle: StdMutex<Option<tokio::task::JoinHandle<()>>>,
}

struct ReaderLoop {
    endpoint: Arc<dyn SessionEndpoint>,
    streams: Arc<Mutex<HashMap<u64, StreamRegistration>>>,
    closed: Arc<Mutex<ClosedStreams>>,
    cleanup: Arc<TerminalCleanup>,
    accepted: mpsc::Sender<IncomingStream>,
    fatal: watch::Sender<Option<String>>,
    session_unavailable: Arc<AtomicBool>,
    generation: watch::Receiver<u64>,
    shutdown: watch::Receiver<bool>,
    role: EndpointRole,
    incoming_budget: IncomingBudget,
    tunnel_resume: bool,
}

/// The receive budgets of frames that wait for their stream's reader. Interactive, Control and
/// Bulk share `total` in tiers (each higher-priority lane keeps a part no lower lane can take);
/// the Tunnel lane has its own `tunnel`, which no other lane shares.
struct IncomingBudget {
    total: Arc<Semaphore>,
    non_interactive: Arc<Semaphore>,
    bulk: Arc<Semaphore>,
    tunnel: Arc<Semaphore>,
}

impl IncomingBudget {
    fn new(total_bytes: usize) -> Self {
        Self {
            total: Arc::new(Semaphore::new(total_bytes)),
            non_interactive: Arc::new(Semaphore::new(Self::scaled_eighths(total_bytes, 7))),
            bulk: Arc::new(Semaphore::new(Self::scaled_eighths(total_bytes, 5))),
            tunnel: Arc::new(Semaphore::new(Self::scaled_eighths(total_bytes, 6))),
        }
    }

    fn scaled_eighths(total_bytes: usize, eighths: usize) -> usize {
        debug_assert!(eighths <= 8);
        (total_bytes / 8) * eighths + ((total_bytes % 8) * eighths) / 8
    }

    fn try_acquire(&self, lane: Lane, bytes: u32) -> Option<StreamBudget> {
        if lane == Lane::Tunnel {
            let tunnel = self.tunnel.clone().try_acquire_many_owned(bytes).ok()?;
            return Some(StreamBudget { _pool: tunnel, _non_interactive: None, _bulk: None });
        }
        let total = self.total.clone().try_acquire_many_owned(bytes).ok()?;
        let non_interactive = if lane == Lane::Interactive {
            None
        } else {
            Some(self.non_interactive.clone().try_acquire_many_owned(bytes).ok()?)
        };
        let bulk = if lane == Lane::Bulk {
            Some(self.bulk.clone().try_acquire_many_owned(bytes).ok()?)
        } else {
            None
        };
        Some(StreamBudget { _pool: total, _non_interactive: non_interactive, _bulk: bulk })
    }
}

impl ReaderTask {
    async fn shutdown(&self) {
        self.shutdown.send_replace(true);
        let task = self.handle.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).take();
        if let Some(task) = task {
            let _ = task.await;
        }
    }
}

impl Drop for ReaderTask {
    fn drop(&mut self) {
        self.shutdown.send_replace(true);
        // Dropping a Tokio JoinHandle detaches it. The shutdown watch is part
        // of the reader select, so even an idle receive future is cancelled
        // and releases its endpoint on the next runtime poll.
        self.handle.get_mut().unwrap_or_else(|poisoned| poisoned.into_inner()).take();
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum StreamFailure {
    GenerationChanged(u64),
    Reset(String),
    Transport(String),
    /// The daemon no longer has the session: no reconnect can resume it.
    SessionUnavailable,
}

impl fmt::Debug for ServiceMultiplexer {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("ServiceMultiplexer")
            .field("next_stream", &self.next_stream.load(Ordering::Relaxed))
            .finish_non_exhaustive()
    }
}

impl ServiceMultiplexer {
    /// Tunnel streams of this session outlive a carrier change (`tunnel-resume-v1`).
    pub fn resumes_tunnels(&self) -> bool {
        self.tunnel_resume
    }

    /// Runs `work` for at most `bound` of time with the carrier up; `None` when that passed.
    /// The bound is for a session that is connected and does not answer. While the endpoint
    /// redials a lost carrier, `work` goes on until the session resumes, and each resume (a new
    /// generation) gives it a fresh `bound`: dropping it in the outage would leave a stream to
    /// reset across the outage, and a reset held up past its recovery deadline closes the
    /// session that the resume is bringing back. A recovery that never ends keeps `work`
    /// waiting, as `work` itself would.
    pub async fn within_carrier_time<F: Future>(
        &self,
        bound: Duration,
        work: F,
    ) -> Option<F::Output> {
        let mut generation = self.generation.clone();
        tokio::pin!(work);
        loop {
            generation.borrow_and_update();
            if let Ok(output) = tokio::time::timeout(bound, &mut work).await {
                return Some(output);
            }
            // Recovery first: the endpoint publishes a resume's generation before it leaves
            // recovery, so a resume between the two reads shows here as a changed generation.
            let recovering = self.endpoint.carrier_recovering();
            if generation.has_changed().unwrap_or(false) {
                // The carrier changed inside the bound: a fresh bound from the resume.
                continue;
            }
            if !recovering {
                return None;
            }
            tokio::select! {
                output = &mut work => return Some(output),
                changed = generation.changed() => {
                    if changed.is_err() {
                        return None;
                    }
                }
            }
        }
    }

    pub fn new(endpoint: Arc<dyn SessionEndpoint>, role: EndpointRole) -> Arc<Self> {
        Self::new_with_incoming_budget(endpoint, role, MAX_BUFFERED_STREAM_BYTES)
    }

    pub(crate) fn new_with_incoming_budget(
        endpoint: Arc<dyn SessionEndpoint>,
        role: EndpointRole,
        incoming_budget_bytes: usize,
    ) -> Arc<Self> {
        let streams = Arc::new(Mutex::new(HashMap::new()));
        let closed = Arc::new(Mutex::new(ClosedStreams::default()));
        let cleanup = TerminalCleanup::new();
        let (accepted_tx, accepted) = mpsc::channel(128);
        let (fatal_tx, fatal) = watch::channel(None);
        let session_unavailable = Arc::new(AtomicBool::new(false));
        let incoming_budget = IncomingBudget::new(incoming_budget_bytes);
        let generation = endpoint.subscribe_generation();
        let tunnel_resume = endpoint.tunnel_resumes();
        let (shutdown, shutdown_rx) = watch::channel(false);
        let handle = tokio::spawn(reader_loop(ReaderLoop {
            endpoint: endpoint.clone(),
            streams: streams.clone(),
            closed: closed.clone(),
            cleanup: cleanup.clone(),
            accepted: accepted_tx,
            fatal: fatal_tx,
            session_unavailable: session_unavailable.clone(),
            generation: generation.clone(),
            shutdown: shutdown_rx,
            role,
            incoming_budget,
            tunnel_resume,
        }));
        Arc::new(Self {
            endpoint,
            streams,
            closed,
            accepted: Mutex::new(accepted),
            next_stream: AtomicU64::new(match role {
                EndpointRole::Client => 1,
                EndpointRole::Daemon => 2,
            }),
            generation,
            fatal,
            session_unavailable,
            reader: ReaderTask { shutdown, handle: StdMutex::new(Some(handle)) },
            cleanup,
            tunnel_resume,
        })
    }

    pub async fn open(
        self: &Arc<Self>,
        service: Service,
        metadata: BTreeMap<String, String>,
    ) -> Result<ServiceStream, ServiceError> {
        let stream = self
            .next_stream
            .fetch_update(Ordering::Relaxed, Ordering::Relaxed, |value| value.checked_add(2))
            .map_err(|_| ServiceError::StreamIdsExhausted)?;
        let (sender, receiver) = mpsc::channel(STREAM_CHUNK_CHANNEL_CAPACITY);
        let generation =
            generation_for_service(service, *self.generation.borrow(), self.tunnel_resume);
        let (failure, failure_changed) = watch::channel(None);
        let state = Arc::new(AtomicU8::new(0));
        let terminal = LaneTerminalState::new(service);
        let window = stream_window(service, self.tunnel_resume);
        let mut streams = self.streams.lock().await;
        if let Some(message) = self.fatal.borrow().clone() {
            return Err(self.fatal_error(message));
        }
        if streams.len() >= MAX_OPEN_STREAMS {
            return Err(ServiceError::TooManyStreams);
        }
        streams.insert(
            stream,
            StreamRegistration {
                service,
                generation,
                chunks: sender,
                failure: failure.clone(),
                state: state.clone(),
                terminal: terminal.clone(),
                window: window.clone(),
            },
        );
        drop(streams);
        let mut pending = PendingOpenGuard::new(
            stream,
            service,
            generation,
            self.endpoint.clone(),
            self.streams.clone(),
            self.closed.clone(),
            self.cleanup.clone(),
            failure.clone(),
            state.clone(),
        );
        let payload = serde_json::to_vec(&ServiceControl::Open { service, metadata })?;
        if let Err(error) = self
            .endpoint
            .send_frame(
                generation,
                open_lane(service),
                stream,
                Bytes::from(payload),
                FrameFlags::OPEN,
            )
            .await
        {
            pending.cleanup("service open failed before completion").await;
            return Err(error);
        }
        pending.disarm();
        Ok(ServiceStream {
            id: stream,
            service,
            default_lane: default_lane(service),
            endpoint: self.endpoint.clone(),
            registrations: self.streams.clone(),
            closed: self.closed.clone(),
            cleanup: self.cleanup.clone(),
            receiver: Mutex::new(StreamReceiver {
                chunks: receiver,
                failure_changed,
                remote_finished_delivered: false,
            }),
            generation,
            failure,
            state,
            terminal,
            outbound: outbound_lane_locks(),
            window,
        })
    }

    pub async fn accept(&self) -> Result<Option<IncomingStream>, ServiceError> {
        if let Some(message) = self.fatal.borrow().clone() {
            return Err(self.fatal_error(message));
        }
        let incoming = self.accepted.lock().await.recv().await;
        if incoming.is_none()
            && let Some(message) = self.fatal.borrow().clone()
        {
            return Err(self.fatal_error(message));
        }
        Ok(incoming)
    }

    /// Whether the reader stopped because the daemon no longer has the
    /// session (it expired or was closed). Permanent for this multiplexer:
    /// the caller should stop redialing and offer a new session.
    pub fn session_unavailable(&self) -> bool {
        self.session_unavailable.load(Ordering::Acquire)
    }

    fn fatal_error(&self, message: String) -> ServiceError {
        if self.session_unavailable() {
            ServiceError::SessionUnavailable
        } else {
            ServiceError::Transport(message)
        }
    }

    /// Observe terminal reader failures without polling an application stream.
    /// The initial value is `None`; a present message is permanent for this
    /// multiplexer and means callers should tear down their local bridge.
    pub fn subscribe_fatal(&self) -> watch::Receiver<Option<String>> {
        self.fatal.clone()
    }

    /// Stop the background reader and wait until its endpoint receive future
    /// and all stream registrations have been released.
    pub async fn shutdown(&self) {
        self.reader.shutdown().await;
    }
}

pub struct IncomingStream {
    pub service: Service,
    pub metadata: BTreeMap<String, String>,
    pub stream: ServiceStream,
}

struct PendingOpenGuard {
    id: u64,
    service: Service,
    generation: Option<u64>,
    endpoint: Arc<dyn SessionEndpoint>,
    registrations: Arc<Mutex<HashMap<u64, StreamRegistration>>>,
    closed: Arc<Mutex<ClosedStreams>>,
    cleanup: Arc<TerminalCleanup>,
    failure: watch::Sender<Option<StreamFailure>>,
    state: Arc<AtomicU8>,
    armed: bool,
}

impl PendingOpenGuard {
    #[allow(clippy::too_many_arguments)]
    fn new(
        id: u64,
        service: Service,
        generation: Option<u64>,
        endpoint: Arc<dyn SessionEndpoint>,
        registrations: Arc<Mutex<HashMap<u64, StreamRegistration>>>,
        closed: Arc<Mutex<ClosedStreams>>,
        cleanup: Arc<TerminalCleanup>,
        failure: watch::Sender<Option<StreamFailure>>,
        state: Arc<AtomicU8>,
    ) -> Self {
        Self {
            id,
            service,
            generation,
            endpoint,
            registrations,
            closed,
            cleanup,
            failure,
            state,
            armed: true,
        }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }

    async fn cleanup(&mut self, reason: &str) {
        if !self.armed {
            return;
        }
        self.state.store(STREAM_LOCAL_FIN | STREAM_REMOTE_FIN | STREAM_RESET, Ordering::Release);
        self.failure.send_replace(Some(StreamFailure::Reset(reason.into())));
        self.closed.lock().await.insert_on(
            self.id,
            rejected_open_tombstone_lane_mask(self.service, open_lane(self.service)),
        );
        self.registrations.lock().await.remove(&self.id);
        self.cleanup.spawn(
            self.endpoint.clone(),
            self.generation,
            open_lane(self.service),
            self.id,
            None,
        );
        self.armed = false;
    }
}

impl Drop for PendingOpenGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        self.armed = false;
        self.state.store(STREAM_LOCAL_FIN | STREAM_REMOTE_FIN | STREAM_RESET, Ordering::Release);
        self.failure.send_replace(Some(StreamFailure::Reset("service open was cancelled".into())));
        let registrations = self.registrations.clone();
        let closed = self.closed.clone();
        let endpoint = self.endpoint.clone();
        let cleanup = self.cleanup.clone();
        let generation = self.generation;
        let lane = open_lane(self.service);
        let service = self.service;
        let id = self.id;
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            runtime.spawn(async move {
                closed
                    .lock()
                    .await
                    .insert_on(id, rejected_open_tombstone_lane_mask(service, open_lane(service)));
                registrations.lock().await.remove(&id);
                cleanup.spawn(endpoint, generation, lane, id, None);
            });
        } else if let Ok(mut registrations) = registrations.try_lock() {
            registrations.remove(&id);
        }
    }
}

pub struct ServiceStream {
    id: u64,
    service: Service,
    default_lane: Lane,
    endpoint: Arc<dyn SessionEndpoint>,
    registrations: Arc<Mutex<HashMap<u64, StreamRegistration>>>,
    closed: Arc<Mutex<ClosedStreams>>,
    cleanup: Arc<TerminalCleanup>,
    receiver: Mutex<StreamReceiver>,
    generation: Option<u64>,
    failure: watch::Sender<Option<StreamFailure>>,
    state: Arc<AtomicU8>,
    terminal: Arc<LaneTerminalState>,
    outbound: [Mutex<()>; 4],
    window: Option<Arc<StreamWindow>>,
}

fn outbound_lane_locks() -> [Mutex<()>; 4] {
    std::array::from_fn(|_| Mutex::new(()))
}

struct StreamReceiver {
    chunks: mpsc::Receiver<StreamChunk>,
    failure_changed: watch::Receiver<Option<StreamFailure>>,
    remote_finished_delivered: bool,
}

impl fmt::Debug for ServiceStream {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("ServiceStream")
            .field("id", &self.id)
            .field("service", &self.service)
            .finish_non_exhaustive()
    }
}

impl ServiceStream {
    pub fn id(&self) -> u64 {
        self.id
    }

    pub fn service(&self) -> Service {
        self.service
    }

    /// The stream outlives a carrier change and has its own window (`tunnel-resume-v1`).
    pub fn resumes(&self) -> bool {
        self.window.is_some()
    }

    pub async fn send(&self, payload: Bytes) -> Result<(), ServiceError> {
        self.send_on(self.default_lane, payload).await
    }

    pub async fn send_on(&self, lane: Lane, payload: Bytes) -> Result<(), ServiceError> {
        let lane = if is_tunnel(self.service) { Lane::Tunnel } else { lane };
        let _outbound = self.outbound[lane as usize].lock().await;
        self.require_active()?;
        if self.terminal.closing.load(Ordering::Acquire) {
            return Err(ServiceError::Closed);
        }
        let state = self.state.load(Ordering::Acquire);
        let closed = if is_tunnel(self.service) {
            state & (STREAM_LOCAL_FIN | STREAM_RESET) != 0
        } else {
            state != 0
        };
        if closed {
            return Err(ServiceError::Closed);
        }
        if payload.is_empty() {
            self.endpoint
                .send_frame(self.generation, lane, self.id, payload, FrameFlags::empty())
                .await?;
            return Ok(());
        }
        for chunk in payload.chunks(MAX_FRAME_PAYLOAD) {
            self.wait_for_window(chunk.len()).await?;
            self.endpoint
                .send_frame(
                    self.generation,
                    lane,
                    self.id,
                    Bytes::copy_from_slice(chunk),
                    FrameFlags::empty(),
                )
                .await?;
        }
        Ok(())
    }

    pub async fn receive(&self) -> Result<Option<StreamChunk>, ServiceError> {
        let mut receiver = self.receiver.lock().await;
        loop {
            let chunk = self.receive_one(&mut receiver).await?;
            // A notice whose bytes an earlier one took: nothing to deliver.
            if let Some(chunk) = &chunk
                && self.window.is_some()
                && chunk.payload.is_empty()
                && !chunk.finished
                && !chunk.reset
            {
                continue;
            }
            return Ok(chunk);
        }
    }

    async fn receive_one(
        &self,
        receiver: &mut StreamReceiver,
    ) -> Result<Option<StreamChunk>, ServiceError> {
        let initial_failure = receiver.failure_changed.borrow().clone();
        if let Some(failure) = initial_failure {
            let error = self.failure_error(failure);
            drain_failed_receiver(receiver);
            return Err(error);
        }
        if receiver.remote_finished_delivered {
            return Ok(None);
        }
        let StreamReceiver { chunks, failure_changed, .. } = &mut *receiver;
        let received = tokio::select! {
            biased;
            changed = failure_changed.changed() => {
                if changed.is_ok()
                    && let Some(failure) = failure_changed.borrow().clone()
                {
                    Err(self.failure_error(failure))
                } else {
                    Ok(None)
                }
            }
            chunk = chunks.recv() => Ok(chunk),
        };
        let chunk = match received {
            Ok(chunk) => chunk,
            Err(error) => {
                drain_failed_receiver(receiver);
                return Err(error);
            }
        };
        if chunk.is_none() {
            let terminal_failure = receiver.failure_changed.borrow().clone();
            if let Some(failure) = terminal_failure {
                let error = self.failure_error(failure);
                drain_failed_receiver(receiver);
                return Err(error);
            }
            let state = self.state.load(Ordering::Acquire);
            if state & (STREAM_LOCAL_FIN | STREAM_REMOTE_FIN)
                == STREAM_LOCAL_FIN | STREAM_REMOTE_FIN
                && state & STREAM_RESET == 0
            {
                return Ok(None);
            }
            return Err(ServiceError::Transport(
                "service stream delivery ended without FIN or RESET".into(),
            ));
        }
        let mut chunk = chunk;
        if let (Some(window), Some(chunk)) = (&self.window, &mut chunk) {
            // Its notice or its end: every byte that arrived before it.
            chunk.payload = window.take_arrived();
        }
        if let (Some(window), Some(chunk)) = (&self.window, &chunk)
            && !chunk.payload.is_empty()
            && let Some(consumed) = window.consume(chunk.payload.len() as u64)
            && self.state.load(Ordering::Acquire) & STREAM_RESET == 0
        {
            self.send_grant(consumed);
        }
        if let Some(chunk) = &chunk
            && (chunk.finished || chunk.reset)
        {
            receiver.remote_finished_delivered = true;
            if is_tunnel(self.service) {
                let flag =
                    if chunk.reset { STREAM_REMOTE_FIN | STREAM_RESET } else { STREAM_REMOTE_FIN };
                self.state.fetch_or(flag, Ordering::AcqRel);
            } else {
                let state = STREAM_LOCAL_FIN
                    | STREAM_REMOTE_FIN
                    | if chunk.reset { STREAM_RESET } else { 0 };
                self.state.store(state, Ordering::Release);
            }
        }
        Ok(chunk)
    }

    /// Sends the grant for `consumed` from its own task, so the bytes already taken reach the
    /// reader at once and a dropped `receive` cannot lose a grant it had counted: a lost grant
    /// would stop the sender at a full window for good. The counts are cumulative, so grants
    /// that arrive out of order are safe. A send fails only when the session closed or the
    /// daemon no longer holds it (a resumable stream is bound to no generation, and its lane
    /// replays across a carrier change); the stream then fails as well.
    fn send_grant(&self, consumed: u64) {
        let endpoint = self.endpoint.clone();
        let (generation, id) = (self.generation, self.id);
        let grant = Bytes::copy_from_slice(&crate::tunnel_resume::encode_window(consumed));
        tokio::spawn(async move {
            let _ =
                endpoint.send_frame(generation, Lane::Tunnel, id, grant, FrameFlags::WINDOW).await;
        });
    }

    pub async fn close(&self) -> Result<(), ServiceError> {
        self.close_on(self.default_lane).await
    }

    pub async fn close_on(&self, lane: Lane) -> Result<(), ServiceError> {
        self.require_active()?;
        if self.state.load(Ordering::Acquire) & STREAM_LOCAL_FIN != 0 {
            return Ok(());
        }
        self.terminal.closing.store(true, Ordering::Release);
        let lane = if is_tunnel(self.service) { Lane::Tunnel } else { lane };
        let lanes = close_lanes(self.service, &lane);
        for lane in lanes {
            let _outbound = self.outbound[*lane as usize].lock().await;
            let bit = lane_bit(*lane);
            if self.terminal.local.load(Ordering::Acquire) & bit != 0 {
                continue;
            }
            self.endpoint
                .send_frame(self.generation, *lane, self.id, Bytes::new(), FrameFlags::FIN)
                .await?;
            self.terminal.local.fetch_or(bit, Ordering::AcqRel);
        }
        self.require_active()?;
        let committed = if is_tunnel(self.service) {
            STREAM_LOCAL_FIN
        } else {
            STREAM_LOCAL_FIN | STREAM_REMOTE_FIN
        };
        let previous = self.state.fetch_or(committed, Ordering::AcqRel);
        if !is_tunnel(self.service) || previous & STREAM_REMOTE_FIN != 0 {
            let lane_mask = lanes.iter().fold(0, |mask, lane| mask | lane_bit(*lane));
            self.closed.lock().await.insert_on(self.id, lane_mask);
            self.registrations.lock().await.remove(&self.id);
        }
        Ok(())
    }

    pub async fn reject(&self, code: String, message: String) -> Result<(), ServiceError> {
        let payload = serde_json::to_vec(&ServiceControl::Rejected { code, message })?;
        let lane = reset_lane(self.service);
        self.send_on(lane, Bytes::from(payload)).await?;
        // Rejection and its terminal FIN share one ordered lane so a split
        // carrier cannot deliver FIN ahead of the reason. Tunnel streams must
        // use the tunnel lane for both frames.
        self.close_on(lane).await?;
        if is_tunnel(self.service) {
            // A rejected OPEN is terminal; unlike an accepted tunnel, it does
            // not wait for the peer's half-close. Mark it complete so Drop
            // does not send a RESET after the ordered rejection and FIN.
            self.state.fetch_or(STREAM_REMOTE_FIN, Ordering::AcqRel);
        }
        Ok(())
    }

    fn require_active(&self) -> Result<(), ServiceError> {
        if let Some(failure) = self.failure.borrow().clone() {
            Err(self.failure_error(failure))
        } else {
            Ok(())
        }
    }

    /// A resumable tunnel stream sends `bytes` only within the peer's window; other streams
    /// send at once.
    async fn wait_for_window(&self, bytes: usize) -> Result<(), ServiceError> {
        let Some(window) = &self.window else { return Ok(()) };
        loop {
            let changed = window.credit_changed();
            tokio::pin!(changed);
            changed.as_mut().enable();
            if window.try_send(bytes as u64) {
                return Ok(());
            }
            self.require_active()?;
            tokio::select! {
                biased;
                error = self.wait_for_failure() => return Err(error),
                _ = &mut changed => {}
            }
        }
    }

    pub async fn wait_for_failure(&self) -> ServiceError {
        let mut failure = self.failure.subscribe();
        loop {
            if let Some(failure) = failure.borrow().clone() {
                return self.failure_error(failure);
            }
            if failure.changed().await.is_err() {
                return ServiceError::Transport("service stream failure monitor closed".into());
            }
        }
    }

    fn failure_error(&self, failure: StreamFailure) -> ServiceError {
        match failure {
            StreamFailure::GenerationChanged(actual) => self.generation_error(actual),
            StreamFailure::Reset(message) => ServiceError::Reset(message),
            StreamFailure::Transport(message) => ServiceError::Transport(message),
            StreamFailure::SessionUnavailable => ServiceError::SessionUnavailable,
        }
    }

    fn generation_error(&self, actual: u64) -> ServiceError {
        ServiceError::GenerationChanged { expected: self.generation.unwrap_or(actual), actual }
    }
}

fn drain_failed_receiver(receiver: &mut StreamReceiver) {
    receiver.chunks.close();
    while receiver.chunks.try_recv().is_ok() {}
}

impl Drop for ServiceStream {
    fn drop(&mut self) {
        let previous = self.state.fetch_or(STREAM_RESET, Ordering::AcqRel);
        let complete = if is_tunnel(self.service) {
            previous & (STREAM_LOCAL_FIN | STREAM_REMOTE_FIN)
                == STREAM_LOCAL_FIN | STREAM_REMOTE_FIN
        } else {
            previous & (STREAM_LOCAL_FIN | STREAM_REMOTE_FIN | STREAM_RESET) != 0
        };
        let registrations = self.registrations.clone();
        let closed = self.closed.clone();
        let endpoint = self.endpoint.clone();
        let cleanup = self.cleanup.clone();
        let generation = self.generation;
        let lane = reset_lane(self.service);
        let id = self.id;
        let state = self.state.clone();
        let service = self.service;
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            runtime.spawn(async move {
                closed.lock().await.insert_on(id, legal_tombstone_lane_mask(service));
                registrations.lock().await.remove(&id);
                if !complete {
                    cleanup.spawn(endpoint, generation, lane, id, Some((state, service)));
                }
            });
        } else if let Ok(mut registrations) = registrations.try_lock() {
            registrations.remove(&id);
        }
    }
}

#[derive(Debug)]
pub(crate) struct StreamBudget {
    /// The lane's pool: `total`, or the Tunnel lane's own.
    _pool: OwnedSemaphorePermit,
    _non_interactive: Option<OwnedSemaphorePermit>,
    _bulk: Option<OwnedSemaphorePermit>,
}

#[derive(Debug)]
pub struct StreamChunk {
    pub lane: Lane,
    pub sequence: u64,
    pub payload: Bytes,
    pub finished: bool,
    pub reset: bool,
    budget: Option<StreamBudget>,
}

impl StreamChunk {
    pub(crate) fn take_budget(&mut self) -> Option<StreamBudget> {
        self.budget.take()
    }
}

async fn reader_loop(reader: ReaderLoop) {
    let ReaderLoop {
        endpoint,
        streams,
        closed,
        cleanup,
        accepted,
        fatal,
        session_unavailable,
        mut generation,
        mut shutdown,
        role,
        incoming_budget,
        tunnel_resume,
    } = reader;
    loop {
        let received = tokio::select! {
            biased;
            _ = shutdown.changed() => break,
            changed = generation.changed() => {
                if changed.is_err() {
                    break;
                }
                let current_generation = *generation.borrow();
                if !tunnel_resume {
                    reset_tunnel_streams(&streams, current_generation).await;
                }
                continue;
            }
            received = endpoint.receive_frame() => received,
        };
        let frame = match received {
            Ok(Some(frame)) => frame,
            Ok(None) => {
                let _ = fatal.send(Some("remote session closed".into()));
                break;
            }
            Err(error) => {
                if error.is_session_unavailable() {
                    session_unavailable.store(true, Ordering::Release);
                }
                let _ = fatal.send(Some(error.to_string()));
                break;
            }
        };
        if frame.flags.contains(FrameFlags::OPEN) {
            let peer_stream_is_valid = match role {
                EndpointRole::Client => frame.stream % 2 == 0,
                EndpointRole::Daemon => frame.stream % 2 == 1,
            };
            if !peer_stream_is_valid
                || frame.flags.contains(FrameFlags::FIN)
                || frame.flags.contains(FrameFlags::RESET)
            {
                let _ = fatal.send(Some(format!("invalid peer stream id {}", frame.stream)));
                break;
            }
            let control = match serde_json::from_slice::<ServiceControl>(&frame.payload) {
                Ok(ServiceControl::Open { service, metadata }) => (service, metadata),
                Ok(_) | Err(_) => {
                    let _ = fatal.send(Some("invalid service open frame".into()));
                    break;
                }
            };
            if (is_tunnel(control.0) && frame.lane != Lane::Tunnel)
                || (!is_tunnel(control.0) && frame.lane == Lane::Tunnel)
            {
                let _ = fatal.send(Some("service open frame used an invalid lane".into()));
                break;
            }
            let stream_generation =
                generation_for_service(control.0, frame.generation, tunnel_resume);
            if stream_generation.is_some() && frame.generation != *generation.borrow() {
                continue;
            }
            if closed.lock().await.ids.contains(&frame.stream) {
                let _ =
                    fatal.send(Some(format!("closed stream {} was opened again", frame.stream)));
                break;
            }
            let (sender, receiver) = mpsc::channel(STREAM_CHUNK_CHANNEL_CAPACITY);
            let (failure, failure_changed) = watch::channel(None);
            let state = Arc::new(AtomicU8::new(0));
            let terminal = LaneTerminalState::new(control.0);
            let window = stream_window(control.0, tunnel_resume);
            let mut table = streams.lock().await;
            if table.len() >= MAX_OPEN_STREAMS {
                drop(table);
                closed.lock().await.insert_on(
                    frame.stream,
                    rejected_open_tombstone_lane_mask(control.0, frame.lane),
                );
                cleanup.spawn(
                    endpoint.clone(),
                    stream_generation,
                    reset_lane(control.0),
                    frame.stream,
                    None,
                );
                continue;
            }
            if table
                .insert(
                    frame.stream,
                    StreamRegistration {
                        service: control.0,
                        generation: stream_generation,
                        chunks: sender,
                        failure: failure.clone(),
                        state: state.clone(),
                        terminal: terminal.clone(),
                        window: window.clone(),
                    },
                )
                .is_some()
            {
                let _ = fatal.send(Some(format!("stream {} was opened twice", frame.stream)));
                break;
            }
            drop(table);
            let stream = ServiceStream {
                id: frame.stream,
                service: control.0,
                default_lane: default_lane(control.0),
                endpoint: endpoint.clone(),
                registrations: streams.clone(),
                closed: closed.clone(),
                cleanup: cleanup.clone(),
                receiver: Mutex::new(StreamReceiver {
                    chunks: receiver,
                    failure_changed,
                    remote_finished_delivered: false,
                }),
                generation: stream_generation,
                failure,
                state,
                terminal,
                outbound: outbound_lane_locks(),
                window,
            };
            match accepted.try_send(IncomingStream {
                service: control.0,
                metadata: control.1,
                stream,
            }) {
                Ok(()) => {}
                Err(mpsc::error::TrySendError::Closed(_)) => break,
                Err(mpsc::error::TrySendError::Full(incoming)) => {
                    closed.lock().await.insert_on(
                        frame.stream,
                        rejected_open_tombstone_lane_mask(control.0, frame.lane),
                    );
                    if let Some(registration) = streams.lock().await.remove(&frame.stream) {
                        fail_registration(
                            registration,
                            StreamFailure::Reset("too many pending service streams".into()),
                        );
                    }
                    cleanup.spawn(
                        endpoint.clone(),
                        stream_generation,
                        reset_lane(control.0),
                        frame.stream,
                        None,
                    );
                    drop(incoming);
                }
            }
            continue;
        }
        let registration = streams.lock().await.get(&frame.stream).map(|registration| {
            (
                registration.service,
                registration.generation,
                registration.chunks.clone(),
                registration.state.clone(),
                registration.terminal.clone(),
                registration.window.clone(),
            )
        });
        let Some((service, stream_generation, sender, state, terminal, window)) = registration
        else {
            // RESET is idempotent. A cancelled local OPEN can enqueue its
            // cleanup RESET before the peer has observed the OPEN. A window
            // grant can trail its stream's close by any time.
            if frame.flags.contains(FrameFlags::RESET)
                || frame.flags.contains(FrameFlags::FIN)
                || frame.flags.contains(FrameFlags::WINDOW)
            {
                continue;
            }
            if closed.lock().await.contains_on(frame.stream, frame.lane) {
                continue;
            }
            if frame.lane == Lane::Tunnel && frame.generation != *generation.borrow() {
                continue;
            }
            let _ = fatal.send(Some(format!("frame for unknown stream {}", frame.stream)));
            break;
        };
        if is_tunnel(service)
            && (frame.lane != Lane::Tunnel
                || stream_generation.is_some_and(|bound| bound != frame.generation))
        {
            let _ = fatal.send(Some("tunnel stream frame crossed its generation boundary".into()));
            break;
        }
        if frame.flags.contains(FrameFlags::WINDOW) {
            // A grant for this end's sending; it may follow the peer's own FIN.
            let consumed = crate::tunnel_resume::decode_window(frame.flags, &frame.payload);
            let valid = window
                .as_ref()
                .zip(consumed)
                .is_some_and(|(window, consumed)| window.peer_consumed(consumed));
            if !valid {
                reset_registered_stream(
                    &streams,
                    &closed,
                    frame.stream,
                    frame.lane,
                    "peer sent an invalid window grant",
                )
                .await;
                cleanup.spawn(endpoint.clone(), stream_generation, frame.lane, frame.stream, None);
            }
            continue;
        }
        if service == Service::MuxControl && frame.lane == Lane::Tunnel {
            reset_registered_stream(
                &streams,
                &closed,
                frame.stream,
                frame.lane,
                "mux-control frame used the tunnel lane",
            )
            .await;
            cleanup.spawn(endpoint.clone(), stream_generation, Lane::Tunnel, frame.stream, None);
            continue;
        }
        let inbound_lane = lane_bit(frame.lane);
        if terminal.remote.load(Ordering::Acquire) & inbound_lane != 0 {
            if frame.flags.contains(FrameFlags::FIN)
                && !frame.flags.contains(FrameFlags::RESET)
                && frame.payload.is_empty()
            {
                continue;
            }
            reset_registered_stream(
                &streams,
                &closed,
                frame.stream,
                frame.lane,
                "peer sent a frame after FIN on the same lane",
            )
            .await;
            cleanup.spawn(endpoint.clone(), stream_generation, frame.lane, frame.stream, None);
            continue;
        }
        let reset = frame.flags.contains(FrameFlags::RESET);
        if reset {
            reset_registered_stream(
                &streams,
                &closed,
                frame.stream,
                frame.lane,
                "remote peer reset the stream",
            )
            .await;
            continue;
        }
        let lane_finished = frame.flags.contains(FrameFlags::FIN);
        let finished = if lane_finished {
            let remote = terminal.remote.fetch_or(inbound_lane, Ordering::AcqRel) | inbound_lane;
            terminal.required == 0 || remote & terminal.required == terminal.required
        } else {
            false
        };
        if lane_finished && !finished && frame.payload.is_empty() {
            continue;
        }
        // A resumable tunnel stream is bounded by its window alone; every other stream by the
        // lane's shared budget.
        let budget = if window.is_some() {
            None
        } else {
            let accounted_bytes = frame.payload.len().max(MIN_BUFFERED_FRAME_ACCOUNTING_BYTES);
            let Ok(accounted_bytes) = u32::try_from(accounted_bytes) else {
                reset_registered_stream(
                    &streams,
                    &closed,
                    frame.stream,
                    frame.lane,
                    "incoming frame length exceeded the stream budget representation",
                )
                .await;
                continue;
            };
            match incoming_budget.try_acquire(frame.lane, accounted_bytes) {
                Some(budget) => Some(budget),
                None => {
                    reset_registered_stream(
                        &streams,
                        &closed,
                        frame.stream,
                        frame.lane,
                        "incoming stream byte budget was exhausted",
                    )
                    .await;
                    cleanup.spawn(
                        endpoint.clone(),
                        stream_generation,
                        frame.lane,
                        frame.stream,
                        None,
                    );
                    continue;
                }
            }
        };
        if let Some(window) = &window
            && !window.admit(frame.payload.len() as u64)
        {
            reset_registered_stream(
                &streams,
                &closed,
                frame.stream,
                frame.lane,
                "peer sent past the stream's window",
            )
            .await;
            cleanup.spawn(endpoint.clone(), stream_generation, frame.lane, frame.stream, None);
            continue;
        }
        // A windowed stream's bytes wait in its window's buffer; its queue holds only a notice
        // per batch of them and its end, so small frames cannot fill the queue.
        let payload = match &window {
            Some(window) => {
                let notice = !frame.payload.is_empty() && window.arrive(&frame.payload);
                if !finished && !notice {
                    continue;
                }
                Bytes::new()
            }
            None => frame.payload,
        };
        let chunk = StreamChunk {
            lane: frame.lane,
            sequence: frame.sequence,
            payload,
            finished,
            reset,
            budget,
        };
        let prior_state = if finished {
            state.fetch_or(STREAM_REMOTE_FIN, Ordering::AcqRel)
        } else {
            state.load(Ordering::Acquire)
        };
        match sender.try_send(chunk) {
            Ok(()) if !finished => {}
            Ok(()) if !is_tunnel(service) || reset || prior_state & STREAM_LOCAL_FIN != 0 => {
                streams.lock().await.remove(&frame.stream);
                closed
                    .lock()
                    .await
                    .insert_on(frame.stream, tombstone_lane_mask(service, frame.lane));
            }
            Ok(()) => {}
            Err(mpsc::error::TrySendError::Closed(_)) => {
                streams.lock().await.remove(&frame.stream);
                closed
                    .lock()
                    .await
                    .insert_on(frame.stream, tombstone_lane_mask(service, frame.lane));
            }
            Err(mpsc::error::TrySendError::Full(_)) => {
                reset_registered_stream(
                    &streams,
                    &closed,
                    frame.stream,
                    frame.lane,
                    "incoming stream delivery queue was full",
                )
                .await;
                cleanup.spawn(endpoint.clone(), stream_generation, frame.lane, frame.stream, None);
            }
        }
    }
    let message =
        fatal.borrow().clone().unwrap_or_else(|| "service multiplexer reader stopped".into());
    fatal.send_replace(Some(message.clone()));
    let failure = if session_unavailable.load(Ordering::Acquire) {
        StreamFailure::SessionUnavailable
    } else {
        StreamFailure::Transport(message)
    };
    fail_all_streams(&streams, failure).await;
}

async fn reset_registered_stream(
    streams: &Mutex<HashMap<u64, StreamRegistration>>,
    closed: &Mutex<ClosedStreams>,
    stream: u64,
    lane: Lane,
    reason: &str,
) -> bool {
    let registration = streams.lock().await.remove(&stream);
    let lane_mask = registration
        .as_ref()
        .map(|registration| rejected_open_tombstone_lane_mask(registration.service, lane))
        .unwrap_or_else(|| lane_bit(lane));
    closed.lock().await.insert_on(stream, lane_mask);
    if let Some(registration) = registration {
        fail_registration(registration, StreamFailure::Reset(reason.into()));
        true
    } else {
        false
    }
}

async fn fail_all_streams(
    streams: &Mutex<HashMap<u64, StreamRegistration>>,
    failure: StreamFailure,
) {
    let registrations =
        streams.lock().await.drain().map(|(_, registration)| registration).collect::<Vec<_>>();
    for registration in registrations {
        fail_registration(registration, failure.clone());
    }
}

fn fail_registration(registration: StreamRegistration, failure: StreamFailure) {
    if let Some(window) = &registration.window {
        window.wake();
        window.discard_arrived();
    }
    registration.terminal.closing.store(true, Ordering::Release);
    registration.terminal.local.store(u8::MAX, Ordering::Release);
    registration.terminal.remote.store(u8::MAX, Ordering::Release);
    registration
        .state
        .store(STREAM_LOCAL_FIN | STREAM_REMOTE_FIN | STREAM_RESET, Ordering::Release);
    registration.failure.send_replace(Some(failure));
}

async fn send_reset_or_close_session(
    endpoint: Arc<dyn SessionEndpoint>,
    generation: Option<u64>,
    lane: Lane,
    stream: u64,
    completion: Option<(Arc<AtomicU8>, Service)>,
    escalating: &AtomicBool,
    reset_deadline: Duration,
) {
    let started = tokio::time::Instant::now();
    let deadline = started + reset_deadline;
    // A send held up by a carrier recovery waits for it: never past this.
    let recovery_deadline = started + reset_deadline.max(TERMINAL_RESET_RECOVERY_DEADLINE);
    let mut backoff = Duration::from_millis(2);
    loop {
        if escalating.load(Ordering::Acquire) {
            return;
        }
        if reset_no_longer_needed(completion.as_ref()) {
            return;
        }
        let send = endpoint.send_frame(generation, lane, stream, Bytes::new(), FrameFlags::RESET);
        tokio::pin!(send);
        // The same send goes on past the deadline while the endpoint recovers
        // its carrier: dropping it would also drop a recovery it runs, and
        // closing the session would end the resume. Checked at each
        // `reset_deadline`, so a wedged peer still closes the session then.
        let mut bound = deadline;
        let sent = loop {
            match tokio::time::timeout_at(bound, &mut send).await {
                Ok(sent) => break Ok(sent),
                Err(_)
                    if endpoint.carrier_recovering()
                        && tokio::time::Instant::now() < recovery_deadline
                        && !escalating.load(Ordering::Acquire)
                        && !reset_no_longer_needed(completion.as_ref()) =>
                {
                    bound = (tokio::time::Instant::now() + reset_deadline).min(recovery_deadline);
                }
                Err(elapsed) => break Err(elapsed),
            }
        };
        match sent {
            Ok(Ok(_)) => return,
            Ok(Err(error)) if terminal_send_is_retryable(&error) => {
                if tokio::time::Instant::now() >= deadline {
                    break;
                }
                tokio::time::sleep(backoff).await;
                backoff = (backoff * 2).min(Duration::from_millis(32));
            }
            Ok(Err(error)) if terminal_send_is_already_closed(&error) => return,
            Ok(Err(error))
                if generation.is_some()
                    && lane == Lane::Tunnel
                    && terminal_send_is_carrier_loss(&error) =>
            {
                return;
            }
            Ok(Err(_)) | Err(_) => break,
        }
    }
    if !reset_no_longer_needed(completion.as_ref()) && !escalating.swap(true, Ordering::AcqRel) {
        let _ = endpoint.close_session().await;
    }
}

fn reset_no_longer_needed(completion: Option<&(Arc<AtomicU8>, Service)>) -> bool {
    let Some((state, service)) = completion else { return false };
    let state = state.load(Ordering::Acquire);
    if is_tunnel(*service) {
        state & (STREAM_LOCAL_FIN | STREAM_REMOTE_FIN) == STREAM_LOCAL_FIN | STREAM_REMOTE_FIN
    } else {
        state & (STREAM_LOCAL_FIN | STREAM_REMOTE_FIN) != 0
    }
}

fn terminal_send_is_retryable(error: &ServiceError) -> bool {
    use crate::session::SessionError;

    let retryable = |error: &SessionError| {
        matches!(error, SessionError::QueueFull(_) | SessionError::ReplayFull(_))
    };
    match error {
        ServiceError::Client(ConnectionError::Session(error))
        | ServiceError::Daemon(DaemonError::Session(error))
        | ServiceError::Daemon(DaemonError::Connection(ConnectionError::Session(error))) => {
            retryable(error)
        }
        _ => false,
    }
}

fn terminal_send_is_already_closed(error: &ServiceError) -> bool {
    matches!(
        error,
        ServiceError::Closed
            | ServiceError::GenerationChanged { .. }
            | ServiceError::Client(ConnectionError::Closed)
            | ServiceError::Client(ConnectionError::GenerationChanged { .. })
            | ServiceError::Daemon(DaemonError::Closed)
            | ServiceError::Daemon(DaemonError::Generation { .. })
            | ServiceError::Daemon(DaemonError::Connection(ConnectionError::Closed))
            | ServiceError::Daemon(DaemonError::Connection(
                ConnectionError::GenerationChanged { .. }
            ))
    )
}

fn terminal_send_is_carrier_loss(error: &ServiceError) -> bool {
    use crate::link::LinkError;
    use crate::session::SessionError;

    let carrier_lost = |error: &SessionError| {
        matches!(
            error,
            SessionError::Link(LinkError::Closed | LinkError::Transport(_))
                | SessionError::LinkMessage(_)
                | SessionError::SchedulerClosed
        )
    };
    match error {
        ServiceError::Client(ConnectionError::Session(error))
        | ServiceError::Daemon(DaemonError::Session(error))
        | ServiceError::Daemon(DaemonError::Connection(ConnectionError::Session(error))) => {
            carrier_lost(error)
        }
        _ => false,
    }
}

async fn reset_tunnel_streams(streams: &Mutex<HashMap<u64, StreamRegistration>>, generation: u64) {
    let registrations = {
        let mut streams = streams.lock().await;
        let stale = streams
            .iter()
            .filter(|(_, registration)| {
                is_tunnel(registration.service) && registration.generation != Some(generation)
            })
            .map(|(stream, _)| *stream)
            .collect::<Vec<_>>();
        stale.into_iter().filter_map(|stream| streams.remove(&stream)).collect::<Vec<_>>()
    };
    for registration in registrations {
        fail_registration(registration, StreamFailure::GenerationChanged(generation));
    }
}

/// The lane a stream uses when its caller names none. It must match
/// `MessageStream::new` in services.rs: a stream's tombstone guards this lane,
/// so a mismatch leaves the lane its frames really use unguarded after close.
pub(crate) fn default_lane(service: Service) -> Lane {
    match service {
        Service::MuxControl | Service::TerminalBytes => Lane::Interactive,
        // Process output replays and event pages are large; they never queue
        // ahead of keystrokes (both ends already open it with Bulk).
        Service::ProcessStream => Lane::Bulk,
        // Computer use runs over workspace RPC on Control; this stream is
        // refused, and a screenshot-sized answer has no place on Interactive.
        Service::WorkspaceRpc | Service::ComputerUse => Lane::Control,
        Service::TcpTunnel | Service::LocalSocket | Service::Acpmux => Lane::Tunnel,
    }
}

const MULTI_LANE_TERMINAL_LANES: [Lane; 3] = [Lane::Interactive, Lane::Control, Lane::Bulk];

fn terminal_lane_mask(service: Service) -> u8 {
    if service == Service::MuxControl { MULTI_LANE_TERMINAL_MASK } else { 0 }
}

fn close_lanes(service: Service, lane: &Lane) -> &[Lane] {
    if terminal_lane_mask(service) == MULTI_LANE_TERMINAL_MASK {
        &MULTI_LANE_TERMINAL_LANES
    } else {
        std::slice::from_ref(lane)
    }
}

fn lane_bit(lane: Lane) -> u8 {
    match lane {
        Lane::Interactive => LANE_INTERACTIVE_BIT,
        Lane::Control => LANE_CONTROL_BIT,
        Lane::Bulk => LANE_BULK_BIT,
        Lane::Tunnel => LANE_TUNNEL_BIT,
    }
}

fn tombstone_lane_mask(service: Service, lane: Lane) -> u8 {
    if service == Service::MuxControl { MULTI_LANE_TERMINAL_MASK } else { lane_bit(lane) }
}

fn legal_tombstone_lane_mask(service: Service) -> u8 {
    tombstone_lane_mask(service, default_lane(service))
}

fn rejected_open_tombstone_lane_mask(service: Service, open_lane: Lane) -> u8 {
    tombstone_lane_mask(service, open_lane) | legal_tombstone_lane_mask(service)
}

/// A raw byte stream on the Tunnel lane, bound to its generation and never
/// replayed: [`Service::TcpTunnel`], [`Service::LocalSocket`] and
/// [`Service::Acpmux`].
fn is_tunnel(service: Service) -> bool {
    matches!(service, Service::TcpTunnel | Service::LocalSocket | Service::Acpmux)
}

fn open_lane(service: Service) -> Lane {
    if is_tunnel(service) { Lane::Tunnel } else { Lane::Control }
}

fn reset_lane(service: Service) -> Lane {
    if is_tunnel(service) { Lane::Tunnel } else { Lane::Control }
}

/// The generation a stream is bound to: a tunnel's own, unless the session resumes tunnels.
fn generation_for_service(service: Service, generation: u64, tunnel_resume: bool) -> Option<u64> {
    (is_tunnel(service) && !tunnel_resume).then_some(generation)
}

/// A resumable tunnel stream's receive window (`crate::service_window`).
fn stream_window(service: Service, tunnel_resume: bool) -> Option<Arc<StreamWindow>> {
    (is_tunnel(service) && tunnel_resume).then(|| Arc::new(StreamWindow::default()))
}

#[derive(Debug)]
pub enum ServiceError {
    Client(ConnectionError),
    Daemon(DaemonError),
    Json(serde_json::Error),
    Transport(String),
    StreamIdsExhausted,
    TooManyStreams,
    Closed,
    Reset(String),
    GenerationChanged {
        expected: u64,
        actual: u64,
    },
    /// The daemon no longer has the session (it outlived its resume lease or
    /// was closed): nothing on it can be resumed, and redialing cannot help.
    SessionUnavailable,
}

impl ServiceError {
    /// Whether the error is the typed end of the session (see
    /// [`ConnectionError::SessionUnavailable`]), at any layer.
    pub fn is_session_unavailable(&self) -> bool {
        matches!(
            self,
            Self::SessionUnavailable
                | Self::Client(ConnectionError::SessionUnavailable)
                | Self::Daemon(DaemonError::Connection(ConnectionError::SessionUnavailable))
        )
    }
}

impl fmt::Display for ServiceError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Client(error) => error.fmt(formatter),
            Self::Daemon(error) => error.fmt(formatter),
            Self::Json(error) => write!(formatter, "service control JSON failed: {error}"),
            Self::Transport(message) => write!(formatter, "service transport failed: {message}"),
            Self::StreamIdsExhausted => formatter.write_str("service stream identifiers exhausted"),
            Self::TooManyStreams => formatter.write_str("too many open service streams"),
            Self::Closed => formatter.write_str("service stream is closed"),
            Self::Reset(message) => write!(formatter, "service stream was reset: {message}"),
            Self::GenerationChanged { expected, actual } => {
                write!(formatter, "service stream generation changed from {expected} to {actual}")
            }
            Self::SessionUnavailable => formatter.write_str(
                "the remote session ended: the daemon no longer has it (it expired or was closed)",
            ),
        }
    }
}

impl std::error::Error for ServiceError {}

impl From<ConnectionError> for ServiceError {
    fn from(error: ConnectionError) -> Self {
        Self::Client(error)
    }
}

impl From<DaemonError> for ServiceError {
    fn from(error: DaemonError) -> Self {
        Self::Daemon(error)
    }
}

impl From<serde_json::Error> for ServiceError {
    fn from(error: serde_json::Error) -> Self {
        Self::Json(error)
    }
}

#[cfg(test)]
#[path = "service_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "service_window_tests.rs"]
mod window_tests;
