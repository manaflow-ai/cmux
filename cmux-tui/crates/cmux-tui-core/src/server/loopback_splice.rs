//! `loopback-splice`: one forwarded connection as the raw byte stream of its own
//! control connection.
//!
//! The session host (`cmux-remote`, a TCP tunnel stream with `loopback-host` and
//! `loopback-port` under `tunnel-resume-v1`) opens a Unix connection, stamps the
//! grant's role as for `mux-control`, and sends one line:
//! `{id, cmd:"loopback-splice", host, port, stream?, egress?}`. The daemon answers one line
//! (`{id, ok:true, data:{address}}` or an error with the same `error_code`s as
//! `loopback-open`), and on success the rest of the connection is the forwarded
//! connection's bytes, both ways, with no framing: the session's tunnel lane
//! carries them as binary frames with their own window, and resumes them across a
//! carrier change.
//!
//! The checks are `loopback-open`'s own, in its order: a Unix client, the daemon
//! policy, a literal loopback name or address (no DNS), the port rules, a slot, a
//! connect within the same timeout whose peer is checked again, and one audit
//! record per refusal and per finished connection in the same ring. The line is
//! the opt-in, as `loopback-forward-v1` is for `loopback-open`. `egress: true` says the
//! session's client declared `remote-egress-v1` as well (the session host relays that
//! declaration, as it relays the client's `set-client-info` on `mux-control`): then a host that
//! is not loopback goes through `remote-egress-v1`'s checks, as `loopback-open` sends it.
//!
//! Each step is its own type ([`Request`], [`Admitted`], [`Connected`]); each
//! transition consumes it, so a socket is never spliced before the policy
//! admitted it, and the slot an admitted request holds is released exactly once
//! (by [`Slot`]'s drop) on every path.

use std::io::{Read, Write};
use std::net::{Shutdown, SocketAddr, TcpStream};
use std::sync::Arc;
use std::time::Instant;

use serde::Deserialize;
use serde_json::{Value, json};

use super::{
    AuditRecord, ForwardTarget, LoopbackForwarder, MAX_FRAME_BYTES, MAX_HOST_BYTES, OpenError,
    classify_target, connect_target, now_ms,
};
use crate::mux::Mux;
use crate::panic_free::RecoverPoison;
use crate::platform::transport;

const COMMAND: &str = "loopback-splice";

/// Unknown fields are ignored, so a newer bridge's line still reaches an older daemon.
#[derive(Deserialize)]
struct Line {
    #[serde(default)]
    id: Option<Value>,
    cmd: String,
    host: String,
    port: u16,
    /// The session's tunnel stream id, for the audit record only.
    #[serde(default)]
    stream: u64,
    /// The client declared `remote-egress-v1` (`loopback_forward_egress.rs`).
    #[serde(default)]
    egress: bool,
}

/// The splice's first line, when `line` is one.
pub(in crate::server) fn frame_command(line: &str) -> Option<()> {
    if !line.contains(COMMAND) {
        return None;
    }
    let value: Value = serde_json::from_str(line.trim_end()).ok()?;
    (value.get("cmd").and_then(Value::as_str) == Some(COMMAND)).then_some(())
}

/// Serves one splice on `socket` (the rest of the connection after `first`).
/// Returns when both directions ended.
pub(in crate::server) fn serve(
    mux: &Arc<Mux>,
    client: u64,
    first: &str,
    leftover: Vec<u8>,
    socket: Box<dyn transport::Stream>,
) {
    let mut socket = socket;
    let request = match serde_json::from_str::<Line>(first) {
        Ok(line) if line.cmd == COMMAND => Request { client, line },
        Ok(_) | Err(_) => {
            reply_error(&mut *socket, None, OpenError::BadRequest);
            return;
        }
    };
    let forwarder = &mux.control_clients().loopback;
    let allowed = mux.control_clients().is_unix(client);
    let admitted = match request.admit(forwarder, allowed) {
        Ok(admitted) => admitted,
        Err(refused) => return refused.answer(forwarder, &mut *socket),
    };
    let connected = match admitted.connect() {
        Ok(connected) => connected,
        Err(refused) => return refused.answer(forwarder, &mut *socket),
    };
    connected.run(forwarder, socket, leftover);
}

/// What the line asked, not yet checked.
struct Request {
    client: u64,
    line: Line,
}

/// A request the policy admitted, holding its slot.
struct Admitted<'a> {
    slot: Slot<'a>,
    id: Option<Value>,
    host: String,
    port: u16,
    stream: u64,
    target: ForwardTarget,
    started: Instant,
}

/// A connected target socket, not yet answered.
struct Connected<'a> {
    admitted: Admitted<'a>,
    tcp: TcpStream,
    address: SocketAddr,
}

/// A refused splice: what its audit record and its answer say.
struct Refused {
    id: Option<Value>,
    client: u64,
    stream: u64,
    host: String,
    port: u16,
    error: OpenError,
    started: Instant,
    /// Requests from clients that may not forward stay out of the log.
    audited: bool,
}

/// One reserved forwarding slot of a client; released when dropped.
struct Slot<'a> {
    forwarder: &'a LoopbackForwarder,
    client: u64,
}

impl Drop for Slot<'_> {
    fn drop(&mut self) {
        self.forwarder.release(self.client);
    }
}

impl Request {
    /// `loopback-open`'s checks, in its order.
    fn admit(self, forwarder: &LoopbackForwarder, allowed: bool) -> Result<Admitted<'_>, Refused> {
        let Self { client, line } = self;
        let Line { id, host, port, stream, egress, .. } = line;
        let started = Instant::now();
        let policy = forwarder.policy.read().recover_poison().clone();
        // The whole name decides, as for `loopback-open`; only the audit record is cut short.
        let target = classify_target(&host).map(ForwardTarget::Loopback).or_else(|| {
            (allowed && egress)
                .then(|| super::classify_egress_host(&host).map(ForwardTarget::RemoteEgress))
                .flatten()
        });
        let host: String = host.chars().take(MAX_HOST_BYTES).collect();
        let refusal = if !allowed {
            Some(OpenError::NotEnabled)
        } else if !policy.enabled {
            Some(OpenError::Disabled)
        } else {
            None
        }
        .or_else(|| target.is_none().then_some(OpenError::DeniedHost))
        .or_else(|| (!policy.permits_port(port)).then_some(OpenError::DeniedPort));
        let refused = |error| Refused {
            id: id.clone(),
            client,
            stream,
            host: host.clone(),
            port,
            error,
            started,
            audited: allowed,
        };
        if let Some(error) = refusal {
            return Err(refused(error));
        }
        let Some(target) = target else { return Err(refused(OpenError::DeniedHost)) };
        // A splice is the whole connection: it never shares an id with a stream of
        // this client, so the slot's count is the only bound to take.
        forwarder.reserve(client, u64::MAX).map_err(refused)?;
        Ok(Admitted { slot: Slot { forwarder, client }, id, host, port, stream, target, started })
    }
}

impl<'a> Admitted<'a> {
    fn connect(self) -> Result<Connected<'a>, Refused> {
        match connect_target(self.target.clone(), self.port) {
            Ok((tcp, address)) => Ok(Connected { admitted: self, tcp, address }),
            Err(error) => Err(Refused {
                id: self.id,
                client: self.slot.client,
                stream: self.stream,
                host: self.host,
                port: self.port,
                error,
                started: self.started,
                audited: true,
            }),
        }
    }
}

impl Refused {
    fn answer(self, forwarder: &LoopbackForwarder, socket: &mut dyn transport::Stream) {
        forwarder.state.lock().recover_poison().refused += 1;
        if self.audited {
            forwarder.record(AuditRecord {
                at_ms: now_ms(),
                client: self.client,
                stream: self.stream,
                host: self.host,
                port: self.port,
                outcome: self.error.code().to_string(),
                bytes_to_target: 0,
                bytes_from_target: 0,
                duration_ms: elapsed_ms(self.started),
            });
        }
        reply_error(socket, self.id, self.error);
    }
}

impl Connected<'_> {
    /// Answers, then copies both ways until both ended; records the audit line.
    fn run(
        self,
        forwarder: &LoopbackForwarder,
        socket: Box<dyn transport::Stream>,
        leftover: Vec<u8>,
    ) {
        let Self { admitted, tcp, address } = self;
        let _ = tcp.set_nodelay(true);
        let mut socket = socket;
        let _ = socket.set_read_timeout(None);
        // The line connection's send timeout (2 s) is the socket's, so every clone has it. Here
        // a blocked write is the stream's window doing its work while its reader stalls: with a
        // timeout the copy would fail, shut the socket, and the session would end the stream as
        // if the target had finished, short of its bytes. The session closes this socket when
        // its stream resets or the session ends, which ends a blocked write.
        if socket.set_write_timeout(None).is_err() {
            let _ = tcp.shutdown(Shutdown::Both);
            return finish(forwarder, &admitted, "internal", 0, 0);
        }
        let reply =
            json!({"id": admitted.id, "ok": true, "data": {"address": address.to_string()}});
        if !write_line(&mut *socket, &reply) {
            let _ = tcp.shutdown(Shutdown::Both);
            return finish(forwarder, &admitted, "client-gone", 0, 0);
        }
        forwarder.state.lock().recover_poison().opened += 1;
        let (Ok(tcp_writer), Ok(socket_writer)) = (tcp.try_clone(), socket.try_clone_box()) else {
            let _ = tcp.shutdown(Shutdown::Both);
            return finish(forwarder, &admitted, "internal", 0, 0);
        };
        let up = std::thread::Builder::new().name("mux-splice-up".into()).spawn(move || {
            let mut socket = socket;
            let mut tcp = tcp_writer;
            let moved = copy(&leftover, &mut *socket, &mut tcp);
            let _ = tcp.shutdown(Shutdown::Write);
            moved
        });
        let Ok(up) = up else {
            let _ = tcp.shutdown(Shutdown::Both);
            let _ = socket_writer.shutdown(Shutdown::Both);
            return finish(forwarder, &admitted, "internal", 0, 0);
        };
        let mut reader = tcp;
        let mut socket_writer = socket_writer;
        let down = copy(&[], &mut reader, &mut *socket_writer);
        let _ = socket_writer.shutdown(Shutdown::Write);
        if down.failed {
            // The client is gone: the upload ends too.
            let _ = reader.shutdown(Shutdown::Both);
            let _ = socket_writer.shutdown(Shutdown::Both);
        }
        let up = up.join().unwrap_or(Copied { bytes: 0, failed: true });
        let _ = reader.shutdown(Shutdown::Both);
        let outcome = if up.failed || down.failed { "disconnected" } else { "closed" };
        finish(forwarder, &admitted, outcome, up.bytes, down.bytes);
    }
}

struct Copied {
    bytes: u64,
    failed: bool,
}

/// Writes `first`, then copies `from` to `to` until `from` ends.
fn copy(first: &[u8], from: &mut dyn Read, to: &mut dyn Write) -> Copied {
    let mut bytes = 0_u64;
    if !first.is_empty() {
        if to.write_all(first).is_err() {
            return Copied { bytes, failed: true };
        }
        bytes += first.len() as u64;
    }
    let mut buffer = vec![0_u8; MAX_FRAME_BYTES];
    loop {
        let read = match from.read(&mut buffer) {
            Ok(0) => return Copied { bytes, failed: false },
            Ok(read) => read,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return Copied { bytes, failed: true },
        };
        let Some(chunk) = buffer.get(..read) else { return Copied { bytes, failed: true } };
        if to.write_all(chunk).and_then(|()| to.flush()).is_err() {
            return Copied { bytes, failed: true };
        }
        bytes += read as u64;
    }
}

fn finish(
    forwarder: &LoopbackForwarder,
    admitted: &Admitted<'_>,
    outcome: &str,
    up: u64,
    down: u64,
) {
    forwarder.record(AuditRecord {
        at_ms: now_ms(),
        client: admitted.slot.client,
        stream: admitted.stream,
        host: admitted.host.clone(),
        port: admitted.port,
        outcome: outcome.to_string(),
        bytes_to_target: up,
        bytes_from_target: down,
        duration_ms: elapsed_ms(admitted.started),
    });
}

fn elapsed_ms(started: Instant) -> u64 {
    u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX)
}

fn reply_error(socket: &mut dyn transport::Stream, id: Option<Value>, error: OpenError) {
    let line = json!({"id": id, "ok": false, "error": error.message(), "error_code": error.code()});
    let _ = write_line(socket, &line);
}

fn write_line(socket: &mut dyn transport::Stream, line: &Value) -> bool {
    let Ok(mut bytes) = serde_json::to_vec(line) else { return false };
    bytes.push(b'\n');
    socket.write_all(&bytes).and_then(|()| socket.flush()).is_ok()
}
