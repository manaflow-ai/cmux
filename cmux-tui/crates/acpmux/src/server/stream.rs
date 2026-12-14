//! One daemon socket connection (Unix and Windows): newline-delimited
//! JSON-RPC both ways over a `local_stream::Stream`.
//!
//! What a client sends is bounded (manaflow-ai/cmuxterm-hq#2888): unbounded, one line with no
//! newline grew the reader's buffer until the daemon ran out of memory. A line holds at most
//! [`MAX_LINE_BYTES`], and a line past [`SMALL_LINE_BYTES`] goes to the server only when nothing
//! read before it still waits there, so one connection holds at most about two of the largest
//! lines read and not yet parsed: the one being read, and one waiting (or 256 small ones).

use super::{ConnAuth, Hub, Origin, serve_connection_from};
use crate::rpc::{Message, RpcError};
use acpmux_core::conn::{HubSource, RouteSource, Source};
use futures_util::StreamExt;
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::{mpsc, oneshot};
use tokio_util::codec::{FramedRead, LinesCodec, LinesCodecError};

/// The longest line a socket client may send: what one WebSocket message may carry
/// (`WS_MAX_MESSAGE_BYTES`), so a request either transport takes, the other takes too.
const MAX_LINE_BYTES: usize = super::WS_MAX_MESSAGE_BYTES;
/// A line longer than this waits until the lines before it were taken (see the module docs).
const SMALL_LINE_BYTES: usize = 64 << 10;
/// Lines read and not yet taken by the server.
const INBOUND_LINES: usize = 256;
/// How long the error that ends a connection may take to go out.
const LAST_LINE_WAIT: Duration = Duration::from_secs(2);

/// How much one connection's reader holds.
#[derive(Debug, Clone, Copy)]
struct Limits {
    /// The longest line.
    line: usize,
    /// The longest line that may wait behind others.
    small: usize,
}

/// One daemon socket connection: newline-delimited JSON-RPC both ways. Unix sockets serve through
/// [`serve_stream_from`] (`unix_serve.rs`); Windows pipes and tests through this.
#[cfg(any(test, windows))]
pub(super) async fn serve_stream(
    hub: Arc<Hub>,
    stream: crate::local_stream::Stream,
    peer: Option<cmux_link::app_caller::PeerToken>,
    provisioner: bool,
    socket_peer: crate::sender_harness::SocketPeer,
    v2: Option<std::sync::Arc<acpmux_core::life::V2>>,
) {
    serve_stream_from(hub, stream, peer, provisioner, socket_peer, v2, None).await;
}

/// [`serve_stream`] of a connection the previous daemon handed over after its client said
/// `initialize` (`conn_capture.rs`): `restored` is the state it captured, replayed here before
/// the client's next line.
pub(super) async fn serve_stream_from(
    hub: Arc<Hub>,
    stream: crate::local_stream::Stream,
    peer: Option<cmux_link::app_caller::PeerToken>,
    provisioner: bool,
    socket_peer: crate::sender_harness::SocketPeer,
    v2: Option<std::sync::Arc<acpmux_core::life::V2>>,
    restored: Option<Value>,
) {
    let daemon_id = hub.run_id();
    let v1 = hub.clone();
    // What a take-over needs to move this connection to the next daemon (`conn_handover.rs`).
    let watched = super::conn_handover::watch(&stream);
    let movable = watched.as_ref().map(|w| w.movable.clone());
    let (rd, wr) = crate::local_stream::split(stream);
    let wr = super::conn_handover::KeepOpen::new(wr, movable.clone());
    let (in_tx, in_rx) = mpsc::channel::<String>(INBOUND_LINES);
    let (out_tx, out_rx) = mpsc::channel::<String>(4096);
    // A restored connection's replies to the replay never reach the client (`conn_capture.rs`).
    let replay = restored.as_ref().and_then(super::conn_capture::replay);
    let filtered = replay.is_some();
    let out_tx = match replay {
        Some(replay) => {
            for line in replay.lines {
                // The replay's `initialize` makes the connection no longer plain, so the next
                // take-over captures it again rather than handing it bare with a request in
                // flight (`conn_handover.rs`).
                if let Some(movable) = &movable {
                    movable.replayed(&line);
                }
                let _ = in_tx.try_send(line);
            }
            let (tx, task) = super::conn_capture::filter(replay.expect, out_tx);
            hub.scope.spawn_named("restore-filter", task);
            tx
        }
        None => out_tx,
    };
    let (last_tx, last_rx) = oneshot::channel();
    let limits = Limits { line: MAX_LINE_BYTES, small: SMALL_LINE_BYTES };
    let reader_v2 = v2.clone();
    // Set once the first line asked for a pipe (`cmux_tui_service.rs`), before the reader ends.
    let piped = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let reader_piped = piped.clone();
    let movable_for_loop = movable.clone();
    let reader = tokio::spawn(async move {
        read_lines_movable(
            rd,
            in_tx,
            last_tx,
            limits,
            reader_v2.as_deref(),
            &reader_piped,
            movable.as_deref(),
        )
        .await
    });
    let fence = movable_for_loop.clone();
    let writer =
        tokio::spawn(
            async move { write_lines_fenced(wr, out_rx, last_rx, fence.as_deref()).await },
        );
    // Who the socket's other end is, which a phone's lane served as the socket keeps.
    let caller = phone_lane::Caller { peer, socket_peer };
    serve_connection_from(
        hub,
        in_rx,
        out_tx,
        Origin::Local,
        ConnAuth::LocalSocket,
        peer,
        super::Transport::LocalStream { provisioner, movable: movable_for_loop, filtered },
        socket_peer,
        None,
        None,
        None,
        None,
        None,
        None,
    )
    .await;
    // Only a connection that may have been taken waits for its reader; any other ends here as
    // it always did, and its writer task drops the write half when its queue is done.
    if v2.is_none() && !piped.load(std::sync::atomic::Ordering::SeqCst) {
        return;
    }
    match reader.await {
        Ok(Some(Taken::V2(upgrade))) => {
            if let Some(v2) = v2
                && let Ok(wr) = writer.await
            {
                let _ = upgrade.serve(wr, &v1, &v2, daemon_id).await;
            }
        }
        Ok(Some(Taken::Pipe(pipe))) => {
            if let Ok(wr) = writer.await {
                pipe.serve(wr, v1, hand_pipe).await;
            }
        }
        Ok(Some(Taken::PhoneLane(lane))) => {
            if let Ok(wr) = writer.await {
                phone_lane::serve(v1, caller, lane.id, lane.params, lane.reader, wr).await;
            }
        }
        _ => {}
    }
}

/// A connection the first line took from JSON-RPC.
enum Taken<R> {
    /// Agent service v2 (`_acpmux/v2`).
    V2(Upgrade<R>),
    /// A pipe to a machine's cmux-tui remote daemon (`_acpmux/remote.pipe`).
    Pipe(Pipe<R>),
    /// A paired phone's daemon lane (`_acpmux/phone_lane`, `phone_lane.rs`).
    PhoneLane(Lane<R>),
}

/// A `_acpmux/phone_lane` request and the rest of the connection.
struct Lane<R> {
    reader: tokio::io::Chain<std::io::Cursor<Vec<u8>>, R>,
    id: Value,
    params: Value,
}

/// A `_acpmux/remote.pipe` request and the rest of the connection.
struct Pipe<R> {
    reader: tokio::io::Chain<std::io::Cursor<Vec<u8>>, R>,
    id: Value,
    params: Value,
}

/// The bytes read past a pipe's request line and the rest of its connection.
type PipeReader<R> = tokio::io::Chain<std::io::Cursor<Vec<u8>>, R>;

impl<R: AsyncRead + Unpin + Send> Pipe<R> {
    /// `hand`: take the connection whole, for a pipe the pipe host holds.
    async fn serve<W, H>(self, writer: W, hub: Arc<Hub>, hand: H)
    where
        W: AsyncWrite + Unpin + Send,
        H: FnOnce(PipeReader<R>, W) -> Option<(crate::local_stream::HandedStream, Vec<u8>)>,
    {
        #[cfg(feature = "hub-carrier")]
        crate::cmux_tui_service::serve_pipe(hub, self.id, self.params, self.reader, writer, hand)
            .await;
        #[cfg(not(feature = "hub-carrier"))]
        {
            let mut writer = writer;
            let _ = (hub, self.params, self.reader, hand);
            let error = RpcError::new(-32000, "this acpmux was built without the hub carrier")
                .with_data(json!({"reason": "carrier.off"}));
            let _ = writer.write_all(Message::err(self.id, error).to_line().as_bytes()).await;
        }
    }
}

/// A pipe's connection taken whole from this daemon: its socket, both halves back together and
/// never shut down here, and the bytes read past the request line and not yet carried. None: it
/// could not be put back together (and is closed).
#[cfg(unix)]
fn hand_pipe(
    reader: PipeReader<crate::local_stream::ReadHalf>,
    writer: super::conn_handover::KeepOpen<crate::local_stream::WriteHalf>,
) -> Option<(crate::local_stream::HandedStream, Vec<u8>)> {
    let (cursor, read) = reader.into_inner();
    let at = usize::try_from(cursor.position()).unwrap_or(usize::MAX);
    let pending = cursor.into_inner().get(at..).unwrap_or_default().to_vec();
    let write = writer.into_inner()?;
    let stream = read.reunite(write).ok()?.into_std().ok()?;
    Some((stream, pending))
}

/// No connection is taken whole off unix.
#[cfg(not(unix))]
fn hand_pipe<R, W>(_: R, _: W) -> Option<(crate::local_stream::HandedStream, Vec<u8>)> {
    None
}

/// A `remote.pipe` request, or a `remote.circuit` one (a pipe this daemon does not hold, marked
/// `circuit` in its params).
fn pipe_request(line: &str) -> Option<(Value, Value)> {
    let Message::Request { id, method, params } = Message::parse(line).ok()? else {
        return None;
    };
    let circuit = method == crate::rpc::method::MUX_REMOTE_CIRCUIT;
    if method != crate::rpc::method::MUX_REMOTE_PIPE && !circuit {
        return None;
    }
    let mut params = params.unwrap_or(Value::Null);
    if circuit && let Some(fields) = params.as_object_mut() {
        fields.insert("circuit".into(), Value::Bool(true));
    }
    Some((id, params))
}

/// Each upgraded connection's number, as chat actors tell its subscriptions apart.
static NEXT_CONN: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);

struct Upgrade<R> {
    reader: tokio::io::Chain<std::io::Cursor<Vec<u8>>, R>,
    id: Value,
    surfaces: Vec<String>,
    /// The v2 protocol both sides speak, which the reply names.
    protocol: u16,
}

impl<R: AsyncRead + Unpin> Upgrade<R> {
    async fn serve<W: AsyncWrite + Unpin>(
        self,
        mut writer: W,
        v1: &Arc<Hub>,
        v2: &acpmux_core::life::V2,
        daemon_id: String,
    ) -> Result<(), acpmux_core::conn::ConnError> {
        // The v1 connection has ended, but its upgraded client is still here.
        let _client = crate::daemon::unused_exit::client();
        let reply = Message::ok(
            self.id,
            json!({
                "protocol": self.protocol, "abi": crate::protocol::ABI, "surfaces": self.surfaces, "upgrade": true,
            }),
        );
        writer.write_all(reply.to_line().as_bytes()).await?;
        let list: Arc<dyn Source> = Arc::new(HubSource::new(v2.hub()));
        // `chat:<id>` goes to that chat's actor when the connection was granted `chat` and the
        // daemon keeps books; else only `list` is served, and a chat's `sub` is refused.
        let source: Arc<dyn Source> = match (v2.registry(), v1.book_tee()) {
            (Some(registry), Some(tee)) if self.surfaces.iter().any(|s| s == "chat") => {
                Arc::new(RouteSource::new(
                    list,
                    registry.clone(),
                    tee.resolve(v1),
                    NEXT_CONN.fetch_add(1, std::sync::atomic::Ordering::Relaxed),
                ))
            }
            _ => list,
        };
        acpmux_core::conn::run(
            self.reader,
            writer,
            source,
            daemon_id,
            &self.surfaces,
            acpmux_core::conn::Role::Local,
        )
        .await
    }
}

/// The v2 protocol an upgrade's params and this build share: the newest in both ranges. A client
/// from before ranges sent only `protocol`; one a release ahead also sends `minProtocol`.
fn upgrade_protocol(params: &Value) -> Option<u16> {
    let wide = |key: &str| params.get(key).and_then(Value::as_u64);
    let max = u16::try_from(wide("protocol")?).ok()?;
    let min = match wide("minProtocol") {
        Some(min) => Some(u16::try_from(min).ok()?),
        None => None,
    };
    acpmux_client::wire::negotiate_protocol(min, max)
}

fn v2_upgrade(line: &str, v2: &acpmux_core::life::V2) -> Option<(Value, Vec<String>, u16)> {
    let Message::Request { id, method, params: Some(params) } = Message::parse(line).ok()? else {
        return None;
    };
    if method != crate::rpc::method::MUX_V2 {
        return None;
    }
    let protocol = upgrade_protocol(&params)?;
    let requested = params
        .get("surfaces")?
        .as_array()?
        .iter()
        .map(Value::as_str)
        .collect::<Option<Vec<_>>>()?;
    // Decision 223: the upgrade grants the named surfaces this build serves and has on, and the
    // reply names them. A name it does not know is never an error, so a newer client keeps v2
    // on an older daemon; with nothing granted the connection stays v1.
    let granted: Vec<String> = ["list", "chat"]
        .into_iter()
        .filter(|surface| requested.contains(surface) && v2.allows_surfaces(&[*surface]))
        .map(str::to_owned)
        .collect();
    (!granted.is_empty()).then_some((id, granted, protocol))
}

/// Hands each line `rd` reads to `in_tx`, holding at most `limits.line` bytes of one (and the
/// `\r` of a `\r\n`, which is not part of it); a line past `limits.small` only once `in_tx` is
/// empty. A longer line ends the connection, as a WebSocket message over its limit does: its
/// request id is in the part not kept, so no reply could name it, and a client waiting on it sees
/// the connection end instead. Why goes to [`write_lines`] on `last`, as the connection's last
/// line.
#[cfg_attr(not(test), allow(dead_code))]
async fn read_lines<R: AsyncRead + Unpin>(
    rd: R,
    in_tx: mpsc::Sender<String>,
    last: oneshot::Sender<String>,
    limits: Limits,
    v2: Option<&acpmux_core::life::V2>,
    piped: &std::sync::atomic::AtomicBool,
) -> Option<Taken<R>> {
    read_lines_movable(rd, in_tx, last, limits, v2, piped, None).await
}

/// [`read_lines`] for a connection a take-over may move to the next daemon (`movable`,
/// `conn_handover.rs`): asked to park, a reader between lines of a plain connection reads no
/// more and holds its half, so what the client sends next waits in the socket for that daemon.
async fn read_lines_movable<R: AsyncRead + Unpin>(
    rd: R,
    in_tx: mpsc::Sender<String>,
    last: oneshot::Sender<String>,
    limits: Limits,
    v2: Option<&acpmux_core::life::V2>,
    piped: &std::sync::atomic::AtomicBool,
    movable: Option<&super::conn_handover::Movable>,
) -> Option<Taken<R>> {
    read_lines_inner(rd, in_tx, last, limits, v2, piped, movable, true).await
}

/// [`read_lines_movable`]; `takes`: its first line may take the connection from JSON-RPC (a v2
/// upgrade, a pipe, a phone's lane). A phone's lane reads with none (`phone_lane.rs`).
#[allow(clippy::too_many_arguments)]
async fn read_lines_inner<R: AsyncRead + Unpin>(
    rd: R,
    in_tx: mpsc::Sender<String>,
    last: oneshot::Sender<String>,
    limits: Limits,
    v2: Option<&acpmux_core::life::V2>,
    piped: &std::sync::atomic::AtomicBool,
    movable: Option<&super::conn_handover::Movable>,
    takes: bool,
) -> Option<Taken<R>> {
    let max = limits.line;
    // The codec counts a line's `\r` with it and strips it after, so it holds one byte more.
    let mut lines = FramedRead::new(rd, LinesCodec::new_with_max_length(max.saturating_add(1)));
    let mut first = true;
    let mut park_open = movable.is_some();
    loop {
        let line = tokio::select! {
            biased;
            () = async {
                match movable {
                    Some(movable) if park_open => movable.park_asked().await,
                    _ => std::future::pending().await,
                }
            } => {
                park_open = false;
                if movable.is_some_and(|m| m.settle(lines.read_buffer().is_empty())) {
                    // Parked: the socket is the next daemon's to read. This task keeps the
                    // read half (and the server's queue) until the process ends. A connection
                    // being captured reads on if its capture is refused.
                    if let Some(movable) = movable.filter(|m| !m.stays_parked()) {
                        movable.resumed().await;
                        continue;
                    }
                    return std::future::pending().await;
                }
                continue;
            }
            line = lines.next() => line,
        };
        let Some(line) = line else { break };
        if let Some(movable) = movable {
            movable.saw(line.as_deref().ok());
        }
        // An HTTP request (a WebSocket upgrade, perhaps with the Cloud carrier's header) is for
        // the carrier socket, never this one (`carrier.rs`): no header here names anyone.
        let is_first = std::mem::take(&mut first);
        let takes_first = is_first && takes;
        if is_first
            && let Ok(line) = &line
            && http_request_line(line)
        {
            tracing::warn!("closing a socket connection that sent an HTTP request");
            let error = RpcError::new(
                -32600,
                "this is acpmux's JSON-RPC socket; HTTP and WebSocket upgrades are refused here",
            )
            .with_data(json!({"reason": super::carrier::WRONG_SOCKET}));
            let _ = last.send(Message::err(Value::Null, error).to_line());
            break;
        }
        let line = match line {
            Ok(line) if line.len() <= max => line,
            Ok(_) | Err(LinesCodecError::MaxLineLengthExceeded) => {
                tracing::warn!(
                    limit = max,
                    "closing a socket connection that sent a line over the limit"
                );
                let error = RpcError::new(
                    -32600,
                    format!("message too large: a line over {max} bytes; closing the connection"),
                )
                .with_data(json!({"reason": "message.too_large", "limit": max}));
                let _ = last.send(Message::err(Value::Null, error).to_line());
                break;
            }
            // Not UTF-8, or the socket failed.
            Err(LinesCodecError::Io(_)) => break,
        };
        // Only the first request of a fresh local socket can upgrade. Trigger
        // admission is itself a v1 request, so an admitted trigger cannot reach
        // this branch; later upgrades use the normal v1 method-not-found path.
        if takes_first
            && let Some((id, surfaces, protocol)) = v2.and_then(|v2| v2_upgrade(&line, v2))
        {
            let parts = lines.into_parts();
            return Some(Taken::V2(Upgrade {
                reader: std::io::Cursor::new(parts.read_buf.to_vec()).chain(parts.io),
                id,
                surfaces,
                protocol,
            }));
        }
        // A pipe is asked for on the first line too, and only there: the reply is its last line.
        if takes_first && let Some((id, params)) = pipe_request(&line) {
            let parts = lines.into_parts();
            piped.store(true, std::sync::atomic::Ordering::SeqCst);
            return Some(Taken::Pipe(Pipe {
                reader: std::io::Cursor::new(parts.read_buf.to_vec()).chain(parts.io),
                id,
                params,
            }));
        }
        // So is a phone's lane: the rest of the connection is served by the phone's record.
        if takes_first && let Some((id, params)) = phone_lane::request(&line) {
            let parts = lines.into_parts();
            piped.store(true, std::sync::atomic::Ordering::SeqCst);
            return Some(Taken::PhoneLane(Lane {
                reader: std::io::Cursor::new(parts.read_buf.to_vec()).chain(parts.io),
                id,
                params,
            }));
        }
        let sent = if line.len() > limits.small {
            // All the queue's room: every line before it was taken.
            match in_tx.reserve_many(in_tx.max_capacity()).await {
                Ok(mut room) => room.next().map(|permit| permit.send(line)).is_some(),
                Err(_) => false,
            }
        } else {
            in_tx.send(line).await.is_ok()
        };
        if !sent {
            break;
        }
    }
    None
}

/// Whether `line` is an HTTP request line (`GET /path HTTP/1.1`), which no JSON-RPC line is.
fn http_request_line(line: &str) -> bool {
    let line = line.trim_end_matches('\r');
    let mut parts = line.split(' ');
    matches!(
        (parts.next(), parts.next(), parts.next(), parts.next()),
        (Some(m), Some(_), Some(v), None)
            if m.bytes().all(|b| b.is_ascii_uppercase()) && !m.is_empty() && v.starts_with("HTTP/")
    )
}

/// Writes each line `out_rx` gives to `wr` until the queue closes, or until a `last` line comes:
/// it goes out after the line being written and in place of the rest (within [`LAST_LINE_WAIT`],
/// so a client that reads nothing cannot hold it), and `wr` is dropped, which closes the write half. The client then
/// reads the end of the connection even while request handlers still hold the queue's sender. A
/// reader that ends without one (the client closed its side) leaves the replies still owed to go
/// out. Served connections write through [`write_lines_fenced`]; tests drive this.
#[cfg(test)]
async fn write_lines<W: AsyncWrite + Unpin>(
    wr: W,
    out_rx: mpsc::Receiver<String>,
    last: oneshot::Receiver<String>,
) -> W {
    write_lines_fenced(wr, out_rx, last, None).await
}

/// [`write_lines`] of a connection a take-over may capture: the fence line
/// (`conn_handover::FENCE`) ends it with everything before it written.
async fn write_lines_fenced<W: AsyncWrite + Unpin>(
    mut wr: W,
    mut out_rx: mpsc::Receiver<String>,
    last: oneshot::Receiver<String>,
    movable: Option<&super::conn_handover::Movable>,
) -> W {
    let last = async move {
        match last.await {
            Ok(line) => line,
            Err(_) => std::future::pending().await,
        }
    };
    tokio::pin!(last);
    'lines: while let Some(next) = tokio::select! {
        biased;
        line = &mut last => {
            let _ = tokio::time::timeout(LAST_LINE_WAIT, wr.write_all(line.as_bytes())).await;
            None
        }
        next = out_rx.recv() => next,
    } {
        if next == super::conn_handover::FENCE
            && let Some(movable) = movable
        {
            movable.fenced();
            break 'lines;
        }
        // `write` takes nothing when it is cancelled, so a line half written is finished before
        // the last one goes.
        let mut rest = next.as_bytes();
        while !rest.is_empty() {
            tokio::select! {
                biased;
                line = &mut last => {
                    let _ = tokio::time::timeout(LAST_LINE_WAIT, async {
                        wr.write_all(rest).await?;
                        wr.write_all(line.as_bytes()).await
                    })
                    .await;
                    break 'lines;
                }
                wrote = wr.write(rest) => match wrote {
                    Ok(0) | Err(_) => break 'lines,
                    Ok(n) => rest = &rest[n..],
                },
            }
        }
    }
    wr
}

#[path = "phone_lane.rs"]
mod phone_lane;

#[cfg(all(test, acpmux_tests_server))]
#[path = "stream_tests.rs"]
mod tests;

// Unix only: the recorded fixtures are compared byte for byte, and a Windows checkout may
// rewrite their line ends.
#[cfg(all(test, acpmux_tests_server, unix))]
#[path = "sidebar_mirror_tests.rs"]
mod sidebar_mirror;
