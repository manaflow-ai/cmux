//! Many relay connections on one WebSocket per relay (`ACPMUX_HUB_MUX=1`, off by default): the
//! client side of `cmux-relay`'s `/v1/relay/mux` (`relay_mux.rs` there has the wire).
//!
//! A Mac, phone or coordinator reaching dozens of machines through one relay otherwise opens a
//! socket per circuit and per control. With the flag, each relay host gets one shared mux socket,
//! and every [`RelaySocket`] to it is a stream on that socket: the stream is a WebSocket over an
//! in-process pipe ([`RelayIo::Mux`]) whose far end a bridge task turns into mux frames, so every
//! caller (registration, standby, connect, join, the circuit itself) reads and writes it exactly
//! as it does a socket of its own. Tickets ride in the controls, as on a plain socket.
//!
//! Negotiation: a relay that predates the mux answers the upgrade with 404; this host then dials
//! sockets of their own to it, as before, and asks again after [`NO_MUX_FOR`]. Any other mux
//! failure falls back the same way for [`MUX_RETRY_AFTER`]. A Durable Object relay
//! (`relay+do`) has no mux and is never asked; neither is a dial that carries an
//! `Authorization` header, which a stream cannot send.
//!
//! Flow control is the relay's: at most its window's bytes sent on a stream and not credited
//! back. The other way, a stream's frames queue at most [`STREAM_QUEUE_FRAMES`] here; a stream
//! that falls that far behind is closed, as the relay closes a slow socket, so one stalled
//! circuit never holds up the others. A mux socket that goes quiet for [`MUX_SILENT_FOR`] (it
//! pings every [`MUX_PING_EVERY`]) ends, and every stream on it with it.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex as StdMutex, OnceLock, PoisonError};
use std::time::Duration;

use bytes::Bytes;
use futures_util::{SinkExt, StreamExt};
use http::StatusCode;
use tokio::sync::{Mutex, Semaphore, mpsc};
use tokio::time::Instant;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;
use tokio_tungstenite::tungstenite::protocol::{CloseFrame, Role, WebSocketConfig};
use tokio_tungstenite::tungstenite::{Error as WebSocketError, Message};
use tokio_tungstenite::{MaybeTlsStream, WebSocketStream, client_async_tls_with_config};
use url::Url;

use super::relay_io::RelayIo;
use super::{RELAY_CONNECT_TIMEOUT, RelaySocket, RelayTls, connect_relay_tcp};

pub(super) const MUX_PATH: &str = "/v1/relay/mux";
const KIND_HELLO: u8 = 0;
const KIND_TEXT: u8 = 1;
const KIND_BINARY: u8 = 2;
const KIND_CLOSE: u8 = 3;
const KIND_CREDIT: u8 = 4;
const HEADER_BYTES: usize = 5;

/// How long a relay that answered the mux upgrade 404 (it predates the mux) gets sockets of
/// their own before this host asks again.
const NO_MUX_FOR: Duration = Duration::from_secs(600);
/// How long any other mux failure falls back to sockets of their own.
const MUX_RETRY_AFTER: Duration = Duration::from_secs(30);
/// The largest mux message this side reads: a relay frame or control and its header.
const MUX_MAXIMUM_MESSAGE_BYTES: usize = 64 * 1024 * 1024;
/// Frames a stream may have waiting for its reader before it is closed as too slow.
const STREAM_QUEUE_FRAMES: usize = 1024;
/// The bytes of a pipe between a stream's WebSocket and its bridge.
const PIPE_BYTES: usize = 256 * 1024;
const MUX_PING_EVERY: Duration = Duration::from_secs(15);
const MUX_SILENT_FOR: Duration = Duration::from_secs(45);

/// `ACPMUX_HUB_MUX=1`: relay sockets share one mux socket per relay. Off by default until tried
/// on a phone and a Mac.
pub(super) fn enabled() -> bool {
    std::env::var_os("ACPMUX_HUB_MUX").is_some_and(|value| value == "1")
}

fn scope() -> &'static cmux_scope::Scope {
    static SCOPE: OnceLock<cmux_scope::Scope> = OnceLock::new();
    SCOPE.get_or_init(|| cmux_scope::Scope::new("relay mux client"))
}

/// The mux socket's URL and its registry key (`scheme://host:port`) for a plain relay socket
/// URL; `None` for one the mux does not carry.
fn mux_target(endpoint: &Url) -> Option<(String, Url)> {
    if !matches!(endpoint.scheme(), "ws" | "wss") || endpoint.path() != "/v1/relay" {
        return None;
    }
    let host = endpoint.host_str()?;
    let port = endpoint.port_or_known_default()?;
    let key = format!("{}://{host}:{port}", endpoint.scheme());
    let mut mux = endpoint.clone();
    mux.set_path(MUX_PATH);
    mux.set_query(None);
    Some((key, mux))
}

#[derive(Default)]
struct Slot {
    socket: Option<Arc<MuxSocket>>,
    no_mux_until: Option<Instant>,
}

fn registry() -> &'static StdMutex<HashMap<String, Arc<Mutex<Slot>>>> {
    static REGISTRY: OnceLock<StdMutex<HashMap<String, Arc<Mutex<Slot>>>>> = OnceLock::new();
    REGISTRY.get_or_init(Default::default)
}

/// A relay socket to `endpoint` as a stream on the relay's shared mux socket, or `None` when
/// the flag is off, the endpoint has no mux, or the relay cannot mux now: the caller then dials
/// a socket of its own.
pub(super) async fn open(
    endpoint: &Url,
    has_authorization: bool,
    maximum_message_bytes: usize,
    tls: &RelayTls,
) -> Option<RelaySocket> {
    if !enabled() || has_authorization {
        return None;
    }
    let (key, mux_url) = mux_target(endpoint)?;
    let slot = registry()
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .entry(key.clone())
        .or_default()
        .clone();
    // One dial per relay at a time: the others wait for it and share its socket.
    let mut slot = slot.lock().await;
    if slot.no_mux_until.is_some_and(|until| Instant::now() < until) {
        return None;
    }
    let socket = match slot.socket.as_ref().filter(|socket| socket.alive()) {
        Some(socket) => socket.clone(),
        None => match MuxSocket::dial(&mux_url, tls).await {
            Ok(socket) => {
                slot.socket = Some(socket.clone());
                slot.no_mux_until = None;
                socket
            }
            Err(no_mux) => {
                tracing::debug!(relay = %key, error = %no_mux.detail, "relay mux unavailable; a socket of its own");
                slot.socket = None;
                slot.no_mux_until = Some(Instant::now() + no_mux.retry_after);
                return None;
            }
        },
    };
    drop(slot);
    Some(socket.stream(maximum_message_bytes).await)
}

struct NoMux {
    detail: String,
    retry_after: Duration,
}

impl NoMux {
    fn soon(detail: impl Into<String>) -> Self {
        Self { detail: detail.into(), retry_after: MUX_RETRY_AFTER }
    }
}

/// What the mux reader routes to a stream's bridge.
enum Inbound {
    Message(Message),
    Close(u16, String),
}

struct StreamEntry {
    inbound: mpsc::Sender<Inbound>,
    credit: Arc<Semaphore>,
}

struct Streams {
    /// The next id to open: ids only grow, and each is opened in the order it is taken.
    next: u32,
    open: HashMap<u32, StreamEntry>,
}

/// One shared WebSocket to a relay's `/v1/relay/mux`.
struct MuxSocket {
    outbound: mpsc::UnboundedSender<Message>,
    streams: StdMutex<Streams>,
    window: u32,
    dead: AtomicBool,
}

impl MuxSocket {
    fn alive(&self) -> bool {
        !self.dead.load(Ordering::Acquire) && !self.outbound.is_closed()
    }

    async fn dial(url: &Url, tls: &RelayTls) -> Result<Arc<Self>, NoMux> {
        let request = url
            .as_str()
            .into_client_request()
            .map_err(|_| NoMux::soon("the mux request could not be built"))?;
        let config = WebSocketConfig::default()
            .max_message_size(Some(MUX_MAXIMUM_MESSAGE_BYTES))
            .max_frame_size(Some(MUX_MAXIMUM_MESSAGE_BYTES));
        let opened = tokio::time::timeout(RELAY_CONNECT_TIMEOUT, async {
            let (socket, via) = connect_relay_tcp(url, &tls.proxy).await?;
            let opened = client_async_tls_with_config(
                request,
                RelayIo::Tcp(socket),
                Some(config),
                tls.connector(),
            )
            .await;
            if let Ok((socket, _)) = &opened {
                tls.outer.record(url.host_str().unwrap_or(""), &via, socket);
            }
            opened
        })
        .await
        .map_err(|_| NoMux::soon("no mux answer in time"))?;
        let mut socket = match opened {
            Ok((socket, _)) => socket,
            Err(WebSocketError::Http(response)) if response.status() == StatusCode::NOT_FOUND => {
                return Err(NoMux {
                    detail: "the relay has no mux (404)".into(),
                    retry_after: NO_MUX_FOR,
                });
            }
            Err(error) => return Err(NoMux::soon(error.to_string())),
        };
        let hello = tokio::time::timeout(RELAY_CONNECT_TIMEOUT, socket.next())
            .await
            .map_err(|_| NoMux::soon("no mux hello in time"))?;
        let Some(Ok(Message::Binary(hello))) = hello else {
            return Err(NoMux::soon("the mux socket did not open with a hello"));
        };
        let Some((KIND_HELLO, 0, payload)) = parse(&hello) else {
            return Err(NoMux::soon("the mux socket's first frame was not a hello"));
        };
        let window = payload
            .get(..4)
            .and_then(|bytes| <[u8; 4]>::try_from(bytes).ok())
            .map(u32::from_be_bytes)
            .filter(|window| *window > 0)
            .ok_or_else(|| NoMux::soon("the mux hello named no window"))?;
        let (outbound, outbound_receiver) = mpsc::unbounded_channel();
        let mux = Arc::new(Self {
            outbound,
            streams: StdMutex::new(Streams { next: 1, open: HashMap::new() }),
            window,
            dead: AtomicBool::new(false),
        });
        scope().spawn_named("relay mux client socket", mux.clone().run(socket, outbound_receiver));
        Ok(mux)
    }

    /// Carries the socket until it ends: writes what the streams send, routes what the relay
    /// sends, and pings it. Ending, every stream on it ends.
    async fn run(
        self: Arc<Self>,
        socket: WebSocketStream<MaybeTlsStream<RelayIo>>,
        mut outbound: mpsc::UnboundedReceiver<Message>,
    ) {
        let (mut writer, mut reader) = socket.split();
        let mut ping = tokio::time::interval(MUX_PING_EVERY);
        ping.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let mut heard = Instant::now();
        loop {
            tokio::select! {
                message = outbound.recv() => {
                    let Some(message) = message else { break };
                    if writer.send(message).await.is_err() {
                        break;
                    }
                }
                _ = ping.tick() => {
                    if heard.elapsed() > MUX_SILENT_FOR
                        || writer.send(Message::Ping(Bytes::new())).await.is_err()
                    {
                        break;
                    }
                }
                message = reader.next() => {
                    heard = Instant::now();
                    match message {
                        Some(Ok(Message::Binary(bytes))) => self.route(&bytes),
                        Some(Ok(Message::Ping(_) | Message::Pong(_) | Message::Frame(_))) => {}
                        Some(Ok(Message::Text(_) | Message::Close(_)) | Err(_)) | None => break,
                    }
                }
            }
        }
        self.dead.store(true, Ordering::Release);
        let open =
            std::mem::take(&mut self.streams.lock().unwrap_or_else(PoisonError::into_inner).open);
        for (_, stream) in open {
            let _ = stream.inbound.try_send(Inbound::Close(1011, "relay mux socket ended".into()));
        }
        let _ = writer.send(Message::Close(None)).await;
    }

    /// One frame from the relay, to its stream.
    fn route(&self, bytes: &Bytes) {
        let Some((kind, stream, payload)) = parse(bytes) else { return };
        let mut streams = self.streams.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(entry) = streams.open.get(&stream) else { return };
        match kind {
            KIND_TEXT | KIND_BINARY => {
                let message = if kind == KIND_TEXT {
                    match std::str::from_utf8(payload) {
                        Ok(text) => Message::Text(text.into()),
                        Err(_) => return,
                    }
                } else {
                    Message::Binary(bytes.slice(HEADER_BYTES..))
                };
                if entry.inbound.try_send(Inbound::Message(message)).is_err() {
                    // Too far behind (or gone): closed as the relay closes a slow socket.
                    streams.open.remove(&stream);
                    let _ = self.outbound.send(close_frame(stream, 1008, "mux-client-queue-full"));
                }
            }
            KIND_CLOSE => {
                let code = payload
                    .get(..2)
                    .and_then(|bytes| <[u8; 2]>::try_from(bytes).ok())
                    .map_or(1000, u16::from_be_bytes);
                let reason =
                    payload.get(2..).map(String::from_utf8_lossy).unwrap_or_default().into_owned();
                if let Some(entry) = streams.open.remove(&stream) {
                    let _ = entry.inbound.try_send(Inbound::Close(code, reason));
                }
            }
            KIND_CREDIT => {
                let granted = payload
                    .get(..4)
                    .and_then(|bytes| <[u8; 4]>::try_from(bytes).ok())
                    .map_or(0, u32::from_be_bytes);
                let room = self.window.saturating_sub(
                    u32::try_from(entry.credit.available_permits()).unwrap_or(u32::MAX),
                );
                entry.credit.add_permits(granted.min(room) as usize);
            }
            _ => {}
        }
    }

    /// A new stream: a client WebSocket over a pipe whose far end the stream's bridge carries.
    async fn stream(self: Arc<Self>, maximum_message_bytes: usize) -> RelaySocket {
        let (near, far) = tokio::io::duplex(PIPE_BYTES);
        let config = WebSocketConfig::default()
            .max_message_size(Some(maximum_message_bytes))
            .max_frame_size(Some(maximum_message_bytes));
        let client = WebSocketStream::from_raw_socket(
            MaybeTlsStream::Plain(RelayIo::Mux(near)),
            Role::Client,
            Some(config),
        )
        .await;
        let bridge_config = WebSocketConfig::default()
            .max_message_size(Some(maximum_message_bytes))
            .max_frame_size(Some(maximum_message_bytes));
        let far = WebSocketStream::from_raw_socket(far, Role::Server, Some(bridge_config)).await;
        scope().spawn_named("relay mux client stream", self.bridge(far));
        client
    }

    /// Carries one stream: the caller's messages out as mux frames within the relay's credit,
    /// the relay's frames in as messages. The stream's id is taken with its first message, so
    /// ids reach the relay in the order they were taken.
    async fn bridge(self: Arc<Self>, mut far: WebSocketStream<tokio::io::DuplexStream>) {
        let credit = Arc::new(Semaphore::new(self.window as usize));
        let (inbound, mut inbound_receiver) = mpsc::channel(STREAM_QUEUE_FRAMES);
        let mut inbound = Some(inbound);
        let mut id: Option<u32> = None;
        let mut pending: Option<(u8, Bytes)> = None;
        loop {
            let wanted = pending.as_ref().map_or(0, |(_, payload)| payload.len());
            tokio::select! {
                message = inbound_receiver.recv(), if id.is_some() => {
                    match message {
                        Some(Inbound::Message(message)) => {
                            if far.send(message).await.is_err() {
                                break;
                            }
                        }
                        Some(Inbound::Close(code, reason)) => {
                            let _ = far.close(Some(CloseFrame { code: CloseCode::from(code), reason: reason.into() })).await;
                            return;
                        }
                        None => break,
                    }
                }
                permit = credit.clone().acquire_many_owned(u32::try_from(wanted).unwrap_or(u32::MAX)), if pending.is_some() => {
                    let Ok(permit) = permit else { break };
                    permit.forget();
                    let Some((kind, payload)) = pending.take() else { continue };
                    if !self.send(&mut id, &mut inbound, &credit, kind, &payload) {
                        break;
                    }
                }
                message = far.next(), if pending.is_none() => {
                    let (kind, payload) = match message {
                        Some(Ok(Message::Text(text))) => (KIND_TEXT, Bytes::copy_from_slice(text.as_bytes())),
                        Some(Ok(Message::Binary(bytes))) => (KIND_BINARY, bytes),
                        Some(Ok(Message::Ping(_) | Message::Pong(_) | Message::Frame(_))) => continue,
                        Some(Ok(Message::Close(close))) => {
                            if let Some(stream) = id {
                                self.forget(stream);
                                let (code, reason) = close.map_or((1000, String::new()), |close| (u16::from(close.code), close.reason.to_string()));
                                let _ = self.outbound.send(close_frame(stream, code, &reason));
                            }
                            let _ = far.close(None).await;
                            return;
                        }
                        Some(Err(_)) | None => break,
                    };
                    if payload.len() > self.window as usize {
                        // More than the relay would ever credit: it would close the stream anyway.
                        break;
                    }
                    if kind == KIND_BINARY && id.is_none() {
                        // A stream opens with a control; binary first would be dropped by the relay.
                        break;
                    }
                    pending = Some((kind, payload));
                }
            }
        }
        if let Some(stream) = id {
            self.forget(stream);
            let _ = self.outbound.send(close_frame(stream, 1011, "mux-stream-ended"));
        }
        let _ = far
            .close(Some(CloseFrame {
                code: CloseCode::from(1011),
                reason: "relay mux stream ended".into(),
            }))
            .await;
    }

    /// Sends one frame for the stream, opening it (taking its id) with its first.
    fn send(
        &self,
        id: &mut Option<u32>,
        inbound: &mut Option<mpsc::Sender<Inbound>>,
        credit: &Arc<Semaphore>,
        kind: u8,
        payload: &[u8],
    ) -> bool {
        if let Some(stream) = *id {
            return self.outbound.send(frame(kind, stream, payload)).is_ok();
        }
        // Taking the id and queuing the open under one lock keeps opens in id order.
        let mut streams = self.streams.lock().unwrap_or_else(PoisonError::into_inner);
        if self.dead.load(Ordering::Acquire) {
            return false;
        }
        let stream = streams.next;
        let Some(next) = stream.checked_add(1) else { return false };
        streams.next = next;
        let Some(sender) = inbound.take() else { return false };
        streams.open.insert(stream, StreamEntry { inbound: sender, credit: credit.clone() });
        *id = Some(stream);
        self.outbound.send(frame(kind, stream, payload)).is_ok()
    }

    fn forget(&self, stream: u32) {
        self.streams.lock().unwrap_or_else(PoisonError::into_inner).open.remove(&stream);
    }
}

fn parse(bytes: &[u8]) -> Option<(u8, u32, &[u8])> {
    let header = bytes.get(..HEADER_BYTES)?;
    let [kind, a, b, c, d] = <[u8; HEADER_BYTES]>::try_from(header).ok()?;
    Some((kind, u32::from_be_bytes([a, b, c, d]), bytes.get(HEADER_BYTES..)?))
}

fn frame(kind: u8, stream: u32, payload: &[u8]) -> Message {
    let mut bytes = Vec::with_capacity(HEADER_BYTES.saturating_add(payload.len()));
    bytes.push(kind);
    bytes.extend_from_slice(&stream.to_be_bytes());
    bytes.extend_from_slice(payload);
    Message::Binary(Bytes::from(bytes))
}

fn close_frame(stream: u32, code: u16, reason: &str) -> Message {
    let mut payload = Vec::with_capacity(reason.len().saturating_add(2));
    payload.extend_from_slice(&code.to_be_bytes());
    payload.extend_from_slice(reason.as_bytes());
    frame(KIND_CLOSE, stream, &payload)
}

#[cfg(test)]
#[path = "relay_mux_client_tests.rs"]
mod tests;
