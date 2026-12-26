//! Per-daemon `_acpmux/remote.circuit` capability cache and circuit redialer for the pipe host.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;

use super::Dial;

/// How long a daemon may take to answer `_acpmux/remote.circuit` (its dial included).
const CIRCUIT_WAIT: Duration = Duration::from_secs(30);
/// The bound on that answer's line.
const CIRCUIT_REPLY_BYTES: u64 = 64 * 1024;
/// The bound on that hello's reply.
const HELLO_REPLY_BYTES: u64 = 1024 * 1024;

/// Socket identity on disk: changes whenever a daemon unlinks and re-binds its socket.
type SocketId = (u64, u64, i64, i64);

fn socket_id(path: &Path) -> Option<SocketId> {
    use std::os::unix::fs::MetadataExt as _;
    let m = std::fs::metadata(path).ok()?;
    Some((m.dev(), m.ino(), m.mtime(), m.mtime_nsec()))
}

/// Shared cache of daemon sockets known to serve `_acpmux/remote.circuit`, with in-flight
/// coalescing so concurrent pipes share one `initialize` handshake.
#[derive(Default)]
pub(super) struct CircuitSupportCache {
    known: Mutex<HashMap<PathBuf, SocketId>>,
    in_flight: Mutex<HashMap<PathBuf, tokio::sync::watch::Receiver<Option<Option<bool>>>>>,
}

impl CircuitSupportCache {
    const MAX_ENTRIES: usize = 64;

    pub(super) fn is_known_yes(&self, socket: &Path) -> bool {
        let Some(id) = socket_id(socket) else { return false };
        self.known.lock().unwrap_or_else(std::sync::PoisonError::into_inner).get(socket)
            == Some(&id)
    }

    pub(super) fn invalidate(&self, socket: &Path) {
        self.known.lock().unwrap_or_else(std::sync::PoisonError::into_inner).remove(socket);
    }

    pub(super) async fn learn(&self, socket: &Path) -> Option<bool> {
        loop {
            if self.is_known_yes(socket) {
                return Some(true);
            }
            let waiter = {
                let mut flight =
                    self.in_flight.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                if let Some(rx) = flight.get(socket) {
                    Err(rx.clone())
                } else {
                    let (tx, rx) = tokio::sync::watch::channel(None);
                    flight.insert(socket.to_path_buf(), rx);
                    Ok(tx)
                }
            };
            match waiter {
                Err(mut rx) => {
                    if let Ok(val) = rx.wait_for(Option::is_some).await {
                        return (*val).flatten();
                    }
                }
                Ok(tx) => {
                    struct Cleanup<'a>(&'a CircuitSupportCache, PathBuf);
                    impl Drop for Cleanup<'_> {
                        fn drop(&mut self) {
                            self.0
                                .in_flight
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner)
                                .remove(&self.1);
                        }
                    }
                    let _cleanup = Cleanup(self, socket.to_path_buf());
                    let before = socket_id(socket);
                    let said = lists_circuits(socket).await;
                    if said == Some(true) && before.is_some() && socket_id(socket) == before {
                        let mut known =
                            self.known.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                        if known.len() >= Self::MAX_ENTRIES && !known.contains_key(socket) {
                            known.clear();
                        }
                        if let Some(id) = before {
                            known.insert(socket.to_path_buf(), id);
                        }
                    } else if said != Some(true) {
                        self.invalidate(socket);
                    }
                    let _ = tx.send(Some(said));
                    return said;
                }
            }
        }
    }
}

/// The circuits of one held pipe, backed by a shared per-daemon capability cache.
pub(super) struct Circuits {
    dial: Dial,
    cache: Arc<CircuitSupportCache>,
}

impl Circuits {
    #[cfg(test)]
    pub(super) fn new(dial: Dial) -> Self {
        Self::with_cache(dial, Arc::new(CircuitSupportCache::default()))
    }

    pub(super) fn with_cache(dial: Dial, cache: Arc<CircuitSupportCache>) -> Self {
        Self { dial, cache }
    }

    pub(super) fn is_known_yes(&self) -> bool {
        self.cache.is_known_yes(&self.dial.daemon)
    }

    /// Asks the daemon what it serves (or uses the cached yes for the same socket).
    pub(super) async fn learn(&self) -> Option<bool> {
        self.cache.learn(&self.dial.daemon).await
    }

    /// The next circuit after a break. A daemon that lists none is not asked for one; a daemon
    /// that gives no list is, as before the capability.
    pub(super) async fn next(&self) -> Result<BufReader<UnixStream>, String> {
        if !self.is_known_yes() && self.learn().await == Some(false) {
            return Err("the daemon does not serve circuits".into());
        }
        match circuit(&self.dial).await {
            Ok(stream) => Ok(stream),
            Err(err) => {
                self.cache.invalidate(&self.dial.daemon);
                Err(err)
            }
        }
    }
}

/// Whether the capabilities of the daemon at `socket` name `remote-circuit-v1` or, for a daemon
/// from before that id, `remote-pipe-v1` (every build that has the method lists it). None: it
/// gives no list.
async fn lists_circuits(socket: &Path) -> Option<bool> {
    use crate::capabilities::{REMOTE_CIRCUIT, REMOTE_PIPE};
    let conn = tokio::time::timeout(CIRCUIT_WAIT, UnixStream::connect(socket)).await.ok()?.ok()?;
    let hello = async {
        let mut conn = BufReader::new(conn);
        let request = serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": crate::rpc::method::INITIALIZE,
            "params": {"protocolVersion": 1, "clientInfo": {"name": "acpmux-pipe-host"}},
        });
        conn.get_mut().write_all(format!("{request}\n").as_bytes()).await.ok()?;
        let mut limited = conn.take(HELLO_REPLY_BYTES);
        let mut line = Vec::new();
        while limited.read_until(b'\n', &mut line).await.ok()? > 0 {
            let said: serde_json::Value = serde_json::from_slice(&line).ok()?;
            if said.get("id").and_then(serde_json::Value::as_u64) == Some(1) {
                let ids = said.pointer("/result/_meta/acpmux/capabilities")?.as_array()?;
                return Some(ids.iter().any(|id| id == REMOTE_CIRCUIT || id == REMOTE_PIPE));
            }
            line.clear();
        }
        None
    };
    tokio::time::timeout(CIRCUIT_WAIT, hello).await.ok()?
}

/// A new circuit stream for `dial`, from whichever daemon serves its socket now: the
/// `_acpmux/remote.circuit` request, its one-line answer, then the stream's bytes.
pub async fn circuit(dial: &Dial) -> Result<BufReader<UnixStream>, String> {
    let conn = tokio::time::timeout(CIRCUIT_WAIT, UnixStream::connect(&dial.daemon))
        .await
        .map_err(|_| "the daemon socket: no answer".to_string())?
        .map_err(|e| format!("the daemon socket: {e}"))?;
    let mut conn = BufReader::new(conn);
    let request = serde_json::json!({
        "jsonrpc": "2.0",
        "id": 1,
        "method": crate::remote_circuit::METHOD,
        "params": dial.params,
    });
    let mut line = serde_json::to_vec(&request).map_err(|e| e.to_string())?;
    line.push(b'\n');
    conn.get_mut().write_all(&line).await.map_err(|e| format!("the circuit request: {e}"))?;
    let mut reply = Vec::new();
    tokio::time::timeout(CIRCUIT_WAIT, async {
        let mut limited = (&mut conn).take(CIRCUIT_REPLY_BYTES);
        limited.read_until(b'\n', &mut reply).await
    })
    .await
    .map_err(|_| format!("the daemon did not answer the circuit within {CIRCUIT_WAIT:?}"))?
    .map_err(|e| format!("the circuit answer: {e}"))?;
    if reply.last() != Some(&b'\n') {
        return Err("the daemon ended before it answered the circuit".into());
    }
    let reply: serde_json::Value =
        serde_json::from_slice(&reply).map_err(|e| format!("the circuit answer: {e}"))?;
    if let Some(error) = reply.get("error") {
        let message = error.get("message").and_then(serde_json::Value::as_str).unwrap_or("refused");
        return Err(format!("the daemon refused the circuit: {message}"));
    }
    Ok(conn)
}
