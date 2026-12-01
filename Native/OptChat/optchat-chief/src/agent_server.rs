//! cmux Agent Server HTTP + WebSocket RPC client for Chief (`AgentServerClient: AgentPort`).
//!
//! Endpoint discovery:
//! - `CMUX_AGENT_SERVER_URL` + `CMUX_AGENT_SERVER_TOKEN` env vars, OR
//! - `<CMUX_AGENT_SERVER_HOME>/runtime-endpoint.json` (`{"httpUrl", "wsUrl", "port", "bootstrapToken"}`).
//!
//! Authentication:
//! - Exchanges `bootstrapToken` via `POST /oauth/token` (RFC 8693 token exchange) for a bearer access token,
//!   or falls back to using the configured token directly as a bearer access token.
//! - Mints a single-use WebSocket ticket via `POST /api/auth/websocket-ticket`.
//! - Opens `ws://<host>:<port>/ws?orchestrationProtocol=2&wsTicket=<ticket>` and speaks Effect RPC JSON frames.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use cmux_chief::acp::{AcpmuxEvent, LastMessage, SessionStatus, SessionSummary};
use serde::Deserialize;
use serde_json::{Map, Value, json};
use tungstenite::stream::MaybeTlsStream;
use tungstenite::{Message, WebSocket};

use crate::acpmux::{AgentEvent, AgentPort, DAEMON_FEATURES, Preset, SessionSpec, SteerWait, TurnSignal};

const ORCHESTRATION_PROTOCOL_VERSION: &str = "2";
const ORCHESTRATION_PROTOCOL_HEADER: &str = "x-t3-orchestration-protocol";
const TOKEN_EXCHANGE_GRANT_TYPE: &str = "urn:ietf:params:oauth:grant-type:token-exchange";
const BOOTSTRAP_TOKEN_TYPE: &str = "urn:t3:params:oauth:token-type:environment-bootstrap";
const ACCESS_TOKEN_TYPE: &str = "urn:ietf:params:oauth:token-type:access_token";

const HTTP_TIMEOUT: Duration = Duration::from_secs(15);
const RPC_TIMEOUT: Duration = Duration::from_secs(30);
const RECONNECT_MIN: Duration = Duration::from_millis(500);
const RECONNECT_MAX: Duration = Duration::from_secs(30);

type Sink = Arc<dyn Fn(AgentEvent) + Send + Sync>;
type WsStream = WebSocket<MaybeTlsStream<TcpStream>>;

/// Discovered Agent Server runtime endpoint and bootstrap credential.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AgentServerEndpoint {
    pub http_url: String,
    pub ws_url: String,
    pub bootstrap_token: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RuntimeEndpointFile {
    http_url: Option<String>,
    ws_url: Option<String>,
    port: Option<u16>,
    bootstrap_token: Option<String>,
}

/// Discovers the cmux Agent Server endpoint from environment variables or `runtime-endpoint.json`.
pub fn discover_endpoint(hint_home: Option<&Path>) -> Result<AgentServerEndpoint, String> {
    discover_endpoint_with(hint_home, |key| std::env::var(key).ok())
}

fn discover_endpoint_with(
    hint_home: Option<&Path>,
    env: impl Fn(&str) -> Option<String>,
) -> Result<AgentServerEndpoint, String> {
    let env_url = env("CMUX_AGENT_SERVER_URL").filter(|v| !v.trim().is_empty());
    let env_token = env("CMUX_AGENT_SERVER_TOKEN").filter(|v| !v.trim().is_empty());
    if let (Some(url), Some(token)) = (env_url.as_deref(), env_token.as_deref()) {
        let http_url = normalize_http_url(url);
        let ws_url = http_to_ws_url(&http_url);
        return Ok(AgentServerEndpoint {
            http_url,
            ws_url,
            bootstrap_token: token.trim().to_owned(),
        });
    }

    let mut candidates = Vec::new();
    if let Some(home) = env("CMUX_AGENT_SERVER_HOME").filter(|v| !v.trim().is_empty()) {
        let base = PathBuf::from(home);
        candidates.push(base.join("runtime-endpoint.json"));
        candidates.push(base.join("userdata").join("runtime-endpoint.json"));
    }
    if let Some(hint) = hint_home {
        candidates.push(hint.join("runtime-endpoint.json"));
        candidates.push(hint.join("userdata").join("runtime-endpoint.json"));
        if let Some(parent) = hint.parent() {
            candidates.push(parent.join("runtime-endpoint.json"));
            candidates.push(parent.join("agent-server").join("runtime-endpoint.json"));
            candidates.push(parent.join("agent-server").join("userdata").join("runtime-endpoint.json"));
        }
    }
    if let Some(home) = env("HOME").filter(|v| !v.trim().is_empty()) {
        let base = PathBuf::from(home).join(".cmux").join("agent-server");
        candidates.push(base.join("runtime-endpoint.json"));
        candidates.push(base.join("userdata").join("runtime-endpoint.json"));
    }

    for path in &candidates {
        if let Ok(raw) = std::fs::read_to_string(path)
            && let Ok(parsed) = serde_json::from_str::<RuntimeEndpointFile>(&raw)
        {
            let http_url = env_url
                .as_deref()
                .map(normalize_http_url)
                .or_else(|| parsed.http_url.as_deref().map(normalize_http_url))
                .or_else(|| parsed.port.map(|port| format!("http://127.0.0.1:{port}")));
            let token = env_token.clone().or(parsed.bootstrap_token);
            if let (Some(http_url), Some(bootstrap_token)) = (http_url, token) {
                let ws_url = parsed
                    .ws_url
                    .as_deref()
                    .map(|u| u.trim_end_matches('/').to_owned())
                    .unwrap_or_else(|| http_to_ws_url(&http_url));
                return Ok(AgentServerEndpoint {
                    http_url,
                    ws_url,
                    bootstrap_token: bootstrap_token.trim().to_owned(),
                });
            }
        }
    }

    Err(format!(
        "agent-server endpoint not found (set CMUX_AGENT_SERVER_URL + CMUX_AGENT_SERVER_TOKEN or CMUX_AGENT_SERVER_HOME/runtime-endpoint.json; checked {})",
        candidates
            .iter()
            .map(|p| p.display().to_string())
            .collect::<Vec<_>>()
            .join(", ")
    ))
}

fn normalize_http_url(raw: &str) -> String {
    let trimmed = raw.trim().trim_end_matches('/');
    if let Some(rest) = trimmed.strip_prefix("ws://") {
        format!("http://{rest}")
    } else if let Some(rest) = trimmed.strip_prefix("wss://") {
        format!("https://{rest}")
    } else {
        trimmed.to_owned()
    }
}

fn http_to_ws_url(http_url: &str) -> String {
    let trimmed = http_url.trim_end_matches('/');
    if let Some(rest) = trimmed.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if let Some(rest) = trimmed.strip_prefix("http://") {
        format!("ws://{rest}")
    } else {
        trimmed.to_owned()
    }
}

fn http_agent() -> ureq::Agent {
    ureq::AgentBuilder::new()
        .timeout_connect(Duration::from_secs(5))
        .timeout(HTTP_TIMEOUT)
        .build()
}

/// Exchanges the bootstrap token for a bearer access token via `POST /oauth/token`.
fn exchange_access_token(endpoint: &AgentServerEndpoint) -> Result<String, String> {
    let agent = http_agent();
    let url = format!("{}/oauth/token", endpoint.http_url);
    let response = agent
        .post(&url)
        .send_form(&[
            ("grant_type", TOKEN_EXCHANGE_GRANT_TYPE),
            ("subject_token", endpoint.bootstrap_token.as_str()),
            ("subject_token_type", BOOTSTRAP_TOKEN_TYPE),
            ("requested_token_type", ACCESS_TOKEN_TYPE),
            ("client_label", "optchat-chief"),
            ("client_device_type", "bot"),
        ]);
    match response {
        Ok(resp) => {
            let body: Value = resp
                .into_json()
                .map_err(|e| format!("agent-server /oauth/token json: {e}"))?;
            body.get("access_token")
                .and_then(Value::as_str)
                .map(str::to_owned)
                .ok_or_else(|| "agent-server /oauth/token answered without access_token".to_owned())
        }
        Err(ureq::Error::Status(400 | 401, _)) => {
            // If the configured token is already an access token rather than a bootstrap grant,
            // fall back to presenting it directly as a bearer token.
            Ok(endpoint.bootstrap_token.clone())
        }
        Err(err) => Err(format!("agent-server /oauth/token: {err}")),
    }
}

/// Mints a WebSocket ticket via `POST /api/auth/websocket-ticket`.
fn mint_ws_ticket(endpoint: &AgentServerEndpoint, access_token: &str) -> Result<String, String> {
    let agent = http_agent();
    let url = format!("{}/api/auth/websocket-ticket", endpoint.http_url);
    let resp = agent
        .post(&url)
        .set("Authorization", &format!("Bearer {access_token}"))
        .set("Content-Type", "application/json")
        .send_string("{}")
        .map_err(|e| format!("agent-server /api/auth/websocket-ticket: {e}"))?;
    let body: Value = resp
        .into_json()
        .map_err(|e| format!("agent-server websocket-ticket json: {e}"))?;
    body.get("ticket")
        .and_then(Value::as_str)
        .map(str::to_owned)
        .ok_or_else(|| "agent-server websocket-ticket answered without ticket".to_owned())
}

fn build_ws_connect_url(endpoint: &AgentServerEndpoint, ticket: &str) -> String {
    if let Ok(mut parsed) = url::Url::parse(&endpoint.ws_url) {
        let trimmed_path = parsed.path().trim_end_matches('/').to_owned();
        if !trimmed_path.ends_with("/ws") {
            let next_path = if trimmed_path.is_empty() {
                "/ws".to_owned()
            } else {
                format!("{trimmed_path}/ws")
            };
            parsed.set_path(&next_path);
        } else if parsed.path() != trimmed_path {
            parsed.set_path(&trimmed_path);
        }
        parsed
            .query_pairs_mut()
            .clear()
            .append_pair("orchestrationProtocol", ORCHESTRATION_PROTOCOL_VERSION)
            .append_pair("wsTicket", ticket);
        return parsed.into();
    }
    let without_query = endpoint
        .ws_url
        .split('?')
        .next()
        .unwrap_or(&endpoint.ws_url)
        .trim_end_matches('/');
    let ws_base = if without_query.ends_with("/ws") {
        without_query.to_owned()
    } else {
        format!("{without_query}/ws")
    };
    let encoded_ticket = url::form_urlencoded::byte_serialize(ticket.as_bytes()).collect::<String>();
    format!("{ws_base}?orchestrationProtocol={ORCHESTRATION_PROTOCOL_VERSION}&wsTicket={encoded_ticket}")
}

fn new_id(prefix: &str) -> String {
    static SEQ: AtomicU64 = AtomicU64::new(1);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos());
    let n = SEQ.fetch_add(1, Ordering::Relaxed);
    format!("{prefix}-{nanos:x}-{n:x}")
}

/// An active WebSocket connection speaking Effect RPC JSON frames.
struct WsRpcConnection {
    outbound: Sender<Value>,
    pending: Arc<Mutex<HashMap<String, PendingCall>>>,
    next_id: AtomicU64,
    closed: Arc<AtomicBool>,
    endpoint: AgentServerEndpoint,
    access_token: String,
}

enum PendingCall {
    Unary(Sender<Result<Value, String>>),
    Stream(Arc<dyn Fn(Value) + Send + Sync>),
}

impl WsRpcConnection {
    fn connect(endpoint: AgentServerEndpoint) -> Result<(Arc<Self>, Receiver<()>), String> {
        let access_token = exchange_access_token(&endpoint)?;
        let ticket = mint_ws_ticket(&endpoint, &access_token)?;
        let ws_url = build_ws_connect_url(&endpoint, &ticket);
        let (mut socket, _resp) = tungstenite::connect(ws_url.as_str())
            .map_err(|e| format!("agent-server ws connect: {e}"))?;
        set_socket_read_timeout(&mut socket, Duration::from_millis(50));

        let (out_tx, out_rx) = mpsc::channel::<Value>();
        let (closed_tx, closed_rx) = mpsc::channel::<()>();
        let pending: Arc<Mutex<HashMap<String, PendingCall>>> =
            Arc::new(Mutex::new(HashMap::new()));
        let closed = Arc::new(AtomicBool::new(false));

        let conn = Arc::new(Self {
            outbound: out_tx.clone(),
            pending: pending.clone(),
            next_id: AtomicU64::new(1),
            closed: closed.clone(),
            endpoint,
            access_token,
        });

        let io_pending = pending;
        let io_closed = closed;
        let io_out_tx = out_tx;
        std::thread::Builder::new()
            .name("agent-server-ws".into())
            .spawn(move || {
                run_ws_loop(socket, out_rx, io_out_tx, io_pending, io_closed, closed_tx);
            })
            .map_err(|e| format!("agent-server ws thread: {e}"))?;

        Ok((conn, closed_rx))
    }

    fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }

    fn request(&self, tag: &str, payload: Value, timeout: Duration) -> Result<Value, String> {
        if self.is_closed() {
            return Err("agent-server connection is closed".to_owned());
        }
        let id = self.next_id.fetch_add(1, Ordering::Relaxed).to_string();
        let (tx, rx) = mpsc::channel();
        self.pending
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(id.clone(), PendingCall::Unary(tx));
        let frame = encode_rpc_request(&id, tag, payload);
        if self.outbound.send(frame).is_err() {
            self.pending
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .remove(&id);
            return Err("agent-server connection closed while sending".to_owned());
        }
        match rx.recv_timeout(timeout) {
            Ok(result) => result,
            Err(_) => {
                self.pending
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .remove(&id);
                Err(format!("agent-server RPC {tag} timed out"))
            }
        }
    }

    fn subscribe(
        &self,
        tag: &str,
        payload: Value,
        handler: impl Fn(Value) + Send + Sync + 'static,
    ) -> Result<String, String> {
        if self.is_closed() {
            return Err("agent-server connection is closed".to_owned());
        }
        let id = self.next_id.fetch_add(1, Ordering::Relaxed).to_string();
        self.pending
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(id.clone(), PendingCall::Stream(Arc::new(handler)));
        let frame = encode_rpc_request(&id, tag, payload);
        if self.outbound.send(frame).is_err() {
            self.pending
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .remove(&id);
            return Err("agent-server connection closed while subscribing".to_owned());
        }
        Ok(id)
    }

    fn interrupt(&self, request_id: &str) {
        self.pending
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(request_id);
        let _ = self.outbound.send(json!({
            "_tag": "Interrupt",
            "requestId": request_id,
        }));
    }

    fn http_get_json(&self, path: &str) -> Result<Value, String> {
        let url = format!("{}{}", self.endpoint.http_url, path);
        let resp = http_agent()
            .get(&url)
            .set("Authorization", &format!("Bearer {}", self.access_token))
            .set(ORCHESTRATION_PROTOCOL_HEADER, ORCHESTRATION_PROTOCOL_VERSION)
            .call()
            .map_err(|e| format!("agent-server GET {path}: {e}"))?;
        resp.into_json()
            .map_err(|e| format!("agent-server GET {path} json: {e}"))
    }

    fn http_post_json(&self, path: &str, body: &Value) -> Result<Value, String> {
        let url = format!("{}{}", self.endpoint.http_url, path);
        let resp = http_agent()
            .post(&url)
            .set("Authorization", &format!("Bearer {}", self.access_token))
            .set(ORCHESTRATION_PROTOCOL_HEADER, ORCHESTRATION_PROTOCOL_VERSION)
            .set("Content-Type", "application/json")
            .send_json(body.clone())
            .map_err(|e| format!("agent-server POST {path}: {e}"))?;
        resp.into_json()
            .map_err(|e| format!("agent-server POST {path} json: {e}"))
    }

    fn close(&self) {
        self.closed.store(true, Ordering::Release);
        let _ = self.outbound.send(json!({ "_tag": "Close" }));
    }
}

fn set_socket_read_timeout(socket: &mut WsStream, timeout: Duration) {
    match socket.get_mut() {
        MaybeTlsStream::Plain(tcp) => {
            let _ = tcp.set_read_timeout(Some(timeout));
        }
        MaybeTlsStream::Rustls(tls) => {
            let _ = tls.get_mut().set_read_timeout(Some(timeout));
        }
        _ => {}
    }
}

/// Encodes an Effect RPC JSON Request frame.
pub(crate) fn encode_rpc_request(id: &str, tag: &str, payload: Value) -> Value {
    json!({
        "_tag": "Request",
        "id": id,
        "tag": tag,
        "payload": payload,
        "headers": [],
    })
}

fn run_ws_loop(
    mut socket: WsStream,
    out_rx: Receiver<Value>,
    out_tx: Sender<Value>,
    pending: Arc<Mutex<HashMap<String, PendingCall>>>,
    closed: Arc<AtomicBool>,
    closed_tx: Sender<()>,
) {
    loop {
        if closed.load(Ordering::Acquire) {
            let _ = socket.close(None);
            break;
        }
        // Drain outbound frames.
        while let Ok(frame) = out_rx.try_recv() {
            if frame.get("_tag").and_then(Value::as_str) == Some("Close") {
                let _ = socket.close(None);
                closed.store(true, Ordering::Release);
                break;
            }
            let text = frame.to_string();
            if socket.send(Message::Text(text.into())).is_err() {
                closed.store(true, Ordering::Release);
                break;
            }
        }
        if closed.load(Ordering::Acquire) {
            break;
        }
        // Read next inbound frame (non-blocking via short TCP read timeout).
        match socket.read() {
            Ok(Message::Text(text)) => {
                if let Ok(value) = serde_json::from_str::<Value>(text.as_str()) {
                    dispatch_rpc_frames(value, &pending, &out_tx);
                }
            }
            Ok(Message::Ping(bytes)) => {
                if socket.send(Message::Pong(bytes)).is_err() {
                    break;
                }
            }
            Ok(Message::Close(_)) => break,
            Ok(_) => {}
            Err(tungstenite::Error::Io(ref io_err))
                if matches!(
                    io_err.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) => {}
            Err(_) => break,
        }
    }
    closed.store(true, Ordering::Release);
    let mut map = pending.lock().unwrap_or_else(PoisonError::into_inner);
    for (_, call) in map.drain() {
        if let PendingCall::Unary(tx) = call {
            let _ = tx.send(Err("agent-server connection closed".to_owned()));
        }
    }
    let _ = closed_tx.send(());
}

fn dispatch_rpc_frames(
    value: Value,
    pending: &Mutex<HashMap<String, PendingCall>>,
    out_tx: &Sender<Value>,
) {
    match value {
        Value::Array(items) => {
            for item in items {
                dispatch_single_rpc_frame(item, pending, out_tx);
            }
        }
        other => dispatch_single_rpc_frame(other, pending, out_tx),
    }
}

fn dispatch_single_rpc_frame(
    frame: Value,
    pending: &Mutex<HashMap<String, PendingCall>>,
    out_tx: &Sender<Value>,
) {
    let tag = frame.get("_tag").and_then(Value::as_str).unwrap_or("");
    match tag {
        "Ping" => {
            let _ = out_tx.send(json!({ "_tag": "Pong" }));
        }
        "Exit" => {
            let req_id = frame_request_id(&frame);
            let call = pending
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .remove(&req_id);
            if let Some(PendingCall::Unary(tx)) = call {
                let exit = frame.get("exit").cloned().unwrap_or(Value::Null);
                let res = parse_rpc_exit(&exit);
                let _ = tx.send(res);
            }
        }
        "Chunk" => {
            let req_id = frame_request_id(&frame);
            let values = frame
                .get("values")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            let _ = out_tx.send(json!({ "_tag": "Ack", "requestId": req_id }));
            let handler = {
                let map = pending.lock().unwrap_or_else(PoisonError::into_inner);
                match map.get(&req_id) {
                    Some(PendingCall::Stream(h)) => Some(Arc::clone(h)),
                    _ => None,
                }
            };
            if let Some(handler) = handler {
                for item in values {
                    handler(item);
                }
            }
        }
        _ => {}
    }
}

fn frame_request_id(frame: &Value) -> String {
    match frame.get("requestId") {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Number(n)) => n.to_string(),
        _ => String::new(),
    }
}

fn parse_rpc_exit(exit: &Value) -> Result<Value, String> {
    match exit.get("_tag").and_then(Value::as_str) {
        Some("Success") => Ok(exit.get("value").cloned().unwrap_or(Value::Null)),
        Some("Failure") => {
            let msg = extract_error_message(exit.get("cause").unwrap_or(exit));
            Err(msg)
        }
        _ => Ok(exit.clone()),
    }
}

fn extract_error_message(v: &Value) -> String {
    if let Some(s) = v.as_str() {
        return s.to_owned();
    }
    for pointer in [
        "/error/message",
        "/defect/message",
        "/failures/0/error/message",
        "/failures/0/defect/message",
        "/message",
    ] {
        if let Some(s) = v.pointer(pointer).and_then(Value::as_str)
            && !s.is_empty()
        {
            return s.to_owned();
        }
    }
    v.to_string()
}

/// Per-thread state maintained from `subscribeShell` and `subscribeThread`.
#[derive(Clone, Debug, Default)]
struct ThreadRecord {
    summary: Option<SessionSummary>,
    active_run_id: Option<String>,
    project_id: Option<String>,
    tags: BTreeMap<String, String>,
    harness: String,
    cwd: String,
    events: Vec<AcpmuxEvent>,
    next_seq: u64,
    assistant_text_lens: HashMap<String, usize>,
    seen_permissions: HashSet<String>,
    subscription_id: Option<String>,
}

struct TurnRoute {
    tx: Sender<TurnSignal>,
    spoke: bool,
    completed: bool,
}

#[derive(Default)]
struct SharedState {
    projects_by_root: HashMap<String, String>,
    projects_by_id: HashMap<String, String>,
    threads: HashMap<String, ThreadRecord>,
    turns: HashMap<String, TurnRoute>,
    config_cache: Option<Value>,
}

/// The cmux Agent Server client implementing [`AgentPort`] over Orchestration V2 HTTP + WebSocket RPC.
pub struct AgentServerClient {
    hint_home: PathBuf,
    conn: Mutex<Option<Arc<WsRpcConnection>>>,
    state: Arc<Mutex<SharedState>>,
    preset: Option<Preset>,
    required: Vec<Preset>,
    starts: bool,
}

impl AgentServerClient {
    pub fn new(
        hint_home: PathBuf,
        preset: Option<Preset>,
        required: Vec<Preset>,
    ) -> Arc<AgentServerClient> {
        Arc::new(Self::build(hint_home, preset, required, true))
    }

    pub fn joining(hint_home: PathBuf) -> Arc<AgentServerClient> {
        Arc::new(Self::build(hint_home, None, Vec::new(), false))
    }

    fn build(
        hint_home: PathBuf,
        preset: Option<Preset>,
        required: Vec<Preset>,
        starts: bool,
    ) -> Self {
        Self {
            hint_home,
            conn: Mutex::new(None),
            state: Arc::new(Mutex::new(SharedState::default())),
            preset,
            required,
            starts,
        }
    }

    fn connection(&self) -> Result<Arc<WsRpcConnection>, String> {
        self.conn
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
            .filter(|c| !c.is_closed())
            .ok_or_else(|| "agent-server is not connected".to_owned())
    }

    /// Runs the background WebSocket connection loop, subscribing to `orchestration.subscribeShell`,
    /// translating updates into [`AgentEvent`], and reconnecting with exponential backoff on drops.
    pub fn spawn_link(self: &Arc<Self>, sink: Sink, log: Arc<dyn Fn(&str) + Send + Sync>) {
        let this = self.clone();
        let report = log.clone();
        let spawned = std::thread::Builder::new()
            .name("agent-server-link".into())
            .spawn(move || {
                let mut delay = RECONNECT_MIN;
                let mut last_error = String::new();
                loop {
                    let started = Instant::now();
                    match this.connect_once(&sink, &*log) {
                        Ok(closed) => {
                            last_error.clear();
                            let _ = closed.recv();
                            log("agent-server connection closed");
                        }
                        Err(err) if err == last_error => {}
                        Err(err) => {
                            log(&format!("agent-server: {err}"));
                            last_error = err;
                        }
                    }
                    *this.conn.lock().unwrap_or_else(PoisonError::into_inner) = None;
                    {
                        let mut st = this.state.lock().unwrap_or_else(PoisonError::into_inner);
                        for (_, turn) in st.turns.drain() {
                            if !turn.completed {
                                let _ = turn.tx.send(TurnSignal::Lost);
                            }
                        }
                        for rec in st.threads.values_mut() {
                            rec.subscription_id = None;
                        }
                    }
                    sink(AgentEvent::Down);
                    if !this.starts && started.elapsed() > Duration::from_secs(60) {
                        delay = RECONNECT_MIN;
                    } else if started.elapsed() > Duration::from_secs(30) {
                        delay = RECONNECT_MIN;
                    }
                    std::thread::sleep(delay);
                    delay = (delay * 2).min(RECONNECT_MAX);
                }
            });
        if let Err(err) = spawned {
            report(&format!("agent-server: cannot start link thread: {err}"));
        }
    }

    fn connect_once(&self, sink: &Sink, log: &dyn Fn(&str)) -> Result<Receiver<()>, String> {
        let endpoint = discover_endpoint(Some(&self.hint_home))?;
        let (conn, closed_rx) = WsRpcConnection::connect(endpoint.clone())?;

        // Fetch server config so provider/model catalog is ready immediately.
        if let Ok(cfg) = conn.request("server.getConfig", json!({}), RPC_TIMEOUT) {
            self.state
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .config_cache = Some(cfg);
        }

        // Subscribe to orchestration.subscribeShell.
        let (up_tx, up_rx) = mpsc::channel::<Vec<SessionSummary>>();
        let up_tx = Arc::new(Mutex::new(Some(up_tx)));
        let state = self.state.clone();
        let sink_clone = sink.clone();
        conn.subscribe("orchestration.subscribeShell", json!({}), move |item| {
            handle_shell_stream_item(&state, &sink_clone, &up_tx, item);
        })?;

        let initial_sessions = up_rx
            .recv_timeout(RPC_TIMEOUT)
            .unwrap_or_default();

        *self.conn.lock().unwrap_or_else(PoisonError::into_inner) = Some(conn);
        log(&format!("agent-server connected at {}", endpoint.http_url));
        sink(AgentEvent::Up(initial_sessions));
        Ok(closed_rx)
    }

    fn ensure_project(&self, conn: &WsRpcConnection, cwd: &Path) -> Result<String, String> {
        let root = if cwd.as_os_str().is_empty() {
            std::env::var("HOME").unwrap_or_else(|_| "/tmp".to_owned())
        } else {
            cwd.display().to_string()
        };
        {
            let st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            if let Some(id) = st.projects_by_root.get(&root) {
                return Ok(id.clone());
            }
        }
        let project_id = new_id("proj");
        let title = Path::new(&root)
            .file_name()
            .and_then(|n| n.to_str())
            .filter(|s| !s.is_empty())
            .unwrap_or("workspace")
            .to_owned();
        let body = json!({
            "type": "project.create",
            "commandId": new_id("cmd"),
            "projectId": project_id,
            "title": title,
            "workspaceRoot": root,
        });
        let _ = conn.http_post_json("/api/projects/mutate", &body).or_else(|_| {
            conn.request("projects.mutate", body, RPC_TIMEOUT)
        })?;
        let mut st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        st.projects_by_root.insert(root.clone(), project_id.clone());
        st.projects_by_id.insert(project_id.clone(), root);
        Ok(project_id)
    }

    fn resolve_model_selection(&self, spec: &SessionSpec) -> Value {
        let st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let (instance_id, default_model) = match_provider_for_harness(st.config_cache.as_ref(), &spec.harness);
        let model = spec
            .model
            .clone()
            .filter(|m| !m.trim().is_empty())
            .unwrap_or(default_model);
        json!({
            "instanceId": instance_id,
            "model": model,
        })
    }

    fn ensure_thread_subscribed(&self, conn: &WsRpcConnection, thread_id: &str) -> Result<(), String> {
        {
            let st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            if st
                .threads
                .get(thread_id)
                .and_then(|r| r.subscription_id.as_ref())
                .is_some()
            {
                return Ok(());
            }
        }
        let state = self.state.clone();
        let tid = thread_id.to_owned();
        let sub_id = conn.subscribe(
            "orchestration.subscribeThread",
            json!({ "threadId": thread_id }),
            move |item| {
                handle_thread_stream_item(&state, &tid, item);
            },
        )?;
        let mut st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        st.threads
            .entry(thread_id.to_owned())
            .or_default()
            .subscription_id = Some(sub_id);
        Ok(())
    }

    fn dispatch_command(&self, conn: &WsRpcConnection, command: Value) -> Result<Value, String> {
        conn.request("orchestration.dispatchCommand", command, RPC_TIMEOUT)
    }

    fn dispatch_message(
        &self,
        session: &str,
        blocks: Vec<Value>,
        prompt_id: &str,
        dispatch_mode: Value,
    ) -> Result<(), String> {
        let conn = self.connection()?;
        self.ensure_thread_subscribed(&conn, session)?;
        let text = blocks_to_text(&blocks);
        let message_id = if prompt_id.trim().is_empty() {
            new_id("msg")
        } else {
            prompt_id.to_owned()
        };
        let command = json!({
            "type": "message.dispatch",
            "createdBy": "agent",
            "creationSource": "server",
            "commandId": new_id("cmd"),
            "threadId": session,
            "messageId": message_id,
            "text": text,
            "attachments": [],
            "dispatchMode": dispatch_mode,
        });
        self.dispatch_command(&conn, command).map(|_| ())
    }
}

impl AgentPort for AgentServerClient {
    fn new_session(&self, spec: &SessionSpec) -> Result<String, String> {
        self.new_session_watching(spec, &mut |_| true)
    }

    fn new_session_watching(
        &self,
        spec: &SessionSpec,
        _keep_waiting: &mut dyn FnMut(Duration) -> bool,
    ) -> Result<String, String> {
        let conn = self.connection()?;
        let project_id = self.ensure_project(&conn, &spec.cwd)?;
        let thread_id = new_id("thread");
        let title = if spec.name.trim().is_empty() {
            thread_id.clone()
        } else {
            spec.name.clone()
        };
        let runtime_mode = policy_to_runtime_mode(&spec.policy);
        let model_selection = self.resolve_model_selection(spec);
        let command = json!({
            "type": "thread.create",
            "createdBy": "agent",
            "creationSource": "server",
            "commandId": new_id("cmd"),
            "threadId": thread_id,
            "projectId": project_id,
            "title": title,
            "modelSelection": model_selection,
            "runtimeMode": runtime_mode,
            "interactionMode": "default",
            "branch": Value::Null,
            "worktreePath": Value::Null,
        });
        self.dispatch_command(&conn, command)?;
        {
            let mut st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            let rec = st.threads.entry(thread_id.clone()).or_default();
            rec.project_id = Some(project_id);
            rec.tags = spec.tags.clone();
            rec.harness = spec.harness.clone();
            rec.cwd = spec.cwd.display().to_string();
            rec.summary = Some(SessionSummary {
                session_id: thread_id.clone(),
                name: title,
                harness: spec.harness.clone(),
                cwd: rec.cwd.clone(),
                status: SessionStatus::Ready,
                pending_permissions: 0,
                state_seq: 0,
                last_seq: Some(0),
                turn_count: Some(0),
                preview: None,
                last_prompt: None,
                last_message: None,
                tags: spec.tags.clone(),
            });
        }
        let _ = self.ensure_thread_subscribed(&conn, &thread_id);
        Ok(thread_id)
    }

    fn new_plain_session(&self, spec: &SessionSpec) -> Result<String, String> {
        self.new_session(spec)
    }

    fn start_prompt(
        &self,
        session: &str,
        blocks: Vec<Value>,
        prompt_id: &str,
        signals: Sender<TurnSignal>,
    ) -> Result<(), String> {
        {
            let mut st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            st.turns.insert(
                session.to_owned(),
                TurnRoute {
                    tx: signals.clone(),
                    spoke: false,
                    completed: false,
                },
            );
            let rec = st.threads.entry(session.to_owned()).or_default();
            append_synth_event(
                rec,
                session,
                "mux",
                "user_message",
                json!({ "promptId": prompt_id, "text": blocks_to_text(&blocks) }),
            );
            append_synth_event(rec, session, "mux", "turn_started", json!({}));
        }
        if let Err(err) = self.dispatch_message(
            session,
            blocks,
            prompt_id,
            json!({ "type": "start_immediately" }),
        ) {
            let _ = signals.send(TurnSignal::Done(Err(err.clone())));
            return Err(err);
        }
        Ok(())
    }

    fn events(&self, session: &str, after: u64) -> Result<Vec<AcpmuxEvent>, String> {
        let local: Vec<AcpmuxEvent> = {
            let st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            st.threads
                .get(session)
                .map(|rec| {
                    rec.events
                        .iter()
                        .filter(|e| e.seq > after)
                        .cloned()
                        .collect()
                })
                .unwrap_or_default()
        };
        if !local.is_empty() {
            return Ok(local);
        }
        if let Ok(conn) = self.connection() {
            let encoded = url::form_urlencoded::byte_serialize(session.as_bytes()).collect::<String>();
            if let Ok(snapshot) = conn.http_get_json(&format!("/api/orchestration/threads/{encoded}")) {
                let projection = snapshot.get("projection").unwrap_or(&snapshot);
                let mut st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
                let rec = st.threads.entry(session.to_owned()).or_default();
                ingest_thread_projection(rec, session, projection);
                return Ok(rec
                    .events
                    .iter()
                    .filter(|e| e.seq > after)
                    .cloned()
                    .collect());
            }
        }
        Ok(Vec::new())
    }

    fn end_session(&self, session: &str) -> Result<(), String> {
        let sub_id = {
            let mut st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            st.turns.remove(session);
            st.threads
                .get_mut(session)
                .and_then(|r| r.subscription_id.take())
        };
        let conn = self.connection()?;
        if let Some(sub_id) = sub_id {
            conn.interrupt(&sub_id);
        }
        let _ = self.dispatch_command(
            &conn,
            json!({
                "type": "thread.stop",
                "commandId": new_id("cmd"),
                "threadId": session,
                "reason": "session ended by chief",
            }),
        );
        self.dispatch_command(
            &conn,
            json!({
                "type": "thread.delete",
                "commandId": new_id("cmd"),
                "threadId": session,
            }),
        )
        .map(|_| ())
    }

    fn find(&self, name: &str) -> Result<Option<String>, String> {
        let st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        if st.threads.contains_key(name) {
            return Ok(Some(name.to_owned()));
        }
        let mut matches = st.threads.iter().filter_map(|(id, rec)| {
            let summary = rec.summary.as_ref()?;
            (summary.name == name).then(|| id.clone())
        });
        let first = matches.next();
        if matches.next().is_some() {
            return Err(format!("find: {name:?} names several threads; use the thread id"));
        }
        Ok(first)
    }

    fn session_names(&self) -> Result<Vec<String>, String> {
        let st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        Ok(st
            .threads
            .values()
            .filter_map(|rec| rec.summary.as_ref().map(|s| s.name.clone()))
            .collect())
    }

    fn session(&self, id: &str) -> Result<Option<SessionSummary>, String> {
        let st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        Ok(st.threads.get(id).and_then(|rec| rec.summary.clone()))
    }

    fn cancel(&self, session: &str) -> Result<(), String> {
        let conn = self.connection()?;
        let active_run = {
            let st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            st.threads.get(session).and_then(|r| r.active_run_id.clone())
        };
        if let Some(run_id) = active_run {
            self.dispatch_command(
                &conn,
                json!({
                    "type": "run.interrupt",
                    "commandId": new_id("cmd"),
                    "threadId": session,
                    "runId": run_id,
                    "reason": "cancelled by chief",
                }),
            )
            .map(|_| ())
        } else {
            self.dispatch_command(
                &conn,
                json!({
                    "type": "thread.stop",
                    "commandId": new_id("cmd"),
                    "threadId": session,
                    "reason": "cancelled by chief",
                }),
            )
            .map(|_| ())
        }
    }

    fn set_mode(&self, session: &str, mode: &str) -> Result<(), String> {
        let conn = self.connection()?;
        let runtime_mode = match mode {
            "bypassPermissions" | "agent-full-access" | "full-access" => "full-access",
            "auto" => "auto-accept-edits",
            _ => "approval-required",
        };
        self.dispatch_command(
            &conn,
            json!({
                "type": "thread.runtime-mode.set",
                "commandId": new_id("cmd"),
                "threadId": session,
                "runtimeMode": runtime_mode,
            }),
        )
        .map(|_| ())
    }

    fn offered_models(&self, harness: &str) -> Result<Vec<Value>, String> {
        let config = self.fetch_or_cached_config()?;
        Ok(models_for_harness(&config, harness))
    }

    fn harness_catalog(&self) -> Result<Value, String> {
        let config = self.fetch_or_cached_config()?;
        Ok(server_config_to_harness_catalog(&config))
    }

    fn respond_permission(
        &self,
        session: &str,
        permission: &str,
        option: Option<&str>,
    ) -> Result<(), String> {
        let conn = self.connection()?;
        let decision = map_approval_decision(option);
        self.dispatch_command(
            &conn,
            json!({
                "type": "runtime-request.respond",
                "commandId": new_id("cmd"),
                "threadId": session,
                "requestId": permission,
                "decision": decision,
            }),
        )
        .map(|_| ())
    }

    fn start_steer(
        &self,
        session: &str,
        blocks: Vec<Value>,
        prompt_id: &str,
    ) -> Result<SteerWait, String> {
        let active_run = {
            let st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            st.threads.get(session).and_then(|r| r.active_run_id.clone())
        };
        let mode = match active_run {
            Some(run_id) => json!({ "type": "steer_active", "targetRunId": run_id }),
            None => json!({ "type": "start_immediately" }),
        };
        let res = self.dispatch_message(session, blocks, prompt_id, mode);
        Ok(Box::new(move || res))
    }

    fn start_steer_now(
        &self,
        session: &str,
        blocks: Vec<Value>,
        prompt_id: &str,
    ) -> Result<SteerWait, String> {
        let active_run = {
            let st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            st.threads.get(session).and_then(|r| r.active_run_id.clone())
        };
        let mode = match active_run {
            Some(run_id) => json!({ "type": "restart_active", "targetRunId": run_id }),
            None => json!({ "type": "start_immediately" }),
        };
        let res = self.dispatch_message(session, blocks, prompt_id, mode);
        Ok(Box::new(move || res))
    }

    fn trust_folder(&self, _cwd: &Path) -> Result<(), String> {
        Ok(())
    }

    fn preset_installed(&self, name: &str) -> Option<bool> {
        let known = self.preset.iter().chain(self.required.iter()).any(|p| p.name == name);
        Some(known)
    }
}

impl AgentServerClient {
    fn fetch_or_cached_config(&self) -> Result<Value, String> {
        if let Ok(conn) = self.connection()
            && let Ok(cfg) = conn.request("server.getConfig", json!({}), RPC_TIMEOUT)
        {
            self.state
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .config_cache = Some(cfg.clone());
            return Ok(cfg);
        }
        let st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        st.config_cache
            .clone()
            .ok_or_else(|| "agent-server config is unavailable".to_owned())
    }
}

/// One-shot `server.getConfig` query translated into Chief's harness catalog JSON shape.
pub fn query_harnesses(hint_home: &Path, _log: &dyn Fn(&str)) -> Result<Value, String> {
    let endpoint = discover_endpoint(Some(hint_home))?;
    let (conn, _closed) = WsRpcConnection::connect(endpoint)?;
    let result = conn
        .request("server.getConfig", json!({}), RPC_TIMEOUT)
        .map(|cfg| server_config_to_harness_catalog(&cfg));
    conn.close();
    result
}

fn handle_shell_stream_item(
    state: &Mutex<SharedState>,
    sink: &Sink,
    up_tx: &Mutex<Option<Sender<Vec<SessionSummary>>>>,
    item: Value,
) {
    let kind = item.get("kind").and_then(Value::as_str).unwrap_or("");
    match kind {
        "snapshot" => {
            let snapshot = item.get("snapshot").unwrap_or(&Value::Null);
            let mut summaries = Vec::new();
            let mut st = state.lock().unwrap_or_else(PoisonError::into_inner);
            if let Some(projects) = snapshot.get("projects").and_then(Value::as_array) {
                for p in projects {
                    if let (Some(id), Some(root)) = (
                        p.get("id").and_then(Value::as_str),
                        p.get("workspaceRoot").and_then(Value::as_str),
                    ) {
                        st.projects_by_root.insert(root.to_owned(), id.to_owned());
                        st.projects_by_id.insert(id.to_owned(), root.to_owned());
                    }
                }
            }
            if let Some(threads) = snapshot.get("threads").and_then(Value::as_array) {
                for thread in threads {
                    if let Some(summary) = upsert_thread_shell(&mut st, thread, None) {
                        summaries.push(summary);
                    }
                }
            }
            drop(st);
            if let Some(tx) = up_tx.lock().unwrap_or_else(PoisonError::into_inner).take() {
                let _ = tx.send(summaries);
            }
        }
        "project.updated" => {
            if let Some(p) = item.get("project")
                && let (Some(id), Some(root)) = (
                    p.get("id").and_then(Value::as_str),
                    p.get("workspaceRoot").and_then(Value::as_str),
                )
            {
                let mut st = state.lock().unwrap_or_else(PoisonError::into_inner);
                st.projects_by_root.insert(root.to_owned(), id.to_owned());
                st.projects_by_id.insert(id.to_owned(), root.to_owned());
            }
        }
        "thread.updated" => {
            let mut pending_perm = None;
            let summary = {
                let mut st = state.lock().unwrap_or_else(PoisonError::into_inner);
                item.get("thread")
                    .and_then(|t| upsert_thread_shell(&mut st, t, Some(&mut pending_perm)))
            };
            if let Some(summary) = summary {
                sink(AgentEvent::SessionChanged(summary));
            }
            if let Some((session_id, permission_id, request)) = pending_perm {
                sink(AgentEvent::Permission {
                    session_id,
                    permission_id,
                    request,
                });
            }
        }
        "thread.removed" => {
            if let Some(thread_id) = item.get("threadId").and_then(Value::as_str) {
                let closed_summary = {
                    let mut st = state.lock().unwrap_or_else(PoisonError::into_inner);
                    st.threads.get_mut(thread_id).and_then(|rec| {
                        rec.active_run_id = None;
                        rec.summary.as_mut().map(|s| {
                            s.status = SessionStatus::Closed;
                            s.clone()
                        })
                    })
                };
                if let Some(summary) = closed_summary {
                    sink(AgentEvent::SessionChanged(summary));
                }
            }
        }
        _ => {}
    }
}

fn upsert_thread_shell(
    st: &mut SharedState,
    thread: &Value,
    mut new_permission: Option<&mut Option<(String, String, Value)>>,
) -> Option<SessionSummary> {
    let thread_id = thread.get("id").and_then(Value::as_str)?.to_owned();
    let project_id = thread
        .get("projectId")
        .and_then(Value::as_str)
        .map(str::to_owned);
    let cwd = project_id
        .as_deref()
        .and_then(|pid| st.projects_by_id.get(pid).cloned())
        .or_else(|| {
            thread
                .get("worktreePath")
                .and_then(Value::as_str)
                .map(str::to_owned)
        })
        .unwrap_or_default();
    let rec = st.threads.entry(thread_id.clone()).or_default();
    if let Some(pid) = project_id {
        rec.project_id = Some(pid);
    }
    if !cwd.is_empty() {
        rec.cwd = cwd.clone();
    }
    rec.active_run_id = thread
        .get("activeRunId")
        .and_then(Value::as_str)
        .map(str::to_owned);

    let title = thread
        .get("title")
        .and_then(Value::as_str)
        .unwrap_or(&thread_id)
        .to_owned();
    let harness = thread
        .get("providerInstanceId")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .unwrap_or_else(|| rec.harness.clone());
    if !harness.is_empty() {
        rec.harness = harness.clone();
    }
    let status = map_shell_status(
        thread.get("status").and_then(Value::as_str).unwrap_or("idle"),
        thread.get("deletedAt").is_some_and(|v| !v.is_null()),
    );
    let pending_req = thread
        .get("pendingRuntimeRequest")
        .filter(|v| !v.is_null());
    let pending_permissions = u64::from(pending_req.is_some());
    if let (Some(out), Some(req)) = (new_permission.as_deref_mut(), pending_req)
        && let Some(req_id) = req.get("id").and_then(Value::as_str)
        && rec.seen_permissions.insert(req_id.to_owned())
    {
        *out = Some((thread_id.clone(), req_id.to_owned(), req.clone()));
    }
    let last_message = thread
        .get("latestVisibleMessage")
        .filter(|v| !v.is_null())
        .and_then(|m| {
            let role = match m.get("role").and_then(Value::as_str) {
                Some("assistant") => "agent",
                Some(other) => other,
                None => "agent",
            };
            let text = m.get("text").and_then(Value::as_str)?;
            Some(LastMessage {
                role: role.to_owned(),
                text: text.to_owned(),
            })
        });
    let summary = SessionSummary {
        session_id: thread_id,
        name: title,
        harness,
        cwd: rec.cwd.clone(),
        status,
        pending_permissions,
        state_seq: rec.next_seq,
        last_seq: Some(rec.next_seq),
        turn_count: None,
        preview: last_message.as_ref().map(|m| m.text.clone()),
        last_prompt: None,
        last_message,
        tags: rec.tags.clone(),
    };
    rec.summary = Some(summary.clone());
    Some(summary)
}

fn handle_thread_stream_item(state: &Mutex<SharedState>, thread_id: &str, item: Value) {
    let kind = item.get("kind").and_then(Value::as_str).unwrap_or("");
    let mut st = state.lock().unwrap_or_else(PoisonError::into_inner);
    match kind {
        "snapshot" => {
            if let Some(projection) = item.get("projection") {
                let rec = st.threads.entry(thread_id.to_owned()).or_default();
                ingest_thread_projection(rec, thread_id, projection);
            }
        }
        "event" => {
            let Some(event) = item.get("event") else { return };
            let ev_type = event.get("type").and_then(Value::as_str).unwrap_or("");
            let payload = event.get("payload").unwrap_or(event);
            let rec = st.threads.entry(thread_id.to_owned()).or_default();
            let mut signal: Option<TurnSignal> = None;

            if matches!(ev_type, "run.created" | "run.updated" | "run.started" | "run.queued") {
                if let Some(run_id) = payload
                    .get("id")
                    .or_else(|| payload.get("runId"))
                    .or_else(|| event.get("runId"))
                    .or_else(|| event.pointer("/run/id"))
                    .and_then(Value::as_str)
                {
                    rec.active_run_id = Some(run_id.to_owned());
                }
            }

            if ev_type == "message.updated" || ev_type.contains("message") || ev_type.contains("delta") || ev_type.contains("assistant") {
                let role = payload
                    .get("role")
                    .or_else(|| event.pointer("/message/role"))
                    .and_then(Value::as_str);
                let is_assistant = role.is_none() || role == Some("assistant");
                if is_assistant {
                    let emitted_delta: Option<String> = if let Some(delta) = payload
                        .get("delta")
                        .or_else(|| event.get("delta"))
                        .and_then(Value::as_str)
                        .filter(|s| !s.is_empty())
                    {
                        Some(delta.to_owned())
                    } else if let Some(full_text) = payload
                        .get("text")
                        .or_else(|| event.get("text"))
                        .or_else(|| event.pointer("/message/text"))
                        .and_then(Value::as_str)
                        .filter(|s| !s.is_empty())
                    {
                        let msg_key = payload
                            .get("id")
                            .or_else(|| payload.get("messageId"))
                            .and_then(Value::as_str)
                            .unwrap_or("_default")
                            .to_owned();
                        let prev_len = rec.assistant_text_lens.get(&msg_key).copied().unwrap_or(0);
                        if full_text.len() > prev_len && full_text.is_char_boundary(prev_len) {
                            let suffix = full_text[prev_len..].to_owned();
                            rec.assistant_text_lens.insert(msg_key, full_text.len());
                            Some(suffix)
                        } else if full_text.len() < prev_len {
                            rec.assistant_text_lens.insert(msg_key, full_text.len());
                            Some(full_text.to_owned())
                        } else {
                            None
                        }
                    } else {
                        None
                    };

                    if let Some(delta) = emitted_delta
                        && !delta.is_empty()
                    {
                        append_synth_event(
                            rec,
                            thread_id,
                            "in",
                            "agent_message_chunk",
                            json!({
                                "params": {
                                    "update": {
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": { "type": "text", "text": delta }
                                    }
                                }
                            }),
                        );
                        signal = Some(TurnSignal::Streamed);
                    }
                }
            }

            let run_status = payload
                .get("status")
                .or_else(|| event.get("status"))
                .or_else(|| event.pointer("/run/status"))
                .and_then(Value::as_str);
            let is_run_event = ev_type.starts_with("run.");
            let is_terminal = matches!(
                ev_type,
                "run.completed" | "run.failed" | "run.cancelled" | "run.interrupted"
            ) || (is_run_event
                && matches!(
                    run_status,
                    Some("completed" | "failed" | "cancelled" | "interrupted" | "rolled_back")
                ));
            if is_terminal {
                rec.active_run_id = None;
                let failed = ev_type == "run.failed" || run_status == Some("failed");
                let cancelled = matches!(ev_type, "run.cancelled" | "run.interrupted")
                    || matches!(run_status, Some("cancelled" | "interrupted" | "rolled_back"));
                if failed {
                    let err_text = payload
                        .pointer("/failure/message")
                        .or_else(|| payload.get("error"))
                        .or_else(|| event.get("error"))
                        .or_else(|| event.pointer("/failure/message"))
                        .and_then(Value::as_str)
                        .unwrap_or("run failed")
                        .to_owned();
                    append_synth_event(
                        rec,
                        thread_id,
                        "mux",
                        "turn_error",
                        json!({ "error": err_text }),
                    );
                    signal = Some(TurnSignal::Done(Err(err_text)));
                } else {
                    let stop_reason = if cancelled { "cancelled" } else { "end_turn" };
                    append_synth_event(
                        rec,
                        thread_id,
                        "mux",
                        "turn_end",
                        json!({ "stopReason": stop_reason }),
                    );
                    signal = Some(TurnSignal::Done(Ok(json!({ "stopReason": stop_reason }))));
                }
            } else if signal.is_none() {
                signal = Some(TurnSignal::Changed);
            }

            if let Some(sig) = signal
                && let Some(turn) = st.turns.get_mut(thread_id)
            {
                let send_sig = match &sig {
                    TurnSignal::Streamed if !turn.spoke => {
                        turn.spoke = true;
                        TurnSignal::Changed
                    }
                    TurnSignal::Done(_) => {
                        turn.completed = true;
                        sig
                    }
                    other => other.clone(),
                };
                let _ = turn.tx.send(send_sig);
            }
        }
        _ => {}
    }
}

fn ingest_thread_projection(rec: &mut ThreadRecord, thread_id: &str, projection: &Value) {
    if !rec.events.is_empty() {
        return;
    }
    if let Some(messages) = projection.get("messages").and_then(Value::as_array) {
        for msg in messages {
            let role = msg.get("role").and_then(Value::as_str).unwrap_or("");
            let text = msg.get("text").and_then(Value::as_str).unwrap_or("");
            let msg_id = msg.get("id").and_then(Value::as_str).unwrap_or("");
            match role {
                "user" => {
                    append_synth_event(
                        rec,
                        thread_id,
                        "mux",
                        "user_message",
                        json!({ "promptId": msg_id, "text": text }),
                    );
                    append_synth_event(rec, thread_id, "mux", "turn_started", json!({}));
                }
                "assistant" => {
                    append_synth_event(
                        rec,
                        thread_id,
                        "in",
                        "agent_message_chunk",
                        json!({
                            "params": {
                                "update": {
                                    "sessionUpdate": "agent_message_chunk",
                                    "content": { "type": "text", "text": text }
                                }
                            }
                        }),
                    );
                    append_synth_event(
                        rec,
                        thread_id,
                        "mux",
                        "turn_end",
                        json!({ "stopReason": "end_turn" }),
                    );
                }
                _ => {}
            }
        }
    }
}

fn append_synth_event(
    rec: &mut ThreadRecord,
    session_id: &str,
    dir: &str,
    kind: &str,
    msg: Value,
) {
    rec.next_seq += 1;
    let map = match msg {
        Value::Object(map) => map,
        _ => Map::new(),
    };
    let at = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .and_then(|d| u64::try_from(d.as_millis()).ok());
    rec.events.push(AcpmuxEvent {
        session_id: Some(session_id.to_owned()),
        seq: rec.next_seq,
        at,
        dir: dir.to_owned(),
        kind: kind.to_owned(),
        msg: map,
        valid: true,
    });
}

fn blocks_to_text(blocks: &[Value]) -> String {
    let mut parts = Vec::new();
    for block in blocks {
        if let Some(text) = block.get("text").and_then(Value::as_str) {
            parts.push(text.to_owned());
        } else if let Some(text) = block.as_str() {
            parts.push(text.to_owned());
        }
    }
    parts.join("\n")
}

fn policy_to_runtime_mode(policy: &str) -> &'static str {
    match policy {
        "approve-all" | "full-access" => "full-access",
        "auto" | "auto-accept-edits" => "auto-accept-edits",
        _ => "approval-required",
    }
}

fn map_approval_decision(option: Option<&str>) -> &'static str {
    match option {
        None => "cancel",
        Some("allow_always" | "acceptForSession" | "always") => "acceptForSession",
        Some("deny" | "reject" | "decline" | "reject_once" | "reject_always") => "decline",
        Some(_) => "accept",
    }
}

fn map_shell_status(status: &str, deleted: bool) -> SessionStatus {
    if deleted {
        return SessionStatus::Closed;
    }
    match status {
        "queued" | "preparing" | "starting" | "running" => SessionStatus::Running,
        "waiting" => SessionStatus::Waiting,
        "idle" | "completed" | "failed" | "cancelled" | "interrupted" => SessionStatus::Ready,
        _ => SessionStatus::Idle,
    }
}

fn match_provider_for_harness(config: Option<&Value>, harness: &str) -> (String, String) {
    let providers = config
        .and_then(|c| c.get("providers"))
        .and_then(Value::as_array);
    let wanted_claude = harness.starts_with("claude");
    let wanted_codex = harness.starts_with("codex");
    if let Some(providers) = providers {
        for p in providers {
            let instance_id = p
                .get("instanceId")
                .or_else(|| p.get("provider"))
                .and_then(Value::as_str)
                .unwrap_or("");
            let driver = p
                .get("driver")
                .or_else(|| p.get("provider"))
                .and_then(Value::as_str)
                .unwrap_or("");
            let matches_exact = instance_id == harness;
            let matches_family = (wanted_claude && (driver.contains("claude") || instance_id.contains("claude")))
                || (wanted_codex && (driver.contains("codex") || instance_id.contains("codex")));
            if matches_exact || matches_family {
                let model = p
                    .get("models")
                    .and_then(Value::as_array)
                    .and_then(|arr| {
                        arr.iter()
                            .find(|m| m.get("isDefault") == Some(&Value::Bool(true)))
                            .or_else(|| arr.first())
                    })
                    .and_then(|m| m.get("slug").and_then(Value::as_str))
                    .unwrap_or("default")
                    .to_owned();
                if !instance_id.is_empty() {
                    return (instance_id.to_owned(), model);
                }
            }
        }
    }
    if wanted_claude {
        ("claudeAgent".to_owned(), "claude-sonnet-4-5".to_owned())
    } else if wanted_codex {
        ("codex".to_owned(), "gpt-5.4".to_owned())
    } else {
        (harness.to_owned(), "default".to_owned())
    }
}

fn models_for_harness(config: &Value, harness: &str) -> Vec<Value> {
    let (target_id, _) = match_provider_for_harness(Some(config), harness);
    let Some(providers) = config.get("providers").and_then(Value::as_array) else {
        return Vec::new();
    };
    for p in providers {
        let id = p
            .get("instanceId")
            .or_else(|| p.get("provider"))
            .and_then(Value::as_str)
            .unwrap_or("");
        if id == target_id {
            return p
                .get("models")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|m| {
                    let slug = m.get("slug").and_then(Value::as_str)?;
                    let name = m.get("name").and_then(Value::as_str).unwrap_or(slug);
                    Some(json!({ "id": slug, "name": name }))
                })
                .collect();
        }
    }
    Vec::new()
}

/// Translates Agent Server `ServerConfig` into the harness catalog shape expected by Chief's gate.
pub(crate) fn server_config_to_harness_catalog(config: &Value) -> Value {
    let mut harnesses = Map::new();
    if let Some(providers) = config.get("providers").and_then(Value::as_array) {
        for p in providers {
            let id = p
                .get("instanceId")
                .or_else(|| p.get("provider"))
                .and_then(Value::as_str)
                .unwrap_or("");
            let driver = p
                .get("driver")
                .or_else(|| p.get("provider"))
                .and_then(Value::as_str)
                .unwrap_or(id);
            if id.is_empty() {
                continue;
            }
            let (kind, family, argv0) = if driver.contains("claude") || id.contains("claude") {
                ("claude-stdio", "claude", "claude")
            } else if driver.contains("codex") || id.contains("codex") {
                ("codex", "codex", "codex")
            } else {
                ("acp", "other", id)
            };
            let entry = json!({
                "kind": kind,
                "family": family,
                "command": argv0,
                "argv": [argv0],
            });
            harnesses.insert(id.to_owned(), entry.clone());
            if family == "claude" && !harnesses.contains_key("claude") {
                harnesses.insert("claude".to_owned(), entry);
            } else if family == "codex" && !harnesses.contains_key("codex") {
                harnesses.insert("codex".to_owned(), entry);
            }
        }
    }
    json!({
        "harnesses": Value::Object(harnesses),
        DAEMON_FEATURES: {
            "builtinPresets": true,
            "brainPresets": true,
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn discovers_endpoint_from_env_vars() {
        let ep = discover_endpoint_with(None, |k| match k {
            "CMUX_AGENT_SERVER_URL" => Some("http://127.0.0.1:4321/".to_owned()),
            "CMUX_AGENT_SERVER_TOKEN" => Some("tok-123".to_owned()),
            _ => None,
        })
        .unwrap();
        assert_eq!(ep.http_url, "http://127.0.0.1:4321");
        assert_eq!(ep.ws_url, "ws://127.0.0.1:4321");
        assert_eq!(ep.bootstrap_token, "tok-123");
    }

    #[test]
    fn discovers_endpoint_from_runtime_endpoint_json() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join("runtime-endpoint.json"),
            r#"{"httpUrl":"http://127.0.0.1:9911","wsUrl":"ws://127.0.0.1:9911","port":9911,"bootstrapToken":"boot-xyz"}"#,
        )
        .unwrap();
        let ep = discover_endpoint_with(Some(dir.path()), |_| None).unwrap();
        assert_eq!(ep.http_url, "http://127.0.0.1:9911");
        assert_eq!(ep.ws_url, "ws://127.0.0.1:9911");
        assert_eq!(ep.bootstrap_token, "boot-xyz");
    }

    #[test]
    fn translates_server_config_providers_into_harness_catalog() {
        let cfg = json!({
            "providers": [
                {
                    "instanceId": "claudeAgent",
                    "driver": "claudeAgent",
                    "models": [{ "slug": "claude-sonnet-4-5", "name": "Sonnet 4.5", "isDefault": true }]
                },
                {
                    "instanceId": "codex",
                    "driver": "codex",
                    "models": [{ "slug": "gpt-5.4", "name": "GPT 5.4", "isDefault": true }]
                }
            ]
        });
        let catalog = server_config_to_harness_catalog(&cfg);
        assert_eq!(catalog["harnesses"]["claude"]["kind"], "claude-stdio");
        assert_eq!(catalog["harnesses"]["claude"]["family"], "claude");
        assert_eq!(catalog["harnesses"]["codex"]["family"], "codex");
        let models = models_for_harness(&cfg, "claude");
        assert_eq!(models.len(), 1);
        assert_eq!(models[0]["id"], "claude-sonnet-4-5");
    }

    #[test]
    fn maps_ws_url_with_protocol_and_ticket() {
        let ep = AgentServerEndpoint {
            http_url: "http://127.0.0.1:7777".to_owned(),
            ws_url: "ws://127.0.0.1:7777".to_owned(),
            bootstrap_token: "b".to_owned(),
        };
        assert_eq!(
            build_ws_connect_url(&ep, "t+1"),
            "ws://127.0.0.1:7777/ws?orchestrationProtocol=2&wsTicket=t%2B1"
        );
        let ep_with_query = AgentServerEndpoint {
            http_url: "http://127.0.0.1:7777".to_owned(),
            ws_url: "ws://127.0.0.1:7777/ws?orchestrationProtocol=2".to_owned(),
            bootstrap_token: "b".to_owned(),
        };
        assert_eq!(
            build_ws_connect_url(&ep_with_query, "t+1"),
            "ws://127.0.0.1:7777/ws?orchestrationProtocol=2&wsTicket=t%2B1"
        );
    }

    #[test]
    fn streams_orchestration_v2_payload_events_and_diffs_cumulative_text() {
        let state = Mutex::new(SharedState::default());
        let (tx, rx) = mpsc::channel();
        state.lock().unwrap().turns.insert(
            "t1".to_owned(),
            TurnRoute {
                tx,
                spoke: false,
                completed: false,
            },
        );
        handle_thread_stream_item(
            &state,
            "t1",
            json!({
                "kind": "event",
                "event": {
                    "type": "run.created",
                    "payload": { "id": "run-1", "status": "running" }
                }
            }),
        );
        assert_eq!(
            state.lock().unwrap().threads["t1"].active_run_id.as_deref(),
            Some("run-1")
        );
        // User message must not emit an assistant chunk.
        handle_thread_stream_item(
            &state,
            "t1",
            json!({
                "kind": "event",
                "event": {
                    "type": "message.updated",
                    "payload": { "id": "m-u1", "role": "user", "text": "hello" }
                }
            }),
        );
        // Cumulative assistant updates emit incremental suffixes only.
        handle_thread_stream_item(
            &state,
            "t1",
            json!({
                "kind": "event",
                "event": {
                    "type": "message.updated",
                    "payload": { "id": "m-a1", "role": "assistant", "text": "Hi " }
                }
            }),
        );
        handle_thread_stream_item(
            &state,
            "t1",
            json!({
                "kind": "event",
                "event": {
                    "type": "message.updated",
                    "payload": { "id": "m-a1", "role": "assistant", "text": "Hi there!" }
                }
            }),
        );
        handle_thread_stream_item(
            &state,
            "t1",
            json!({
                "kind": "event",
                "event": {
                    "type": "run.updated",
                    "payload": { "id": "run-1", "status": "completed" }
                }
            }),
        );
        let st = state.lock().unwrap();
        assert_eq!(st.threads["t1"].active_run_id, None);
        let chunks: Vec<&str> = st.threads["t1"]
            .events
            .iter()
            .filter(|e| e.kind == "agent_message_chunk")
            .filter_map(|e| {
                e.msg
                    .get("params")
                    .and_then(|v| v.pointer("/update/content/text"))
                    .and_then(Value::as_str)
            })
            .collect();
        assert_eq!(chunks, vec!["Hi ", "there!"]);
        let signals: Vec<TurnSignal> = rx.try_iter().collect();
        assert!(matches!(signals.last(), Some(TurnSignal::Done(Ok(_)))));
    }
}
