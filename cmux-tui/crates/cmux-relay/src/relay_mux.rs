//! Many relay connections on one client WebSocket (AutoCloud hub, cmuxterm-hq
//! `docs/design/autocloud-hub.md`, "Many circuits on one socket").
//!
//! A Mac, phone or coordinator that talks to dozens of machines through a relay would otherwise
//! hold a socket per circuit and per control. On `/v1/relay/mux` it holds one: every frame it
//! sends or gets carries a stream id, and each stream is a relay connection exactly as a plain
//! `/v1/relay` socket is (its first control registers, stands by, connects or joins; then it
//! carries controls or a circuit's binary frames). The relay runs each stream through the same
//! code as a socket ([`Relay::serve`]), so tickets, quotas and forwarding do not change, and
//! Noise stays end to end: the relay still sees only ciphertext.
//!
//! Negotiation: a relay that predates this answers the upgrade on `/v1/relay/mux` with 404, and
//! the client goes on with a socket per connection, as before.
//!
//! Wire: every WebSocket message is binary: `kind (u8) | stream (u32 BE) | payload`.
//!
//! | kind | from | payload |
//! | --- | --- | --- |
//! | `HELLO` 0 | relay, stream 0, first | stream window (u32 BE), most streams (u32 BE) |
//! | `TEXT` 1 | both | a relay control's JSON; a client's first `TEXT` on a new id opens it |
//! | `BINARY` 2 | both | a circuit frame |
//! | `CLOSE` 3 | both | close code (u16 BE), reason (UTF-8); the relay's error control comes as `TEXT` first |
//! | `CREDIT` 4 | relay | bytes (u32 BE) the client may send on the stream again |
//!
//! Stream ids are the client's, start at 1 and only grow: an id at or below the newest opened
//! one is never opened again, so a late frame for a closed stream is dropped, not mistaken for a
//! new one. Flow control is per stream: the client may have at most the window's bytes (`TEXT`
//! and `BINARY` payloads) sent and not yet credited; the relay credits them as the stream reads
//! them, so one stalled circuit holds its window, not the socket. A client past its window has
//! that stream closed (`mux-credit-exceeded`). From the relay to the client a stream's frames go
//! through the stream's own bounded queue, as a socket's do, then the shared socket.
//!
//! Each stream counts toward the relay's concurrent WebSocket limit as the socket it replaces
//! would, so `/healthz` headroom reads the same; `/healthz` also reports `mux_sockets` and
//! `mux_streams`.

use std::collections::{HashMap, hash_map::Entry};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use axum::body::Bytes;
use axum::extract::State;
use axum::extract::ws::{CloseFrame, Message, Utf8Bytes, WebSocket, WebSocketUpgrade};
use axum::http::header::{ORIGIN, RETRY_AFTER};
use axum::http::{HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use futures_util::{SinkExt, StreamExt};
use tokio::sync::mpsc;

use cmux_scope::Scope;

use super::{Relay, UpgradedConnectionPermit};

/// How long a closing mux socket waits for its streams and its writer to end before aborting
/// them: a stream's own close takes at most two writer timeouts.
const MUX_CLOSE_TIMEOUT: Duration = Duration::from_secs(4);

pub(super) const MUX_PATH: &str = "/v1/relay/mux";

pub const KIND_HELLO: u8 = 0;
pub const KIND_TEXT: u8 = 1;
pub const KIND_BINARY: u8 = 2;
pub const KIND_CLOSE: u8 = 3;
pub const KIND_CREDIT: u8 = 4;
const HEADER_BYTES: usize = 5;

/// Streams one mux socket carries at once; a further open is closed with a retryable 1013.
pub const MAX_STREAMS_PER_SOCKET: usize = 4096;

/// One frame on a mux socket.
fn frame(kind: u8, stream: u32, payload: &[u8]) -> Message {
    let mut bytes = Vec::with_capacity(HEADER_BYTES.saturating_add(payload.len()));
    bytes.push(kind);
    bytes.extend_from_slice(&stream.to_be_bytes());
    bytes.extend_from_slice(payload);
    Message::Binary(Bytes::from(bytes))
}

fn close_frame(stream: u32, code: u16, reason: &str) -> Message {
    let mut bytes = Vec::with_capacity(HEADER_BYTES.saturating_add(2).saturating_add(reason.len()));
    bytes.push(KIND_CLOSE);
    bytes.extend_from_slice(&stream.to_be_bytes());
    bytes.extend_from_slice(&code.to_be_bytes());
    bytes.extend_from_slice(reason.as_bytes());
    Message::Binary(Bytes::from(bytes))
}

/// A stream's outgoing message as its mux frame; `None` for what a stream never forwards
/// (WebSocket ping and pong belong to the shared socket).
fn encode(stream: u32, message: Message) -> Option<Message> {
    match message {
        Message::Text(text) => Some(frame(KIND_TEXT, stream, text.as_str().as_bytes())),
        Message::Binary(bytes) => Some(frame(KIND_BINARY, stream, &bytes)),
        Message::Close(close) => {
            let (code, reason) = close
                .as_ref()
                .map_or((1000, ""), |CloseFrame { code, reason }| (*code, reason.as_str()));
            Some(close_frame(stream, code, reason))
        }
        Message::Ping(_) | Message::Pong(_) => None,
    }
}

struct StreamIn {
    sender: mpsc::UnboundedSender<Message>,
    /// Payload bytes the client sent on this stream that the stream has not read yet.
    unread: Arc<AtomicUsize>,
}

/// Counts a live mux socket or stream for `/healthz` while it is held.
struct Counted<'a>(&'a AtomicUsize);

impl<'a> Counted<'a> {
    fn new(counter: &'a AtomicUsize) -> Self {
        counter.fetch_add(1, Ordering::AcqRel);
        Self(counter)
    }
}

impl Drop for Counted<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

impl Relay {
    pub(super) async fn mux_handler(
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
        let maximum = relay
            .inner
            .config
            .max_control_bytes
            .max(relay.inner.config.max_frame_bytes)
            .saturating_add(HEADER_BYTES);
        upgrade
            .max_message_size(maximum)
            .max_frame_size(maximum)
            .on_upgrade(move |socket| async move { relay.handle_mux(socket, permit).await })
            .into_response()
    }

    /// The window each stream starts with and is credited back to: one full frame or control
    /// always fits, and at least the queue a socket of its own would have had.
    fn mux_window(&self) -> usize {
        let config = &self.inner.config;
        config.max_queue_bytes.max(config.max_frame_bytes).max(config.max_control_bytes)
    }

    async fn handle_mux(&self, socket: WebSocket, _permit: UpgradedConnectionPermit) {
        let _counted = Counted::new(&self.inner.mux_sockets);
        // The socket owns its writer and its streams: closing it joins them, so no stream's
        // circuit outlives the socket that carried it.
        let scope = Scope::new("relay mux socket");
        self.demux(&scope, socket).await;
        let _ = scope.close(MUX_CLOSE_TIMEOUT).await;
    }

    async fn demux(&self, scope: &Scope, socket: WebSocket) {
        let window = self.mux_window();
        let (mut socket_writer, mut socket_reader) = socket.split();
        let (outbound, mut outbound_receiver) =
            mpsc::channel::<Message>(self.inner.config.max_queue_frames);
        scope.spawn_named("relay mux writer", async move {
            while let Some(message) = outbound_receiver.recv().await {
                if socket_writer.send(message).await.is_err() {
                    return;
                }
            }
            let _ = socket_writer.send(Message::Close(None)).await;
        });

        let [w0, w1, w2, w3] = u32::try_from(window).unwrap_or(u32::MAX).to_be_bytes();
        let [m0, m1, m2, m3] =
            u32::try_from(MAX_STREAMS_PER_SOCKET).unwrap_or(u32::MAX).to_be_bytes();
        let hello = [w0, w1, w2, w3, m0, m1, m2, m3];
        if outbound.send(frame(KIND_HELLO, 0, &hello)).await.is_err() {
            return;
        }

        let (done_sender, mut done) = mpsc::unbounded_channel::<u32>();
        let mut streams: HashMap<u32, StreamIn> = HashMap::new();
        let mut newest_opened = 0u32;
        loop {
            tokio::select! {
                Some(stream) = done.recv() => {
                    streams.remove(&stream);
                }
                message = socket_reader.next() => {
                    let bytes = match message {
                        Some(Ok(Message::Binary(bytes))) => bytes,
                        Some(Ok(Message::Ping(bytes))) => {
                            let _ = outbound.try_send(Message::Pong(bytes));
                            continue;
                        }
                        Some(Ok(Message::Pong(_))) => continue,
                        Some(Ok(Message::Text(_))) => {
                            let _ = outbound.try_send(Message::Close(Some(CloseFrame {
                                code: 1002,
                                reason: "mux-text".into(),
                            })));
                            break;
                        }
                        Some(Ok(Message::Close(_))) | Some(Err(_)) | None => break,
                    };
                    let Some(&[kind, a, b, c, d]) =
                        bytes.get(..HEADER_BYTES).and_then(|header| <&[u8; HEADER_BYTES]>::try_from(header).ok())
                    else {
                        continue;
                    };
                    let stream = u32::from_be_bytes([a, b, c, d]);
                    let payload = bytes.slice(HEADER_BYTES..);
                    if stream == 0 {
                        continue;
                    }
                    match kind {
                        KIND_TEXT | KIND_BINARY => {
                            let payload_len = payload.len();
                            let message = if kind == KIND_TEXT {
                                match Utf8Bytes::try_from(payload) {
                                    Ok(text) => Message::Text(text),
                                    Err(_) => {
                                        streams.remove(&stream);
                                        let _ = outbound.try_send(close_frame(stream, 1007, "mux-text-not-utf8"));
                                        continue;
                                    }
                                }
                            } else {
                                Message::Binary(payload)
                            };
                            let open_now = streams.len();
                            let open = match streams.entry(stream) {
                                Entry::Occupied(entry) => entry.into_mut(),
                                Entry::Vacant(entry) => {
                                    if kind != KIND_TEXT || stream <= newest_opened {
                                        continue; // a late frame for a stream that already ended
                                    }
                                    newest_opened = stream;
                                    let Some(opened) = self.open_stream(
                                        scope,
                                        stream,
                                        window,
                                        &outbound,
                                        &done_sender,
                                        open_now,
                                    ) else {
                                        continue;
                                    };
                                    entry.insert(opened)
                                }
                            };
                            let unread =
                                open.unread.fetch_add(payload_len, Ordering::AcqRel).saturating_add(payload_len);
                            if unread > window || open.sender.send(message).is_err() {
                                streams.remove(&stream);
                                if unread > window {
                                    let _ = outbound.try_send(close_frame(stream, 1008, "mux-credit-exceeded"));
                                }
                            }
                        }
                        KIND_CLOSE => {
                            streams.remove(&stream);
                        }
                        _ => {}
                    }
                }
            }
        }

        // Every stream's reader ends, so each stream closes as a socket would and frees its
        // circuit; the writer ends once the last stream drops its sender.
        streams.clear();
        drop(outbound);
        drop(done_sender);
    }

    /// Starts stream `stream` as a relay connection of its own, or answers its open with a
    /// close when the socket or the relay is full.
    fn open_stream(
        &self,
        scope: &Scope,
        stream: u32,
        window: usize,
        outbound: &mpsc::Sender<Message>,
        done: &mpsc::UnboundedSender<u32>,
        open_now: usize,
    ) -> Option<StreamIn> {
        let permit =
            if open_now < MAX_STREAMS_PER_SOCKET { self.try_admit_upgraded_socket() } else { None };
        let Some(permit) = permit else {
            let _ = outbound.try_send(close_frame(
                stream,
                1013,
                "relay concurrent WebSocket limit was reached",
            ));
            return None;
        };
        let (sender, receiver) = mpsc::unbounded_channel::<Message>();
        let unread = Arc::new(AtomicUsize::new(0));
        let relay = self.clone();
        let credit_to = outbound.clone();
        let reader_unread = unread.clone();
        // Credit goes back once half the window was read, so a busy stream sends one CREDIT per
        // half window, not one per frame.
        let reader = Box::pin(futures_util::stream::unfold(
            (receiver, reader_unread, credit_to, 0usize),
            move |(mut receiver, unread, credit_to, mut read)| async move {
                let message = receiver.recv().await?;
                let size = match &message {
                    Message::Text(text) => text.len(),
                    Message::Binary(bytes) => bytes.len(),
                    _ => 0,
                };
                unread.fetch_sub(size, Ordering::AcqRel);
                read = read.saturating_add(size);
                if read >= window / 2 {
                    let granted = u32::try_from(read).unwrap_or(u32::MAX);
                    let _ =
                        credit_to.send(frame(KIND_CREDIT, stream, &granted.to_be_bytes())).await;
                    read = 0;
                }
                Some((Ok::<Message, axum::Error>(message), (receiver, unread, credit_to, read)))
            },
        ));
        let writer = Box::pin(futures_util::sink::unfold(
            outbound.clone(),
            move |outbound, message: Message| async move {
                if let Some(frame) = encode(stream, message) {
                    outbound.send(frame).await.map_err(|_| ())?;
                }
                Ok::<_, ()>(outbound)
            },
        ));
        let done = done.clone();
        scope.spawn_named("relay mux stream", async move {
            let _counted = Counted::new(&relay.inner.mux_streams);
            let mut reader = reader;
            relay.serve(writer, &mut reader).await;
            drop(permit);
            let _ = done.send(stream);
        });
        Some(StreamIn { sender, unread })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn close_frame_and_encode_preserve_exact_wire_format() {
        let Some(Message::Binary(encoded)) = encode(
            42,
            Message::Close(Some(CloseFrame { code: 1008, reason: "mux-credit-exceeded".into() })),
        ) else {
            panic!("expected binary mux frame");
        };
        let mut expected = vec![KIND_CLOSE];
        expected.extend_from_slice(&42_u32.to_be_bytes());
        expected.extend_from_slice(&1008_u16.to_be_bytes());
        expected.extend_from_slice(b"mux-credit-exceeded");
        assert_eq!(encoded.as_ref(), expected.as_slice());

        let Some(Message::Binary(default_close)) = encode(7, Message::Close(None)) else {
            panic!("expected binary mux frame");
        };
        assert_eq!(default_close.as_ref(), &[KIND_CLOSE, 0, 0, 0, 7, 0x03, 0xe8]);

        assert!(encode(1, Message::Ping(Bytes::from_static(b"hi"))).is_none());
        assert!(encode(1, Message::Pong(Bytes::from_static(b"hi"))).is_none());
    }
}
