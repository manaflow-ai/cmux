//! `loopback-splice`: one forwarded connection as the raw byte stream of its own
//! control connection.
//!
//! The session host (`cmux-remote`, a TCP tunnel stream with `loopback-host` and
//! `loopback-port` under `tunnel-resume-v1`) opens a Unix connection, stamps the
//! grant's role as for `mux-control`, and sends one line:
//! `{id, cmd:"loopback-splice", host, port, stream?}`. The daemon answers one line
//! (`{id, ok:true, data:{address}}` or an error with the same `error_code`s as
//! `loopback-open`), and on success the rest of the connection is the forwarded
//! connection's bytes, both ways: the session's tunnel lane carries them as binary
//! frames with their own window, and resumes them across a carrier change. With
//! `loopback-splice-v2` the bytes come in frames whose end says whether the half
//! finished or aborted (`loopback_splice_frames.rs`); `loopback-splice` carries them
//! raw, for a session host from before it.
//!
//! The checks are `loopback-open`'s own, in its order: a Unix client, the daemon
//! policy, a literal loopback name or address (no DNS), the port rules, a slot, a
//! connect within the same timeout whose peer is checked again, and one audit
//! record per refusal and per finished connection in the same ring. The line is
//! the opt-in, as `loopback-forward-v1` is for `loopback-open`.
//!
//! Each step is its own type ([`Request`], [`Admitted`], [`Connected`]); each
//! transition consumes it, so a socket is never spliced before the policy
//! admitted it, and the slot an admitted request holds is released exactly once
//! (by [`Slot`]'s drop) on every path.

use std::net::{Shutdown, SocketAddr, TcpStream};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

use serde::Deserialize;
use serde_json::{Value, json};

use super::splice_frames::{self as frames, Copied};
use super::{
    AuditRecord, LoopbackForwarder, LoopbackTarget, MAX_HOST_BYTES, OpenError, classify_target,
    connect_target, now_ms,
};
use crate::mux::Mux;
use crate::panic_free::RecoverPoison;
use crate::platform::transport;

const COMMAND: &str = "loopback-splice";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Line {
    #[serde(default)]
    id: Option<Value>,
    cmd: String,
    host: String,
    port: u16,
    /// The session's tunnel stream id, for the audit record only.
    #[serde(default)]
    stream: u64,
}

/// How the spliced bytes cross the socket.
#[derive(Clone, Copy)]
enum Framing {
    /// `loopback-splice`: raw; an abort reads as the end of the connection.
    Raw,
    /// `loopback-splice-v2`: framed; a half ends cleanly only with its end frame.
    Framed,
}

impl Framing {
    fn of(cmd: &str) -> Option<Self> {
        match cmd {
            COMMAND => Some(Self::Raw),
            frames::COMMAND => Some(Self::Framed),
            _ => None,
        }
    }
}

/// The splice's first line, when `line` is one.
pub(in crate::server) fn frame_command(line: &str) -> Option<()> {
    if !line.contains(COMMAND) {
        return None;
    }
    let value: Value = serde_json::from_str(line.trim_end()).ok()?;
    value.get("cmd").and_then(Value::as_str).and_then(Framing::of).map(|_| ())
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
        Ok(line) => match Framing::of(&line.cmd) {
            Some(framing) => Request { client, line, framing },
            None => {
                reply_error(&mut *socket, None, OpenError::BadRequest);
                return;
            }
        },
        Err(_) => {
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
    framing: Framing,
}

/// A request the policy admitted, holding its slot.
struct Admitted<'a> {
    slot: Slot<'a>,
    id: Option<Value>,
    host: String,
    port: u16,
    stream: u64,
    target: LoopbackTarget,
    started: Instant,
    framing: Framing,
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
        let Self { client, line, framing } = self;
        let Line { id, host, port, stream, .. } = line;
        let host: String = host.chars().take(MAX_HOST_BYTES).collect();
        let started = Instant::now();
        let policy = forwarder.policy.read().recover_poison().clone();
        let target = classify_target(&host);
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
        Ok(Admitted {
            slot: Slot { forwarder, client },
            id,
            host,
            port,
            stream,
            target,
            started,
            framing,
        })
    }
}

impl<'a> Admitted<'a> {
    fn connect(self) -> Result<Connected<'a>, Refused> {
        match connect_target(self.target, self.port) {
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

/// The splice's socket with the line connection's bounds taken off. The line
/// writer bounds each write (`STREAM_WRITE_TIMEOUT`, 2 s) so that a line client
/// that stops reading cannot hold its thread, and the bound belongs to the
/// socket, so every handle of it has it. A splice must not keep it: the session
/// host stops reading whenever the forward's tunnel window is spent, and a
/// carrier cut keeps the window spent for as long as the cut lasts. A write
/// that timed out there ended the target's half as if the target had finished:
/// the host read a clean end and the client got an EOF with bytes missing.
/// Without the bound a stall is backpressure on the target, and the bytes flow
/// on when the tunnel resumes; the host's end of the socket closes when its
/// stream ends, which ends a blocked write. Only [`Unbounded::take`] makes one,
/// and the copies run only on one.
struct Unbounded(Box<dyn transport::Stream>);

impl Unbounded {
    fn take(socket: Box<dyn transport::Stream>) -> Option<Self> {
        socket.set_read_timeout(None).ok()?;
        socket.set_write_timeout(None).ok()?;
        Some(Self(socket))
    }

    /// Another handle of the same socket, so without the bounds as well.
    fn try_clone(&self) -> Option<Self> {
        self.0.try_clone_box().ok().map(Self)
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
        let Some(mut socket) = Unbounded::take(socket) else {
            let _ = tcp.shutdown(Shutdown::Both);
            return finish(forwarder, &admitted, "internal", 0, 0);
        };
        let reply =
            json!({"id": admitted.id, "ok": true, "data": {"address": address.to_string()}});
        if !write_line(&mut *socket.0, &reply) {
            let _ = tcp.shutdown(Shutdown::Both);
            return finish(forwarder, &admitted, "client-gone", 0, 0);
        }
        forwarder.state.lock().recover_poison().opened += 1;
        let (Ok(tcp_writer), Some(socket_writer)) = (tcp.try_clone(), socket.try_clone()) else {
            let _ = tcp.shutdown(Shutdown::Both);
            return finish(forwarder, &admitted, "internal", 0, 0);
        };
        let framing = admitted.framing;
        let framed = matches!(framing, Framing::Framed);
        // Set when an abort reset the target: the reply's end is a reset then, not an end.
        let aborted = Arc::new(AtomicBool::new(false));
        let up_aborted = aborted.clone();
        let up = std::thread::Builder::new().name("mux-splice-up".into()).spawn(move || {
            let mut socket = socket;
            let mut tcp = tcp_writer;
            let moved = match framing {
                Framing::Raw => frames::copy_raw(&leftover, &mut *socket.0, &mut tcp),
                Framing::Framed => frames::receive_framed(&leftover, &mut *socket.0, &mut tcp),
            };
            // An aborted framed upload resets the target, which ends its reply too.
            if moved.failed && framed {
                frames::abort_target(&tcp, &up_aborted);
            } else {
                let _ = tcp.shutdown(Shutdown::Write);
            }
            moved
        });
        let Ok(up) = up else {
            let _ = tcp.shutdown(Shutdown::Both);
            let _ = socket_writer.0.shutdown(Shutdown::Both);
            return finish(forwarder, &admitted, "internal", 0, 0);
        };
        let mut reader = tcp;
        let Unbounded(mut socket_writer) = socket_writer;
        let down = match framing {
            Framing::Raw => frames::copy_raw(&[], &mut reader, &mut *socket_writer),
            Framing::Framed => frames::send_framed(&mut reader, &mut *socket_writer, &aborted),
        };
        let _ = socket_writer.shutdown(Shutdown::Write);
        if down.failed {
            // The client is gone: the upload ends too.
            if framed {
                frames::abort_target(&reader, &aborted);
            } else {
                let _ = reader.shutdown(Shutdown::Both);
            }
            let _ = socket_writer.shutdown(Shutdown::Both);
        }
        let up = up.join().unwrap_or(Copied { bytes: 0, failed: true });
        // A reset target is left to its reset, which a FIN here would come before.
        if !aborted.load(Ordering::Acquire) {
            let _ = reader.shutdown(Shutdown::Both);
        }
        let outcome = if up.failed || down.failed { "disconnected" } else { "closed" };
        finish(forwarder, &admitted, outcome, up.bytes, down.bytes);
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
