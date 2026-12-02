//! The cmux engine's RPC wire: Effect RPC messages, one JSON object per
//! WebSocket text frame, on `/ws?orchestrationProtocol=2`.
//!
//! Client to server: `Request {id, tag, payload, headers}`, `Ack {requestId}`
//! after every `Chunk` of a stream (the server holds the next chunk until it),
//! `Interrupt {requestId}` to end a call, `Ping`. Server to client: `Chunk
//! {requestId, values}`, `Exit {requestId, exit}`, `Defect {defect}`, `Pong`
//! (also unsolicited, every 20 s, as the server's heartbeat).
//!
//! One I/O thread owns the socket: it writes queued frames, reads with a short
//! timeout, answers chunks with their Ack at once, and pings when it has sent
//! nothing for a while. A connection that hears nothing for `SILENCE` is dead.
//! A dead connection fails every call in flight; `Connection::closed` says so,
//! and the owner (port.rs) connects again.

use std::collections::HashMap;
use std::net::TcpStream;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use tungstenite::client::IntoClientRequest as _;
use tungstenite::http::HeaderValue;
use tungstenite::stream::MaybeTlsStream;
use tungstenite::{Message, WebSocket};

/// The read timeout of one poll of the socket: how late a queued write goes out.
const POLL: Duration = Duration::from_millis(25);
/// The server pongs every 20 s; three missed heartbeats and the link is dead.
const SILENCE: Duration = Duration::from_secs(60);
/// A ping when the client has sent nothing for this long.
const PING_EVERY: Duration = Duration::from_secs(15);
/// The longest wait for a unary call's answer.
pub const CALL_TIMEOUT: Duration = Duration::from_secs(60);

/// Where the engine listens and the bearer it takes (discovery.rs).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Endpoint {
    /// `ws://127.0.0.1:<port>` or `wss://host:port`, no path.
    pub ws_base: String,
    pub token: String,
}

impl Endpoint {
    /// The RPC socket URL.
    pub fn rpc_url(&self) -> String {
        format!(
            "{}/ws?orchestrationProtocol=2",
            self.ws_base.trim_end_matches('/')
        )
    }
}

/// What a stream subscriber hears.
#[derive(Debug)]
pub enum StreamItem {
    /// One value of a chunk, in order.
    Value(Value),
    /// The stream ended: Ok on a success exit, Err with the failure text (or
    /// the connection's end).
    End(Result<(), String>),
}

type StreamSink = Box<dyn FnMut(StreamItem) + Send>;

enum Pending {
    Unary(Sender<Result<Value, String>>),
    Stream(StreamSink),
}

/// One live connection to the engine.
pub struct Connection {
    out: Sender<Outgoing>,
    pending: Arc<Mutex<HashMap<String, Pending>>>,
    closed: Arc<AtomicBool>,
    next: AtomicU64,
}

enum Outgoing {
    Frame(String),
    Close,
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

impl Connection {
    /// Opens the socket with the bearer and starts its I/O thread. `closed_tx`
    /// gets one message when the connection ends.
    pub fn open(endpoint: &Endpoint, closed_tx: Sender<String>) -> Result<Arc<Connection>, String> {
        let mut request = endpoint
            .rpc_url()
            .into_client_request()
            .map_err(|e| format!("engine url: {e}"))?;
        let mut bearer = HeaderValue::from_str(&format!("Bearer {}", endpoint.token))
            .map_err(|_| "the engine token is not a header value".to_owned())?;
        bearer.set_sensitive(true);
        request.headers_mut().insert("Authorization", bearer);
        // The error never carries the request, so the token stays out of logs.
        let (ws, _) = tungstenite::connect(request).map_err(|e| match e {
            tungstenite::Error::Http(response) => {
                format!("engine refused the connection (HTTP {})", response.status())
            }
            other => format!("connecting to the engine: {other}"),
        })?;
        set_read_timeout(&ws, POLL);
        let (out, rx) = channel();
        let conn = Arc::new(Connection {
            out,
            pending: Arc::new(Mutex::new(HashMap::new())),
            closed: Arc::new(AtomicBool::new(false)),
            next: AtomicU64::new(1),
        });
        let pending = conn.pending.clone();
        let closed = conn.closed.clone();
        std::thread::Builder::new()
            .name("engine-io".into())
            .spawn(move || {
                let why = io_loop(ws, rx, &pending);
                closed.store(true, Ordering::SeqCst);
                let calls: Vec<Pending> = lock(&pending).drain().map(|(_, p)| p).collect();
                for call in calls {
                    match call {
                        Pending::Unary(tx) => {
                            let _ = tx.send(Err(format!("engine connection closed: {why}")));
                        }
                        Pending::Stream(mut sink) => sink(StreamItem::End(Err(format!(
                            "engine connection closed: {why}"
                        )))),
                    }
                }
                let _ = closed_tx.send(why);
            })
            .map_err(|e| format!("starting the engine link thread: {e}"))?;
        Ok(conn)
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::SeqCst)
    }

    /// Closes the socket; every call in flight ends with an error.
    pub fn close(&self) {
        let _ = self.out.send(Outgoing::Close);
    }

    fn id(&self) -> String {
        self.next.fetch_add(1, Ordering::SeqCst).to_string()
    }

    fn send_request(&self, id: &str, tag: &str, payload: Value) -> Result<(), String> {
        let frame =
            json!({"_tag": "Request", "id": id, "tag": tag, "payload": payload, "headers": []});
        self.out
            .send(Outgoing::Frame(frame.to_string()))
            .map_err(|_| "engine connection closed".to_owned())
    }

    /// Starts a unary call; the receiver gets its success value or failure text.
    pub fn start(&self, tag: &str, payload: Value) -> Receiver<Result<Value, String>> {
        let (tx, rx) = channel();
        if self.is_closed() {
            let _ = tx.send(Err("engine connection closed".into()));
            return rx;
        }
        let id = self.id();
        lock(&self.pending).insert(id.clone(), Pending::Unary(tx.clone()));
        if let Err(e) = self.send_request(&id, tag, payload) {
            lock(&self.pending).remove(&id);
            let _ = tx.send(Err(e));
        }
        rx
    }

    /// A unary call, waited for up to `CALL_TIMEOUT`.
    pub fn call(&self, tag: &str, payload: Value) -> Result<Value, String> {
        self.call_within(tag, payload, CALL_TIMEOUT)
    }

    pub fn call_within(&self, tag: &str, payload: Value, wait: Duration) -> Result<Value, String> {
        match self.start(tag, payload).recv_timeout(wait) {
            Ok(result) => result.map_err(|e| format!("{tag}: {e}")),
            Err(_) => Err(format!("{tag}: no answer in {} s", wait.as_secs())),
        }
    }

    /// Starts a stream call; `sink` hears every value and then its end. The
    /// returned id interrupts it (`interrupt`).
    pub fn subscribe(
        &self,
        tag: &str,
        payload: Value,
        sink: impl FnMut(StreamItem) + Send + 'static,
    ) -> Result<String, String> {
        if self.is_closed() {
            return Err("engine connection closed".into());
        }
        let id = self.id();
        // Registered before the request goes out: the first chunk can come at once.
        lock(&self.pending).insert(id.clone(), Pending::Stream(Box::new(sink)));
        if let Err(e) = self.send_request(&id, tag, payload) {
            lock(&self.pending).remove(&id);
            return Err(e);
        }
        Ok(id)
    }

    /// Ends a stream (or a unary call) the client no longer wants.
    pub fn interrupt(&self, id: &str) {
        lock(&self.pending).remove(id);
        let frame = json!({"_tag": "Interrupt", "requestId": id});
        let _ = self.out.send(Outgoing::Frame(frame.to_string()));
    }
}

fn set_read_timeout(ws: &WebSocket<MaybeTlsStream<TcpStream>>, t: Duration) {
    let _ = match ws.get_ref() {
        MaybeTlsStream::Plain(s) => s.set_read_timeout(Some(t)),
        MaybeTlsStream::Rustls(s) => s.sock.set_read_timeout(Some(t)),
        _ => Ok(()),
    };
}

/// The I/O loop; returns why the connection ended.
fn io_loop(
    mut ws: WebSocket<MaybeTlsStream<TcpStream>>,
    rx: Receiver<Outgoing>,
    pending: &Mutex<HashMap<String, Pending>>,
) -> String {
    let mut heard = Instant::now();
    let mut sent = Instant::now();
    loop {
        // Queued frames first, in order.
        loop {
            match rx.try_recv() {
                Ok(Outgoing::Frame(text)) => {
                    if let Err(e) = ws.send(Message::text(text)) {
                        return format!("write: {e}");
                    }
                    sent = Instant::now();
                }
                Ok(Outgoing::Close) => {
                    let _ = ws.close(None);
                    let _ = ws.flush();
                    return "closed by the client".into();
                }
                Err(std::sync::mpsc::TryRecvError::Empty) => break,
                Err(std::sync::mpsc::TryRecvError::Disconnected) => {
                    let _ = ws.close(None);
                    return "the client went away".into();
                }
            }
        }
        if sent.elapsed() >= PING_EVERY {
            if let Err(e) = ws.send(Message::text(r#"{"_tag":"Ping"}"#)) {
                return format!("ping: {e}");
            }
            sent = Instant::now();
        }
        if heard.elapsed() >= SILENCE {
            let _ = ws.close(None);
            return format!("no frame from the engine for {} s", SILENCE.as_secs());
        }
        match ws.read() {
            Ok(Message::Text(text)) => {
                heard = Instant::now();
                // A frame is one message or an array of them.
                let parsed: Value = match serde_json::from_str(text.as_str()) {
                    Ok(v) => v,
                    Err(e) => return format!("unreadable frame: {e}"),
                };
                let messages = match parsed {
                    Value::Array(list) => list,
                    one => vec![one],
                };
                for message in messages {
                    if let Some(ack) = handle(message, pending)
                        && let Err(e) = ws.send(Message::text(ack))
                    {
                        return format!("ack: {e}");
                    }
                }
            }
            Ok(Message::Close(frame)) => {
                return match frame {
                    Some(f) => format!("closed by the engine ({} {})", u16::from(f.code), f.reason),
                    None => "closed by the engine".into(),
                };
            }
            Ok(_) => heard = Instant::now(),
            Err(tungstenite::Error::Io(e))
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) => {}
            Err(tungstenite::Error::ConnectionClosed | tungstenite::Error::AlreadyClosed) => {
                return "the connection closed".into();
            }
            Err(e) => return format!("read: {e}"),
        }
    }
}

/// The request id of a server message, string or number.
fn request_id(message: &Value) -> Option<String> {
    match message.get("requestId")? {
        Value::String(s) => Some(s.clone()),
        Value::Number(n) => Some(n.to_string()),
        _ => None,
    }
}

/// Handles one server message; returns the Ack frame to send, if any.
fn handle(message: Value, pending: &Mutex<HashMap<String, Pending>>) -> Option<String> {
    match message.get("_tag").and_then(Value::as_str).unwrap_or("") {
        "Chunk" => {
            let id = request_id(&message)?;
            let values = match message.get("values") {
                Some(Value::Array(values)) => values.clone(),
                _ => Vec::new(),
            };
            // The sink runs with the call taken out of the map, so it may
            // start other calls; it goes back unless it was interrupted meanwhile.
            let taken = lock(pending).remove(&id);
            match taken {
                Some(Pending::Stream(mut sink)) => {
                    for value in values {
                        sink(StreamItem::Value(value));
                    }
                    lock(pending)
                        .entry(id.clone())
                        .or_insert(Pending::Stream(sink));
                }
                Some(other) => {
                    lock(pending).insert(id.clone(), other);
                }
                None => {}
            }
            // Every chunk is acked, even one for a call we dropped, so the
            // server's stream never stalls before it sees the interrupt.
            Some(json!({"_tag": "Ack", "requestId": id}).to_string())
        }
        "Exit" => {
            let id = request_id(&message)?;
            let exit = message.get("exit").cloned().unwrap_or(Value::Null);
            let result = exit_result(&exit);
            match lock(pending).remove(&id) {
                Some(Pending::Unary(tx)) => {
                    let _ = tx.send(result);
                }
                Some(Pending::Stream(mut sink)) => sink(StreamItem::End(result.map(|_| ()))),
                None => {}
            }
            None
        }
        "Defect" => {
            let text = failure_text(message.get("defect").unwrap_or(&Value::Null));
            let calls: Vec<Pending> = lock(pending).drain().map(|(_, p)| p).collect();
            for call in calls {
                match call {
                    Pending::Unary(tx) => {
                        let _ = tx.send(Err(format!("engine defect: {text}")));
                    }
                    Pending::Stream(mut sink) => {
                        sink(StreamItem::End(Err(format!("engine defect: {text}"))))
                    }
                }
            }
            None
        }
        // Pong (heartbeat), a server-originated Request, ClientProtocolError: nothing to do.
        _ => None,
    }
}

/// An encoded Exit: Ok(value) on success, else the failure's text.
pub fn exit_result(exit: &Value) -> Result<Value, String> {
    match exit.get("_tag").and_then(Value::as_str) {
        Some("Success") => Ok(exit.get("value").cloned().unwrap_or(Value::Null)),
        _ => {
            let causes = exit.get("cause");
            let text = match causes {
                Some(Value::Array(list)) => list
                    .iter()
                    .map(|c| match c.get("_tag").and_then(Value::as_str) {
                        Some("Fail") => failure_text(c.get("error").unwrap_or(&Value::Null)),
                        Some("Die") => {
                            format!(
                                "defect: {}",
                                failure_text(c.get("defect").unwrap_or(&Value::Null))
                            )
                        }
                        Some("Interrupt") => "interrupted".to_owned(),
                        _ => c.to_string(),
                    })
                    .collect::<Vec<_>>()
                    .join("; "),
                Some(other) => failure_text(other),
                None => exit.to_string(),
            };
            Err(if text.is_empty() {
                "failed".into()
            } else {
                text
            })
        }
    }
}

/// A tagged error's words: its `message` (and `detail`), else its tag, else its JSON.
pub fn failure_text(error: &Value) -> String {
    match error {
        Value::String(s) => s.clone(),
        Value::Null => String::new(),
        Value::Object(map) => {
            let message = map.get("message").and_then(Value::as_str);
            let detail = map.get("detail").and_then(Value::as_str);
            let tag = map.get("_tag").and_then(Value::as_str);
            match (message, detail, tag) {
                (Some(m), Some(d), _) => format!("{m} ({d})"),
                (Some(m), None, _) => m.to_owned(),
                (None, _, Some(t)) => t.to_owned(),
                _ => error.to_string(),
            }
        }
        other => other.to_string(),
    }
}
