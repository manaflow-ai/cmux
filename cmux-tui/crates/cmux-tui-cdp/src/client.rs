use std::collections::{HashMap, VecDeque};
use std::io::{Read, Write};
use std::mem::size_of;
use std::net::{TcpStream, ToSocketAddrs};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{
    Receiver, Sender, SyncSender, TryRecvError, TrySendError, channel,
    sync_channel as bounded_channel,
};
use std::sync::{Arc, Condvar, Mutex, PoisonError, Weak};
use std::time::{Duration, Instant};

use base64::Engine;
use serde_json::{Value, json};
use tungstenite::client::IntoClientRequest;
use tungstenite::http::HeaderValue;
use tungstenite::http::header::AUTHORIZATION;
use tungstenite::protocol::WebSocketConfig;
use tungstenite::{Error as WsError, Message, WebSocket, client};

mod locks;
use locks::{close_inner, frame_sessions, frame_state_error, pending_calls};
/// Maximum number of pending events in each bounded CDP event queue.
///
/// Downstream queue implementations use the same limit so moving an event
/// between CDP layers cannot expand the maximum pending event count.
pub const CDP_EVENT_QUEUE_CAPACITY: usize = 64;
/// Events one ingress queue holds besides its byte bound.
/// Measured: the bytes are bounded by CDP_EVENT_QUEUE_MAX_BYTES; this bounds the per-event
/// overhead (a `QueuedEvent` and a `VecDeque` slot) of many tiny events a stalled reader leaves.
const CDP_INGRESS_EVENT_CAPACITY: usize = 1024;
// Navigation may invalidate a frame tree while its response is in flight.
// Bound retries so a continuously navigating page cannot block the caller forever.
const MAIN_FRAME_SNAPSHOT_ATTEMPTS: usize = 8;
/// Maximum estimated retained bytes in each bounded CDP event queue.
///
/// The estimate covers dynamically retained event payloads and uses saturating
/// arithmetic. It is a queue-enforcement budget, not an exact allocator usage
/// measurement.
pub const CDP_EVENT_QUEUE_MAX_BYTES: usize = 32 * 1024 * 1024;
/// Maximum number of commands waiting for the CDP reader thread.
///
/// A bounded command queue keeps a stalled browser from retaining an
/// unbounded number of JSON messages. Callers fail fast when the queue is
/// full, so a blocked reader cannot block the TUI thread indefinitely.
const CDP_OUTBOUND_QUEUE_CAPACITY: usize = 256;
const CDP_OUTBOUND_QUEUE_MAX_BYTES: usize = 8 * 1024 * 1024;
// Include tungstenite's default 128 KiB staging buffer and frame overhead in
// addition to the largest message admitted by the outbound byte budget.
const CDP_SOCKET_WRITE_BUFFER_MAX_BYTES: usize = CDP_OUTBOUND_QUEUE_MAX_BYTES + 256 * 1024;
pub const CDP_CONNECTION_UNAVAILABLE_MESSAGE: &str =
    "browser connection unavailable; retry the command";
const CDP_OUTBOUND_QUEUE_BYTE_BUDGET_DETAIL: &str = "CDP outbound queue byte budget exceeded";
const MAX_ENCODED_FRAME_BYTES: usize = 16 * 1024 * 1024;
const MAX_DECODED_FRAME_BYTES: usize = 12 * 1024 * 1024;
const TIMESTAMPLESS_CAPTURE_INTERVAL: Duration = Duration::from_secs(1);
const SCREENCAST_CLOCK_RECOVERY_BUDGET: Duration = Duration::from_secs(1);

/// Monotonic browser-frame generation shared by CDP ingress and one surface.
///
/// Navigation events and successful capture restarts advance the generation
/// before later frames enter either bounded event queue.
#[derive(Debug, Default)]
pub struct FrameEpoch {
    current: AtomicU64,
    latest_navigation: AtomicU64,
    latest_same_document_navigation: AtomicU64,
    pointer_motion_generation: AtomicU64,
    wait_lock: Mutex<()>,
    changed: Condvar,
}

impl FrameEpoch {
    pub fn current(&self) -> u64 {
        self.current.load(Ordering::Acquire)
    }

    pub fn advance(&self) -> u64 {
        let _guard = self.wait_lock.lock().unwrap_or_else(PoisonError::into_inner);
        let epoch = self.current.fetch_add(1, Ordering::AcqRel).wrapping_add(1);
        self.changed.notify_all();
        epoch
    }

    pub fn advance_navigation(&self) -> u64 {
        let _guard = self.wait_lock.lock().unwrap_or_else(PoisonError::into_inner);
        let epoch = self.current.fetch_add(1, Ordering::AcqRel).wrapping_add(1);
        self.latest_navigation.store(epoch, Ordering::Release);
        self.changed.notify_all();
        epoch
    }

    pub fn advance_same_document(&self) -> u64 {
        let _guard = self.wait_lock.lock().unwrap_or_else(PoisonError::into_inner);
        // Odd values mark the ingress transition itself. Captured motion sees
        // the mismatch immediately, while new presses reject the unstable
        // token until the frame epoch has advanced.
        self.pointer_motion_generation.fetch_add(1, Ordering::AcqRel);
        let epoch = self.current.fetch_add(1, Ordering::AcqRel).wrapping_add(1);
        self.latest_same_document_navigation.store(epoch, Ordering::Release);
        self.pointer_motion_generation.fetch_add(1, Ordering::AcqRel);
        self.changed.notify_all();
        epoch
    }

    pub fn latest_navigation(&self) -> u64 {
        self.latest_navigation.load(Ordering::Acquire)
    }

    pub fn latest_same_document_navigation(&self) -> u64 {
        self.latest_same_document_navigation.load(Ordering::Acquire)
    }

    pub fn pointer_motion_generation(&self) -> u64 {
        self.pointer_motion_generation.load(Ordering::Acquire)
    }

    pub fn wait_until_at_least(&self, expected: u64, timeout: Duration) -> bool {
        if self.current() >= expected {
            return true;
        }
        let deadline = Instant::now() + timeout;
        let mut guard = self.wait_lock.lock().unwrap_or_else(PoisonError::into_inner);
        loop {
            if self.current() >= expected {
                return true;
            }
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return false;
            }
            let (next_guard, wait) =
                self.changed.wait_timeout(guard, remaining).unwrap_or_else(PoisonError::into_inner);
            guard = next_guard;
            if wait.timed_out() && self.current() < expected {
                return false;
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScreencastFrame {
    pub session_id: String,
    pub data_b64: String,
    pub css_width: u32,
    pub css_height: u32,
    pub image_width: u32,
    pub image_height: u32,
    pub ack_id: u64,
    pub frame_epoch: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CapturedFrame {
    pub data_b64: String,
    pub css_width: u32,
    pub css_height: u32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TargetInfo {
    pub session_id: Option<String>,
    pub target_id: String,
    pub title: String,
    pub url: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TargetCreated {
    pub target_id: String,
    pub opener_id: Option<String>,
    pub target_type: String,
    pub title: String,
    pub url: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NavigationEntry {
    pub id: u64,
    pub url: String,
    pub title: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NavigationHistory {
    pub current_index: usize,
    pub entries: Vec<NavigationEntry>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NavigationResult {
    pub error_text: Option<String>,
    pub is_download: bool,
    pub loader_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MainFrameSnapshot {
    pub frame_id: String,
    pub loader_id: String,
    pub same_document_navigation_epoch: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CdpEvent {
    ScreencastFrame(ScreencastFrame),
    ScreencastFrameCaptureRequested {
        session_id: String,
        frame_id: String,
        loader_id: String,
        request_id: u64,
        frame_epoch: u64,
        navigation_epoch: u64,
    },
    FrameNavigated {
        params: Value,
        session_id: String,
        frame_epoch: u64,
    },
    DocumentPainted {
        session_id: String,
        frame_id: String,
        loader_id: String,
        navigation_epoch: u64,
    },
    NavigatedWithinDocument {
        params: Value,
        session_id: String,
        frame_id: String,
        loader_id: String,
        frame_epoch: u64,
    },
    TargetCreated(TargetCreated),
    TargetInfoChanged(TargetInfo),
    Other {
        method: String,
        params: Value,
        session_id: Option<String>,
    },
    Closed(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CdpKeyEvent<'a> {
    pub event_type: &'a str,
    pub key: &'a str,
    pub code: &'a str,
    pub windows_virtual_key_code: u32,
    pub modifiers: u32,
    pub text: Option<&'a str>,
}

#[inline]
fn write_json_str(out: &mut Vec<u8>, value: &str) -> anyhow::Result<()> {
    let bytes = value.as_bytes();
    if bytes.iter().all(|&b| (0x20..=0x7e).contains(&b) && b != b'"' && b != b'\\') {
        out.push(b'"');
        out.extend_from_slice(bytes);
        out.push(b'"');
    } else {
        serde_json::to_writer(out, value)?;
    }
    Ok(())
}

#[inline]
fn write_json_f64(out: &mut Vec<u8>, value: f64) -> anyhow::Result<()> {
    if value.is_finite() {
        serde_json::to_writer(out, &value)?;
    } else {
        out.extend_from_slice(b"null");
    }
    Ok(())
}

fn encode_cdp_request(
    id: u64,
    method: &str,
    session_id: Option<&str>,
    capacity_hint: usize,
    write_params: impl FnOnce(&mut Vec<u8>) -> anyhow::Result<()>,
) -> anyhow::Result<String> {
    let mut buf =
        Vec::with_capacity(64 + method.len() + session_id.map_or(0, str::len) + capacity_hint);
    buf.extend_from_slice(b"{\"id\":");
    serde_json::to_writer(&mut buf, &id)?;
    buf.extend_from_slice(b",\"method\":");
    write_json_str(&mut buf, method)?;
    buf.extend_from_slice(b",\"params\":");
    write_params(&mut buf)?;
    if let Some(session_id) = session_id {
        buf.extend_from_slice(b",\"sessionId\":");
        write_json_str(&mut buf, session_id)?;
    }
    buf.push(b'}');
    Ok(String::from_utf8(buf).unwrap_or_default())
}

fn cdp_debug() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("CMUX_MUX_CDP_DEBUG").is_some())
}

#[derive(Clone)]
pub struct CdpClient {
    inner: Arc<Inner>,
}

struct Inner {
    outbound: SyncSender<Outbound>,
    outbound_bytes: AtomicU64,
    outbound_byte_budget: usize,
    pending: Mutex<HashMap<u64, PendingCall>>,
    events: Arc<EventQueue>,
    frame_epochs: Mutex<HashMap<String, FrameSession>>,
    next_id: AtomicU64,
    next_screencast_capture_request_id: AtomicU64,
    closed: AtomicBool,
    timeout: Duration,
}

struct PendingCall {
    response: Sender<Result<Value, String>>,
    frame_barrier: Option<Arc<FrameEpoch>>,
}

struct FrameSession {
    epoch: Arc<FrameEpoch>,
    main_frame_id: Option<String>,
    main_loader_id: Option<String>,
    pending_document: Option<PendingDocument>,
    screencast_barrier: Option<ScreencastBarrier>,
    pending_timestampless_capture: Option<PendingTimestamplessCapture>,
    timestampless_capture_throttle: Option<TimestamplessCaptureThrottle>,
    suppressed_timestampless_epoch: Option<u64>,
}

#[derive(Clone, Copy)]
enum ScreencastBarrier {
    Timestamp(f64),
    LoaderVerifiedCapture,
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct PendingTimestamplessCapture {
    request_id: u64,
    frame_epoch: u64,
    navigation_epoch: u64,
}

#[derive(Clone, Copy)]
struct TimestamplessCaptureThrottle {
    frame_epoch: u64,
    navigation_epoch: u64,
    retry_at: Instant,
}

struct PendingDocument {
    frame_id: String,
    loader_id: String,
    navigation_epoch: u64,
}

#[derive(Debug)]
struct MainFrameSnapshotInvalidated;

impl std::fmt::Display for MainFrameSnapshotInvalidated {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("Page.getFrameTree snapshot was invalidated by concurrent navigation")
    }
}

impl std::error::Error for MainFrameSnapshotInvalidated {}

struct EventQueue {
    state: Mutex<EventQueueState>,
}

#[derive(Default)]
struct EventQueueState {
    events: VecDeque<QueuedEvent>,
    retained_bytes: usize,
    closed: bool,
}

struct QueuedEvent {
    event: CdpEvent,
    retained_bytes: usize,
}

impl EventQueue {
    fn new() -> Self {
        Self { state: Mutex::new(EventQueueState::default()) }
    }

    fn push(&self, event: CdpEvent) -> Result<(), ()> {
        let mut state = self.lock_state();
        if state.closed {
            return Err(());
        }
        let event_bytes = event_retained_bytes(&event);
        if let Some(index) =
            state.events.iter().position(|queued| same_replaceable(&queued.event, &event))
        {
            let previous_bytes = state.events.get(index).map_or(0, |queued| queued.retained_bytes);
            let retained_bytes = state
                .retained_bytes
                .checked_sub(previous_bytes)
                .and_then(|bytes| bytes.checked_add(event_bytes))
                .ok_or(())?;
            if retained_bytes > CDP_EVENT_QUEUE_MAX_BYTES {
                return Err(());
            }
            if index + 1 == state.events.len()
                && let Some(slot) = state.events.back_mut()
            {
                *slot = QueuedEvent { event, retained_bytes: event_bytes };
            } else {
                state.events.remove(index);
                state.events.push_back(QueuedEvent { event, retained_bytes: event_bytes });
            }
            state.retained_bytes = retained_bytes;
        } else {
            let retained_bytes = state.retained_bytes.checked_add(event_bytes).ok_or(())?;
            if state.events.len() >= CDP_INGRESS_EVENT_CAPACITY
                || retained_bytes > CDP_EVENT_QUEUE_MAX_BYTES
            {
                return Err(());
            }
            state.events.push_back(QueuedEvent { event, retained_bytes: event_bytes });
            state.retained_bytes = retained_bytes;
        }
        Ok(())
    }

    fn drain_into(&self, output: &SyncSender<CdpEvent>) -> Result<(), ()> {
        let mut state = self.lock_state();
        while let Some(queued) = state.events.pop_front() {
            state.retained_bytes = state.retained_bytes.saturating_sub(queued.retained_bytes);
            match output.try_send(queued.event) {
                Ok(()) => {}
                Err(TrySendError::Full(event)) => {
                    state.retained_bytes =
                        state.retained_bytes.saturating_add(queued.retained_bytes);
                    state
                        .events
                        .push_front(QueuedEvent { event, retained_bytes: queued.retained_bytes });
                    return Ok(());
                }
                Err(TrySendError::Disconnected(_)) => return Err(()),
            }
        }
        Ok(())
    }

    fn close(&self, reason: &str) {
        let mut state = self.lock_state();
        if state.closed {
            return;
        }
        state.events.clear();
        let event = CdpEvent::Closed(reason.to_string());
        let retained_bytes = event_retained_bytes(&event);
        state.retained_bytes = retained_bytes;
        state.events.push_back(QueuedEvent { event, retained_bytes });
        state.closed = true;
    }
}

fn same_replaceable(queued: &CdpEvent, incoming: &CdpEvent) -> bool {
    match (queued, incoming) {
        (CdpEvent::ScreencastFrame(queued), CdpEvent::ScreencastFrame(incoming)) => {
            queued.session_id == incoming.session_id
        }
        (
            CdpEvent::ScreencastFrameCaptureRequested { session_id: queued, .. },
            CdpEvent::ScreencastFrameCaptureRequested { session_id: incoming, .. },
        ) => queued == incoming,
        (CdpEvent::TargetInfoChanged(queued), CdpEvent::TargetInfoChanged(incoming)) => {
            queued.target_id == incoming.target_id
        }
        _ => false,
    }
}

/// Estimates the bytes retained by a CDP event for bounded-queue accounting.
///
/// The result includes dynamically owned strings and JSON data, plus the frame
/// container size, using saturating arithmetic. Callers should compare it with
/// [`CDP_EVENT_QUEUE_MAX_BYTES`], not treat it as exact allocator usage.
pub fn event_retained_bytes(event: &CdpEvent) -> usize {
    match event {
        CdpEvent::ScreencastFrame(frame) => frame
            .data_b64
            .len()
            .saturating_add(frame.session_id.len())
            .saturating_add(size_of::<ScreencastFrame>()),
        CdpEvent::ScreencastFrameCaptureRequested { session_id, frame_id, loader_id, .. } => {
            session_id
                .len()
                .saturating_add(frame_id.len())
                .saturating_add(loader_id.len())
                .saturating_add(size_of::<u64>().saturating_mul(3))
        }
        CdpEvent::FrameNavigated { params, session_id, .. } => session_id
            .len()
            .saturating_add(json_retained_bytes(params))
            .saturating_add(size_of::<u64>()),
        CdpEvent::DocumentPainted { session_id, frame_id, loader_id, .. } => session_id
            .len()
            .saturating_add(frame_id.len())
            .saturating_add(loader_id.len())
            .saturating_add(size_of::<u64>()),
        CdpEvent::NavigatedWithinDocument { params, session_id, frame_id, loader_id, .. } => {
            session_id
                .len()
                .saturating_add(frame_id.len())
                .saturating_add(loader_id.len())
                .saturating_add(json_retained_bytes(params))
                .saturating_add(size_of::<u64>())
        }
        CdpEvent::TargetCreated(target) => target
            .target_id
            .len()
            .saturating_add(target.opener_id.as_ref().map_or(0, String::len))
            .saturating_add(target.target_type.len())
            .saturating_add(target.title.len())
            .saturating_add(target.url.len()),
        CdpEvent::TargetInfoChanged(info) => info
            .session_id
            .as_ref()
            .map_or(0, String::len)
            .saturating_add(info.target_id.len())
            .saturating_add(info.title.len())
            .saturating_add(info.url.len()),
        CdpEvent::Other { method, params, session_id } => method
            .len()
            .saturating_add(json_retained_bytes(params))
            .saturating_add(session_id.as_ref().map_or(0, String::len)),
        CdpEvent::Closed(reason) => reason.len(),
    }
}

fn json_retained_bytes(value: &Value) -> usize {
    let base = size_of::<Value>();
    match value {
        Value::Null | Value::Bool(_) | Value::Number(_) => base,
        Value::String(value) => base.saturating_add(value.capacity()),
        Value::Array(values) => values.iter().fold(
            base.saturating_add(values.capacity().saturating_mul(size_of::<Value>())),
            |bytes, value| bytes.saturating_add(json_retained_bytes(value)),
        ),
        Value::Object(values) => values.iter().fold(base, |bytes, (key, value)| {
            bytes
                .saturating_add(size_of::<String>())
                .saturating_add(size_of::<Value>())
                .saturating_add(key.capacity())
                .saturating_add(json_retained_bytes(value))
        }),
    }
}

impl Drop for Inner {
    fn drop(&mut self) {
        self.events.close("CDP client dropped");
    }
}

enum Outbound {
    Message(String),
    Flush(Sender<()>),
}

impl CdpClient {
    pub fn connect(web_socket_url: &str, events: SyncSender<CdpEvent>) -> anyhow::Result<Self> {
        Self::connect_with_bearer(web_socket_url, None, events)
    }

    pub fn connect_with_bearer(
        web_socket_url: &str,
        bearer_token: Option<&str>,
        events: SyncSender<CdpEvent>,
    ) -> anyhow::Result<Self> {
        let endpoint = WsEndpoint::parse(web_socket_url)?;
        let mut addrs = (endpoint.host.as_str(), endpoint.port).to_socket_addrs()?;
        let addr = addrs.next().ok_or_else(|| {
            anyhow::anyhow!("no socket address for {}:{}", endpoint.host, endpoint.port)
        })?;
        let stream = TcpStream::connect_timeout(&addr, Duration::from_secs(5))?;
        stream.set_nodelay(true)?;
        stream.set_read_timeout(Some(Duration::from_secs(5)))?;
        stream.set_write_timeout(Some(Duration::from_secs(5)))?;
        let mut request = web_socket_url.into_client_request()?;
        if let Some(token) = bearer_token {
            let value = HeaderValue::from_str(&format!("Bearer {token}"))
                .map_err(|error| anyhow::anyhow!("invalid CDP bearer token: {error}"))?;
            request.headers_mut().insert(AUTHORIZATION, value);
        }
        let (ws, _) = client::client_with_config(request, stream, Some(cdp_websocket_config()))?;
        // The reader thread owns the socket and drains queued outbound
        // writes before each read poll. A message enqueued just after a
        // read starts can wait for this window, but writers never contend
        // on the socket itself.
        ws.get_ref().set_read_timeout(Some(Duration::from_millis(20)))?;
        ws.get_ref().set_write_timeout(Some(Duration::from_secs(5)))?;
        let (outbound_tx, outbound_rx) = bounded_channel(CDP_OUTBOUND_QUEUE_CAPACITY);
        let event_queue = Arc::new(EventQueue::new());
        let client = CdpClient {
            inner: Arc::new(Inner {
                outbound: outbound_tx,
                outbound_bytes: AtomicU64::new(0),
                outbound_byte_budget: CDP_OUTBOUND_QUEUE_MAX_BYTES,
                pending: Mutex::new(HashMap::new()),
                events: event_queue,
                frame_epochs: Mutex::new(HashMap::new()),
                next_id: AtomicU64::new(1),
                next_screencast_capture_request_id: AtomicU64::new(1),
                closed: AtomicBool::new(false),
                timeout: Duration::from_secs(30),
            }),
        };
        client.spawn_reader(ws, outbound_rx, events)?;
        Ok(client)
    }

    fn spawn_reader(
        &self,
        ws: WebSocket<TcpStream>,
        outbound: Receiver<Outbound>,
        event_output: SyncSender<CdpEvent>,
    ) -> anyhow::Result<()> {
        let weak = Arc::downgrade(&self.inner);
        std::thread::Builder::new().name("cmux-tui-cdp-reader".into()).spawn(move || {
            reader_loop(&weak, ws, &outbound, &event_output);
        })?;
        Ok(())
    }

    /// JSON-RPC call. Page-scoped commands pass a flat-session
    /// `session_id`, which is emitted as the top-level CDP `sessionId`.
    pub fn call(
        &self,
        method: &str,
        params: Value,
        session_id: Option<&str>,
    ) -> anyhow::Result<Value> {
        self.call_inner(method, params, session_id, None, None)
    }

    fn call_before(
        &self,
        method: &str,
        params: Value,
        session_id: Option<&str>,
        deadline: Instant,
    ) -> anyhow::Result<Value> {
        self.call_inner(method, params, session_id, None, Some(deadline))
    }

    fn call_with_frame_barrier(
        &self,
        method: &str,
        params: Value,
        session_id: &str,
        frame_barrier: Arc<FrameEpoch>,
    ) -> anyhow::Result<Value> {
        self.call_inner(method, params, Some(session_id), Some(frame_barrier), None)
    }

    fn call_with_frame_barrier_before(
        &self,
        method: &str,
        params: Value,
        session_id: &str,
        frame_barrier: Arc<FrameEpoch>,
        deadline: Instant,
    ) -> anyhow::Result<Value> {
        self.call_inner(method, params, Some(session_id), Some(frame_barrier), Some(deadline))
    }

    fn call_inner(
        &self,
        method: &str,
        params: Value,
        session_id: Option<&str>,
        frame_barrier: Option<Arc<FrameEpoch>>,
        deadline: Option<Instant>,
    ) -> anyhow::Result<Value> {
        self.call_with_params(method, session_id, frame_barrier, deadline, 64, |buf| {
            serde_json::to_writer(buf, &params)?;
            Ok(())
        })
    }

    fn call_with_params(
        &self,
        method: &str,
        session_id: Option<&str>,
        frame_barrier: Option<Arc<FrameEpoch>>,
        deadline: Option<Instant>,
        params_hint: usize,
        write_params: impl FnOnce(&mut Vec<u8>) -> anyhow::Result<()>,
    ) -> anyhow::Result<Value> {
        let timeout = match deadline {
            Some(deadline) => {
                let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                    anyhow::bail!("CDP call {method} timed out");
                };
                self.inner.timeout.min(remaining)
            }
            None => self.inner.timeout,
        };
        if timeout.is_zero() {
            anyhow::bail!("CDP call {method} timed out");
        }
        let id = self.inner.next_id.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = channel();
        pending_calls(&self.inner).insert(id, PendingCall { response: tx, frame_barrier });

        let text = match encode_cdp_request(id, method, session_id, params_hint, write_params) {
            Ok(text) => text,
            Err(e) => {
                pending_calls(&self.inner).remove(&id);
                return Err(e);
            }
        };
        if let Err(e) = self.send_text(text) {
            pending_calls(&self.inner).remove(&id);
            return Err(e);
        }

        match rx.recv_timeout(timeout) {
            Ok(Ok(value)) => Ok(value),
            Ok(Err(e)) => anyhow::bail!("{e}"),
            Err(_) => {
                pending_calls(&self.inner).remove(&id);
                anyhow::bail!("CDP call {method} timed out")
            }
        }
    }

    pub fn register_frame_epoch(&self, session_id: &str, frame_epoch: Arc<FrameEpoch>) {
        let Some(mut frame_sessions) = frame_sessions(&self.inner) else { return };
        frame_sessions.insert(
            session_id.to_string(),
            FrameSession {
                epoch: frame_epoch,
                main_frame_id: None,
                main_loader_id: None,
                pending_document: None,
                screencast_barrier: None,
                pending_timestampless_capture: None,
                timestampless_capture_throttle: None,
                suppressed_timestampless_epoch: None,
            },
        );
    }

    pub fn unregister_frame_epoch(&self, session_id: &str) {
        frame_sessions(&self.inner).map(|mut sessions| sessions.remove(session_id));
    }

    pub fn set_discover_targets(&self, discover: bool) -> anyhow::Result<()> {
        self.call("Target.setDiscoverTargets", json!({ "discover": discover }), None).map(|_| ())
    }

    pub fn browser_version(&self) -> anyhow::Result<String> {
        let result = self.call("Browser.getVersion", json!({}), None)?;
        result
            .get("userAgent")
            .and_then(|value| value.as_str())
            .map(str::to_string)
            .ok_or_else(|| anyhow::anyhow!("Browser.getVersion response missing userAgent"))
    }

    pub fn create_target(&self, url: &str) -> anyhow::Result<String> {
        let result = self.call("Target.createTarget", json!({ "url": url }), None)?;
        result
            .get("targetId")
            .and_then(|v| v.as_str())
            .map(str::to_string)
            .ok_or_else(|| anyhow::anyhow!("Target.createTarget response missing targetId"))
    }

    pub fn attach_to_target(&self, target_id: &str) -> anyhow::Result<String> {
        let result = self.call(
            "Target.attachToTarget",
            json!({ "targetId": target_id, "flatten": true }),
            None,
        )?;
        result
            .get("sessionId")
            .and_then(|v| v.as_str())
            .map(str::to_string)
            .ok_or_else(|| anyhow::anyhow!("Target.attachToTarget response missing sessionId"))
    }

    pub fn close_target(&self, target_id: &str) -> anyhow::Result<()> {
        self.call("Target.closeTarget", json!({ "targetId": target_id }), None).map(|_| ())
    }

    pub fn close_target_detached(&self, target_id: &str) -> anyhow::Result<()> {
        let id = self.inner.next_id.fetch_add(1, Ordering::Relaxed);
        let msg = json!({
            "id": id,
            "method": "Target.closeTarget",
            "params": { "targetId": target_id },
        });
        self.send_value(&msg)
    }

    /// Release one flattened target session without closing the page it
    /// belongs to. Provider-owned browser tabs outlive cmux-tui renderers, so
    /// their teardown must detach instead of sending `Target.closeTarget`.
    pub fn detach_from_target_detached(&self, session_id: &str) -> anyhow::Result<()> {
        let id = self.inner.next_id.fetch_add(1, Ordering::Relaxed);
        let msg = json!({
            "id": id,
            "method": "Target.detachFromTarget",
            "params": { "sessionId": session_id },
        });
        self.send_value(&msg)
    }

    /// Wait until every command queued before this call has been written to
    /// the socket. Responses remain asynchronous.
    pub fn flush_outbound(&self, timeout: Duration) -> anyhow::Result<()> {
        if self.inner.closed.load(Ordering::Acquire) {
            anyhow::bail!("CDP connection is closed");
        }
        let (tx, rx) = channel();
        self.inner.outbound.try_send(Outbound::Flush(tx)).map_err(outbound_send_error)?;
        rx.recv_timeout(timeout).map_err(|_| anyhow::anyhow!("timed out flushing CDP commands"))
    }

    pub fn page_enable(&self, session_id: &str) -> anyhow::Result<()> {
        self.call("Page.enable", json!({}), Some(session_id)).map(|_| ())
    }

    pub fn set_lifecycle_events_enabled(&self, session_id: &str) -> anyhow::Result<()> {
        self.call("Page.setLifecycleEventsEnabled", json!({ "enabled": true }), Some(session_id))
            .map(|_| ())
    }

    pub fn seed_main_frame(&self, session_id: &str) -> anyhow::Result<()> {
        self.snapshot_main_frame_with_retry(session_id).map(|_| ())
    }

    pub fn snapshot_main_frame_with_retry(
        &self,
        session_id: &str,
    ) -> anyhow::Result<MainFrameSnapshot> {
        let mut remaining_attempts = MAIN_FRAME_SNAPSHOT_ATTEMPTS;
        loop {
            match self.snapshot_main_frame(session_id) {
                Ok(snapshot) => return Ok(snapshot),
                Err(error)
                    if error.is::<MainFrameSnapshotInvalidated>() && remaining_attempts > 1 =>
                {
                    remaining_attempts -= 1;
                }
                Err(error) => return Err(error),
            }
        }
    }

    pub fn snapshot_main_frame(&self, session_id: &str) -> anyhow::Result<MainFrameSnapshot> {
        let (frame_epoch, observed_epoch, observed_same_document_navigation_epoch) = {
            let frame_epochs = frame_sessions(&self.inner).ok_or_else(frame_state_error)?;
            let frame_session = frame_epochs.get(session_id).ok_or_else(|| {
                anyhow::anyhow!("missing frame epoch for CDP session {session_id}")
            })?;
            (
                frame_session.epoch.clone(),
                frame_session.epoch.current(),
                frame_session.epoch.latest_same_document_navigation(),
            )
        };
        let result = self.call("Page.getFrameTree", json!({}), Some(session_id))?;
        let frame = result
            .get("frameTree")
            .and_then(|frame_tree| frame_tree.get("frame"))
            .ok_or_else(|| anyhow::anyhow!("Page.getFrameTree response missing root frame"))?;
        let frame_id = frame
            .get("id")
            .and_then(|value| value.as_str())
            .ok_or_else(|| anyhow::anyhow!("Page.getFrameTree root frame missing id"))?;
        let loader_id = frame
            .get("loaderId")
            .and_then(Value::as_str)
            .ok_or_else(|| anyhow::anyhow!("Page.getFrameTree root frame missing loaderId"))?;
        if !commit_main_frame_snapshot(
            &self.inner,
            session_id,
            &frame_epoch,
            observed_epoch,
            frame_id,
            loader_id,
        ) {
            return Err(MainFrameSnapshotInvalidated.into());
        }
        Ok(MainFrameSnapshot {
            frame_id: frame_id.to_string(),
            loader_id: loader_id.to_string(),
            same_document_navigation_epoch: observed_same_document_navigation_epoch,
        })
    }

    pub fn set_user_agent(&self, session_id: &str, user_agent: &str) -> anyhow::Result<()> {
        self.call(
            "Emulation.setUserAgentOverride",
            json!({ "userAgent": user_agent }),
            Some(session_id),
        )
        .map(|_| ())
    }

    pub fn start_screencast(
        &self,
        session_id: &str,
        max_width: u32,
        max_height: u32,
    ) -> anyhow::Result<()> {
        self.call(
            "Page.startScreencast",
            json!({
                "format": "png",
                "maxWidth": max_width,
                "maxHeight": max_height,
                "everyNthFrame": 1,
            }),
            Some(session_id),
        )
        .map(|_| ())
    }

    pub fn start_screencast_with_frame_barrier(
        &self,
        session_id: &str,
        max_width: u32,
        max_height: u32,
    ) -> anyhow::Result<u64> {
        self.start_screencast_with_frame_barrier_deadline(session_id, max_width, max_height, None)
    }

    pub fn start_screencast_with_frame_barrier_before(
        &self,
        session_id: &str,
        max_width: u32,
        max_height: u32,
        deadline: Instant,
    ) -> anyhow::Result<u64> {
        self.start_screencast_with_frame_barrier_deadline(
            session_id,
            max_width,
            max_height,
            Some(deadline),
        )
    }

    fn start_screencast_with_frame_barrier_deadline(
        &self,
        session_id: &str,
        max_width: u32,
        max_height: u32,
        deadline: Option<Instant>,
    ) -> anyhow::Result<u64> {
        let (frame_epoch, main_frame_id) = {
            let frame_sessions = frame_sessions(&self.inner).ok_or_else(frame_state_error)?;
            let frame_session = frame_sessions.get(session_id).ok_or_else(|| {
                anyhow::anyhow!("missing frame epoch for CDP session {session_id}")
            })?;
            let main_frame_id = frame_session.main_frame_id.clone().ok_or_else(|| {
                anyhow::anyhow!("missing main frame for CDP session {session_id}")
            })?;
            (frame_session.epoch.clone(), main_frame_id)
        };
        let screencast_barrier = self
            .chrome_wall_time_upper_bound(session_id, &main_frame_id, deadline)
            .map_or(ScreencastBarrier::LoaderVerifiedCapture, ScreencastBarrier::Timestamp);
        {
            let mut frame_sessions = frame_sessions(&self.inner).ok_or_else(frame_state_error)?;
            let frame_session = frame_sessions.get_mut(session_id).ok_or_else(|| {
                anyhow::anyhow!("missing frame epoch for CDP session {session_id}")
            })?;
            if !Arc::ptr_eq(&frame_session.epoch, &frame_epoch)
                || frame_session.main_frame_id.as_deref() != Some(main_frame_id.as_str())
            {
                anyhow::bail!(
                    "main frame changed while establishing screencast barrier for {session_id}"
                );
            }
            // Chromium records this timestamp when pixels enter the screencast
            // pipeline, before asynchronous encoding. A frame captured before
            // stopScreencast may otherwise be emitted after this restart with
            // the new Chromium session id.
            // When JavaScript execution is unavailable, streamed timestamps
            // have no trustworthy cutoff. Keep the stream alive and verify
            // its pixels through the bounded loader-bracketed capture path.
            frame_session.screencast_barrier = Some(screencast_barrier);
            frame_session.pending_timestampless_capture = None;
            frame_session.timestampless_capture_throttle = None;
            frame_session.suppressed_timestampless_epoch = None;
        }
        let params = json!({
            "format": "png",
            "maxWidth": max_width,
            "maxHeight": max_height,
            "everyNthFrame": 1,
        });
        match deadline {
            Some(deadline) => self.call_with_frame_barrier_before(
                "Page.startScreencast",
                params,
                session_id,
                frame_epoch.clone(),
                deadline,
            )?,
            None => self.call_with_frame_barrier(
                "Page.startScreencast",
                params,
                session_id,
                frame_epoch.clone(),
            )?,
        };
        Ok(frame_epoch.current())
    }

    /// Complete one loader-verified recovery request and restore timestamp
    /// admission when Chrome's wall clock is available again.
    pub fn settle_timestampless_screencast_capture(
        &self,
        session_id: &str,
        request_id: u64,
        frame_epoch: u64,
        navigation_epoch: u64,
    ) -> bool {
        let expected = PendingTimestamplessCapture { request_id, frame_epoch, navigation_epoch };
        let recovery_frame = {
            let Some(frame_sessions) = frame_sessions(&self.inner) else { return false };
            let Some(frame_session) = frame_sessions.get(session_id) else {
                return false;
            };
            if frame_session.epoch.current() != frame_epoch
                || frame_session.pending_timestampless_capture != Some(expected)
            {
                return false;
            }
            matches!(
                frame_session.screencast_barrier,
                Some(ScreencastBarrier::LoaderVerifiedCapture)
            )
            .then(|| frame_session.main_frame_id.clone())
            .flatten()
        };
        let recovered_barrier = recovery_frame.and_then(|frame_id| {
            self.chrome_wall_time_upper_bound(
                session_id,
                &frame_id,
                Some(Instant::now() + SCREENCAST_CLOCK_RECOVERY_BUDGET),
            )
            .ok()
            .map(ScreencastBarrier::Timestamp)
        });
        let Some(mut frame_sessions) = frame_sessions(&self.inner) else { return false };
        let Some(frame_session) = frame_sessions.get_mut(session_id) else {
            return false;
        };
        if frame_session.epoch.current() != frame_epoch
            || frame_session.pending_timestampless_capture != Some(expected)
        {
            return false;
        }
        frame_session.pending_timestampless_capture = None;
        if let Some(barrier) = recovered_barrier {
            frame_session.screencast_barrier = Some(barrier);
            frame_session.timestampless_capture_throttle = None;
            frame_session.suppressed_timestampless_epoch = None;
        }
        true
    }

    /// Release a recovery request without treating cancellation or
    /// displacement as loader verification.
    pub fn cancel_timestampless_screencast_capture(
        &self,
        session_id: &str,
        request_id: u64,
        frame_epoch: u64,
        navigation_epoch: u64,
    ) -> bool {
        let Some(mut frame_sessions) = frame_sessions(&self.inner) else { return false };
        let Some(frame_session) = frame_sessions.get_mut(session_id) else {
            return false;
        };
        let expected = PendingTimestamplessCapture { request_id, frame_epoch, navigation_epoch };
        if frame_session.epoch.current() != frame_epoch
            || frame_session.pending_timestampless_capture != Some(expected)
        {
            return false;
        }
        frame_session.pending_timestampless_capture = None;
        true
    }

    /// Reject timestamp-less screencast frames only when the failed capture
    /// still owns recovery for this exact stream and navigation generation.
    pub fn suppress_timestampless_screencast_capture(
        &self,
        session_id: &str,
        request_id: u64,
        frame_epoch: u64,
        navigation_epoch: u64,
    ) -> bool {
        let Some(mut frame_sessions) = frame_sessions(&self.inner) else { return false };
        let Some(frame_session) = frame_sessions.get_mut(session_id) else {
            return false;
        };
        let expected = PendingTimestamplessCapture { request_id, frame_epoch, navigation_epoch };
        if frame_session.epoch.current() != frame_epoch
            || frame_session.pending_timestampless_capture != Some(expected)
        {
            return false;
        }
        frame_session.pending_timestampless_capture = None;
        frame_session.suppressed_timestampless_epoch = Some(frame_epoch);
        true
    }

    fn chrome_wall_time_upper_bound(
        &self,
        session_id: &str,
        frame_id: &str,
        deadline: Option<Instant>,
    ) -> anyhow::Result<f64> {
        let world_params = json!({
            "frameId": frame_id,
            "worldName": "cmux-screencast-barrier",
            "grantUniversalAccess": false,
        });
        let world = match deadline {
            Some(deadline) => self.call_before(
                "Page.createIsolatedWorld",
                world_params,
                Some(session_id),
                deadline,
            )?,
            None => self.call("Page.createIsolatedWorld", world_params, Some(session_id))?,
        };
        let context_id =
            world.get("executionContextId").and_then(Value::as_u64).ok_or_else(|| {
                anyhow::anyhow!("Page.createIsolatedWorld response missing executionContextId")
            })?;
        let evaluate_params = json!({
            "expression": "globalThis.Date.now()",
            "contextId": context_id,
            "returnByValue": true,
            "silent": true,
        });
        let evaluated = match deadline {
            Some(deadline) => {
                self.call_before("Runtime.evaluate", evaluate_params, Some(session_id), deadline)?
            }
            None => self.call("Runtime.evaluate", evaluate_params, Some(session_id))?,
        };
        if evaluated.get("exceptionDetails").is_some() {
            anyhow::bail!("Runtime.evaluate failed while reading Chrome wall time");
        }
        let milliseconds = evaluated
            .get("result")
            .and_then(|result| result.get("value"))
            .and_then(Value::as_f64)
            .filter(|value| value.is_finite() && *value >= 0.0)
            .ok_or_else(|| {
                anyhow::anyhow!("Runtime.evaluate returned an invalid Chrome wall time")
            })?;
        // Date.now() has millisecond resolution. Adding one millisecond makes
        // this an upper bound on the evaluation instant, so no pre-stop
        // capture can slip through a truncated value. A first post-start
        // capture inside this millisecond may be skipped; later frames pass.
        Ok(milliseconds / 1_000.0 + 0.001)
    }

    pub fn stop_screencast(&self, session_id: &str) -> anyhow::Result<()> {
        self.call("Page.stopScreencast", json!({}), Some(session_id)).map(|_| ())
    }

    pub fn stop_screencast_before(
        &self,
        session_id: &str,
        deadline: Instant,
    ) -> anyhow::Result<()> {
        self.call_before("Page.stopScreencast", json!({}), Some(session_id), deadline).map(|_| ())
    }

    /// Capture the presented viewport only while the main frame remains
    /// attached to `loader_id`. The before/after checks make the returned
    /// pixels document authority instead of inferring identity from event
    /// arrival order.
    pub fn capture_main_frame_for_loader(
        &self,
        session_id: &str,
        frame_id: &str,
        loader_id: &str,
    ) -> anyhow::Result<CapturedFrame> {
        self.capture_main_frame_for_loader_deadline(session_id, frame_id, loader_id, None)
    }

    pub fn capture_main_frame_for_loader_before(
        &self,
        session_id: &str,
        frame_id: &str,
        loader_id: &str,
        deadline: Instant,
    ) -> anyhow::Result<CapturedFrame> {
        self.capture_main_frame_for_loader_deadline(session_id, frame_id, loader_id, Some(deadline))
    }

    fn capture_main_frame_for_loader_deadline(
        &self,
        session_id: &str,
        frame_id: &str,
        loader_id: &str,
        deadline: Option<Instant>,
    ) -> anyhow::Result<CapturedFrame> {
        self.require_main_frame_loader(session_id, frame_id, loader_id, deadline)?;
        let params = json!({
            "format": "png",
            "fromSurface": true,
            "captureBeyondViewport": false,
        });
        let mut result = match deadline {
            Some(deadline) => {
                self.call_before("Page.captureScreenshot", params, Some(session_id), deadline)?
            }
            None => self.call("Page.captureScreenshot", params, Some(session_id))?,
        };
        self.require_main_frame_loader(session_id, frame_id, loader_id, deadline)?;
        let Some(Value::String(data_b64)) =
            result.as_object_mut().and_then(|object| object.remove("data"))
        else {
            anyhow::bail!("Page.captureScreenshot response missing data");
        };
        let decoded_len = canonical_base64_decoded_len(&data_b64)
            .ok_or_else(|| anyhow::anyhow!("Page.captureScreenshot returned invalid base64"))?;
        if data_b64.len() > MAX_ENCODED_FRAME_BYTES || decoded_len > MAX_DECODED_FRAME_BYTES {
            anyhow::bail!("Page.captureScreenshot returned an oversized frame");
        }
        let (css_width, css_height) = png_dimensions(&data_b64)
            .ok_or_else(|| anyhow::anyhow!("Page.captureScreenshot returned an invalid PNG"))?;
        Ok(CapturedFrame { data_b64, css_width, css_height })
    }

    fn require_main_frame_loader(
        &self,
        session_id: &str,
        expected_frame_id: &str,
        expected_loader_id: &str,
        deadline: Option<Instant>,
    ) -> anyhow::Result<()> {
        let result = match deadline {
            Some(deadline) => {
                self.call_before("Page.getFrameTree", json!({}), Some(session_id), deadline)?
            }
            None => self.call("Page.getFrameTree", json!({}), Some(session_id))?,
        };
        let frame = result
            .get("frameTree")
            .and_then(|tree| tree.get("frame"))
            .ok_or_else(|| anyhow::anyhow!("Page.getFrameTree response missing root frame"))?;
        let frame_id = frame.get("id").and_then(Value::as_str).unwrap_or_default();
        let loader_id = frame.get("loaderId").and_then(Value::as_str).unwrap_or_default();
        if frame_id != expected_frame_id || loader_id != expected_loader_id {
            anyhow::bail!(
                "main document changed while authorizing captured pixels \
                 (expected frame {expected_frame_id} loader {expected_loader_id})"
            );
        }
        Ok(())
    }

    pub fn navigate(&self, session_id: &str, url: &str) -> anyhow::Result<NavigationResult> {
        let result = self.call("Page.navigate", json!({ "url": url }), Some(session_id))?;
        let error_text = result
            .get("errorText")
            .and_then(|value| value.as_str())
            .filter(|error| !error.is_empty())
            .map(ToOwned::to_owned);
        let is_download = result.get("isDownload").and_then(Value::as_bool).unwrap_or(false);
        let loader_id = result
            .get("loaderId")
            .and_then(Value::as_str)
            .filter(|loader_id| !loader_id.is_empty())
            .map(ToOwned::to_owned);
        Ok(NavigationResult { error_text, is_download, loader_id })
    }

    pub fn stop_loading(&self, session_id: &str) -> anyhow::Result<()> {
        self.call("Page.stopLoading", json!({}), Some(session_id)).map(|_| ())
    }

    pub fn navigation_history(&self, session_id: &str) -> anyhow::Result<NavigationHistory> {
        let result = self.call("Page.getNavigationHistory", json!({}), Some(session_id))?;
        let current_index = result
            .get("currentIndex")
            .and_then(|v| v.as_u64())
            .ok_or_else(|| anyhow::anyhow!("Page.getNavigationHistory missing currentIndex"))?
            as usize;
        let entries = result
            .get("entries")
            .and_then(|v| v.as_array())
            .ok_or_else(|| anyhow::anyhow!("Page.getNavigationHistory missing entries"))?
            .iter()
            .filter_map(|entry| {
                Some(NavigationEntry {
                    id: entry.get("id")?.as_u64()?,
                    url: entry.get("url").and_then(|v| v.as_str()).unwrap_or_default().to_string(),
                    title: entry
                        .get("title")
                        .and_then(|v| v.as_str())
                        .unwrap_or_default()
                        .to_string(),
                })
            })
            .collect();
        Ok(NavigationHistory { current_index, entries })
    }

    pub fn navigate_to_history_entry(&self, session_id: &str, entry_id: u64) -> anyhow::Result<()> {
        self.call("Page.navigateToHistoryEntry", json!({ "entryId": entry_id }), Some(session_id))
            .map(|_| ())
    }

    pub fn reload(&self, session_id: &str) -> anyhow::Result<()> {
        self.call("Page.reload", json!({}), Some(session_id)).map(|_| ())
    }

    pub fn activate_target(&self, target_id: &str, session_id: &str) -> anyhow::Result<()> {
        self.call("Target.activateTarget", json!({ "targetId": target_id }), None)?;
        let _ = self.call("Page.bringToFront", json!({}), Some(session_id));
        Ok(())
    }

    pub fn handle_javascript_dialog(&self, session_id: &str, accept: bool) -> anyhow::Result<()> {
        self.call("Page.handleJavaScriptDialog", json!({ "accept": accept }), Some(session_id))
            .map(|_| ())
    }

    /// [`Self::handle_javascript_dialog`] without waiting for the answer: an
    /// event handler must never wait on a CDP reply.
    pub fn handle_javascript_dialog_detached(
        &self,
        session_id: &str,
        accept: bool,
    ) -> anyhow::Result<()> {
        let id = self.inner.next_id.fetch_add(1, Ordering::Relaxed);
        let msg = json!({
            "id": id,
            "method": "Page.handleJavaScriptDialog",
            "params": { "accept": accept },
            "sessionId": session_id,
        });
        self.send_value(&msg)
    }

    pub fn set_device_metrics(
        &self,
        session_id: &str,
        width: u32,
        height: u32,
    ) -> anyhow::Result<()> {
        let width = width.max(1);
        let height = height.max(1);
        self.call_with_params(
            "Emulation.setDeviceMetricsOverride",
            Some(session_id),
            None,
            None,
            72,
            |buf| {
                buf.extend_from_slice(b"{\"deviceScaleFactor\":1,\"height\":");
                serde_json::to_writer(&mut *buf, &height)?;
                buf.extend_from_slice(b",\"mobile\":false,\"width\":");
                serde_json::to_writer(&mut *buf, &width)?;
                buf.push(b'}');
                Ok(())
            },
        )
        .map(|_| ())
    }

    pub fn dispatch_mouse_event(
        &self,
        session_id: &str,
        event_type: &str,
        x: f64,
        y: f64,
        button: Option<&str>,
        click_count: Option<u32>,
    ) -> anyhow::Result<()> {
        self.call_with_params("Input.dispatchMouseEvent", Some(session_id), None, None, 96, |buf| {
            buf.push(b'{');
            if let Some(button) = button {
                buf.extend_from_slice(b"\"button\":");
                write_json_str(buf, button)?;
                buf.push(b',');
            }
            if let Some(click_count) = click_count {
                buf.extend_from_slice(b"\"clickCount\":");
                serde_json::to_writer(&mut *buf, &click_count)?;
                buf.push(b',');
            }
            buf.extend_from_slice(b"\"type\":");
            write_json_str(buf, event_type)?;
            buf.extend_from_slice(b",\"x\":");
            write_json_f64(buf, x)?;
            buf.extend_from_slice(b",\"y\":");
            write_json_f64(buf, y)?;
            buf.push(b'}');
            Ok(())
        })
        .map(|_| ())
    }

    pub fn dispatch_wheel(
        &self,
        session_id: &str,
        x: f64,
        y: f64,
        delta_x: f64,
        delta_y: f64,
    ) -> anyhow::Result<()> {
        self.call_with_params("Input.dispatchMouseEvent", Some(session_id), None, None, 96, |buf| {
            buf.extend_from_slice(b"{\"deltaX\":");
            write_json_f64(buf, delta_x)?;
            buf.extend_from_slice(b",\"deltaY\":");
            write_json_f64(buf, delta_y)?;
            buf.extend_from_slice(b",\"type\":\"mouseWheel\",\"x\":");
            write_json_f64(buf, x)?;
            buf.extend_from_slice(b",\"y\":");
            write_json_f64(buf, y)?;
            buf.push(b'}');
            Ok(())
        })
        .map(|_| ())
    }

    pub fn dispatch_key_event(
        &self,
        session_id: &str,
        event: CdpKeyEvent<'_>,
    ) -> anyhow::Result<()> {
        self.call_with_params("Input.dispatchKeyEvent", Some(session_id), None, None, 128, |buf| {
            buf.push(b'{');
            if !event.code.is_empty() {
                buf.extend_from_slice(b"\"code\":");
                write_json_str(buf, event.code)?;
                buf.push(b',');
            }
            buf.extend_from_slice(b"\"key\":");
            write_json_str(buf, event.key)?;
            buf.extend_from_slice(b",\"modifiers\":");
            serde_json::to_writer(&mut *buf, &event.modifiers)?;
            if event.windows_virtual_key_code != 0 {
                buf.extend_from_slice(b",\"nativeVirtualKeyCode\":");
                serde_json::to_writer(&mut *buf, &event.windows_virtual_key_code)?;
            }
            if let Some(text) = event.text {
                buf.extend_from_slice(b",\"text\":");
                write_json_str(buf, text)?;
            }
            buf.extend_from_slice(b",\"type\":");
            write_json_str(buf, event.event_type)?;
            if let Some(text) = event.text {
                buf.extend_from_slice(b",\"unmodifiedText\":");
                write_json_str(buf, text)?;
            }
            if event.windows_virtual_key_code != 0 {
                buf.extend_from_slice(b",\"windowsVirtualKeyCode\":");
                serde_json::to_writer(&mut *buf, &event.windows_virtual_key_code)?;
            }
            buf.push(b'}');
            Ok(())
        })
        .map(|_| ())
    }

    pub fn insert_text(&self, session_id: &str, text: &str) -> anyhow::Result<()> {
        self.call_with_params(
            "Input.insertText",
            Some(session_id),
            None,
            None,
            16 + text.len(),
            |buf| {
                buf.extend_from_slice(b"{\"text\":");
                write_json_str(buf, text)?;
                buf.push(b'}');
                Ok(())
            },
        )
        .map(|_| ())
    }

    fn send_value(&self, value: &Value) -> anyhow::Result<()> {
        if self.inner.closed.load(Ordering::Acquire) {
            anyhow::bail!("CDP connection is closed");
        }
        let text = serde_json::to_string(value)?;
        self.send_text(text)
    }

    fn send_text(&self, text: String) -> anyhow::Result<()> {
        if self.inner.closed.load(Ordering::Acquire) {
            anyhow::bail!("CDP connection is closed");
        }
        if cdp_debug() {
            eprintln!("cdp-> {text}");
        }
        reserve_outbound_bytes(&self.inner, text.len())?;
        if let Err(error) = self.inner.outbound.try_send(Outbound::Message(text)) {
            outbound_bytes_sub(&self.inner, outbound_bytes(&error));
            return Err(outbound_send_error(error));
        }
        Ok(())
    }
}

fn cdp_websocket_config() -> WebSocketConfig {
    WebSocketConfig::default().max_write_buffer_size(CDP_SOCKET_WRITE_BUFFER_MAX_BYTES)
}

fn outbound_bytes(error: &TrySendError<Outbound>) -> usize {
    match error {
        TrySendError::Full(Outbound::Message(text))
        | TrySendError::Disconnected(Outbound::Message(text)) => text.len(),
        _ => 0,
    }
}

fn outbound_send_error(error: TrySendError<Outbound>) -> anyhow::Error {
    match error {
        TrySendError::Full(_) => anyhow::anyhow!("CDP outbound queue is full"),
        TrySendError::Disconnected(_) => anyhow::anyhow!("CDP connection is closed"),
    }
}

fn reserve_outbound_bytes(inner: &Inner, bytes: usize) -> anyhow::Result<()> {
    let bytes = u64::try_from(bytes).unwrap_or(u64::MAX);
    loop {
        let current = inner.outbound_bytes.load(Ordering::Acquire);
        let next = current.checked_add(bytes).ok_or_else(outbound_byte_budget_error)?;
        if next > inner.outbound_byte_budget as u64 {
            return Err(outbound_byte_budget_error());
        }
        if inner
            .outbound_bytes
            .compare_exchange(current, next, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
        {
            return Ok(());
        }
    }
}

fn outbound_byte_budget_error() -> anyhow::Error {
    anyhow::anyhow!(CDP_OUTBOUND_QUEUE_BYTE_BUDGET_DETAIL)
        .context(CDP_CONNECTION_UNAVAILABLE_MESSAGE)
}

pub fn is_connection_unavailable(error: &anyhow::Error) -> bool {
    error.chain().any(|cause| cause.to_string() == CDP_CONNECTION_UNAVAILABLE_MESSAGE)
}

fn outbound_bytes_sub(inner: &Inner, bytes: usize) {
    inner.outbound_bytes.fetch_sub(bytes as u64, Ordering::AcqRel);
}

pub fn resolve_browser_ws_url(input: &str) -> anyhow::Result<String> {
    let trimmed = input.trim();
    if trimmed.starts_with("ws://") {
        return Ok(trimmed.to_string());
    }
    if trimmed.starts_with("http://") {
        let endpoint = HttpEndpoint::parse(trimmed)?;
        return fetch_json_version(&endpoint.host, endpoint.port);
    }
    anyhow::bail!("CDP URL must start with ws:// or http://, got {input:?}")
}

pub fn discover_browser_ws_url(ports: &[u16]) -> Option<String> {
    ports.iter().find_map(|port| fetch_json_version("127.0.0.1", *port).ok())
}

fn reader_loop(
    weak: &Weak<Inner>,
    mut ws: WebSocket<TcpStream>,
    outbound: &Receiver<Outbound>,
    event_output: &SyncSender<CdpEvent>,
) {
    loop {
        let Some(inner) = weak.upgrade() else { break };
        if inner.events.drain_into(event_output).is_err() {
            close_inner(&inner, "CDP event receiver closed");
            break;
        }
        if inner.closed.load(Ordering::Acquire) {
            break;
        }
        if let Err(err) = drain_outbound(&inner, &mut ws, outbound) {
            close_inner(&inner, &format!("CDP socket error: {err}"));
            break;
        }
        let message = ws.read();
        match message {
            Ok(Message::Text(text)) => handle_text(&inner, &text),
            Ok(Message::Binary(bytes)) => {
                if let Ok(text) = String::from_utf8(bytes.to_vec()) {
                    handle_text(&inner, &text);
                }
            }
            Ok(Message::Close(_)) => {
                close_inner(&inner, "CDP socket closed");
                let _ = inner.events.drain_into(event_output);
                break;
            }
            Ok(Message::Ping(_)) | Ok(Message::Pong(_)) | Ok(Message::Frame(_)) => {}
            Err(WsError::Io(e))
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                continue;
            }
            Err(e) => {
                close_inner(&inner, &format!("CDP socket error: {e}"));
                let _ = inner.events.drain_into(event_output);
                break;
            }
        }
    }
}

trait OutboundWriter {
    fn send_text(&mut self, text: String) -> anyhow::Result<()>;
}

impl OutboundWriter for WebSocket<TcpStream> {
    fn send_text(&mut self, text: String) -> anyhow::Result<()> {
        self.send(Message::Text(text.into()))?;
        Ok(())
    }
}

fn drain_outbound<W: OutboundWriter>(
    inner: &Arc<Inner>,
    ws: &mut W,
    outbound: &Receiver<Outbound>,
) -> anyhow::Result<()> {
    loop {
        match outbound.try_recv() {
            Ok(Outbound::Message(text)) => {
                let bytes = text.len();
                // Keep the reservation while the socket write is in progress.
                // Release it only after the write returns, including errors.
                match ws.send_text(text) {
                    Ok(()) => outbound_bytes_sub(inner, bytes),
                    Err(error) => {
                        outbound_bytes_sub(inner, bytes);
                        return Err(error);
                    }
                }
            }
            Ok(Outbound::Flush(done)) => {
                let _ = done.send(());
            }
            Err(TryRecvError::Empty | TryRecvError::Disconnected) => return Ok(()),
        }
    }
}

fn handle_text(inner: &Arc<Inner>, text: &str) {
    if cdp_debug() {
        let preview = text.get(..text.floor_char_boundary(300)).unwrap_or(text);
        eprintln!("cdp<- {preview}");
    }
    let Ok(Value::Object(mut root)) = serde_json::from_str::<Value>(text) else { return };
    if let Some(id) = root.get("id").and_then(Value::as_u64) {
        if let Some(pending) = pending_calls(inner).remove(&id) {
            let response = if let Some(error) = root.get("error") {
                Err(error.to_string())
            } else {
                Ok(root.remove("result").unwrap_or(Value::Null))
            };
            if response.is_ok()
                && let Some(frame_barrier) = pending.frame_barrier
            {
                frame_barrier.advance();
            }
            let _ = pending.response.send(response);
        }
        return;
    }

    let Some(Value::String(method)) = root.remove("method") else { return };
    let mut params = root.remove("params").unwrap_or(Value::Null);
    let session_id = match root.remove("sessionId") {
        Some(Value::String(session_id)) => Some(session_id),
        _ => None,
    };
    match method.as_str() {
        "Page.screencastFrame" => {
            if let Some(target_session) = session_id {
                let Some(ack_id) = params.get("sessionId").and_then(Value::as_u64) else {
                    return;
                };
                ack_screencast_frame(inner, &target_session, ack_id, |message| {
                    eprintln!("{message}");
                });
                let Some(sessions) = frame_sessions(inner) else { return };
                let (
                    frame_epoch,
                    navigation_epoch,
                    screencast_barrier,
                    suppressed_timestampless_epoch,
                ) = sessions.get(&target_session).map_or((0, 0, None, None), |frame_session| {
                    (
                        frame_session.epoch.current(),
                        frame_session.epoch.latest_navigation(),
                        frame_session.screencast_barrier,
                        frame_session.suppressed_timestampless_epoch,
                    )
                });
                drop(sessions);
                let capture_timestamp = params
                    .get("metadata")
                    .and_then(|metadata| metadata.get("timestamp"))
                    .and_then(Value::as_f64)
                    .filter(|value| value.is_finite());
                if let Some(ScreencastBarrier::Timestamp(minimum_timestamp)) = screencast_barrier
                    && capture_timestamp.is_some_and(|timestamp| timestamp < minimum_timestamp)
                {
                    return;
                }
                let needs_loader_verified_capture =
                    matches!(screencast_barrier, Some(ScreencastBarrier::LoaderVerifiedCapture))
                        || matches!(screencast_barrier, Some(ScreencastBarrier::Timestamp(_)))
                            && capture_timestamp.is_none();
                if needs_loader_verified_capture {
                    if suppressed_timestampless_epoch == Some(frame_epoch) {
                        return;
                    }
                    let Some(mut frame_sessions) = frame_sessions(inner) else { return };
                    let Some(frame_session) = frame_sessions.get_mut(&target_session) else {
                        return;
                    };
                    let now = Instant::now();
                    if frame_session.epoch.current() != frame_epoch
                        || frame_session.epoch.latest_navigation() != navigation_epoch
                        || frame_session.suppressed_timestampless_epoch == Some(frame_epoch)
                        || frame_session.pending_timestampless_capture.is_some_and(|pending| {
                            pending.frame_epoch == frame_epoch
                                && pending.navigation_epoch == navigation_epoch
                        })
                        || frame_session.timestampless_capture_throttle.is_some_and(|throttle| {
                            throttle.frame_epoch == frame_epoch
                                && throttle.navigation_epoch == navigation_epoch
                                && now < throttle.retry_at
                        })
                    {
                        return;
                    }
                    let (Some(frame_id), Some(loader_id)) =
                        (frame_session.main_frame_id.clone(), frame_session.main_loader_id.clone())
                    else {
                        return;
                    };
                    let request_id =
                        inner.next_screencast_capture_request_id.fetch_add(1, Ordering::Relaxed);
                    frame_session.pending_timestampless_capture =
                        Some(PendingTimestamplessCapture {
                            request_id,
                            frame_epoch,
                            navigation_epoch,
                        });
                    frame_session.timestampless_capture_throttle =
                        Some(TimestamplessCaptureThrottle {
                            frame_epoch,
                            navigation_epoch,
                            retry_at: now + TIMESTAMPLESS_CAPTURE_INTERVAL,
                        });
                    drop(frame_sessions);
                    dispatch_event(
                        inner,
                        CdpEvent::ScreencastFrameCaptureRequested {
                            session_id: target_session,
                            frame_id,
                            loader_id,
                            request_id,
                            frame_epoch,
                            navigation_epoch,
                        },
                    );
                    return;
                }
                let Some(frame) = screencast_frame_owned(&mut params, target_session, frame_epoch)
                else {
                    return;
                };
                if capture_timestamp.is_some()
                    && let Some(mut sessions) = frame_sessions(inner)
                    && let Some(frame_session) = sessions.get_mut(&frame.session_id)
                    && frame_session.epoch.current() == frame_epoch
                {
                    // A timestamped post-barrier frame can reopen bounded
                    // loader verification without granting authority to any
                    // later timestamp-less pixels.
                    frame_session.pending_timestampless_capture = None;
                    frame_session.timestampless_capture_throttle = None;
                    frame_session.suppressed_timestampless_epoch = None;
                }
                dispatch_event(inner, CdpEvent::ScreencastFrame(frame));
            }
        }
        "Target.targetCreated" => {
            if let Some(created) = target_created(&mut params) {
                dispatch_event(inner, CdpEvent::TargetCreated(created));
            }
        }
        "Target.targetInfoChanged" => {
            if let Some(info) = target_info(&mut params, session_id) {
                dispatch_event(inner, CdpEvent::TargetInfoChanged(info));
            }
        }
        "Page.frameNavigated" if session_id.is_some() => {
            let Some(session_id) = session_id else { return };
            if let Some((frame_epoch, restored_document)) =
                main_frame_navigation_epoch(inner, &params, &session_id)
            {
                dispatch_event(inner, CdpEvent::FrameNavigated { params, session_id, frame_epoch });
                if let Some(restored_document) = restored_document {
                    dispatch_event(inner, restored_document);
                }
            }
        }
        "Page.lifecycleEvent" if session_id.is_some() => {
            let Some(session_id) = session_id else { return };
            if let Some(event) = main_frame_document_paint(inner, &params, &session_id) {
                dispatch_event(inner, event);
            }
        }
        "Page.navigatedWithinDocument" if session_id.is_some() => {
            let Some(session_id) = session_id else { return };
            if let Some(event) = main_frame_same_document_navigation(inner, params, session_id) {
                dispatch_event(inner, event);
            }
        }
        _ => {
            dispatch_event(inner, CdpEvent::Other { method, params, session_id });
        }
    }
}

fn commit_main_frame_snapshot(
    inner: &Inner,
    session_id: &str,
    frame_epoch: &Arc<FrameEpoch>,
    observed_epoch: u64,
    frame_id: &str,
    loader_id: &str,
) -> bool {
    let Some(mut frame_epochs) = frame_sessions(inner) else { return false };
    let Some(frame_session) = frame_epochs.get_mut(session_id) else {
        return false;
    };
    if !Arc::ptr_eq(&frame_session.epoch, frame_epoch)
        || frame_session.epoch.current() != observed_epoch
    {
        return false;
    }
    frame_session.main_frame_id = Some(frame_id.to_string());
    frame_session.main_loader_id = Some(loader_id.to_string());
    true
}

fn main_frame_navigation_epoch(
    inner: &Inner,
    params: &Value,
    session_id: &str,
) -> Option<(u64, Option<CdpEvent>)> {
    let mut frame_epochs = frame_sessions(inner)?;
    let frame_session = frame_epochs.get_mut(session_id)?;
    let frame = params.get("frame")?;
    if frame.get("parentId").is_some() {
        return None;
    }
    let frame_id = frame.get("id")?.as_str()?.to_string();
    let loader_id = frame.get("loaderId").and_then(Value::as_str).map(str::to_string);
    let navigation_epoch = frame_session.epoch.advance_navigation();
    frame_session.main_frame_id = Some(frame_id.clone());
    frame_session.main_loader_id = loader_id.clone();
    frame_session.pending_document =
        loader_id.map(|loader_id| PendingDocument { frame_id, loader_id, navigation_epoch });
    let restored_document =
        if params.get("type").and_then(Value::as_str) == Some("BackForwardCacheRestore") {
            frame_session
                .pending_document
                .as_ref()
                .map(|pending| pending_document_paint_event(pending, session_id))
        } else {
            None
        };
    Some((navigation_epoch, restored_document))
}

fn main_frame_document_paint(inner: &Inner, params: &Value, session_id: &str) -> Option<CdpEvent> {
    if !matches!(
        params.get("name").and_then(Value::as_str),
        Some("firstPaint" | "firstContentfulPaint" | "load")
    ) {
        return None;
    }
    let frame_id = params.get("frameId")?.as_str()?;
    let lifecycle_loader_id = params.get("loaderId").and_then(Value::as_str).unwrap_or_default();
    let frame_epochs = frame_sessions(inner)?;
    let pending = frame_epochs.get(session_id)?.pending_document.as_ref()?;
    if pending.frame_id != frame_id
        || !lifecycle_loader_id.is_empty() && pending.loader_id != lifecycle_loader_id
    {
        return None;
    }
    Some(pending_document_paint_event(pending, session_id))
}

fn pending_document_paint_event(pending: &PendingDocument, session_id: &str) -> CdpEvent {
    CdpEvent::DocumentPainted {
        session_id: session_id.to_string(),
        frame_id: pending.frame_id.clone(),
        loader_id: pending.loader_id.clone(),
        navigation_epoch: pending.navigation_epoch,
    }
}

fn main_frame_same_document_navigation(
    inner: &Inner,
    params: Value,
    session_id: String,
) -> Option<CdpEvent> {
    let frame_id = params.get("frameId")?.as_str()?.to_string();
    let frame_epochs = frame_sessions(inner)?;
    let frame_session = frame_epochs.get(&session_id)?;
    if frame_session.main_frame_id.as_deref() != Some(frame_id.as_str()) {
        return None;
    }
    let loader_id = frame_session.main_loader_id.clone()?;
    // Advance at CDP ingress, before the bounded event queue, so guarded
    // pointer input fails closed even if surface event handling is delayed.
    let frame_epoch = frame_session.epoch.advance_same_document();
    Some(CdpEvent::NavigatedWithinDocument { params, session_id, frame_id, loader_id, frame_epoch })
}

fn dispatch_event(inner: &Arc<Inner>, event: CdpEvent) {
    if inner.events.push(event).is_err() {
        close_inner(inner, "CDP event queue overflow");
    }
}

const CDP_ACK_REJECTED_DIAGNOSTIC: &str = "cmux-tui-cdp: screencast acknowledgment rejected";

fn ack_screencast_frame(
    inner: &Arc<Inner>,
    target_session: &str,
    frame_session: u64,
    report: impl FnOnce(&str),
) {
    let id = inner.next_id.fetch_add(1, Ordering::Relaxed);
    let Ok(text) =
        encode_cdp_request(id, "Page.screencastFrameAck", Some(target_session), 32, |buf| {
            buf.extend_from_slice(b"{\"sessionId\":");
            serde_json::to_writer(&mut *buf, &frame_session)?;
            buf.push(b'}');
            Ok(())
        })
    else {
        return;
    };
    if reserve_outbound_bytes(inner, text.len()).is_err() {
        // Keep queue and protocol details out of stderr. The close event
        // carries the stable recovery message to callers.
        report(CDP_ACK_REJECTED_DIAGNOSTIC);
        close_inner(inner, CDP_CONNECTION_UNAVAILABLE_MESSAGE);
        return;
    }
    if let Err(error) = inner.outbound.try_send(Outbound::Message(text)) {
        outbound_bytes_sub(inner, outbound_bytes(&error));
        let reason = match error {
            TrySendError::Full(_) => "CDP outbound queue overflow",
            TrySendError::Disconnected(_) => "CDP connection is closed",
        };
        close_inner(inner, reason);
    }
}

fn screencast_frame_owned(
    params: &mut Value,
    session_id: String,
    frame_epoch: u64,
) -> Option<ScreencastFrame> {
    let obj = params.as_object_mut()?;
    let ack_id = obj.get("sessionId")?.as_u64()?;
    let (css_width, css_height) = {
        let metadata = obj.get("metadata").unwrap_or(&Value::Null);
        let css_width = metadata
            .get("deviceWidth")
            .and_then(Value::as_u64)
            .or_else(|| metadata.get("width").and_then(Value::as_u64))
            .and_then(|width| u32::try_from(width).ok())
            .unwrap_or(0);
        let css_height = metadata
            .get("deviceHeight")
            .and_then(Value::as_u64)
            .or_else(|| metadata.get("height").and_then(Value::as_u64))
            .and_then(|height| u32::try_from(height).ok())
            .unwrap_or(0);
        (css_width, css_height)
    };
    let Some(Value::String(data_b64)) = obj.remove("data") else {
        return None;
    };
    if data_b64.len() > MAX_ENCODED_FRAME_BYTES {
        return None;
    }
    if canonical_base64_decoded_len(&data_b64)? > MAX_DECODED_FRAME_BYTES {
        return None;
    }
    let (image_width, image_height) = png_dimensions(&data_b64).unwrap_or((css_width, css_height));
    Some(ScreencastFrame {
        session_id,
        data_b64,
        css_width,
        css_height,
        image_width,
        image_height,
        ack_id,
        frame_epoch,
    })
}

fn png_dimensions(data_b64: &str) -> Option<(u32, u32)> {
    const PNG_HEADER_BYTES: usize = 24;
    const PNG_HEADER_BASE64_BYTES: usize = 32;
    const PNG_SIGNATURE: [u8; 8] = *b"\x89PNG\r\n\x1a\n";

    let encoded_header = data_b64.get(..PNG_HEADER_BASE64_BYTES)?;
    let mut header = [0_u8; PNG_HEADER_BYTES];
    let decoded =
        base64::engine::general_purpose::STANDARD.decode_slice(encoded_header, &mut header).ok()?;
    if decoded != PNG_HEADER_BYTES {
        return None;
    }
    let [
        s0,
        s1,
        s2,
        s3,
        s4,
        s5,
        s6,
        s7,
        l0,
        l1,
        l2,
        l3,
        t0,
        t1,
        t2,
        t3,
        w0,
        w1,
        w2,
        w3,
        h0,
        h1,
        h2,
        h3,
    ] = header;
    if [s0, s1, s2, s3, s4, s5, s6, s7] != PNG_SIGNATURE
        || [l0, l1, l2, l3] != [0, 0, 0, 13]
        || [t0, t1, t2, t3] != *b"IHDR"
    {
        return None;
    }
    let width = u32::from_be_bytes([w0, w1, w2, w3]);
    let height = u32::from_be_bytes([h0, h1, h2, h3]);
    (width > 0 && height > 0).then_some((width, height))
}

#[allow(clippy::indexing_slicing, reason = "const table initializer bounded by while i < 256")]
const B64_BODY_BAD: [u8; 256] = {
    let mut table = [1u8; 256];
    let mut i = 0usize;
    while i < 256 {
        let b = i as u8;
        if b.is_ascii_alphanumeric() || b == b'+' || b == b'/' {
            table[i] = 0;
        }
        i += 1;
    }
    table
};

#[inline]
fn b64_body_bad(b: u8) -> u8 {
    // LLVM eliminates the bounds check because `usize::from(b) < 256 == B64_BODY_BAD.len()`.
    B64_BODY_BAD.get(usize::from(b)).copied().unwrap_or(1)
}

/// The decoded length of canonical padded standard base64, or `None`.
/// Validates every 4-byte body quantum via an 8-way unrolled 256-byte LUT
/// (avoiding bit-packing and output buffer writes) and uses `base64::STANDARD`
/// on the final 4-byte quantum for canonical trailing-bit and padding checks.
fn canonical_base64_decoded_len(input: &str) -> Option<usize> {
    let bytes = input.as_bytes();
    let len = bytes.len();
    if len == 0 {
        return Some(0);
    }
    if len & 3 != 0 {
        return None;
    }
    let body_len = len - 4;
    let body = bytes.get(..body_len)?;
    let mut bad = 0u8;
    let mut chunks = body.chunks_exact(8);
    for chunk in &mut chunks {
        if let [b0, b1, b2, b3, b4, b5, b6, b7] = *chunk {
            bad |= b64_body_bad(b0)
                | b64_body_bad(b1)
                | b64_body_bad(b2)
                | b64_body_bad(b3)
                | b64_body_bad(b4)
                | b64_body_bad(b5)
                | b64_body_bad(b6)
                | b64_body_bad(b7);
        }
    }
    for &b in chunks.remainder() {
        bad |= b64_body_bad(b);
    }
    if bad != 0 {
        return None;
    }
    let tail = bytes.get(body_len..)?;
    let mut out = [0_u8; 3];
    let tail_len = base64::engine::general_purpose::STANDARD.decode_slice(tail, &mut out).ok()?;
    (body_len / 4).checked_mul(3)?.checked_add(tail_len)
}

fn take_opt_string(obj: &mut serde_json::Map<String, Value>, key: &str) -> Option<String> {
    match obj.remove(key) {
        Some(Value::String(value)) => Some(value),
        _ => None,
    }
}

fn target_info(params: &mut Value, session_id: Option<String>) -> Option<TargetInfo> {
    let info = params.as_object_mut()?.get_mut("targetInfo")?.as_object_mut()?;
    let target_id = take_opt_string(info, "targetId")?;
    let title = take_opt_string(info, "title").unwrap_or_default();
    let url = take_opt_string(info, "url").unwrap_or_default();
    Some(TargetInfo { session_id, target_id, title, url })
}

fn target_created(params: &mut Value) -> Option<TargetCreated> {
    let info = params.as_object_mut()?.get_mut("targetInfo")?.as_object_mut()?;
    let target_id = take_opt_string(info, "targetId")?;
    let opener_id = take_opt_string(info, "openerId");
    let target_type = take_opt_string(info, "type").unwrap_or_default();
    let title = take_opt_string(info, "title").unwrap_or_default();
    let url = take_opt_string(info, "url").unwrap_or_default();
    Some(TargetCreated { target_id, opener_id, target_type, title, url })
}

struct WsEndpoint {
    host: String,
    port: u16,
}

struct HttpEndpoint {
    host: String,
    port: u16,
}

impl HttpEndpoint {
    fn parse(url: &str) -> anyhow::Result<Self> {
        let rest = url
            .strip_prefix("http://")
            .ok_or_else(|| anyhow::anyhow!("CDP discovery URL must be http://, got {url:?}"))?;
        let host_port = rest.split('/').next().unwrap_or(rest);
        let (host, port) = match host_port.rsplit_once(':') {
            Some((host, port)) => (host, port.parse::<u16>()?),
            None => (host_port, 80),
        };
        Ok(HttpEndpoint { host: host.trim_matches(['[', ']']).to_string(), port })
    }
}

fn fetch_json_version(host: &str, port: u16) -> anyhow::Result<String> {
    let mut addrs = (host, port).to_socket_addrs()?;
    let addr =
        addrs.next().ok_or_else(|| anyhow::anyhow!("no socket address for {host}:{port}"))?;
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_millis(250))?;
    stream.set_nodelay(true)?;
    stream.set_read_timeout(Some(Duration::from_millis(500)))?;
    stream.set_write_timeout(Some(Duration::from_millis(500)))?;
    write!(
        stream,
        "GET /json/version HTTP/1.1\r\nHost: {host}:{port}\r\nConnection: close\r\n\r\n"
    )?;
    stream.flush()?;
    let response = read_http_response(&mut stream)?;
    let body = response
        .split_once("\r\n\r\n")
        .map(|(_, body)| body)
        .ok_or_else(|| anyhow::anyhow!("bad /json/version response from {host}:{port}"))?;
    let value: Value = serde_json::from_str(body)?;
    value
        .get("webSocketDebuggerUrl")
        .and_then(|v| v.as_str())
        .map(str::to_string)
        .ok_or_else(|| anyhow::anyhow!("/json/version missing webSocketDebuggerUrl"))
}

fn read_http_response(stream: &mut TcpStream) -> anyhow::Result<String> {
    read_http_response_with_limits(stream, 64 * 1024, Duration::from_secs(2))
}

fn read_http_response_with_limits(
    stream: &mut TcpStream,
    max_bytes: usize,
    timeout: Duration,
) -> anyhow::Result<String> {
    let deadline = Instant::now() + timeout;
    let mut bytes = Vec::new();
    let mut buf = [0u8; 1024];
    loop {
        let remaining = deadline
            .checked_duration_since(Instant::now())
            .ok_or_else(|| anyhow::anyhow!("CDP discovery deadline exceeded"))?;
        stream.set_read_timeout(Some(remaining.min(Duration::from_millis(500))))?;
        match stream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                let new_len = bytes
                    .len()
                    .checked_add(n)
                    .ok_or_else(|| anyhow::anyhow!("CDP discovery response size overflow"))?;
                if new_len > max_bytes {
                    anyhow::bail!("CDP discovery response exceeds size limit");
                }
                if let Some(chunk) = buf.get(..n) {
                    bytes.extend_from_slice(chunk);
                }
                if complete_http_response(&bytes, max_bytes)? {
                    break;
                }
            }
            Err(e) if !bytes.is_empty() && e.kind() == std::io::ErrorKind::ConnectionReset => {
                break;
            }
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                if Instant::now() >= deadline {
                    anyhow::bail!("CDP discovery deadline exceeded");
                }
                continue;
            }
            Err(e) => return Err(e.into()),
        }
    }
    Ok(String::from_utf8(bytes)?)
}

fn complete_http_response(bytes: &[u8], max_bytes: usize) -> anyhow::Result<bool> {
    let Some(header_end) = bytes.windows(4).position(|window| window == b"\r\n\r\n") else {
        return Ok(false);
    };
    let headers = String::from_utf8_lossy(bytes.get(..header_end).unwrap_or_default());
    let Some(content_len) = headers.lines().find_map(|line| {
        let (name, value) = line.split_once(':')?;
        name.eq_ignore_ascii_case("content-length").then(|| value.trim().parse::<usize>().ok())?
    }) else {
        return Ok(false);
    };
    if content_len > max_bytes {
        anyhow::bail!("CDP discovery response exceeds size limit");
    }
    let expected_len = header_end
        .checked_add(4)
        .and_then(|length| length.checked_add(content_len))
        .ok_or_else(|| anyhow::anyhow!("CDP discovery response size overflow"))?;
    if expected_len > max_bytes {
        anyhow::bail!("CDP discovery response exceeds size limit");
    }
    Ok(bytes.len() >= expected_len)
}

impl WsEndpoint {
    fn parse(url: &str) -> anyhow::Result<Self> {
        let rest = url.strip_prefix("ws://").ok_or_else(|| {
            anyhow::anyhow!("CDP endpoint must be an unencrypted ws:// URL, got {url:?}")
        })?;
        let host_port = rest.split('/').next().unwrap_or(rest);
        let (host, port) = match host_port.rsplit_once(':') {
            Some((host, port)) => (host, port.parse::<u16>()?),
            None => (host_port, 80),
        };
        Ok(WsEndpoint { host: host.trim_matches(['[', ']']).to_string(), port })
    }
}

#[cfg(test)]
#[path = "client_tests.rs"]
mod tests;
