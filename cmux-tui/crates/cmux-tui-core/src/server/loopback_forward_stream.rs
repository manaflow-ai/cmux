//! One forwarded connection of `loopback-forward-v1` (`loopback_forward.rs`): its
//! state, the client's data, credit and half-close as they arrive, and the two
//! threads that pump it, target to client (`run_reader`) and client to target
//! (`run_writer`), each within the other side's window. It ends once, with one
//! `loopback-closed` event and one audit record.

use std::collections::VecDeque;
use std::io::{Read, Write};
use std::net::{Shutdown, TcpStream};
use std::sync::{Arc, Condvar, Mutex};
use std::time::Instant;

use base64::Engine;
use serde_json::{Value, json};

use super::{
    AuditRecord, DAEMON_RECEIVE_WINDOW, LoopbackForwarder, MAX_CLIENT_WINDOW, MAX_FRAME_BYTES,
    MessageWriter, OutboundStream, now_ms,
};
use crate::stream_interrupt::StreamInterrupt;
use crate::{mux::Mux, panic_free::RecoverPoison};

pub(super) struct ForwardStream {
    pub(super) client: u64,
    pub(super) id: u64,
    pub(super) host: String,
    pub(super) port: u16,
    pub(super) started: Instant,
    pub(super) tcp: TcpStream,
    pub(super) writer: MessageWriter,
    pub(super) outbound: OutboundStream,
    pub(super) inner: Mutex<StreamInner>,
    pub(super) changed: Condvar,
}

#[derive(Default)]
pub(super) struct StreamInner {
    /// Bytes the daemon may still send to the client.
    pub(super) send_credit: usize,
    /// Client bytes waiting for the target socket.
    pub(super) queue: VecDeque<Vec<u8>>,
    /// Client bytes received and not yet returned as credit.
    pub(super) unacknowledged: usize,
    /// Written bytes not yet returned as credit.
    pub(super) to_credit: usize,
    pub(super) client_shutdown: bool,
    /// Why the stream ended early, for tests and the audit record.
    pub(super) reason: Option<String>,
    pub(super) reader_done: bool,
    pub(super) writer_done: bool,
    pub(super) closed: bool,
    pub(super) bytes_to_target: u64,
    pub(super) bytes_from_target: u64,
    /// Fired when the stream's connection writer closes; kept here because
    /// the writer holds it weakly.
    pub(super) connection_closed: Option<Arc<StreamInterrupt>>,
}

impl ForwardStream {
    pub(super) fn event(&self, value: &Value) -> std::io::Result<()> {
        self.writer.send_stream_backpressured(value, &self.outbound)
    }

    /// Accepts one client data frame. A client that exceeds the daemon's
    /// window broke flow control; its stream ends.
    pub(super) fn accept_data(&self, forwarder: &LoopbackForwarder, bytes: Vec<u8>) {
        let mut inner = self.inner.lock().recover_poison();
        if inner.closed || inner.client_shutdown {
            drop(inner);
            self.fail(forwarder, "data-after-shutdown", true);
            return;
        }
        if inner.unacknowledged + bytes.len() > DAEMON_RECEIVE_WINDOW {
            drop(inner);
            self.fail(forwarder, "window-exceeded", true);
            return;
        }
        inner.unacknowledged += bytes.len();
        inner.queue.push_back(bytes);
        drop(inner);
        self.changed.notify_all();
    }

    pub(super) fn grant(&self, bytes: usize) {
        let mut inner = self.inner.lock().recover_poison();
        inner.send_credit = inner.send_credit.saturating_add(bytes).min(MAX_CLIENT_WINDOW);
        drop(inner);
        self.changed.notify_all();
    }

    pub(super) fn shutdown_from_client(&self) {
        let mut inner = self.inner.lock().recover_poison();
        inner.client_shutdown = true;
        drop(inner);
        self.changed.notify_all();
    }

    /// Ends the stream once: closes the socket, reports `loopback-closed`
    /// (unless the connection itself is gone) and writes the audit record.
    pub(super) fn fail(&self, forwarder: &LoopbackForwarder, reason: &str, notify: bool) {
        {
            let mut inner = self.inner.lock().recover_poison();
            if inner.closed {
                return;
            }
            inner.closed = true;
            inner.queue.clear();
            inner.reason = Some(reason.to_string());
        }
        self.changed.notify_all();
        let _ = self.tcp.shutdown(Shutdown::Both);
        if notify {
            // The outbound stream may be full; the close notice is the
            // overflow text, so it still reaches the client in order.
            self.outbound.close();
            let _ = self.writer.send_control(
                &json!({"event": "loopback-closed", "stream": self.id, "error": reason}),
            );
        }
        self.finish(forwarder, reason);
    }

    /// Both directions finished normally.
    pub(super) fn complete_if_done(&self, forwarder: &LoopbackForwarder) {
        {
            let mut inner = self.inner.lock().recover_poison();
            if inner.closed || !(inner.reader_done && inner.writer_done) {
                return;
            }
            inner.closed = true;
        }
        let _ = self.tcp.shutdown(Shutdown::Both);
        let _ = self.event(&json!({"event": "loopback-closed", "stream": self.id}));
        self.finish(forwarder, "closed");
    }

    pub(super) fn finish(&self, forwarder: &LoopbackForwarder, outcome: &str) {
        forwarder.remove(self);
        let (up, down) = {
            let inner = self.inner.lock().recover_poison();
            (inner.bytes_to_target, inner.bytes_from_target)
        };
        forwarder.record(AuditRecord {
            at_ms: now_ms(),
            client: self.client,
            stream: self.id,
            host: self.host.clone(),
            port: self.port,
            outcome: outcome.to_string(),
            bytes_to_target: up,
            bytes_from_target: down,
            duration_ms: u64::try_from(self.started.elapsed().as_millis()).unwrap_or(u64::MAX),
        });
    }
}

/// Target to client. Reads only while the client granted credit, and the
/// outbound stream holds at most two frames, so memory stays bounded.
pub(super) fn run_reader(stream: Arc<ForwardStream>, forwarder: Arc<Mux>) {
    let forwarder = &forwarder.control_clients().loopback;
    let Ok(mut socket) = stream.tcp.try_clone() else {
        stream.fail(forwarder, "internal", true);
        return;
    };
    let mut buffer = vec![0_u8; MAX_FRAME_BYTES];
    loop {
        let allowed = {
            let mut inner = stream.inner.lock().recover_poison();
            while inner.send_credit == 0 && !inner.closed {
                inner = stream.changed.wait(inner).recover_poison();
            }
            if inner.closed {
                return;
            }
            inner.send_credit.min(MAX_FRAME_BYTES)
        };
        let read = match socket.read(buffer.get_mut(..allowed).unwrap_or_default()) {
            Ok(read) => read,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => {
                stream.fail(forwarder, "read-failed", true);
                return;
            }
        };
        if read == 0 {
            let closed = stream.inner.lock().recover_poison().closed;
            if closed {
                return;
            }
            if stream.event(&json!({"event": "loopback-eof", "stream": stream.id})).is_err() {
                stream.fail(forwarder, "client-gone", false);
                return;
            }
            stream.inner.lock().recover_poison().reader_done = true;
            stream.complete_if_done(forwarder);
            return;
        }
        {
            let mut inner = stream.inner.lock().recover_poison();
            inner.send_credit = inner.send_credit.saturating_sub(read);
            inner.bytes_from_target += read as u64;
        }
        let Some(read_bytes) = buffer.get(..read) else { return };
        let data = base64::engine::general_purpose::STANDARD.encode(read_bytes);
        let event = json!({"event": "loopback-data", "stream": stream.id, "data": data});
        if stream.event(&event).is_err() {
            stream.fail(forwarder, "client-gone", false);
            return;
        }
    }
}

/// Client to target. Returns credit after each write, batched to a quarter
/// window or an empty queue.
pub(super) fn run_writer(stream: Arc<ForwardStream>, forwarder: Arc<Mux>) {
    let forwarder = &forwarder.control_clients().loopback;
    let Ok(mut socket) = stream.tcp.try_clone() else {
        stream.fail(forwarder, "internal", true);
        return;
    };
    loop {
        let chunk = {
            let mut inner = stream.inner.lock().recover_poison();
            while inner.queue.is_empty() && !inner.client_shutdown && !inner.closed {
                inner = stream.changed.wait(inner).recover_poison();
            }
            if inner.closed {
                return;
            }
            match inner.queue.pop_front() {
                Some(chunk) => chunk,
                None => {
                    // Client half-closed and everything is written.
                    drop(inner);
                    let _ = socket.shutdown(Shutdown::Write);
                    stream.inner.lock().recover_poison().writer_done = true;
                    stream.complete_if_done(forwarder);
                    return;
                }
            }
        };
        if socket.write_all(&chunk).is_err() {
            stream.fail(forwarder, "write-failed", true);
            return;
        }
        let credit = {
            let mut inner = stream.inner.lock().recover_poison();
            inner.bytes_to_target += chunk.len() as u64;
            inner.to_credit += chunk.len();
            if inner.to_credit >= DAEMON_RECEIVE_WINDOW / 4 || inner.queue.is_empty() {
                let credit = inner.to_credit;
                inner.to_credit = 0;
                inner.unacknowledged = inner.unacknowledged.saturating_sub(credit);
                credit
            } else {
                0
            }
        };
        if credit > 0
            && stream
                .writer
                .send_control(
                    &json!({"event": "loopback-credit", "stream": stream.id, "bytes": credit}),
                )
                .is_err()
        {
            stream.fail(forwarder, "client-gone", false);
            return;
        }
    }
}
