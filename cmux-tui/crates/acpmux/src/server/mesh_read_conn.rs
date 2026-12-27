//! Reusable multiplexed relay connection for stateless `acpmux-mesh-read` calls.
//!
//! Previously `mesh_read::run_read` spawned a fresh `relay_connection` task and ran a full
//! `initialize` handshake on every mesh read. Non-`MUX_ATTACH` reads attach no stream to the
//! connection, so they safely multiplex over one initialized `Origin::Peer` (`ConnAuth::PeerToken`)
//! connection that closes automatically after an idle period or hub shutdown (preventing any
//! `Arc<Hub>` retention cycle).

use super::super::ControlFailure;
use crate::hub::Hub;
use crate::rpc::method;
use serde_json::{Value, json};
use std::collections::HashMap;
#[cfg(test)]
use std::sync::atomic::AtomicU64;
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::{Arc, Mutex as StdMutex, Weak};
use std::time::Duration;
use tokio::sync::{Mutex, Notify, mpsc, oneshot};

/// How long the shared relay connection stays open with no requests in flight before closing itself.
/// Active traffic resets the wait on every request; idle shutdown drops the sender and ends the
/// `serve_connection_authed` task so no `Arc<Hub>` cycle persists.
const RELAY_IDLE_CLOSE: Duration = Duration::from_secs(30);

type PendingMap = StdMutex<HashMap<i64, oneshot::Sender<Result<Value, ControlFailure>>>>;

/// Holds the lazily-initialized shared `acpmux-mesh-read` relay connection for one `Hub`.
#[derive(Default)]
pub(super) struct Pool {
    slot: Arc<Mutex<Option<Arc<Client>>>>,
    #[cfg(test)]
    init_count: Arc<AtomicU64>,
}

impl Pool {
    /// Runs one stateless mesh-read RPC over the shared initialized relay connection, reconnecting
    /// once if the cached connection closed before accepting the request.
    pub(super) async fn call(
        &self,
        hub: &Arc<Hub>,
        method_name: &str,
        params: Value,
    ) -> Result<Value, ControlFailure> {
        for attempt in 0..2 {
            let client = self.get_or_init(hub).await?;
            match client.request(method_name, &params).await {
                Ok(reply) => return Ok(reply),
                Err(CallError::ClosedBeforeSend) if attempt == 0 => {
                    self.clear_if_same(&client).await;
                }
                Err(CallError::ClosedBeforeSend) => return Err(ControlFailure::Unknown),
                Err(CallError::Failed(failure)) => return Err(failure),
            }
        }
        Err(ControlFailure::Unknown)
    }

    #[cfg(test)]
    pub(super) fn init_count(&self) -> u64 {
        self.init_count.load(Ordering::SeqCst)
    }

    async fn clear_if_same(&self, client: &Arc<Client>) {
        let mut guard = self.slot.lock().await;
        if guard.as_ref().is_some_and(|current| Arc::ptr_eq(current, client)) {
            *guard = None;
        }
    }

    async fn get_or_init(&self, hub: &Arc<Hub>) -> Result<Arc<Client>, ControlFailure> {
        let mut guard = self.slot.lock().await;
        if let Some(existing) = guard.as_ref()
            && !existing.is_closed()
        {
            return Ok(Arc::clone(existing));
        }
        let (tx, mut rx) = super::super::relay_connection(hub);
        let init = json!({
            "protocolVersion": 1,
            "clientCapabilities": {},
            "clientInfo": {"name": "acpmux-mesh-read", "version": crate::hub::VERSION},
            "_meta": crate::abi_hello::meta(),
        });
        super::super::rpc_call(&tx, &mut rx, 1, method::INITIALIZE, init).await?;
        #[cfg(test)]
        self.init_count.fetch_add(1, Ordering::SeqCst);

        let pending: Arc<PendingMap> = Arc::new(StdMutex::new(HashMap::new()));
        let closed = Arc::new(AtomicBool::new(false));
        let wake_idle = Arc::new(Notify::new());
        let client = Arc::new(Client {
            tx,
            next_id: AtomicI64::new(2),
            pending: Arc::clone(&pending),
            closed: Arc::clone(&closed),
            wake_idle: Arc::clone(&wake_idle),
        });
        let client_ptr = Arc::as_ptr(&client) as usize;
        *guard = Some(Arc::clone(&client));
        let slot = Arc::downgrade(&self.slot);
        let _reader = hub.scope.spawn_until_cancelled(
            "mesh-read-relay-reader",
            reader_loop(rx, pending, closed, wake_idle, slot, client_ptr, RELAY_IDLE_CLOSE),
        );
        Ok(client)
    }
}

enum CallError {
    ClosedBeforeSend,
    Failed(ControlFailure),
}

struct Client {
    tx: mpsc::Sender<String>,
    next_id: AtomicI64,
    pending: Arc<PendingMap>,
    closed: Arc<AtomicBool>,
    wake_idle: Arc<Notify>,
}

impl Client {
    fn is_closed(&self) -> bool {
        self.closed.load(Ordering::SeqCst) || self.tx.is_closed()
    }

    async fn request(&self, method_name: &str, params: &Value) -> Result<Value, CallError> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let (resp_tx, resp_rx) = oneshot::channel();
        {
            let mut map = self.pending.lock().unwrap_or_else(|e| e.into_inner());
            if self.closed.load(Ordering::SeqCst) {
                return Err(CallError::ClosedBeforeSend);
            }
            map.insert(id, resp_tx);
        }
        let mut guard = PendingGuard {
            id,
            pending: Arc::clone(&self.pending),
            wake_idle: Arc::clone(&self.wake_idle),
            armed: true,
        };
        self.wake_idle.notify_one();

        let line = crate::rpc::Message::request(id, method_name, params.clone()).to_line();
        if self.tx.send(line).await.is_err() {
            self.closed.store(true, Ordering::SeqCst);
            return Err(CallError::ClosedBeforeSend);
        }

        let outcome = resp_rx.await.map_err(|_| CallError::Failed(ControlFailure::Unknown))?;
        guard.armed = false;
        outcome.map_err(CallError::Failed)
    }
}

/// Removes a pending waiter if the caller future is cancelled or fails before receiving a reply.
struct PendingGuard {
    id: i64,
    pending: Arc<PendingMap>,
    wake_idle: Arc<Notify>,
    armed: bool,
}

impl Drop for PendingGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let became_empty = {
            let mut map = self.pending.lock().unwrap_or_else(|e| e.into_inner());
            map.remove(&self.id);
            map.is_empty()
        };
        if became_empty {
            self.wake_idle.notify_one();
        }
    }
}

/// Ensures closing/cancelling the reader wakes all pending waiters and clears the pool slot.
struct ReaderDrop {
    pending: Arc<PendingMap>,
    closed: Arc<AtomicBool>,
    slot: Weak<Mutex<Option<Arc<Client>>>>,
    client_ptr: usize,
}

impl Drop for ReaderDrop {
    fn drop(&mut self) {
        let waiters: Vec<_> = {
            let mut map = self.pending.lock().unwrap_or_else(|e| e.into_inner());
            self.closed.store(true, Ordering::SeqCst);
            map.drain().map(|(_, tx)| tx).collect()
        };
        for tx in waiters {
            let _ = tx.send(Err(ControlFailure::Unknown));
        }
        if let Some(slot) = self.slot.upgrade()
            && let Ok(mut guard) = slot.try_lock()
            && guard.as_ref().is_some_and(|c| Arc::as_ptr(c) as usize == self.client_ptr)
        {
            *guard = None;
        }
    }
}

async fn reader_loop(
    mut rx: mpsc::Receiver<String>,
    pending: Arc<PendingMap>,
    closed: Arc<AtomicBool>,
    wake_idle: Arc<Notify>,
    slot: Weak<Mutex<Option<Arc<Client>>>>,
    client_ptr: usize,
    idle_close: Duration,
) {
    let _drop_guard = ReaderDrop {
        pending: Arc::clone(&pending),
        closed: Arc::clone(&closed),
        slot: slot.clone(),
        client_ptr,
    };
    loop {
        let is_idle = pending.lock().unwrap_or_else(|e| e.into_inner()).is_empty();
        let line = if is_idle {
            let sleep = tokio::time::sleep(idle_close);
            tokio::pin!(sleep);
            tokio::select! {
                biased;
                msg = rx.recv() => msg,
                () = wake_idle.notified() => continue,
                () = &mut sleep => {
                    let should_close = {
                        let map = pending.lock().unwrap_or_else(|e| e.into_inner());
                        if map.is_empty() {
                            closed.store(true, Ordering::SeqCst);
                            true
                        } else {
                            false
                        }
                    };
                    if should_close {
                        break;
                    }
                    continue;
                }
            }
        } else {
            rx.recv().await
        };
        let Some(line) = line else {
            break;
        };
        let Ok(response) = crate::rpc::Message::parse(&line) else {
            continue;
        };
        if let crate::rpc::Message::Response { id, result, error } = response
            && let Some(id_num) = id.as_i64()
        {
            let waiter = pending.lock().unwrap_or_else(|e| e.into_inner()).remove(&id_num);
            if let Some(waiter) = waiter {
                let outcome = match (result, error) {
                    (Some(result), None) => Ok(result),
                    (_, Some(error)) => {
                        Err(ControlFailure::Refused(super::super::refusal_detail(&error)))
                    }
                    _ => Err(ControlFailure::Unknown),
                };
                let _ = waiter.send(outcome);
            }
        }
    }
    if let Some(slot) = slot.upgrade() {
        let mut guard = slot.lock().await;
        if guard.as_ref().is_some_and(|c| Arc::as_ptr(c) as usize == client_ptr) {
            *guard = None;
        }
    }
}

/// Internal-only `_acpmux/info` param set by `mesh_read::run_read` so `requests/info.rs` applies
/// [`fit_info`] before `serve_connection_authed` serializes a large detail onto the wire.
/// Never listed in `crossing`, so external callers cannot set it.
pub(crate) const MESH_FIT_PARAM: &str = "_meshFit";

/// The queued prompts an `_acpmux/info` through the hub carries: the next ones to run. The
/// rest are counted (`queueCount`, `queueTruncated`); `acpmux queue HOST/NAME` lists them all.
pub(super) const HUB_QUEUE_KEEP: usize = 16;

/// The most an `_acpmux/info` answer through the hub holds: one hub message, with room for the
/// ack and the `peer`/`via` the sender adds.
pub(super) const HUB_INFO_BYTES: usize = 56 * 1024;

/// A chat's detail as one hub message, whatever its queue or fields hold: its queue cut to
/// [`HUB_QUEUE_KEEP`], then its largest fields trimmed, marked `omitted` (`hub/reply_fit.rs`),
/// until it fits [`HUB_INFO_BYTES`].
pub(crate) fn fit_info(reply: &mut Value) {
    let queued = reply.get_mut("queue").and_then(Value::as_array_mut).and_then(|queue| {
        let count = queue.len();
        (count > HUB_QUEUE_KEEP).then(|| {
            queue.truncate(HUB_QUEUE_KEEP);
            count
        })
    });
    if let Some(count) = queued
        && let Some(object) = reply.as_object_mut()
    {
        object.insert("queueCount".into(), json!(count));
        object.insert("queueTruncated".into(), json!(true));
    }
    crate::hub::reply_fit::fit_object(reply, HUB_INFO_BYTES);
}

/// Opens a one-shot initialized `acpmux-mesh-read` relay connection (used for `MUX_ATTACH` so the
/// connection closes as soon as the read finishes and never streams live events).
pub(super) async fn open_ephemeral(
    hub: &Arc<Hub>,
) -> Result<(mpsc::Sender<String>, mpsc::Receiver<String>), ControlFailure> {
    let (tx, mut rx) = super::super::relay_connection(hub);
    let init = json!({
        "protocolVersion": 1,
        "clientCapabilities": {},
        "clientInfo": {"name": "acpmux-mesh-read", "version": crate::hub::VERSION},
        "_meta": crate::abi_hello::meta(),
    });
    super::super::rpc_call(&tx, &mut rx, 1, method::INITIALIZE, init).await?;
    Ok((tx, rx))
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "mesh_read_conn_tests.rs"]
mod tests;
