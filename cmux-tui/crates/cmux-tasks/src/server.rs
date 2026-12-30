//! The local owner's Unix socket server (JSON lines, protocol.rs).
//!
//! One writer thread owns the `Engine`: it blocks on its channel, drains
//! whatever else is queued (group commit), flushes once, then answers and
//! fans out events. Connection threads only parse and write lines. Nothing
//! polls: every thread blocks on a channel or a socket read.

#![cfg(unix)]

use std::collections::BTreeMap;
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::Arc;
use std::sync::mpsc::{self, Receiver, Sender, SyncSender, TrySendError};
use std::thread;

use cmux_tasks_core::ids::Principal;
use serde_json::{Value, json};

use crate::engine::Engine;
use crate::owner::LocalOwner;
use crate::protocol::{ClientLine, ErrorBody, ErrorCode, Request, ServerLineRef, Settled};

const MAX_BATCH: usize = 256;
/// Requests queued for the writer; a full queue blocks that client's reader
/// (backpressure on the client that floods, not on others).
const REQUEST_QUEUE: usize = 1_024;
/// Lines queued for one connection; a client that falls this far behind is
/// disconnected and resumes with `after_seq` (no unbounded buffers).
const OUT_QUEUE: usize = 4_096;

enum Msg {
    Request {
        conn: u64,
        actor: Principal,
        request: Request,
    },
    Hangup {
        conn: u64,
    },
    Connected {
        conn: u64,
        out: SyncSender<Arc<str>>,
    },
    /// A line for one connection that did not come from a request (includes trailing `\n`).
    Raw {
        conn: u64,
        text: Arc<str>,
    },
}

/// Serializes a server line with its trailing newline so the socket pump writes
/// each message in a single `write_all` syscall and fan-out clones an `Arc`.
fn line_nl(value: &ServerLineRef<'_>) -> Arc<str> {
    let mut s = serde_json::to_string(value).unwrap_or_else(|_| "{}".to_owned());
    s.push('\n');
    Arc::from(s)
}

/// Why [`serve`] stopped.
#[derive(Debug)]
pub enum ServeError {
    /// Binding the socket, accepting or starting a thread failed.
    Io(io::Error),
    /// The op log write failed: memory is ahead of disk. The process must
    /// exit and restart from disk (crash-only); the CLI exits 70.
    LogWrite(io::Error),
}

impl std::fmt::Display for ServeError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Io(error) => error.fmt(formatter),
            Self::LogWrite(error) => write!(formatter, "log write failed, exiting: {error}"),
        }
    }
}

impl std::error::Error for ServeError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Io(error) | Self::LogWrite(error) => Some(error),
        }
    }
}

impl From<io::Error> for ServeError {
    fn from(error: io::Error) -> Self {
        Self::Io(error)
    }
}

/// Sends `Err(stopped)` when its thread ends without a result (it
/// unwound), so [`serve`] never waits on a thread that is gone.
struct StopReport {
    tx: Option<Sender<Result<(), ServeError>>>,
    stopped: &'static str,
}

impl StopReport {
    fn send(mut self, result: Result<(), ServeError>) {
        if let Some(tx) = self.tx.take() {
            let _ = tx.send(result);
        }
    }
}

impl Drop for StopReport {
    fn drop(&mut self) {
        if let Some(tx) = self.tx.take() {
            let _ = tx.send(Err(ServeError::Io(io::Error::other(self.stopped))));
        }
    }
}

/// Bind the socket and serve until the writer or the accept loop stops.
/// `on_ready` runs once the socket accepts connections.
pub fn serve(
    owner: &LocalOwner,
    engine: Engine,
    on_ready: impl FnOnce(),
) -> Result<(), ServeError> {
    // We hold the store lock, so any socket file left here is stale.
    let _ = std::fs::remove_file(&owner.socket);
    let listener = UnixListener::bind(&owner.socket)?;
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&owner.socket, std::fs::Permissions::from_mode(0o600))?;
    }
    let (tx, rx) = mpsc::sync_channel::<Msg>(REQUEST_QUEUE);
    // The writer and the accept loop each report here when they stop; the
    // first report ends `serve`.
    let (stopped_tx, stopped_rx) = mpsc::channel::<Result<(), ServeError>>();
    let writer_report =
        StopReport { tx: Some(stopped_tx.clone()), stopped: "tasks writer stopped" };
    thread::Builder::new()
        .name("tasks-writer".to_owned())
        .spawn(move || writer_report.send(writer_loop(engine, rx)))?;
    let accept_report = StopReport { tx: Some(stopped_tx), stopped: "tasks accept loop stopped" };
    thread::Builder::new()
        .name("tasks-accept".to_owned())
        .spawn(move || accept_report.send(accept_loop(&listener, &tx).map_err(ServeError::Io)))?;
    on_ready();
    stopped_rx
        .recv()
        .unwrap_or_else(|_| Err(ServeError::Io(io::Error::other("tasks server stopped"))))
}

fn accept_loop(listener: &UnixListener, tx: &SyncSender<Msg>) -> io::Result<()> {
    let mut next_conn = 0u64;
    for stream in listener.incoming() {
        let stream = match stream {
            Ok(stream) => stream,
            Err(_) => continue,
        };
        next_conn = next_conn.saturating_add(1);
        let conn = next_conn;
        let tx = tx.clone();
        thread::Builder::new()
            .name(format!("tasks-conn-{conn}"))
            .spawn(move || connection(conn, stream, tx))?;
    }
    Ok(())
}

fn connection(conn: u64, stream: UnixStream, tx: SyncSender<Msg>) {
    let Ok(write_half) = stream.try_clone() else { return };
    let (out_tx, out_rx) = mpsc::sync_channel::<Arc<str>>(OUT_QUEUE);
    // Only the writer holds the sender, so dropping it there closes the
    // socket of a slow client.
    if tx.send(Msg::Connected { conn, out: out_tx }).is_err() {
        return;
    }
    let pump = thread::spawn(move || {
        let mut write_half = write_half;
        for text in out_rx {
            if write_half.write_all(text.as_bytes()).is_err() {
                break;
            }
        }
        // The writer dropped this connection (too slow) or it hung up: close
        // the socket so the client sees EOF and reconnects.
        let _ = write_half.shutdown(std::net::Shutdown::Both);
    });
    // Without a hello the connection acts as the machine's person, never
    // as whatever agent environment the server itself was started in.
    let mut actor = crate::owner::local_person();
    let mut reader = BufReader::new(stream);
    let mut raw = String::new();
    loop {
        raw.clear();
        let Ok(n) = reader.read_line(&mut raw) else { break };
        if n == 0 {
            break;
        }
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        match serde_json::from_str::<ClientLine>(trimmed) {
            Ok(ClientLine::Hello { hello }) => actor = hello.actor,
            Ok(ClientLine::Request(request)) => {
                if tx.send(Msg::Request { conn, actor: actor.clone(), request }).is_err() {
                    break;
                }
            }
            Err(e) => {
                let err_body = ErrorBody::new(ErrorCode::Usage, format!("bad line: {e}"));
                let err = ServerLineRef::Err { id: 0, err: &err_body };
                if tx.send(Msg::Raw { conn, text: line_nl(&err) }).is_err() {
                    break;
                }
            }
        }
    }
    let _ = tx.send(Msg::Hangup { conn });
    let _ = pump.join();
}

fn writer_loop(mut engine: Engine, rx: Receiver<Msg>) -> Result<(), ServeError> {
    let mut outs: BTreeMap<u64, SyncSender<Arc<str>>> = BTreeMap::new();
    let mut subscribers: BTreeMap<u64, SyncSender<Arc<str>>> = BTreeMap::new();
    let mut batch: Vec<Msg> = Vec::with_capacity(MAX_BATCH);
    let mut conns: Vec<u64> = Vec::with_capacity(MAX_BATCH);
    let mut subscribes: Vec<(u64, Principal, Request)> = Vec::new();
    let mut slow: Vec<u64> = Vec::new();
    while let Ok(first) = rx.recv() {
        batch.clear();
        batch.push(first);
        while batch.len() < MAX_BATCH {
            match rx.try_recv() {
                Ok(msg) => batch.push(msg),
                Err(_) => break,
            }
        }
        conns.clear();
        subscribes.clear();
        let mut requests = Vec::with_capacity(batch.len());
        for msg in batch.drain(..) {
            match msg {
                Msg::Connected { conn, out } => {
                    outs.insert(conn, out);
                }
                Msg::Raw { conn, text } => {
                    if let Some(out) = outs.get(&conn)
                        && !deliver(out, text)
                    {
                        outs.remove(&conn);
                    }
                }
                Msg::Hangup { conn } => {
                    outs.remove(&conn);
                    subscribers.remove(&conn);
                }
                Msg::Request { conn, actor, request } if request.op == "task.subscribe" => {
                    subscribes.push((conn, actor, request));
                }
                Msg::Request { conn, actor, request } => {
                    conns.push(conn);
                    requests.push((actor, request));
                }
            }
        }
        let outcomes = match engine.handle_batch(requests) {
            Ok(outcomes) => outcomes,
            Err(e) => {
                // The log write failed: memory is ahead of disk. Stop;
                // the process exits and the supervisor restarts it from
                // disk (crash-only).
                return Err(ServeError::LogWrite(e));
            }
        };
        for (&conn, outcome) in conns.iter().zip(outcomes) {
            if !subscribers.is_empty() {
                for event in &outcome.events {
                    let text = line_nl(&ServerLineRef::Event { event });
                    slow.clear();
                    for (&c, out) in &subscribers {
                        if !deliver(out, Arc::clone(&text)) {
                            slow.push(c);
                        }
                    }
                    for &c in &slow {
                        subscribers.remove(&c);
                        outs.remove(&c);
                    }
                }
            }
            if let Some(out) = outs.get(&conn) {
                let reply_line = match &outcome.reply {
                    Ok(ok) => line_nl(&ServerLineRef::Ok { id: outcome.settled.id, ok }),
                    Err(err) => line_nl(&ServerLineRef::Err { id: outcome.settled.id, err }),
                };
                let settled_line = line_nl(&ServerLineRef::Settled { settled: &outcome.settled });
                let delivered = deliver(out, reply_line) && deliver(out, settled_line);
                if !delivered {
                    outs.remove(&conn);
                    subscribers.remove(&conn);
                }
            }
        }
        for (conn, actor, request) in subscribes.drain(..) {
            subscribe(&engine, &outs, &mut subscribers, conn, &actor, &request);
        }
    }
    Ok(())
}

/// Queue a line without blocking the writer; false when the client is gone
/// or too far behind (the caller then drops the connection).
fn deliver(out: &SyncSender<Arc<str>>, text: Arc<str>) -> bool {
    match out.try_send(text) {
        Ok(()) => true,
        Err(TrySendError::Full(_) | TrySendError::Disconnected(_)) => false,
    }
}

fn subscribe(
    engine: &Engine,
    outs: &BTreeMap<u64, SyncSender<Arc<str>>>,
    subscribers: &mut BTreeMap<u64, SyncSender<Arc<str>>>,
    conn: u64,
    actor: &Principal,
    request: &Request,
) {
    let Some(out) = outs.get(&conn) else { return };
    let seq = engine.state().seq;
    let settled = Settled { id: request.id, tx: None, seq };
    let settled_line = line_nl(&ServerLineRef::Settled { settled: &settled });
    match request.params.get("after_seq").and_then(Value::as_u64) {
        None => {
            let ok_val = json!({"seq": seq});
            let _ = out.try_send(line_nl(&ServerLineRef::Ok { id: request.id, ok: &ok_val }));
            let _ = out.try_send(settled_line);
            let snapshot = engine.snapshot_value(actor);
            let _ = out.try_send(line_nl(&ServerLineRef::Snapshot { snapshot: &snapshot }));
        }
        Some(after) => match engine.events_after(after) {
            // More catch-up than one connection may queue: start over.
            Ok(events) if events.len().saturating_add(8) >= OUT_QUEUE => {
                let err = ErrorBody::new(
                    ErrorCode::Resync,
                    "too many events to catch up; subscribe without after_seq",
                );
                let _ = out.try_send(line_nl(&ServerLineRef::Err { id: request.id, err: &err }));
                let _ = out.try_send(settled_line);
                return;
            }
            Ok(events) => {
                let ok_val = json!({"seq": seq});
                let _ = out.try_send(line_nl(&ServerLineRef::Ok { id: request.id, ok: &ok_val }));
                let _ = out.try_send(settled_line);
                for event in &events {
                    let _ = out.try_send(line_nl(&ServerLineRef::Event { event }));
                }
            }
            Err(err) => {
                let _ = out.try_send(line_nl(&ServerLineRef::Err { id: request.id, err: &err }));
                let _ = out.try_send(settled_line);
                return;
            }
        },
    }
    subscribers.insert(conn, out.clone());
}
