//! Wire adapter for `fs-v1` (request file `daemon-fs-for-cloud.md`).
//!
//! Line ops: `{id, cmd: "fs.<op>", ...flat params}` answered in the v12
//! envelope (`{id, ok, data}` or `{id, ok:false, error, error_code,
//! error_details?}`). Only two transports may use them: the trusted local
//! socket (same user) and the link's remote entry, where the stamped peer
//! already passed the link's own authorization and the remote gate
//! ([`FsGate`]) admitted the frame. WebSocket clients are refused. On a
//! Linux machine of the person's own (`fs_ops::Scope::Owner`) only the
//! owner's connections pass ([`transport_allows_fs_in`],
//! [`remote_dial_admits`]). A daemon without an installed owner (a Mac)
//! answers `fs.unavailable` to every op.
//!
//! Byte streams (`"stream": true`) need a connection of their own: the
//! remote entry routes a dial whose FIRST line asks for one to
//! [`route_first_line`], which serves it raw and closes the dial.

use crate::server::MuxControlClientsExt as _;
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::sync::Arc;
use std::time::Duration;

use serde_json::Value;

use super::remote_entry::{RemoteGate, RemotePeer};
use super::{
    BoundedOutbound, ClientTransport, MAX_JSON_LINE_BYTES, MessageWriter, QueuedSink,
    RenderService, SinkControl, transport,
};
use cmux_tui_core::fs_ops::stream::{self, StreamRequest};
use cmux_tui_core::fs_ops::{FsError, FsService, frame_command};
use cmux_tui_core::mux::Mux;
use crate::server::remote_relay::MuxRemoteRelayExt;

/// A stream that sends nothing for this long is cancelled.
const STREAM_IDLE_TIMEOUT: Duration = Duration::from_secs(60);

/// The remote gate of the link entry: it admits a frame only when its `cmd`
/// is one of the seven `fs-v1` ops, the two `fs-symlink-v1` ops, the two `git-seed-v1` ops, or a `cloud.repo.*`
/// op other than `cloud.repo.local` and `cloud.repo.remember`, exactly;
/// every other frame is denied as before (`remote_denied`, no detail),
/// except the explicit agent carrier admitted separately for authenticated
/// Native owners.
/// Whether the op is served is decided after admission: a daemon with no file
/// owner installed answers `fs.unavailable` (`seed.unavailable`).
pub struct FsGate;

impl RemoteGate for FsGate {
    fn admit(&self, _peer: &RemotePeer, frame: &str) -> bool {
        data_frame(frame)
    }

    fn admit_native_owner(&self, frame: &str) -> bool {
        super::native_owner::admits(frame)
    }
}

/// Whether `frame` is one of the file, seed, blob or `cloud.repo.*` frames [`FsGate`] admits.
pub(super) fn data_frame(frame: &str) -> bool {
    frame_command(frame).is_some()
        || cmux_tui_core::git_seed::frame_command(frame).is_some()
        || cmux_tui_core::blob_fetch::frame_command(frame).is_some()
        || cmux_tui_core::projection::frame_command(frame).is_some()
        || cmux_tui_core::live_sync::frame_command(frame).is_some()
        || cmux_tui_core::cloud_repos::frame_command(frame)
            .is_some_and(|cmd| !matches!(cmd.as_str(), "cloud.repo.local" | "cloud.repo.remember"))
}

/// Whether a dial stamped with a Native link token of `vm_kind` may send `frame`: a data frame
/// ([`data_frame`]) reads and writes the machine owner's files, so on a Native dial only the
/// owner's (`vm_kind` owner) may send one; a team or unverified Native dial is refused it. Every
/// other frame, and every classic (non-Native) dial (`None`), keeps the gate's own answer.
pub(super) fn native_dial_admits(
    vm_kind: Option<Option<cmux_link::token::VmKind>>,
    frame: &str,
) -> bool {
    match vm_kind {
        Some(Some(cmux_link::token::VmKind::Owner)) | None => true,
        Some(_) => !data_frame(frame),
    }
}

/// [`native_dial_admits`] for a dial of the link's remote entry. On a machine of the person's own
/// ([`cmux_tui_core::fs_ops::owner_only`]) a classic dial (`None`) is a paired peer that may not be its
/// owner and has no shell there, so it never sends a data frame either: only the owner's Native
/// dial does.
pub(super) fn remote_dial_admits(
    vm_kind: Option<Option<cmux_link::token::VmKind>>,
    frame: &str,
) -> bool {
    remote_dial_admits_in(cmux_tui_core::fs_ops::owner_only(), vm_kind, frame)
}

pub(super) fn remote_dial_admits_in(
    owner_only: bool,
    vm_kind: Option<Option<cmux_link::token::VmKind>>,
    frame: &str,
) -> bool {
    if owner_only && vm_kind.is_none() && data_frame(frame) {
        return false;
    }
    native_dial_admits(vm_kind, frame)
}

/// Handles an `fs.*` line; `None` when the message is not one.
pub(super) fn try_handle(
    mux: &Arc<Mux>,
    client: u64,
    message: &str,
    writer: &MessageWriter,
) -> Option<bool> {
    // One read of the file owner, before the connection check, answers this frame: a service
    // installed after the check is not used under the policy read before it.
    let served = cmux_tui_core::fs_ops::installed().is_some();
    if message.contains("\"git.seed.") && cmux_tui_core::git_seed::frame_command(message).is_some() {
        // The same transports and principal as the fs ops: the seed reads
        // and writes under the same roots.
        let allowed = transport_allows_fs(mux, client) && mux.frame_principal(client).is_some();
        let seed = cmux_tui_core::git_seed::installed().filter(|_| served);
        let reply = cmux_tui_core::git_seed::answer_line(seed, allowed, message);
        return Some(writer.send_control(&reply).is_ok());
    }
    if message.contains("\"blob.fetch.") && cmux_tui_core::blob_fetch::frame_command(message).is_some() {
        // The same transports and principal as the fs ops: the fetch writes
        // under the same roots.
        let allowed = transport_allows_fs(mux, client) && mux.frame_principal(client).is_some();
        let fetch = cmux_tui_core::blob_fetch::installed().filter(|_| served);
        let reply = cmux_tui_core::blob_fetch::answer_line(fetch, allowed, message);
        return Some(writer.send_control(&reply).is_ok());
    }
    if !message.contains("\"fs.") {
        return None;
    }
    frame_command(message)?;
    let service = cmux_tui_core::fs_ops::installed();
    // The transport first, then the principal of this frame: a remote client
    // needs a bound peer whose install may keep its streams (a revoke or the
    // 72 h limit refuses it before its stream closes). Either one missing:
    // permission denied.
    let owner = transport_allows_fs(mux, client)
        .then(|| mux.frame_principal(client))
        .flatten()
        .map(super::remote_relay::Principal::participant);
    let reply = answer_line(
        service,
        owner.is_some(),
        owner.as_deref().unwrap_or(super::remote_relay::NO_PRINCIPAL),
        message,
    );
    Some(writer.send_control(&reply).is_ok())
}

/// True for a trusted local or a remote-entry connection. A poisoned
/// registry lock refuses (fail closed).
pub(super) fn transport_allows_fs(mux: &Mux, client: u64) -> bool {
    // Callers read the service before this check and answer from that read: with the service
    // visible, the scope (published first) is final, so this check and the dispatch agree.
    let owner_only = cmux_tui_core::fs_ops::owner_only();
    if !owner_only {
        // A Cloud host: the transport alone, from the published facts.
        return mux
            .control_clients()
            .transport_of(client)
            .is_some_and(|transport| transport_allows_fs_in(false, transport, None));
    }
    // A poisoned registry refuses (fails closed), as `transport_of` does.
    let record = mux.control_clients().state.lock().ok().and_then(|state| {
        state.clients.get(&client).map(|record| (record.transport, record.native_vm_kind))
    });
    record.is_some_and(|(transport, vm_kind)| transport_allows_fs_in(true, transport, vm_kind))
}

/// The local socket and the link's remote entry may use file ops. On a machine of the person's own
/// ([`cmux_tui_core::fs_ops::owner_only`]) only the owner's connections may: the local socket stamped
/// owner by the carrier, and a remote dial signed for the owner. An unstamped local connection is
/// refused there: a bridge (a trusted-network WebSocket's `mux-control`) may open the socket for
/// a remote member with no owner grant and no stamp.
pub(super) fn transport_allows_fs_in(
    owner_only: bool,
    transport: ClientTransport,
    vm_kind: Option<Option<cmux_link::token::VmKind>>,
) -> bool {
    use cmux_link::token::VmKind;
    match transport {
        ClientTransport::Unix => !owner_only || vm_kind == Some(Some(VmKind::Owner)),
        ClientTransport::Remote => !owner_only || vm_kind == Some(Some(VmKind::Owner)),
        _ => false,
    }
}

/// The answer to one `fs.*` request line. `owner` keys the caller's
/// listing snapshots (the connection's principal, so a later dial of the
/// same peer can page a listing).
pub(super) fn answer_line(
    service: Option<&FsService>,
    transport_allowed: bool,
    owner: &str,
    line: &str,
) -> Value {
    let Ok(Value::Object(request)) = serde_json::from_str::<Value>(line) else {
        return stream::answer(
            &Value::Null,
            Err(FsError::ParamsInvalid("not a JSON object".into())),
        );
    };
    let id = request.get("id").cloned().unwrap_or(Value::Null);
    let Some(cmd) = frame_command(line) else {
        return stream::answer(&id, Err(FsError::ParamsInvalid("unknown fs op".into())));
    };
    if !transport_allowed {
        return stream::answer(&id, Err(FsError::PermissionDenied));
    }
    let Some(service) = service else {
        return stream::answer(&id, Err(FsError::Unavailable));
    };
    if request.get("stream").and_then(Value::as_bool) == Some(true) {
        return stream::answer(
            &id,
            Err(FsError::ParamsInvalid("a byte stream needs a link dial of its own".into())),
        );
    }
    cmux_tui_core::git_seed::held_op(cmux_tui_core::git_seed::installed(), &id, request, |request| {
        service.call(owner, cmd, Value::Object(request))
    })
}

/// How long a remote dial may take to send its whole first line.
pub const FIRST_LINE_DEADLINE: Duration = Duration::from_secs(10);

/// What the remote entry needs for `fs-v1` dials: the owner (none on a host
/// that is not a Cloud host) and the first-line deadline.
#[derive(Clone, Copy)]
pub struct EntryFs {
    pub service: Option<&'static FsService>,
    pub first_line_deadline: Duration,
}

impl EntryFs {
    /// The daemon's own owner and the standard deadline.
    #[must_use]
    pub fn installed() -> Self {
        Self { service: cmux_tui_core::fs_ops::installed(), first_line_deadline: FIRST_LINE_DEADLINE }
    }
}

/// Reads the first line of a remote dial within `entry.first_line_deadline`
/// (a dial that is silent or too slow is closed: `None`). A dial whose first
/// line is an admitted `fs.*` stream request is registered as a remote
/// client, served here, and `None` is returned; any other dial comes back
/// unchanged (that line first) for the line connection.
#[cfg(test)]
pub(super) fn route_first_line(
    mux: &Arc<Mux>,
    stream: UnixStream,
    gate: &dyn RemoteGate,
    peer: &RemotePeer,
    entry: EntryFs,
) -> Option<Box<dyn transport::Stream>> {
    route_first_line_of(mux, stream, gate, peer, entry, None)
}

/// [`route_first_line`] for a dial whose stamp carried `native_vm_kind` (`None`: a classic
/// dial): a Native dial that is not the owner's never opens a byte stream
/// ([`native_dial_admits`]).
pub(super) fn route_first_line_of(
    mux: &Arc<Mux>,
    stream: UnixStream,
    gate: &dyn RemoteGate,
    peer: &RemotePeer,
    entry: EntryFs,
    native_vm_kind: Option<Option<cmux_link::token::VmKind>>,
) -> Option<Box<dyn transport::Stream>> {
    let (first, rest) = read_first_line(&stream, entry.first_line_deadline)?;
    let admitted = std::str::from_utf8(&first)
        .ok()
        .filter(|line| gate.admit(peer, line) && remote_dial_admits(native_vm_kind, line));
    // A projection's dial (projection.rs): its manifest, then the Mac's answers, raw.
    if let Some(line) = admitted.filter(|line| cmux_tui_core::projection::frame_command(line).is_some()) {
        serve_projection(mux, peer, entry.service, line, rest, stream);
        return None;
    }
    // An AutoCloud chat's live folder sync (live_sync.rs): its answer, then cmux-live-sync frames.
    if let Some(line) = admitted.filter(|line| cmux_tui_core::live_sync::frame_command(line).is_some()) {
        serve_sync_live(mux, peer, entry.service, line, rest, stream);
        return None;
    }
    let request = admitted.and_then(StreamRequest::parse);
    let Some(request) = request else {
        let mut prefix = first;
        prefix.extend_from_slice(&rest);
        return Some(Box::new(Prefixed { prefix, at: 0, inner: stream }));
    };
    serve_stream(mux, peer, entry.service, request, rest, stream);
    None
}

/// The first line (with its newline, or everything up to EOF or the size
/// limit) and the bytes read after it. `None` when the dial sends nothing,
/// fails, or misses the deadline.
fn read_first_line(stream: &UnixStream, deadline: Duration) -> Option<(Vec<u8>, Vec<u8>)> {
    let end = std::time::Instant::now() + deadline;
    let mut buffer = Vec::new();
    let mut chunk = vec![0u8; 64 * 1024];
    loop {
        if let Some(at) = buffer.iter().position(|byte| *byte == b'\n') {
            let rest = buffer.split_off(at + 1);
            stream.set_read_timeout(None).ok()?;
            return Some((buffer, rest));
        }
        if buffer.len() > MAX_JSON_LINE_BYTES + 1 {
            // Oversized: the line connection refuses it as before.
            stream.set_read_timeout(None).ok()?;
            return Some((buffer, Vec::new()));
        }
        let remaining = end.checked_duration_since(std::time::Instant::now())?;
        stream.set_read_timeout(Some(remaining.max(Duration::from_millis(1)))).ok()?;
        match (&mut &*stream).read(&mut chunk) {
            Ok(0) if buffer.is_empty() => return None,
            Ok(0) => {
                stream.set_read_timeout(None).ok()?;
                return Some((buffer, Vec::new()));
            }
            Ok(read) => buffer.extend_from_slice(chunk.get(..read)?),
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(_) => return None,
        }
    }
}

/// Serves one byte stream as a registered remote client, so that closing
/// it (a kick, a handoff, the entry's shutdown) shuts its socket down and
/// ends the transfer at once.
fn serve_stream(
    mux: &Arc<Mux>,
    peer: &RemotePeer,
    service: Option<&FsService>,
    request: Result<StreamRequest, (Value, FsError)>,
    leftover: Vec<u8>,
    stream: UnixStream,
) {
    let (Ok(control), Ok(closer)) = (stream.try_clone(), stream.try_clone()) else { return };
    // The sink's descriptor closes when this stream ends, also while a clone
    // of `writer` lives on elsewhere (bounded_outbound.rs, SinkControl).
    let control = SinkControl::unix(Box::new(control));
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new_with_render_service(
        QueuedSink { outbound: outbound.clone(), control: Some(control.clone()) },
        Arc::new(RenderService::new()),
    );
    // Closing the client (a kick, a handoff, the entry's shutdown, or the
    // end of the stream) closes its queue; this thread then shuts the
    // socket down, which ends a blocked read or write of the stream at once.
    let watcher = std::thread::Builder::new().name("mux-fs-stream-close".into()).spawn(move || {
        while outbound.recv().is_some() {}
        let _ = closer.shutdown(std::net::Shutdown::Both);
    });
    if watcher.is_err() {
        return;
    }
    let client = mux.control_clients().register(ClientTransport::Remote, writer.clone());
    // The stamped peer, as for a line dial: a revoked install (or one past
    // its offline limit) gets no stream, and a revocation closes this one.
    let bound = writer.is_open() && mux.bind_remote_peer(client, peer).is_ok();
    if bound {
        let _ = stream.set_read_timeout(Some(STREAM_IDLE_TIMEOUT));
        let _ = stream.set_write_timeout(Some(STREAM_IDLE_TIMEOUT));
        if let Ok(mut out) = stream.try_clone() {
            let mut reader = std::io::Cursor::new(leftover).chain(&stream);
            let _ = match request {
                Ok(request) => stream::serve(service, request, &mut reader, &mut out),
                Err((id, error)) => {
                    let line = stream::answer(&id, Err(error));
                    serde_json::to_vec(&line).map_err(std::io::Error::other).and_then(
                        |mut bytes| {
                            bytes.push(b'\n');
                            out.write_all(&bytes)
                        },
                    )
                }
            };
        }
    }
    super::disconnect_client(mux, client, false);
    // A refused registration has no record to disconnect: drop the peer
    // binding (and stop the watcher) here too.
    mux.unbind_conversation_principal(client);
    writer.close();
    let _ = stream.shutdown(std::net::Shutdown::Both);
    control.close();
}

/// Serves a projection's dial ([`cmux_tui_core::projection::serve`]) as a registered remote client, as
/// [`serve_stream`] does a byte stream: a kick, a revocation or the entry's shutdown closes it.
/// No idle limit: the dial lives as long as the chat's projection, quiet between reads.
fn serve_projection(
    mux: &Arc<Mux>,
    peer: &RemotePeer,
    service: Option<&FsService>,
    first: &str,
    leftover: Vec<u8>,
    stream: UnixStream,
) {
    let (Ok(control), Ok(closer)) = (stream.try_clone(), stream.try_clone()) else { return };
    let control = SinkControl::unix(Box::new(control));
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new_with_render_service(
        QueuedSink { outbound: outbound.clone(), control: Some(control.clone()) },
        Arc::new(RenderService::new()),
    );
    let watcher =
        std::thread::Builder::new().name("mux-projection-close".into()).spawn(move || {
            while outbound.recv().is_some() {}
            let _ = closer.shutdown(std::net::Shutdown::Both);
        });
    if watcher.is_err() {
        return;
    }
    let client = mux.control_clients().register(ClientTransport::Remote, writer.clone());
    let bound = writer.is_open() && mux.bind_remote_peer(client, peer).is_ok();
    if bound {
        let roots: Vec<std::path::PathBuf> = service
            .map(|service| {
                service.roots().canonical_paths().map(std::path::Path::to_path_buf).collect()
            })
            .unwrap_or_default();
        if roots.is_empty() || cmux_tui_core::projection::advertised().is_empty() {
            let id = serde_json::from_str::<Value>(first)
                .ok()
                .and_then(|value| value.get("id").cloned())
                .unwrap_or(Value::Null);
            let line = serde_json::json!({
                "id": id,
                "ok": false,
                "error": "this machine does not serve projected folders",
                "error_code": "projection.unavailable",
            });
            if let Ok(mut bytes) = serde_json::to_vec(&line) {
                bytes.push(b'\n');
                let _ = (&stream).write_all(&bytes);
            }
        } else {
            super::projection_away::install(mux);
            cmux_tui_core::projection::serve(&stream, first, leftover, &roots);
        }
    }
    super::disconnect_client(mux, client, false);
    mux.unbind_conversation_principal(client);
    writer.close();
    let _ = stream.shutdown(std::net::Shutdown::Both);
    control.close();
}

/// Serves a `sync.live` dial ([`cmux_tui_core::live_sync::serve_io`]) as a registered remote client, as
/// [`serve_projection`] does a projection: a kick, a revocation or the entry's shutdown closes
/// it. One follower per root outlives the dial, so a reconnect resumes from its synced copy.
fn serve_sync_live(
    mux: &Arc<Mux>,
    peer: &RemotePeer,
    service: Option<&FsService>,
    first: &str,
    leftover: Vec<u8>,
    stream: UnixStream,
) {
    let (Ok(control), Ok(closer), Ok(reader)) =
        (stream.try_clone(), stream.try_clone(), stream.try_clone())
    else {
        return;
    };
    let control = SinkControl::unix(Box::new(control));
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new_with_render_service(
        QueuedSink { outbound: outbound.clone(), control: Some(control.clone()) },
        Arc::new(RenderService::new()),
    );
    let watcher = std::thread::Builder::new().name("mux-sync-live-close".into()).spawn(move || {
        while outbound.recv().is_some() {}
        let _ = closer.shutdown(std::net::Shutdown::Both);
    });
    if watcher.is_err() {
        return;
    }
    let client = mux.control_clients().register(ClientTransport::Remote, writer.clone());
    let bound = writer.is_open() && mux.bind_remote_peer(client, peer).is_ok();
    if bound {
        let roots = live_roots(service);
        if roots.is_empty() {
            cmux_tui_core::live_sync::refuse(
                &stream,
                first,
                "sync.unavailable",
                "this machine does not serve live folder sync",
            );
        } else {
            let _ = stream.set_read_timeout(None);
            let _ = stream.set_write_timeout(Some(Duration::from_secs(60)));
            let reader = std::io::Cursor::new(leftover).chain(reader);
            let close = || {
                let _ = stream.shutdown(std::net::Shutdown::Both);
            };
            cmux_tui_core::live_sync::serve_io(reader, &stream, close, first, &roots);
        }
    }
    super::disconnect_client(mux, client, false);
    mux.unbind_conversation_principal(client);
    writer.close();
    let _ = stream.shutdown(std::net::Shutdown::Both);
    control.close();
}

/// The file roots a `sync.live` dial may sync under (none: this daemon serves no files).
fn live_roots(service: Option<&FsService>) -> Vec<std::path::PathBuf> {
    service
        .map(|service| {
            service.roots().canonical_paths().map(std::path::Path::to_path_buf).collect()
        })
        .unwrap_or_default()
}

/// Serves a `sync.live` dial that arrived on a line connection of the local socket (the Cloud
/// carrier's `mux-control` stream, as [`serve_local_projection`]): only a connection a data
/// frame may use ([`native_dial_admits`]: no stamp, or the owner's) is served. Returns when the
/// Mac closes the dial or it idles out.
#[cfg(unix)]
pub(super) fn serve_local_sync_live(
    mux: &Arc<Mux>,
    client: u64,
    first: &str,
    leftover: Vec<u8>,
    stream: Box<dyn transport::Stream>,
) {
    let kind = {
        let state =
            mux.control_clients().state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        state.clients.get(&client).map(|record| record.native_vm_kind)
    };
    let service = cmux_tui_core::fs_ops::installed();
    let allowed = transport_allows_fs(mux, client)
        && kind.is_some_and(|kind| native_dial_admits(kind, first));
    let roots = live_roots(service);
    let refusal = if !allowed {
        Some(("sync.denied", "this connection may not sync a folder"))
    } else if roots.is_empty() {
        Some(("sync.unavailable", "this machine does not serve live folder sync"))
    } else {
        None
    };
    if let Some((code, message)) = refusal {
        let mut stream = stream;
        cmux_tui_core::live_sync::refuse(&mut stream, first, code, message);
        return;
    }
    let _ = stream.set_read_timeout(None);
    let _ = stream.set_write_timeout(Some(Duration::from_secs(60)));
    let (Ok(writer), Ok(closer)) = (stream.try_clone_box(), stream.try_clone_box()) else { return };
    let reader = std::io::Cursor::new(leftover).chain(stream);
    let close = move || {
        let _ = closer.shutdown(std::net::Shutdown::Both);
    };
    cmux_tui_core::live_sync::serve_io(reader, writer, close, first, &roots);
}

/// Serves a projection's dial that arrived on a line connection of the local socket: the Cloud
/// carrier opens each connection of the Mac as a `mux-control` stream to this socket (after its
/// `carrier-role` stamp), so a dial whose line is `projection.serve` comes here, not to the
/// remote entry. Its manifest and the Mac's answers follow raw, as on the remote entry. Only a
/// connection a data frame may use ([`native_dial_admits`]: no stamp, or the owner's) is
/// served; it stays registered as the line connection's client while it is served, so a kick
/// closes it. Returns when the Mac closes the dial.
#[cfg(unix)]
pub(super) fn serve_local_projection(
    mux: &Arc<Mux>,
    client: u64,
    first: &str,
    leftover: Vec<u8>,
    stream: Box<dyn transport::Stream>,
) {
    let kind = {
        let state =
            mux.control_clients().state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        state.clients.get(&client).map(|record| record.native_vm_kind)
    };
    // The service once, before the check (see `try_handle`).
    let service = cmux_tui_core::fs_ops::installed();
    let allowed = transport_allows_fs(mux, client)
        && kind.is_some_and(|kind| native_dial_admits(kind, first));
    let roots: Vec<std::path::PathBuf> = service
        .map(|service| {
            service.roots().canonical_paths().map(std::path::Path::to_path_buf).collect()
        })
        .unwrap_or_default();
    let refusal = if !allowed {
        Some(("projection.denied", "this connection may not project a folder"))
    } else if roots.is_empty() || cmux_tui_core::projection::advertised().is_empty() {
        Some(("projection.unavailable", "this machine does not serve projected folders"))
    } else {
        None
    };
    if let Some((code, message)) = refusal {
        let id = serde_json::from_str::<Value>(first)
            .ok()
            .and_then(|value| value.get("id").cloned())
            .unwrap_or(Value::Null);
        let line = serde_json::json!({"id": id, "ok": false, "error": message, "error_code": code});
        if let Ok(mut bytes) = serde_json::to_vec(&line) {
            bytes.push(b'\n');
            let mut stream = stream;
            let _ = stream.write_all(&bytes);
            let _ = stream.flush();
        }
        return;
    }
    let _ = stream.set_read_timeout(None);
    let _ = stream.set_write_timeout(Some(Duration::from_secs(60)));
    let Ok(writer) = stream.try_clone_box() else { return };
    super::projection_away::install(mux);
    cmux_tui_core::projection::serve_io(stream, writer, first, leftover, &roots);
}

/// Closes every remote client (line dials and byte streams): the entry is
/// shutting down, so their sockets are shut down and their transfers end.
pub(super) fn close_remote_clients(mux: &Arc<Mux>) {
    let remote: Vec<u64> = {
        // Safety: this list only closes streams; a stale id closes nothing.
        let state =
            mux.control_clients().state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        state
            .clients
            .iter()
            .filter(|(_, record)| matches!(record.transport, ClientTransport::Remote))
            .map(|(client, _)| *client)
            .collect()
    };
    for client in remote {
        super::disconnect_client(mux, client, false);
    }
}

/// A stream whose first bytes were already read: they are replayed before
/// the socket. Its clones (the line connection's write half) never read.
struct Prefixed {
    prefix: Vec<u8>,
    at: usize,
    inner: UnixStream,
}

impl Read for Prefixed {
    fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        if let Some(rest) = self.prefix.get(self.at..).filter(|rest| !rest.is_empty()) {
            let count = buffer.len().min(rest.len());
            for (slot, byte) in buffer.iter_mut().zip(rest) {
                *slot = *byte;
            }
            self.at += count;
            return Ok(count);
        }
        self.inner.read(buffer)
    }
}

impl Write for Prefixed {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.inner.write(bytes)
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.inner.flush()
    }
}

impl transport::Stream for Prefixed {
    fn try_clone_box(&self) -> std::io::Result<Box<dyn transport::Stream>> {
        Ok(Box::new(self.inner.try_clone()?))
    }

    fn set_read_timeout(&self, timeout: Option<Duration>) -> std::io::Result<()> {
        self.inner.set_read_timeout(timeout)
    }

    fn set_write_timeout(&self, timeout: Option<Duration>) -> std::io::Result<()> {
        self.inner.set_write_timeout(timeout)
    }

    fn shutdown(&self, how: std::net::Shutdown) -> std::io::Result<()> {
        self.inner.shutdown(how)
    }

    /// The replayed bytes are readable at once; then the socket's wait.
    fn wait_readable(&self, waiter: &mut transport::ReadWaiter) -> std::io::Result<()> {
        if self.at < self.prefix.len() {
            return Ok(());
        }
        transport::Stream::wait_readable(&self.inner, waiter)
    }
}

/// Tests: the remote entry's stream, `prefix` replayed before `inner`.
#[cfg(test)]
pub(super) fn prefixed_for_test(prefix: Vec<u8>, inner: UnixStream) -> Box<dyn transport::Stream> {
    Box::new(Prefixed { prefix, at: 0, inner })
}

#[cfg(test)]
#[path = "fs_wire_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "fs_stream_tests.rs"]
mod stream_tests;

#[cfg(test)]
#[path = "fs_wire_live_sync_tests.rs"]
mod live_sync_tests;
