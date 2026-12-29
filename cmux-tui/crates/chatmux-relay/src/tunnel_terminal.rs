//! Tunnel-direct terminal listener (managed sandboxes only).
//!
//! The chatmux tunnel gateway's `/tcp` endpoint splices a browser WebSocket
//! onto a raw byte stream that dials 127.0.0.1:<port> inside this sandbox.
//! This module is that port: a loopback TCP server that serves terminals
//! through the SAME PtyManager the relay-socket path uses (whole-session
//! attach, W86 single-terminal attach, scrollback replay, sizing,
//! backpressure caps — all shared, none duplicated). Rust port of the Node
//! reference `packages/relay/bin/tunnel-terminal.mjs` in chatmux; the wire
//! shapes are pinned there (docs/TERMINAL.md) and by the tests below.
//!
//! FRAMING — the splice is a raw byte pipe (the browser's WebSocket message
//! boundaries are lost in transit), so every message is length-prefixed:
//!
//!   u32 big-endian payloadLength | u8 kind | payload[payloadLength]
//!
//!   kind 0 = UTF-8 JSON control frame
//!   kind 1 = raw PTY bytes (client->server stdin, server->client output)
//!
//! payloadLength is bounded by MAX_TUNNEL_FRAME_BYTES (1 MiB). An oversized
//! length, an unknown kind, or an undecodable control frame is a protocol
//! error: the server hard-closes the connection (a desynced length stream
//! can never be re-synchronized).
//!
//! CONTROL FRAMES mirror the browser terminal wire, minus the auth step:
//!
//!   c->s first frame  {t:"open", session?, surface?, cols, rows}
//!   s->c              {t:"opened", session, surface?, created, cols, rows}
//!                     or {t:"error", code, message?}
//!   then kind-1 byte flow both ways; later control frames:
//!   c->s              {t:"resize", cols, rows}, {t:"detach"}
//!   s->c              {t:"exit", code}, {t:"error", code, message?}
//!
//! THREAT MODEL — there is deliberately NO auth frame. The tunnel gateway
//! already enforced a capability token minted by the Worker (policyd client
//! token bound to this sandbox + port) before splicing the connection, and
//! this listener binds loopback only, inside a sandbox where local code can
//! already attach terminals through the cmux CLI. Paired human machines
//! never run this listener: it starts from the managed branch only.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use bytes::{Buf, BytesMut};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

use crate::pty::{
    FrameContext, PTY_PROTOCOL_VERSION, PtyManager, random_hex, session_name_ok, surface_ref_ok,
};
use cmux_json::JsonSet as _;

/// Loopback port the gateway's spliced streams dial. The chatmux Worker
/// mirrors this value in apps/backend/src/tunnel/terminal-ticket-route.ts —
/// KEEP IN SYNC.
pub const TUNNEL_TERMINAL_PORT: u16 = 9776;
/// Loopback ONLY: the tunnel backhaul dials local ports; nothing else may.
pub const TUNNEL_TERMINAL_HOST: &str = "127.0.0.1";
/// Hard per-frame payload bound (matches the relay JSON frame maximum).
pub const MAX_TUNNEL_FRAME_BYTES: usize = 1_048_576;
pub const FRAME_KIND_CONTROL: u8 = 0;
pub const FRAME_KIND_PTY: u8 = 1;
/// u32 length + u8 kind.
const HEADER_BYTES: usize = 5;
/// The opened (or refused) reply must arrive within this budget.
const OPEN_TIMEOUT: Duration = Duration::from_secs(10);
/// Writer flow control: pause the PTY source above the high-water mark of
/// bytes queued toward the socket, resume below the low-water mark. The
/// manager's own 1 MiB output cap stays the hard boundary above this.
const FLOW_PAUSE_BYTES: u64 = 262_144;
const FLOW_RESUME_BYTES: u64 = 32_768;

/// Relay pty_error codes -> browser wire codes. Mirrors the Worker's
/// browserErrorCode map (apps/backend/src/terminal/relay-pty.ts). KEEP IN
/// SYNC; `wire_error_codes_match_the_worker_map` pins the shape here.
pub fn wire_error_code(code: &str) -> &'static str {
    match code {
        "bad_request" => "bad_request",
        "trust_refused" => "trust_blocked",
        "session_limit" => "session_limit",
        "terminal_gone" => "terminal_gone",
        "overflow" => "overflow",
        "trust_revoked" => "trust_revoked",
        "busy" => "busy",
        _ => "failed",
    }
}

// ---------------------------------------------------------------------------
// Framing codec
// ---------------------------------------------------------------------------

#[derive(Debug, PartialEq)]
pub struct TunnelFrame {
    pub kind: u8,
    pub payload: Vec<u8>,
}

/// Encode one frame: u32be payload length, u8 kind, payload.
pub fn encode_tunnel_frame(kind: u8, payload: &[u8]) -> Vec<u8> {
    debug_assert!(payload.len() <= MAX_TUNNEL_FRAME_BYTES);
    let mut frame = Vec::with_capacity(HEADER_BYTES.saturating_add(payload.len()));
    frame.extend_from_slice(&u32::try_from(payload.len()).unwrap_or(0).to_be_bytes());
    frame.push(kind);
    frame.extend_from_slice(payload);
    frame
}

pub fn encode_control_frame(frame: &Value) -> Vec<u8> {
    encode_tunnel_frame(FRAME_KIND_CONTROL, frame.to_string().as_bytes())
}

pub fn encode_pty_frame(bytes: &[u8]) -> Vec<u8> {
    encode_tunnel_frame(FRAME_KIND_PTY, bytes)
}

/// Incremental frame decoder. After one failure the decoder is poisoned: a
/// length-prefixed stream that desynced once can never be trusted again, so
/// the caller must close the connection.
pub struct TunnelFrameDecoder {
    buffer: BytesMut,
    storage_capacity: usize,
    failed: bool,
    max_frame_bytes: usize,
}

impl TunnelFrameDecoder {
    pub fn new(max_frame_bytes: usize) -> TunnelFrameDecoder {
        let max_frame_bytes = max_frame_bytes.clamp(1, MAX_TUNNEL_FRAME_BYTES);
        TunnelFrameDecoder {
            storage_capacity: 0,
            buffer: BytesMut::new(),
            failed: false,
            max_frame_bytes,
        }
    }

    pub fn push(&mut self, chunk: &[u8]) -> Result<Vec<TunnelFrame>, &'static str> {
        if self.failed {
            return Err("decoder_poisoned");
        }
        self.buffer.extend_from_slice(chunk);
        self.storage_capacity = self.storage_capacity.max(self.buffer.capacity());
        let mut frames = Vec::new();
        while let Some(&[b0, b1, b2, b3, kind]) = self.buffer.get(..HEADER_BYTES) {
            let Ok(length) = usize::try_from(u32::from_be_bytes([b0, b1, b2, b3])) else {
                self.failed = true;
                return Err("frame_too_large");
            };
            if length > self.max_frame_bytes {
                self.failed = true;
                return Err("frame_too_large");
            }
            if kind != FRAME_KIND_CONTROL && kind != FRAME_KIND_PTY {
                self.failed = true;
                return Err("unknown_frame_kind");
            }
            if self.buffer.len() < HEADER_BYTES.saturating_add(length) {
                break;
            }
            self.buffer.advance(HEADER_BYTES);
            let payload = self.buffer.split_to(length).to_vec();
            frames.push(TunnelFrame { kind, payload });
        }
        // A single read may contain many frames. Keep the retained decoder
        // storage bounded by one maximum-size frame plus its header instead
        // of holding the capacity of that whole read forever.
        let retained_limit = self.max_frame_bytes.saturating_add(HEADER_BYTES);
        if self.storage_capacity > retained_limit && self.buffer.len() <= retained_limit {
            let mut compacted = BytesMut::with_capacity(retained_limit);
            compacted.extend_from_slice(&self.buffer);
            self.storage_capacity = compacted.capacity();
            self.buffer = compacted;
        }
        Ok(frames)
    }
}

// ---------------------------------------------------------------------------
// Client control frame parsing (mirror of the browser wire minus `auth`)
// ---------------------------------------------------------------------------

#[derive(Debug, PartialEq)]
pub enum ClientFrame {
    Open { session: Option<String>, surface: Option<String>, cols: u16, rows: u16 },
    Resize { cols: u16, rows: u16 },
    Detach,
}

enum OptDim {
    Valid(u16),
    Invalid,
}

impl<'de> serde::Deserialize<'de> for OptDim {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> serde::de::Visitor<'de> for V {
            type Value = OptDim;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("any json value")
            }
            fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
                if (1..=10_000).contains(&v)
                    && let Ok(dim) = u16::try_from(v)
                {
                    Ok(OptDim::Valid(dim))
                } else {
                    Ok(OptDim::Invalid)
                }
            }
            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(OptDim::Invalid)
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(OptDim::Invalid)
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(OptDim::Invalid)
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(OptDim::Invalid)
            }
            fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                Ok(OptDim::Invalid)
            }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                Ok(OptDim::Invalid)
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                while map.next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?.is_some() {}
                Ok(OptDim::Invalid)
            }
        }
        deserializer.deserialize_any(V)
    }
}

enum OptStr<'a> {
    Valid(std::borrow::Cow<'a, str>),
    Invalid,
}

impl<'de: 'a, 'a> serde::Deserialize<'de> for OptStr<'a> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> serde::de::Visitor<'de> for V {
            type Value = OptStr<'de>;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("any json value")
            }
            fn visit_borrowed_str<E>(self, v: &'de str) -> Result<Self::Value, E> {
                Ok(OptStr::Valid(std::borrow::Cow::Borrowed(v)))
            }
            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                Ok(OptStr::Valid(std::borrow::Cow::Owned(v.to_owned())))
            }
            fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
                Ok(OptStr::Valid(std::borrow::Cow::Owned(v)))
            }
            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(OptStr::Invalid)
            }
            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(OptStr::Invalid)
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(OptStr::Invalid)
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(OptStr::Invalid)
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(OptStr::Invalid)
            }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                Ok(OptStr::Invalid)
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                while map.next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?.is_some() {}
                Ok(OptStr::Invalid)
            }
        }
        deserializer.deserialize_any(V)
    }
}

struct RawClientFrame<'a> {
    t: Option<OptStr<'a>>,
    cols: Option<OptDim>,
    rows: Option<OptDim>,
    session: Option<OptStr<'a>>,
    surface: Option<OptStr<'a>>,
}

impl<'de: 'a, 'a> serde::Deserialize<'de> for RawClientFrame<'a> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> serde::de::Visitor<'de> for V {
            type Value = RawClientFrame<'de>;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("tunnel client frame object")
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                let mut frame = RawClientFrame {
                    t: None,
                    cols: None,
                    rows: None,
                    session: None,
                    surface: None,
                };
                while let Some(key) = map.next_key::<std::borrow::Cow<'de, str>>()? {
                    match key.as_ref() {
                        "t" => frame.t = Some(map.next_value()?),
                        "cols" => frame.cols = Some(map.next_value()?),
                        "rows" => frame.rows = Some(map.next_value()?),
                        "session" => frame.session = Some(map.next_value()?),
                        "surface" => frame.surface = Some(map.next_value()?),
                        _ => {
                            let _ = map.next_value::<serde::de::IgnoredAny>()?;
                        }
                    }
                }
                Ok(frame)
            }
        }
        deserializer.deserialize_map(V)
    }
}

/// None = malformed (a protocol error; the caller closes).
pub fn parse_tunnel_client_frame(payload: &[u8]) -> Option<ClientFrame> {
    let raw: RawClientFrame<'_> = serde_json::from_slice(payload).ok()?;
    let OptStr::Valid(kind) = raw.t? else { return None };
    match kind.as_ref() {
        "open" => {
            let (Some(OptDim::Valid(cols)), Some(OptDim::Valid(rows))) = (raw.cols, raw.rows)
            else {
                return None;
            };
            let session = match raw.session {
                None => None,
                Some(OptStr::Valid(name)) if session_name_ok(name.as_ref()) => {
                    Some(name.into_owned())
                }
                Some(_) => return None,
            };
            let surface = match raw.surface {
                None => None,
                Some(OptStr::Valid(surface)) => {
                    session.as_ref()?;
                    if !surface_ref_ok(surface.as_ref()) {
                        return None;
                    }
                    Some(surface.into_owned())
                }
                Some(OptStr::Invalid) => return None,
            };
            Some(ClientFrame::Open { session, surface, cols, rows })
        }
        "resize" => {
            let (Some(OptDim::Valid(cols)), Some(OptDim::Valid(rows))) = (raw.cols, raw.rows)
            else {
                return None;
            };
            Some(ClientFrame::Resize { cols, rows })
        }
        "detach" => Some(ClientFrame::Detach),
        _ => None,
    }
}

/// Server-generated session names: same alphabet and prefix the Worker route
/// uses, so pickers and process tables read consistently.
pub fn generate_session_name() -> String {
    const ALPHABET: &[u8; 31] = b"abcdefghjkmnpqrstuvwxyz23456789";
    let mut bytes = [0_u8; 4];
    let _ = getrandom::fill(&mut bytes);
    let mut out = [b'w', b'e', b'b', b'-', 0, 0, 0, 0];
    for (slot, byte) in out.iter_mut().skip(4).zip(bytes.iter()) {
        let idx = usize::from(*byte).checked_rem(ALPHABET.len()).unwrap_or(0);
        *slot = ALPHABET.get(idx).copied().unwrap_or(b'a');
    }
    String::from_utf8(out.to_vec()).unwrap_or_else(|_| "web-aaaa".to_owned())
}

// ---------------------------------------------------------------------------
// One spliced connection = one terminal attachment
// ---------------------------------------------------------------------------

enum WriterMessage {
    Frame(Vec<u8>),
    /// Flush what is queued, then close the write half.
    End,
}

/// State shared between the reader task, the writer task, and the manager's
/// synchronous reply sink.
struct Connection {
    pty_id: String,
    manager: Arc<PtyManager>,
    writer_tx: mpsc::UnboundedSender<WriterMessage>,
    /// pty_flow requests from the writer's water marks (true = pause).
    flow_tx: mpsc::UnboundedSender<bool>,
    /// Bytes queued toward the socket and not yet written.
    pending_out: AtomicU64,
    paused: AtomicBool,
    /// The open frame was forwarded to the manager (pty_close owed on exit).
    open_sent: AtomicBool,
    /// The manager answered pty_opened (clears the open deadline).
    opened_seen: AtomicBool,
    finished: AtomicBool,
    done: CancellationToken,
}

impl Connection {
    fn send_control(&self, frame: &Value) {
        self.enqueue(WriterMessage::Frame(encode_control_frame(frame)));
    }

    fn enqueue(&self, message: WriterMessage) {
        if self.finished.load(Ordering::SeqCst) {
            return;
        }
        if let WriterMessage::Frame(frame) = &message {
            self.pending_out.fetch_add(frame.len() as u64, Ordering::SeqCst);
        }
        let _ = self.writer_tx.send(message);
    }

    /// Idempotent shutdown: flush queued frames, close the socket, and let
    /// the reader task settle the owed pty_close (detach, never kill — the
    /// session lives on for a later re-attach, the same rule a dropped
    /// relay-socket viewer follows).
    fn finish(&self) {
        if self.finished.swap(true, Ordering::SeqCst) {
            return;
        }
        let _ = self.writer_tx.send(WriterMessage::End);
        self.done.cancel();
    }

    fn protocol_error(&self, code: &str, message: &str) {
        if self.finished.load(Ordering::SeqCst) {
            return;
        }
        self.send_control(&json!({ "t": "error", "code": code, "message": message }));
        self.finish();
    }

    /// The manager's reply sink (FrameContext::send). Synchronous: enqueue
    /// only, never block.
    fn on_manager_frame(&self, frame: &Value) {
        if self.finished.load(Ordering::SeqCst) {
            return;
        }
        if frame.get("ptyId").and_then(Value::as_str) != Some(self.pty_id.as_str()) {
            return;
        }
        match frame.get("type").and_then(Value::as_str) {
            Some("pty_opened") => {
                self.opened_seen.store(true, Ordering::SeqCst);
                let mut opened = json!({
                    "t": "opened",
                    "session": frame.get("session").cloned().unwrap_or(Value::Null),
                    "created": frame.get("created").and_then(Value::as_bool) == Some(true),
                    "cols": frame.get("cols").cloned().unwrap_or(Value::Null),
                    "rows": frame.get("rows").cloned().unwrap_or(Value::Null),
                });
                if let Some(surface) = frame.get("surface").and_then(Value::as_str) {
                    opened.set("surface", Value::from(surface));
                }
                self.send_control(&opened);
            }
            Some("pty_output") => {
                let Some(bytes) = frame
                    .get("dataB64")
                    .and_then(Value::as_str)
                    .and_then(|b64| BASE64.decode(b64).ok())
                    .filter(|bytes| !bytes.is_empty())
                else {
                    return;
                };
                self.enqueue(WriterMessage::Frame(encode_pty_frame(&bytes)));
                // Socket-side congestion: pause the source through the
                // manager's own flow verb; the writer resumes it below the
                // low-water mark.
                if self.pending_out.load(Ordering::SeqCst) > FLOW_PAUSE_BYTES
                    && !self.paused.swap(true, Ordering::SeqCst)
                {
                    let _ = self.flow_tx.send(true);
                }
            }
            Some("pty_exit") => {
                let code = frame.get("code").and_then(Value::as_i64).unwrap_or(0);
                self.send_control(&json!({ "t": "exit", "code": code }));
                self.finish();
            }
            Some("pty_error") => {
                let code =
                    wire_error_code(frame.get("code").and_then(Value::as_str).unwrap_or("failed"));
                let mut error = json!({ "t": "error", "code": code });
                if let Some(message) = frame.get("message").and_then(Value::as_str) {
                    error.set("message", Value::from(message));
                }
                self.send_control(&error);
                // Non-fatal errors (an oversized input frame) keep the
                // attachment; a refused open or a dropped attachment ends
                // the connection.
                if !self.manager.has_attachment(&self.pty_id) {
                    self.finish();
                }
            }
            _ => {}
        }
    }

    fn frame_context(self: &Arc<Self>) -> FrameContext {
        let sink = Arc::clone(self);
        let probe = Arc::clone(self);
        FrameContext {
            send: Arc::new(move |frame: Value| sink.on_manager_frame(&frame)),
            buffered_amount: Arc::new(move || probe.pending_out.load(Ordering::SeqCst)),
            trust: "supervised".to_owned(),
            local_roots: None,
            owner_user_id: None,
            transport_id: Some(self.pty_id.clone()),
            cancellation: self.done.clone(),
        }
    }
}

async fn handle_client_frame(
    connection: &Arc<Connection>,
    context: &FrameContext,
    frame: TunnelFrame,
) {
    if connection.finished.load(Ordering::SeqCst) {
        return;
    }
    if frame.kind == FRAME_KIND_PTY {
        if !connection.open_sent.load(Ordering::SeqCst) {
            connection.protocol_error("bad_request", "bytes before open");
            return;
        }
        let input = json!({
            "version": PTY_PROTOCOL_VERSION,
            "type": "pty_input",
            "ptyId": connection.pty_id,
            "dataB64": BASE64.encode(&frame.payload),
        });
        connection.manager.handle_frame(&input, context).await;
        return;
    }
    let Some(parsed) = parse_tunnel_client_frame(&frame.payload) else {
        connection.protocol_error("bad_request", "invalid terminal request");
        return;
    };
    match parsed {
        ClientFrame::Open { session, surface, cols, rows } => {
            if connection.open_sent.swap(true, Ordering::SeqCst) {
                connection.protocol_error("bad_request", "duplicate open");
                return;
            }
            let mut open = json!({
                "version": PTY_PROTOCOL_VERSION,
                "type": "pty_open",
                "ptyId": connection.pty_id,
                "session": session.unwrap_or_else(generate_session_name),
                "cols": cols,
                "rows": rows,
            });
            if let Some(surface) = surface {
                open.set("surface", Value::from(surface));
            }
            connection.manager.handle_frame(&open, context).await;
        }
        ClientFrame::Resize { cols, rows } => {
            if !connection.open_sent.load(Ordering::SeqCst) {
                return;
            }
            let resize = json!({
                "version": PTY_PROTOCOL_VERSION,
                "type": "pty_resize",
                "ptyId": connection.pty_id,
                "cols": cols,
                "rows": rows,
            });
            connection.manager.handle_frame(&resize, context).await;
        }
        ClientFrame::Detach => connection.finish(),
    }
}

async fn serve_connection(stream: TcpStream, manager: Arc<PtyManager>, parent: CancellationToken) {
    let _ = stream.set_nodelay(true);
    let (mut read_half, mut write_half) = stream.into_split();
    let (writer_tx, mut writer_rx) = mpsc::unbounded_channel::<WriterMessage>();
    let (flow_tx, mut flow_rx) = mpsc::unbounded_channel::<bool>();
    let connection = Arc::new(Connection {
        pty_id: format!("tunnel-{}", random_hex(8)),
        manager: Arc::clone(&manager),
        writer_tx,
        flow_tx,
        pending_out: AtomicU64::new(0),
        paused: AtomicBool::new(false),
        open_sent: AtomicBool::new(false),
        opened_seen: AtomicBool::new(false),
        finished: AtomicBool::new(false),
        done: CancellationToken::new(),
    });
    let context = connection.frame_context();

    // Writer: the only task that touches the write half. Applies the flow
    // water marks as the queue drains.
    let mut writer = {
        let connection = Arc::clone(&connection);
        tokio::spawn(async move {
            while let Some(message) = writer_rx.recv().await {
                match message {
                    WriterMessage::Frame(frame) => {
                        let written = write_half.write_all(&frame).await;
                        // Every dequeued frame added exactly its length at
                        // enqueue, so this never underflows.
                        let length = frame.len() as u64;
                        let previous = connection.pending_out.fetch_sub(length, Ordering::SeqCst);
                        if written.is_err() {
                            connection.finish();
                            break;
                        }
                        if previous.saturating_sub(length) < FLOW_RESUME_BYTES
                            && connection.paused.swap(false, Ordering::SeqCst)
                        {
                            let _ = connection.flow_tx.send(false);
                        }
                    }
                    WriterMessage::End => break,
                }
            }
            let _ = write_half.shutdown().await;
        })
    };

    // Flow verbs need the async manager; drain them on their own task so a
    // slow open never delays a pause.
    let flow = {
        let connection = Arc::clone(&connection);
        let context = context.clone();
        tokio::spawn(async move {
            while let Some(pause) = flow_rx.recv().await {
                if connection.finished.load(Ordering::SeqCst) {
                    break;
                }
                let frame = json!({
                    "version": PTY_PROTOCOL_VERSION,
                    "type": "pty_flow",
                    "ptyId": connection.pty_id,
                    "pause": pause,
                });
                connection.manager.handle_frame(&frame, &context).await;
            }
        })
    };

    // Reader: strictly in arrival order, so input received while an open
    // settles lands after the attachment exists. Awaiting each frame is the
    // ingest backpressure (the socket is simply not read meanwhile).
    let mut buffer = vec![0_u8; 65_536];
    let mut decoder = TunnelFrameDecoder::new(MAX_TUNNEL_FRAME_BYTES);
    let open_deadline = tokio::time::sleep(OPEN_TIMEOUT);
    tokio::pin!(open_deadline);
    loop {
        tokio::select! {
            biased;
            _ = parent.cancelled() => {
                connection.finish();
                break;
            }
            _ = connection.done.cancelled() => break,
            _ = &mut open_deadline, if !connection.opened_seen.load(Ordering::SeqCst) => {
                connection.protocol_error("bad_request", "no open frame");
                break;
            }
            read = read_half.read(&mut buffer) => {
                let count = match read {
                    Ok(0) | Err(_) => {
                        // A torn splice is a detach, exactly like a dropped
                        // browser socket.
                        connection.finish();
                        break;
                    }
                    Ok(count) => count,
                };
                match decoder.push(buffer.get(..count).unwrap_or_default()) {
                    Ok(frames) => {
                        for frame in frames {
                            handle_client_frame(&connection, &context, frame).await;
                        }
                    }
                    Err(_) => {
                        connection.protocol_error("bad_request", "malformed frame");
                        break;
                    }
                }
            }
        }
    }
    connection.finish();
    // Detach, never kill: the owed close releases only this connection's
    // attachment (transport-fenced), and the session lives on.
    if connection.open_sent.load(Ordering::SeqCst) {
        let close = json!({
            "version": PTY_PROTOCOL_VERSION,
            "type": "pty_close",
            "ptyId": connection.pty_id,
        });
        manager.handle_frame(&close, &context).await;
    }
    flow.abort();
    // A peer that stopped reading can wedge the final flush forever; the
    // attachment is already released above, so cap the flush and reap.
    if tokio::time::timeout(Duration::from_secs(30), &mut writer).await.is_err() {
        writer.abort();
    }
    let _ = flow.await;
}

/// Start the loopback listener. Managed mode only — the caller's managed
/// branch is the gate; paired human machines never reach this. Returns the
/// bound port; a bind failure is the caller's cue to degrade (the relay
/// socket path still serves terminals).
pub async fn start_tunnel_terminal_listener(
    manager: Arc<PtyManager>,
    cancellation: CancellationToken,
    host: &str,
    port: u16,
) -> std::io::Result<u16> {
    let listener = TcpListener::bind((host, port)).await?;
    let bound = listener.local_addr()?.port();
    tokio::spawn(async move {
        loop {
            let accepted = tokio::select! {
                biased;
                _ = cancellation.cancelled() => break,
                accepted = listener.accept() => accepted,
            };
            match accepted {
                Ok((stream, _)) => {
                    let manager = Arc::clone(&manager);
                    let child = cancellation.child_token();
                    tokio::spawn(serve_connection(stream, manager, child));
                }
                Err(_) => {
                    // Transient accept errors (EMFILE and friends) must not
                    // spin; the listener itself stays up.
                    tokio::time::sleep(Duration::from_millis(100)).await;
                }
            }
        }
    });
    Ok(bound)
}

// ---------------------------------------------------------------------------
// Tests — mirror packages/relay/test/tunnel-terminal.test.mjs in chatmux.
// A fake PtyDeps drives the real PtyManager over a real loopback socket.
// ---------------------------------------------------------------------------

#[cfg(test)]
#[path = "tunnel_terminal_tests.rs"]
mod tests;
