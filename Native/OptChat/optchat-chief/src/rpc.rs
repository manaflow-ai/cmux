//! A blocking JSON-RPC 2.0 client over one newline-delimited Unix socket
//! connection: acpmux's wire. One reader thread hands responses to the
//! waiting caller and notifications to a callback, in arrival order.
//!
//! Deviation: the `acpmux` crate's own client is tokio-async and comes with
//! the TUI's dependency tree; this host is threads and blocking calls (like
//! cmux-sdk and optchat-host), so it speaks the same small wire directly and
//! reads it with cmux-chief's acpmux types.

use std::collections::HashMap;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

/// A server notification.
#[derive(Clone, Debug, PartialEq)]
pub struct Notification {
    pub method: String,
    pub params: Value,
}

/// Why a request failed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RpcError {
    /// The server answered with an error object; `kind` is its typed
    /// `data.errorKind` (acpmux `recovery::kind`), when it has one.
    Remote {
        code: Option<i64>,
        message: String,
        kind: Option<String>,
        /// Only a structured refusal with no foreground work can
        /// distinguish deferred cleanup from a live session.
        retained: Option<(String, u64)>,
    },
    /// The connection is gone; nothing was or will be answered.
    Closed,
    /// No answer within the deadline (a later answer is dropped).
    Timeout(Duration),
    /// The caller's watch ended the wait (`request_watching`; a later answer is dropped).
    Stopped,
}

/// How long a control request (everything but a prompt) may take, so an
/// acpmux that never answers does not hang the caller, and with it the turn
/// and every message after it. A Chief turn's `session/new` waits longer
/// (`acpmux::SESSION_NEW_DEADLINE`): acpmux bounds that start itself and
/// says why it failed.
pub const CONTROL_DEADLINE: Duration = Duration::from_secs(60);

/// How often `request_watching` asks its caller whether to go on.
const WATCH_TICK: Duration = Duration::from_secs(1);

impl std::fmt::Display for RpcError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            RpcError::Remote { message, .. } => f.write_str(message),
            RpcError::Closed => f.write_str("connection closed"),
            RpcError::Timeout(d) => write!(f, "no answer within {} s", d.as_secs()),
            RpcError::Stopped => f.write_str("stopped waiting"),
        }
    }
}

type Waiters = Arc<Mutex<Option<HashMap<u64, Sender<Result<Value, RpcError>>>>>>;

pub struct RpcClient {
    writer: Mutex<UnixStream>,
    waiters: Waiters,
    next_id: AtomicU64,
    closed: Arc<AtomicBool>,
}

impl RpcClient {
    /// Connects with no peer check (this module's own tests); acpmux
    /// connections go through `acpmux_peer::connect`. `on_notification` runs on
    /// the reader thread for every notification, then once with method `""`
    /// when the connection ends.
    #[cfg(test)]
    pub fn connect(
        path: &std::path::Path,
        on_notification: impl Fn(Notification) + Send + 'static,
    ) -> std::io::Result<Arc<RpcClient>> {
        Self::over(UnixStream::connect(path)?, on_notification)
    }

    /// The client over a connected stream (acpmux: one whose server peer
    /// passed `acpmux_peer::check`).
    pub fn over(
        stream: UnixStream,
        on_notification: impl Fn(Notification) + Send + 'static,
    ) -> std::io::Result<Arc<RpcClient>> {
        let reader = stream.try_clone()?;
        let waiters: Waiters = Arc::new(Mutex::new(Some(HashMap::new())));
        let closed = Arc::new(AtomicBool::new(false));
        let client = Arc::new(RpcClient {
            writer: Mutex::new(stream),
            waiters: waiters.clone(),
            next_id: AtomicU64::new(1),
            closed: closed.clone(),
        });
        std::thread::Builder::new()
            .name("rpc-reader".into())
            .spawn(move || {
                let mut lines = BufReader::new(reader);
                let mut line = String::new();
                loop {
                    line.clear();
                    match lines.read_line(&mut line) {
                        Ok(0) | Err(_) => break,
                        Ok(_) => {}
                    }
                    let Ok(message) = serde_json::from_str::<Value>(line.trim()) else {
                        continue;
                    };
                    dispatch(&waiters, &on_notification, message);
                }
                closed.store(true, Ordering::SeqCst);
                // Taking the map refuses later registrations and fails the waiting ones.
                if let Some(pending) = waiters
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take()
                {
                    for (_, tx) in pending {
                        let _ = tx.send(Err(RpcError::Closed));
                    }
                }
                on_notification(Notification {
                    method: String::new(),
                    params: Value::Null,
                });
            })?;
        Ok(client)
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::SeqCst)
    }

    /// Ends the connection; waiting calls fail with `Closed`.
    pub fn close(&self) {
        let _ = self
            .writer
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .shutdown(std::net::Shutdown::Both);
    }

    /// Sends a request; the receiver gets its one answer. No deadline: for
    /// prompts, whose answer comes when the turn ends.
    pub fn start(&self, method: &str, params: Value) -> Receiver<Result<Value, RpcError>> {
        self.send(method, params).1
    }

    pub(crate) fn send(
        &self,
        method: &str,
        params: Value,
    ) -> (u64, Receiver<Result<Value, RpcError>>) {
        let (tx, rx) = channel();
        let id = self.next_id.fetch_add(1, Ordering::SeqCst);
        {
            let mut waiters = self
                .waiters
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let Some(map) = waiters.as_mut() else {
                let _ = tx.send(Err(RpcError::Closed));
                return (id, rx);
            };
            map.insert(id, tx.clone());
        }
        let line = format!(
            "{}\n",
            json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params})
        );
        let sent = self
            .writer
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .write_all(line.as_bytes());
        if sent.is_err()
            && let Some(map) = self
                .waiters
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .as_mut()
            && let Some(tx) = map.remove(&id)
        {
            let _ = tx.send(Err(RpcError::Closed));
        }
        (id, rx)
    }

    /// Sends a control request and waits for its answer, at most `CONTROL_DEADLINE`.
    pub fn request(&self, method: &str, params: Value) -> Result<Value, RpcError> {
        self.request_within(method, params, CONTROL_DEADLINE)
    }

    /// Sends a request and waits for its answer, at most `deadline`.
    pub fn request_within(
        &self,
        method: &str,
        params: Value,
        deadline: Duration,
    ) -> Result<Value, RpcError> {
        let (id, rx) = self.send(method, params);
        match rx.recv_timeout(deadline) {
            Ok(answer) => answer,
            Err(RecvTimeoutError::Disconnected) => Err(RpcError::Closed),
            Err(RecvTimeoutError::Timeout) => {
                self.forget(id);
                Err(RpcError::Timeout(deadline))
            }
        }
    }

    /// `request_within`, asking `keep_waiting` about once a second, with how long it has waited,
    /// whether to go on: false ends the wait with `RpcError::Stopped`.
    pub fn request_watching(
        &self,
        method: &str,
        params: Value,
        deadline: Duration,
        keep_waiting: &mut dyn FnMut(Duration) -> bool,
    ) -> Result<Value, RpcError> {
        let (id, rx) = self.send(method, params);
        let began = Instant::now();
        loop {
            let left = deadline.saturating_sub(began.elapsed());
            match rx.recv_timeout(left.min(WATCH_TICK)) {
                Ok(answer) => return answer,
                Err(RecvTimeoutError::Disconnected) => return Err(RpcError::Closed),
                Err(RecvTimeoutError::Timeout) if left <= WATCH_TICK => {
                    self.forget(id);
                    return Err(RpcError::Timeout(deadline));
                }
                Err(RecvTimeoutError::Timeout) if !keep_waiting(began.elapsed()) => {
                    self.forget(id);
                    return Err(RpcError::Stopped);
                }
                Err(RecvTimeoutError::Timeout) => {}
            }
        }
    }

    /// No one waits on request `id` any more: its answer, if one comes, is dropped.
    pub(crate) fn forget(&self, id: u64) {
        if let Some(map) = self
            .waiters
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .as_mut()
        {
            map.remove(&id);
        }
    }
}

fn dispatch(waiters: &Waiters, on_notification: &impl Fn(Notification), message: Value) {
    let id = message.get("id").and_then(Value::as_u64);
    let is_response = message.get("result").is_some() || message.get("error").is_some();
    if let (Some(id), true) = (id, is_response) {
        let tx = waiters
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .as_mut()
            .and_then(|m| m.remove(&id));
        if let Some(tx) = tx {
            let answer = match message.get("error").filter(|e| !e.is_null()) {
                Some(error) => Err(RpcError::Remote {
                    code: error.get("code").and_then(Value::as_i64),
                    message: error
                        .get("message")
                        .and_then(Value::as_str)
                        .map_or_else(|| error.to_string(), str::to_owned),
                    retained: error.get("data").and_then(|data| {
                        if data["reason"] != "busy"
                            || !matches!(
                                data["busyWith"].as_str(),
                                Some("process" | "subagent" | "unstored")
                            )
                        {
                            return None;
                        }
                        Some((
                            data["sessionId"].as_str()?.to_owned(),
                            data["revision"].as_u64()?,
                        ))
                    }),
                    kind: error
                        .pointer("/data/errorKind")
                        .and_then(Value::as_str)
                        .map(str::to_owned),
                }),
                None => Ok(message.get("result").cloned().unwrap_or(Value::Null)),
            };
            let _ = tx.send(answer);
        }
        return;
    }
    if let Some(method) = message.get("method").and_then(Value::as_str) {
        on_notification(Notification {
            method: method.to_owned(),
            params: message.get("params").cloned().unwrap_or(Value::Null),
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::net::UnixListener;

    #[test]
    fn requests_and_notifications_in_order() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("s.sock");
        let listener = UnixListener::bind(&path).unwrap();
        std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut out = stream.try_clone().unwrap();
            for line in BufReader::new(stream).lines() {
                let req: Value = serde_json::from_str(&line.unwrap()).unwrap();
                let id = req["id"].clone();
                writeln!(
                    out,
                    "{}",
                    json!({"jsonrpc": "2.0", "method": "note", "params": {"n": 1}})
                )
                .unwrap();
                if req["method"] == "fail" {
                    writeln!(
                        out,
                        "{}",
                        json!({"jsonrpc": "2.0", "id": id, "error": {"code": -1, "message": "no"}})
                    )
                    .unwrap();
                } else {
                    writeln!(
                        out,
                        "{}",
                        json!({"jsonrpc": "2.0", "id": id, "result": {"echo": req["params"]}})
                    )
                    .unwrap();
                }
            }
        });
        let (ntx, nrx) = channel();
        let client = RpcClient::connect(&path, move |n| {
            let _ = ntx.send(n.method);
        })
        .unwrap();
        assert_eq!(client.request("x", json!(5)).unwrap(), json!({"echo": 5}));
        assert_eq!(
            nrx.recv().unwrap(),
            "note",
            "the notification before the answer came first"
        );
        assert_eq!(
            client.request("fail", json!({})),
            Err(RpcError::Remote {
                code: Some(-1),
                message: "no".into(),
                kind: None,
                retained: None,
            })
        );
        client.close();
        while let Ok(method) = nrx.recv() {
            if method.is_empty() {
                break;
            }
        }
        assert_eq!(client.request("x", json!(1)), Err(RpcError::Closed));
    }

    /// Audit round 2: a server that never answers (a harness that never
    /// initializes) must not hang the caller forever.
    #[test]
    fn a_request_without_an_answer_times_out() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("s.sock");
        let listener = UnixListener::bind(&path).unwrap();
        std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            for line in BufReader::new(stream).lines() {
                if line.is_err() {
                    return;
                }
            }
        });
        let client = RpcClient::connect(&path, |_| {}).unwrap();
        let deadline = Duration::from_millis(200);
        assert_eq!(
            client.request_within("session/new", json!({}), deadline),
            Err(RpcError::Timeout(deadline))
        );
        client.close();
    }

    #[test]
    fn a_watch_ends_a_wait_and_a_silent_server_still_hits_the_deadline() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("s");
        let listener = UnixListener::bind(&path).unwrap();
        std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut lines = BufReader::new(stream).lines();
            while let Some(Ok(_)) = lines.next() {}
        });
        let client = RpcClient::connect(&path, |_| {}).unwrap();
        let mut asked = 0;
        let stopped = client.request_watching(
            "session/new",
            json!({}),
            Duration::from_secs(60),
            &mut |_| {
                asked += 1;
                false
            },
        );
        assert_eq!(stopped, Err(RpcError::Stopped));
        assert_eq!(asked, 1);
        let deadline = Duration::from_millis(100);
        assert_eq!(
            client.request_watching("session/new", json!({}), deadline, &mut |_| true),
            Err(RpcError::Timeout(deadline))
        );
        client.close();
    }
}
