//! The client end of loopback forwards on resumable tunnel streams (`tunnel-resume-v1`).
//!
//! A local client that declared `loopback-forward-v1` speaks `loopback-open`, `-data`,
//! `-credit`, `-shutdown` and `-close` lines to this bridge, as it would to the daemon.
//! When the session resumes tunnels, the bridge answers those lines itself: each forwarded
//! connection becomes one [`Service::TcpTunnel`] stream (`loopback-host`, `loopback-port`)
//! with its own window, so its bytes cross the carrier raw on the tunnel lane, never as
//! base64 lines on the lane that carries terminal output. The base64 lines stay between
//! the local client and this bridge, on the same machine.
//!
//! Flow control mirrors the daemon's: the client may send [`RECEIVE_WINDOW`] bytes ahead
//! and gets `loopback-credit` once they went into the stream; the bridge sends the client
//! data only within the window the client named and the credit it returned.
//!
//! A session daemon without the splice refuses the first open as `unsupported`; from then
//! on this bridge passes every `loopback-*` line through to the daemon, as before.
//! `loopback-status` always goes to the daemon, and so does every line of a stream whose host
//! the splice does not take (a remote egress host, which only `loopback-open` opens).

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex as StdMutex, PoisonError};

use base64::Engine;
use bytes::Bytes;
use cmux_remote_protocol::{Service, TCP_TUNNEL_LOOPBACK_HOST, TCP_TUNNEL_LOOPBACK_PORT};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::sync::{Notify, mpsc};
use tokio::task::JoinSet;

use super::BridgeError;
use super::bridge_lanes::LineSender;
use crate::service::{ServiceMultiplexer, ServiceStream};

const CAPABILITY: &str = "loopback-forward-v1";
/// Largest decoded payload of one `loopback-data` line, both directions (the daemon's).
const FRAME_BYTES: usize = 64 * 1024;
/// Bytes the client may send before this bridge returns credit (the daemon's window).
const RECEIVE_WINDOW: usize = 256 * 1024;
const DEFAULT_CLIENT_WINDOW: usize = 256 * 1024;
const MIN_CLIENT_WINDOW: usize = 16 * 1024;
const MAX_CLIENT_WINDOW: usize = 4 * 1024 * 1024;
/// Lines to the local client queued ahead of its socket.
pub(super) const EVENT_QUEUE: usize = 64;
/// A tunnel open the session has not answered by then fails as `loopback.timeout`, so the
/// client's `loopback-open` always gets an answer.
pub(super) const TUNNEL_OPEN_WITHIN: std::time::Duration = super::STREAM_OPEN_WITHIN;

#[derive(Deserialize)]
struct Request {
    id: Option<Value>,
    #[serde(flatten)]
    command: Command,
}

#[derive(Deserialize)]
#[serde(tag = "cmd")]
enum Command {
    #[serde(rename = "loopback-open")]
    Open {
        stream: u64,
        host: String,
        port: u16,
        #[serde(default)]
        window: Option<usize>,
    },
    #[serde(rename = "loopback-data")]
    Data { stream: u64, data: String },
    #[serde(rename = "loopback-credit")]
    Credit { stream: u64, bytes: usize },
    #[serde(rename = "loopback-shutdown")]
    Shutdown { stream: u64 },
    #[serde(rename = "loopback-close")]
    Close { stream: u64 },
}

/// What the client sent one forwarded connection, in order.
enum Upload {
    Data(Bytes),
    Shutdown,
    Fail(&'static str),
}

/// The client's returned credit for one connection's downloads.
#[derive(Default)]
struct Credit {
    available: StdMutex<usize>,
    changed: Notify,
}

impl Credit {
    fn grant(&self, bytes: usize) {
        let mut available = self.available.lock().unwrap_or_else(PoisonError::into_inner);
        *available = available.saturating_add(bytes);
        drop(available);
        self.changed.notify_waiters();
    }

    /// Waits for credit, then takes up to `want` bytes of it (at least one).
    async fn take(&self, want: usize) -> usize {
        loop {
            let changed = self.changed.notified();
            tokio::pin!(changed);
            changed.as_mut().enable();
            {
                let mut available = self.available.lock().unwrap_or_else(PoisonError::into_inner);
                if *available > 0 {
                    let taken = want.min(*available);
                    *available = available.saturating_sub(taken);
                    return taken;
                }
            }
            changed.await;
        }
    }

    async fn wait(&self) {
        loop {
            let changed = self.changed.notified();
            tokio::pin!(changed);
            changed.as_mut().enable();
            if *self.available.lock().unwrap_or_else(PoisonError::into_inner) > 0 {
                return;
            }
            changed.await;
        }
    }
}

struct Handle {
    uploads: mpsc::UnboundedSender<Upload>,
    credit: Arc<Credit>,
    /// Bytes the client sent that are not in the stream yet.
    queued: Arc<AtomicUsize>,
}

#[derive(Default)]
struct Shared {
    streams: StdMutex<HashMap<u64, Handle>>,
    /// The daemon has no splice: every `loopback-*` line goes to it.
    fallback: AtomicBool,
}

impl Shared {
    fn streams(&self) -> std::sync::MutexGuard<'_, HashMap<u64, Handle>> {
        self.streams.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// One bridge connection's forwards. Dropping it ends every one of them (their streams reset).
pub(super) struct Splicer {
    multiplexer: Arc<ServiceMultiplexer>,
    lines: Arc<LineSender>,
    events: mpsc::Sender<Vec<u8>>,
    shared: Arc<Shared>,
    tasks: JoinSet<()>,
    declared: bool,
    /// Streams the daemon opened itself (a host the splice does not take): their lines go to it.
    daemon_streams: HashSet<u64>,
}

impl Splicer {
    /// `None` unless the session resumes tunnels.
    pub(super) fn new(
        multiplexer: Arc<ServiceMultiplexer>,
        lines: Arc<LineSender>,
        events: mpsc::Sender<Vec<u8>>,
    ) -> Option<Self> {
        multiplexer.resumes_tunnels().then(|| Self {
            multiplexer,
            lines,
            events,
            shared: Arc::default(),
            tasks: JoinSet::new(),
            declared: false,
            daemon_streams: HashSet::new(),
        })
    }

    /// Answers `line` here when it is a loopback line this bridge serves; `false` sends it
    /// on to the daemon.
    pub(super) async fn take(&mut self, line: &[u8]) -> Result<bool, BridgeError> {
        while self.tasks.try_join_next().is_some() {}
        let text = std::str::from_utf8(line).unwrap_or_default();
        // First: the declaration names `loopback-forward-v1` itself (and often the kind
        // `loopback-forward`), so it also matches the loopback test below.
        if text.contains("\"set-client-info\"") {
            self.observe_client_info(text);
            return Ok(false);
        }
        if !text.contains("\"loopback-") {
            return Ok(false);
        }
        if !self.declared || self.shared.fallback.load(Ordering::Acquire) {
            return Ok(false);
        }
        // `loopback-status` and anything unreadable go to the daemon, which answers them.
        let Ok(Request { id, command }) = serde_json::from_str::<Request>(text) else {
            return Ok(false);
        };
        // A host the splice does not take (a remote egress host, `remote-egress-v1`) is the
        // daemon's to open through `loopback-open`, and every later line of that stream too.
        let daemon_owned = match &command {
            Command::Open { stream, host, .. } if splice_takes(host) => {
                self.daemon_streams.remove(stream);
                false
            }
            Command::Open { stream, .. } => {
                self.daemon_streams.insert(*stream);
                true
            }
            Command::Close { stream } => self.daemon_streams.remove(stream),
            Command::Data { stream, .. }
            | Command::Credit { stream, .. }
            | Command::Shutdown { stream } => self.daemon_streams.contains(stream),
        };
        if daemon_owned {
            return Ok(false);
        }
        match command {
            Command::Open { stream, host, port, window } => {
                self.open(id, stream, host, port, window, line.to_vec()).await?;
            }
            Command::Data { stream, data } => {
                let decoded = base64::engine::general_purpose::STANDARD.decode(data.as_bytes());
                let known = {
                    let streams = self.shared.streams();
                    streams.get(&stream).map(|handle| {
                        let upload = match decoded {
                            Ok(bytes) if bytes.len() <= FRAME_BYTES => {
                                let queued = handle.queued.fetch_add(bytes.len(), Ordering::AcqRel);
                                if queued.saturating_add(bytes.len())
                                    > RECEIVE_WINDOW.saturating_add(FRAME_BYTES)
                                {
                                    Upload::Fail("window-exceeded")
                                } else {
                                    Upload::Data(Bytes::from(bytes))
                                }
                            }
                            _ => Upload::Fail("bad-frame"),
                        };
                        let _ = handle.uploads.send(upload);
                    })
                };
                self.answer(id, stream, known.is_some()).await?;
            }
            Command::Credit { stream, bytes } => {
                let credit = self.shared.streams().get(&stream).map(|handle| handle.credit.clone());
                if let Some(credit) = &credit {
                    credit.grant(bytes);
                }
                self.answer(id, stream, credit.is_some()).await?;
            }
            Command::Shutdown { stream } => {
                let known = self.send_upload(stream, Upload::Shutdown);
                self.answer(id, stream, known).await?;
            }
            Command::Close { stream } => {
                let known = self.send_upload(stream, Upload::Fail("closed-by-client"));
                self.answer(id, stream, known).await?;
            }
        }
        Ok(true)
    }

    fn observe_client_info(&mut self, text: &str) {
        let Ok(value) = serde_json::from_str::<Value>(text) else { return };
        if value.get("cmd").and_then(Value::as_str) != Some("set-client-info") {
            return;
        }
        self.declared = value
            .get("capabilities")
            .and_then(Value::as_array)
            .is_some_and(|list| list.iter().any(|entry| entry.as_str() == Some(CAPABILITY)));
    }

    fn send_upload(&self, stream: u64, upload: Upload) -> bool {
        self.shared.streams().get(&stream).is_some_and(|handle| handle.uploads.send(upload).is_ok())
    }

    /// The daemon's reply to a data, credit, shutdown or close line: `{}` with an id; an
    /// unknown stream's error, or its `loopback-closed` without one.
    async fn answer(&self, id: Option<Value>, stream: u64, known: bool) -> Result<(), BridgeError> {
        let line = match (id, known) {
            (None, true) => return Ok(()),
            (Some(id), true) => json!({"id": id, "ok": true, "data": {}}),
            (Some(id), false) => {
                error_reply(Some(id), "loopback.unknown-stream", "unknown loopback stream".into())
            }
            (None, false) => {
                json!({"event": "loopback-closed", "stream": stream, "error": "unknown-stream"})
            }
        };
        emit(&self.events, &line).await
    }

    async fn open(
        &mut self,
        id: Option<Value>,
        stream: u64,
        host: String,
        port: u16,
        window: Option<usize>,
        line: Vec<u8>,
    ) -> Result<(), BridgeError> {
        if window.is_some_and(|window| window < MIN_CLIENT_WINDOW) {
            let reply = error_reply(id, "loopback.bad-request", "bad loopback-open request".into());
            return emit(&self.events, &reply).await;
        }
        let (uploads, receiver) = mpsc::unbounded_channel();
        let credit = Arc::new(Credit::default());
        credit.grant(window.unwrap_or(DEFAULT_CLIENT_WINDOW).min(MAX_CLIENT_WINDOW));
        let queued = Arc::new(AtomicUsize::new(0));
        let handle = Handle { uploads, credit: credit.clone(), queued: queued.clone() };
        let inserted = match self.shared.streams().entry(stream) {
            std::collections::hash_map::Entry::Occupied(_) => false,
            std::collections::hash_map::Entry::Vacant(slot) => {
                slot.insert(handle);
                true
            }
        };
        if !inserted {
            let reply =
                error_reply(id, "loopback.duplicate-stream", "stream id is already in use".into());
            return emit(&self.events, &reply).await;
        }
        let forward = Forward {
            stream,
            events: self.events.clone(),
            shared: self.shared.clone(),
            credit,
            queued,
        };
        let pending = PendingOpen {
            forward,
            multiplexer: self.multiplexer.clone(),
            lines: self.lines.clone(),
            id,
            host,
            port,
            line,
        };
        self.tasks.spawn(pending.run(receiver));
        Ok(())
    }
}

/// One forwarded connection's shared parts.
struct Forward {
    stream: u64,
    events: mpsc::Sender<Vec<u8>>,
    shared: Arc<Shared>,
    credit: Arc<Credit>,
    queued: Arc<AtomicUsize>,
}

impl Drop for Forward {
    fn drop(&mut self) {
        self.shared.streams().remove(&self.stream);
    }
}

/// A `loopback-open` the bridge took, before the tunnel stream answered.
struct PendingOpen {
    forward: Forward,
    multiplexer: Arc<ServiceMultiplexer>,
    lines: Arc<LineSender>,
    id: Option<Value>,
    host: String,
    port: u16,
    /// The client's line, sent to the daemon instead when it has no splice.
    line: Vec<u8>,
}

/// How a tunnel open ended when it did not open.
#[cfg_attr(test, derive(Debug))]
pub(super) enum Refusal {
    /// The daemon has no splice, or the grant takes forwards only on mux-control.
    Fallback,
    Refused(String, String),
}

impl PendingOpen {
    async fn run(self, mut uploads: mpsc::UnboundedReceiver<Upload>) {
        let Self { forward, multiplexer, lines, id, host, port, line } = self;
        match open_tunnel(&multiplexer, &host, port).await {
            Ok((stream, address)) => {
                // `tunnel`: this forward rides its own resumable tunnel stream (diagnostics).
                let reply = json!({"id": id, "ok": true, "data": {
                    "stream": forward.stream, "address": address, "window": RECEIVE_WINDOW,
                    "tunnel": true,
                }});
                if emit(&forward.events, &reply).await.is_ok() {
                    forward.run(Arc::new(stream), uploads).await;
                }
            }
            Err(Refusal::Fallback) => {
                let shared = forward.shared.clone();
                let (events, stream) = (forward.events.clone(), forward.stream);
                // First the stream goes: a line for it from now on is refused as unknown, so
                // nothing more is queued here.
                drop(forward);
                shared.fallback.store(true, Ordering::Release);
                if uploads.try_recv().is_ok() {
                    // The client sent bytes, its end or a reset before the open was answered.
                    // They are here, not at the daemon, which cannot take them before its own
                    // open: the open fails, so they are never lost without an error.
                    let message = format!(
                        "loopback stream {stream} sent data or its end before its open was \
                         answered; open it again"
                    );
                    let _ = emit(&events, &error_reply(id, "loopback.refused", message)).await;
                    return;
                }
                // The daemon answers the open, and every later line of the connection.
                let _ = lines.send(&line).await;
            }
            Err(Refusal::Refused(code, message)) => {
                let _ = emit(&forward.events, &error_reply(id, &code, message)).await;
            }
        }
    }
}

/// Opens the tunnel stream and reads its answer within [`TUNNEL_OPEN_WITHIN`] of carrier time:
/// the stream and the target address. A late answer is `loopback.timeout`; the dropped stream
/// resets.
pub(super) async fn open_tunnel(
    multiplexer: &Arc<ServiceMultiplexer>,
    host: &str,
    port: u16,
) -> Result<(ServiceStream, String), Refusal> {
    multiplexer
        .within_carrier_time(TUNNEL_OPEN_WITHIN, open_tunnel_unbounded(multiplexer, host, port))
        .await
        .unwrap_or_else(|| {
            Err(Refusal::Refused(
                "loopback.timeout".into(),
                format!(
                    "the session did not answer the forward within {} s",
                    TUNNEL_OPEN_WITHIN.as_secs()
                ),
            ))
        })
}

async fn open_tunnel_unbounded(
    multiplexer: &Arc<ServiceMultiplexer>,
    host: &str,
    port: u16,
) -> Result<(ServiceStream, String), Refusal> {
    let refused = |message: String| Refusal::Refused("loopback.refused".into(), message);
    let metadata = BTreeMap::from([
        (TCP_TUNNEL_LOOPBACK_HOST.to_owned(), host.to_owned()),
        (TCP_TUNNEL_LOOPBACK_PORT.to_owned(), port.to_string()),
    ]);
    let stream = multiplexer
        .open(Service::TcpTunnel, metadata)
        .await
        .map_err(|error| refused(error.to_string()))?;
    let answer = match stream.receive().await {
        Ok(Some(chunk)) => serde_json::from_slice::<Value>(&chunk.payload).unwrap_or_default(),
        Ok(None) => Value::Null,
        Err(error) => return Err(refused(error.to_string())),
    };
    let text = |key: &str| answer.get(key).and_then(Value::as_str).unwrap_or_default().to_owned();
    match answer.get("type").and_then(Value::as_str) {
        Some("opened") => Ok((stream, text("address"))),
        Some("rejected") => {
            let code = text("code");
            // `unsupported`: the daemon has no splice (`services_loopback.rs`).
            if code == "unsupported" || code == "permission-denied" {
                return Err(Refusal::Fallback);
            }
            let code = if code.starts_with("loopback.") { code } else { "loopback.refused".into() };
            Err(Refusal::Refused(code, text("message")))
        }
        _ => Err(refused("the session ended the forward before answering".into())),
    }
}

/// How one half of a forwarded connection ended.
enum Ended {
    /// Upload: the client half-closed. Download: the target half-closed.
    Finished,
    /// The connection ends now, with this reason for the client.
    Failed(&'static str),
    /// The local client is gone: nothing more to tell it.
    ClientGone,
}

impl Forward {
    async fn run(self, stream: Arc<ServiceStream>, uploads: mpsc::UnboundedReceiver<Upload>) {
        let up = upload(&stream, uploads, &self.events, &self.queued, self.stream);
        let down = download(&stream, &self.credit, &self.events, self.stream);
        tokio::pin!(up);
        tokio::pin!(down);
        let (mut up_done, mut down_done) = (false, false);
        let failure = loop {
            let ended = tokio::select! {
                ended = &mut up, if !up_done => { up_done = true; ended }
                ended = &mut down, if !down_done => {
                    down_done = true;
                    if matches!(ended, Ended::Finished) {
                        let eof = json!({"event": "loopback-eof", "stream": self.stream});
                        if emit(&self.events, &eof).await.is_err() {
                            break Some(Ended::ClientGone);
                        }
                    }
                    ended
                }
            };
            match ended {
                Ended::Finished if up_done && down_done => break None,
                Ended::Finished => {}
                other => break Some(other),
            }
        };
        let closed = match failure {
            None => json!({"event": "loopback-closed", "stream": self.stream}),
            Some(Ended::Failed(reason)) => {
                json!({"event": "loopback-closed", "stream": self.stream, "error": reason})
            }
            Some(Ended::ClientGone | Ended::Finished) => return,
        };
        let _ = emit(&self.events, &closed).await;
    }
}

/// Client to target: each line's bytes into the stream (within its window), then credit.
async fn upload(
    stream: &ServiceStream,
    mut uploads: mpsc::UnboundedReceiver<Upload>,
    events: &mpsc::Sender<Vec<u8>>,
    queued: &AtomicUsize,
    id: u64,
) -> Ended {
    while let Some(upload) = uploads.recv().await {
        match upload {
            Upload::Data(bytes) => {
                let length = bytes.len();
                if stream.send(bytes).await.is_err() {
                    return Ended::Failed("write-failed");
                }
                queued.fetch_sub(length, Ordering::AcqRel);
                let credit = json!({"event": "loopback-credit", "stream": id, "bytes": length});
                if emit(events, &credit).await.is_err() {
                    return Ended::ClientGone;
                }
            }
            Upload::Shutdown => {
                return match stream.close().await {
                    Ok(()) => Ended::Finished,
                    Err(_) => Ended::Failed("write-failed"),
                };
            }
            Upload::Fail(reason) => return Ended::Failed(reason),
        }
    }
    Ended::ClientGone
}

/// Target to client: reads the stream only while the client has credit.
async fn download(
    stream: &ServiceStream,
    credit: &Credit,
    events: &mpsc::Sender<Vec<u8>>,
    id: u64,
) -> Ended {
    loop {
        credit.wait().await;
        let chunk = match stream.receive().await {
            Ok(Some(chunk)) => chunk,
            Ok(None) => return Ended::Finished,
            Err(_) => return Ended::Failed("disconnected"),
        };
        let mut payload = chunk.payload;
        while !payload.is_empty() {
            let taken = credit.take(payload.len().min(FRAME_BYTES)).await;
            let piece = payload.split_to(taken);
            let data = base64::engine::general_purpose::STANDARD.encode(&piece);
            let line = json!({"event": "loopback-data", "stream": id, "data": data});
            if emit(events, &line).await.is_err() {
                return Ended::ClientGone;
            }
        }
        if chunk.reset {
            return Ended::Failed("reset");
        }
        if chunk.finished {
            return Ended::Finished;
        }
    }
}

/// A host the session daemon's splice takes (cmux-tui-core `classify_target`: `localhost`, a
/// name under `.localhost`, a loopback IP literal). The splice refuses every other host, while
/// `loopback-open` on mux-control may open it as a remote egress host.
fn splice_takes(host: &str) -> bool {
    if let Some(inner) = host.strip_prefix('[').and_then(|rest| rest.strip_suffix(']')) {
        return inner
            .parse::<std::net::Ipv6Addr>()
            .is_ok_and(|address| std::net::IpAddr::V6(address).to_canonical().is_loopback());
    }
    if let Ok(address) = host.parse::<std::net::IpAddr>() {
        return address.to_canonical().is_loopback();
    }
    let name = host.strip_suffix('.').unwrap_or(host);
    name.rsplit('.').next().is_some_and(|label| label.eq_ignore_ascii_case("localhost"))
}

fn error_reply(id: Option<Value>, code: &str, message: String) -> Value {
    json!({"id": id, "ok": false, "error": message, "error_code": code})
}

async fn emit(events: &mpsc::Sender<Vec<u8>>, line: &Value) -> Result<(), BridgeError> {
    let mut bytes = serde_json::to_vec(line)?;
    bytes.push(b'\n');
    events.send(bytes).await.map_err(|_| BridgeError::Rejected("the local client is gone".into()))
}
