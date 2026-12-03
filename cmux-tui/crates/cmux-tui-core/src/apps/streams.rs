//! Streams an app opens (FEEDBACK 5: an extension reads `terminal.attach`, whose patches carry the
//! cursor). `open {cb, sub, name, params}` is checked like a call (a stream op whose scope the
//! host's grant holds), opened on a worker thread and answered on `cb`. Then the stream's items
//! reach the host as `event {sub, body: {item}}` and its end, once, as `event {sub, body: {end}}`.
//!
//! Flow control: at most [`STREAM_WINDOW`] items are in flight, and the VM answers `consumed {sub}`
//! for each item it handled. A stream with no room waits before it takes its next item, so a
//! render stream skips to its newest frame and a slow app never fills its host's queue (a full
//! queue kills the host). A stream closes when the app closes it (`unsubscribe`), when its grant
//! changes, when its host exits or restarts, or with its record (dropping [`OpenStream`]); its
//! worker then stops and releases what it held.

use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};

use cmux_app_host::ToHost;
use cmux_app_host::protocol::STREAM_WINDOW;
use cmux_tui_util::stream_interrupt::StreamInterrupt;
use serde_json::{Value, json};

use super::grants::{Decision, Grant, OpClass, ScopeTable};
use super::host::HostProcess;
use super::supervisor::{HostKey, Inner, Out, Supervisor};

/// Streams one app host may hold open at once.
pub(super) const MAX_STREAMS: usize = 8;
/// Streams every app together may hold open: each holds one of the daemon's render attachments
/// (64), which the person's own windows, phone and CLI need too.
pub(super) const MAX_APP_STREAMS: usize = 16;

/// The producer's end of one app stream: a worker waits for room, sends items, ends it.
#[derive(Clone)]
pub struct AppStreamSink {
    state: Arc<SinkState>,
}

struct SinkState {
    flow: Mutex<Flow>,
    changed: Condvar,
    /// Fired when the stream closes, so a worker blocked on its source wakes.
    closed: Arc<StreamInterrupt>,
    deliver: Box<dyn Fn(Value) + Send + Sync>,
}

struct Flow {
    /// Items sent and not consumed yet; a full window until the open was answered, so no item
    /// reaches the app before the open's answer.
    in_flight: usize,
    closed: bool,
}

impl AppStreamSink {
    /// A held sink: items wait until [`Self::start`]. `deliver` sends one body to the host.
    pub(crate) fn new(deliver: impl Fn(Value) + Send + Sync + 'static) -> Self {
        Self {
            state: Arc::new(SinkState {
                flow: Mutex::new(Flow { in_flight: STREAM_WINDOW, closed: false }),
                changed: Condvar::new(),
                closed: StreamInterrupt::new(),
                deliver: Box::new(deliver),
            }),
        }
    }

    fn flow(&self) -> MutexGuard<'_, Flow> {
        self.state.flow.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Fires when the stream closes: a worker's source wakes on it.
    pub(crate) fn closed_signal(&self) -> &Arc<StreamInterrupt> {
        &self.state.closed
    }

    #[cfg(test)]
    pub(crate) fn is_closed(&self) -> bool {
        self.flow().closed
    }

    /// Blocks until one more item may go out; false once the stream is closed.
    pub(crate) fn wait_for_room(&self) -> bool {
        let mut flow = self.flow();
        while !flow.closed && flow.in_flight >= STREAM_WINDOW {
            flow = self.state.changed.wait(flow).unwrap_or_else(PoisonError::into_inner);
        }
        !flow.closed
    }

    /// Sends one item (after [`Self::wait_for_room`]); false once the stream is closed.
    pub(crate) fn item(&self, item: Value) -> bool {
        {
            let mut flow = self.flow();
            if flow.closed {
                return false;
            }
            flow.in_flight += 1;
        }
        (self.state.deliver)(json!({ "item": item }));
        true
    }

    /// Ends the stream with `end` (a `StreamEnd`, `{reason, error?}`); nothing goes out after it.
    pub(crate) fn end(&self, end: Value) {
        if self.close() {
            (self.state.deliver)(json!({ "end": end }));
        }
    }

    /// The open was answered: items may flow.
    pub(crate) fn start(&self) {
        self.flow().in_flight = 0;
        self.state.changed.notify_all();
    }

    /// The app handled one item.
    pub(crate) fn consumed(&self) {
        let mut flow = self.flow();
        flow.in_flight = flow.in_flight.saturating_sub(1);
        drop(flow);
        self.state.changed.notify_all();
    }

    /// Closes the stream; true when it was open.
    pub(crate) fn close(&self) -> bool {
        let was_open = !std::mem::replace(&mut self.flow().closed, true);
        self.state.changed.notify_all();
        self.state.closed.fire();
        was_open
    }
}

/// A host's open stream; dropping it closes the stream.
pub(crate) struct OpenStream {
    sink: AppStreamSink,
}

impl Drop for OpenStream {
    fn drop(&mut self) {
        self.sink.close();
    }
}

fn refuse(process: &HostProcess, cb: u64, op: &str, code: &str, message: String) -> Vec<Out> {
    let body =
        json!({ "code": code, "message": message, "details": { "op": op }, "retryable": false });
    process.send(&ToHost::Resolve { cb, ok: false, body });
    Vec::new()
}

impl Supervisor {
    /// `open {cb, sub, name, params}` from a host.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn open_stream_locked(
        &self,
        inner: &mut Inner,
        key: &HostKey,
        cb: u64,
        sub: u64,
        op: String,
        params: Value,
        _options: Value,
    ) -> Vec<Out> {
        let Some(host) = inner.hosts.get_mut(key) else { return vec![] };
        let Some(process) = host.process.clone() else { return vec![] };
        if host.streams.contains_key(&sub) || host.subs.contains_key(&sub) {
            let message = format!("stream {sub} is already open");
            return refuse(&process, cb, &op, "validation.invalid", message);
        }
        if host.streams.len() >= MAX_STREAMS {
            let message = format!("an app holds at most {MAX_STREAMS} open streams");
            return refuse(&process, cb, &op, "app.limit", message);
        }
        if host.inflight >= super::calls::MAX_INFLIGHT {
            return refuse(&process, cb, &op, "app.limit", "too many calls in flight".into());
        }
        let open = inner.hosts.values().map(|host| host.streams.len()).sum::<usize>();
        let Some(host) = inner.hosts.get_mut(key) else { return vec![] };
        if open >= MAX_APP_STREAMS {
            let message = format!("apps hold at most {MAX_APP_STREAMS} open streams together");
            return refuse(&process, cb, &op, "app.limit", message);
        }
        match ScopeTable::get().check(&op, &params, &host.grant) {
            Decision::Unsupported => {
                let message = format!("{op} is not an operation of this cmux version");
                return refuse(&process, cb, &op, "operation.unsupported", message);
            }
            Decision::ScopeMissing(reason) => {
                return refuse(&process, cb, &op, "scope.missing", reason.to_string());
            }
            Decision::Allow(OpClass::Stream) => {}
            Decision::Allow(_) => {
                let message = format!("{op} is not a stream; call it without an item callback");
                return refuse(&process, cb, &op, "validation.invalid", message);
            }
        }
        let (generation, grant) = (host.generation, host.grant.clone());
        let me = self.me.clone();
        let to = key.clone();
        let sink = AppStreamSink::new(move |body| {
            if let Some(me) = me.upgrade() {
                me.deliver_stream(&to, generation, sub, body);
            }
        });
        host.streams.insert(sub, OpenStream { sink: sink.clone() });
        host.inflight += 1;
        let me = self.me.clone();
        let host_key = key.clone();
        let answer_to = process.clone();
        let spawned = std::thread::Builder::new().name("cmux-app-stream-open".into()).spawn({
            let op = op.clone();
            move || {
                let Some(me) = me.upgrade() else { return };
                let opened = me
                    .stream_current(&host_key, generation, &grant, sub)
                    .and_then(|()| me.router.open_stream(&host_key.app, &op, params, sink.clone()));
                let (ok, body) = match opened {
                    Ok(body) => (true, body),
                    Err(body) => (false, body),
                };
                if !ok {
                    me.forget_stream(&host_key, generation, sub);
                }
                me.answer(&host_key, generation, &answer_to, ToHost::Resolve { cb, ok, body });
                if ok {
                    sink.start();
                }
            }
        });
        if let Err(e) = spawned {
            if let Some(host) = inner.hosts.get_mut(key) {
                host.inflight -= 1;
                host.streams.remove(&sub);
            }
            return refuse(&process, cb, &op, "operation.failed", format!("no worker thread: {e}"));
        }
        vec![]
    }

    /// `consumed {sub}`: credit for one more item.
    pub(super) fn stream_consumed_locked(inner: &Inner, key: &HostKey, sub: u64) -> Vec<Out> {
        if let Some(stream) = inner.hosts.get(key).and_then(|host| host.streams.get(&sub)) {
            stream.sink.consumed();
        }
        vec![]
    }

    /// The same process still holds stream `sub` under the grant it was opened with (a preview
    /// host runs no op, as `calls.rs` decides).
    fn stream_current(
        &self,
        key: &HostKey,
        generation: u64,
        admitted: &Grant,
        sub: u64,
    ) -> Result<(), Value> {
        let inner = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let host = inner.hosts.get(key).filter(|host| {
            !key.preview
                && host.generation == generation
                && !host.grant.revoked
                && host.grant == *admitted
        });
        match host {
            Some(host) if host.streams.contains_key(&sub) => Ok(()),
            // The app closed it before the open was answered.
            Some(_) => Err(
                json!({ "code": "aborted", "message": "the app closed the stream", "retryable": false }),
            ),
            None => Err(
                json!({ "code": "app.revoked", "message": "the app's access was taken back", "retryable": false }),
            ),
        }
    }

    fn forget_stream(&self, key: &HostKey, generation: u64, sub: u64) {
        let mut inner = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(host) = inner.hosts.get_mut(key).filter(|host| host.generation == generation) {
            host.streams.remove(&sub);
        }
    }

    /// One body of stream `sub`, to the process that opened it while it still holds the stream.
    fn deliver_stream(&self, key: &HostKey, generation: u64, sub: u64, body: Value) {
        let outs = {
            let mut inner = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            let Some(host) = inner.hosts.get_mut(key).filter(|host| host.generation == generation)
            else {
                return;
            };
            if !host.streams.contains_key(&sub) {
                return;
            }
            let end = body.get("end").is_some();
            if let Some(process) = &host.process {
                process.send(&ToHost::Event { sub, body });
            }
            if !end {
                return;
            }
            host.streams.remove(&sub);
            // An `onEvent` host with nothing left open may idle out.
            self.idle_check_locked(&mut inner, key)
        };
        self.emit(outs);
    }
}
