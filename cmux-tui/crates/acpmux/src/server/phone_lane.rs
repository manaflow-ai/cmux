//! A paired phone's daemon lane (T45). The Mac's mobile host splices a phone to cmux-tui's
//! socket (its `daemon` service), and cmux-tui runs the phone's agent verbs (`agent-session-*`,
//! `mobile-chat-send`) on links of its own to this daemon's unix socket. Such a link names the
//! phone on its first line, `_acpmux/phone_lane {device}`: the phone's link id, which the mobile
//! host stamped on cmux-tui's connection before any line of the phone's, so the phone cannot name
//! another. The rest of the connection is then served by that phone's own pairing record (the name
//! the Mac app issues its credential under, `pairing::phone_record_name`), as the phone's own
//! credential is on the WebSocket listener (`pairing.rs` `origin_of`):
//!
//! - Full access on (a phone's default): as the unix socket, the Mac app's own rights, unchanged;
//! - Full access off: as the Web under the phone's id, held to every Web rule (asking modes, Web
//!   folder roots, no folder trust answer), and the owner's phone for D13;
//! - removed (its record revoked): refused (`device.revoked`), and the connection ends;
//! - no record yet (the Mac app has not issued it one): refused with a reason to try again
//!   (`device.pending`, `retryable`), never served under other rules meanwhile, which a chat it
//!   started then would keep once the record came.
//!
//! The answer says which (`{origin, fullAccess}`). A change of that (the person's switch, a
//! removal) ends the connection, and refuses each request and Stop read
//! before it ended (`pairing::device_refusal`); cmux-tui connects again and is served by the new
//! state. A new
//! credential alone (the Mac app's at each launch, which keeps the setting) is no change
//! (`PhoneLane::served_as`): an off lane keeps naming the id it was served under, which
//! `Pairing::current_phone` reads as the phone's record now.
//! A link that names no phone is the unix socket's, as before.

use super::{
    INBOUND_LINES, Limits, MAX_LINE_BYTES, SMALL_LINE_BYTES, read_lines_inner, write_lines_fenced,
};
use crate::hub::Hub;
use crate::pairing::PhoneLane;
use crate::rpc::{Message, RpcError};
use crate::server::{ConnAuth, Origin, Transport, serve_connection_from};
use serde_json::{Value, json};
use std::sync::Arc;
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt};
use tokio::sync::{mpsc, oneshot};

/// The first line that names the phone (not a dispatcher method: on any later line, or on any
/// other connection, it is unknown).
pub(super) const METHOD: &str = "_acpmux/phone_lane";

/// The longest phone id a lane may name: the most of it the phone's pairing name keeps
/// (`pairing::phone_record_name`).
const MAX_DEVICE_BYTES: usize = 74;

/// Whether `device` is a phone id as the link gives it (a UUID): ASCII letters, digits and `-`,
/// at most [`MAX_DEVICE_BYTES`]. Only such an id has one pairing name, the one the Mac app
/// issues the phone's credential under; any other id names no lane.
fn canonical_device(device: &str) -> bool {
    (1..=MAX_DEVICE_BYTES).contains(&device.len())
        && device.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

/// How long the lane's end waits for its own tasks (each already aborted or done).
const CLOSE_WITHIN: std::time::Duration = std::time::Duration::from_secs(1);

/// The socket's other end (cmux-tui), as the socket read it: a lane served as the socket keeps it.
#[derive(Clone, Copy)]
pub(super) struct Caller {
    pub(super) peer: Option<cmux_link::app_caller::PeerToken>,
    pub(super) socket_peer: crate::sender_harness::SocketPeer,
}

/// A `_acpmux/phone_lane` request: its id and params.
pub(super) fn request(line: &str) -> Option<(Value, Value)> {
    if !line.contains(METHOD) {
        return None;
    }
    let Message::Request { id, method, params } = Message::parse(line).ok()? else {
        return None;
    };
    (method == METHOD).then(|| (id, params.unwrap_or(Value::Null)))
}

/// How a lane in `lane`'s state is served: its origin, proof and the device it names to the rules;
/// or why it is not.
fn served(lane: &PhoneLane) -> Result<(Origin, ConnAuth, Option<String>), RpcError> {
    match lane {
        PhoneLane::Phone { full_access: true, .. } => {
            Ok((Origin::Local, ConnAuth::LocalSocket, None))
        }
        PhoneLane::Phone { id, full_access: false } => {
            Ok((Origin::Web, ConnAuth::Device, Some(id.clone())))
        }
        PhoneLane::Unpaired => Err(super::super::pairing::pending_phone()),
        PhoneLane::Removed => Err(super::super::pairing::removed_phone()),
    }
}

/// Answers the lane's first line on `writer`, then serves the rest of the connection (`reader`)
/// as the phone's record says, until the client hangs up or that state changes.
pub(super) async fn serve<R, W>(
    hub: Arc<Hub>,
    caller: Caller,
    id: Value,
    params: Value,
    reader: R,
    mut writer: W,
) where
    R: AsyncRead + Unpin + Send + 'static,
    W: AsyncWrite + Unpin + Send + 'static,
{
    let device = params.get("device").and_then(Value::as_str).filter(|d| canonical_device(d));
    let Some(device) = device else {
        let error = RpcError::invalid_params(
            "_acpmux/phone_lane takes {device}, the phone's id: ASCII letters, digits and -, at most 74",
        )
        .with_data(json!({"reason": "device.invalid"}));
        let _ = writer.write_all(Message::err(id, error).to_line().as_bytes()).await;
        return;
    };
    let name = crate::pairing::phone_record_name(device);
    let lane = hub.pairing.phone_lane(&name);
    let (origin, auth, served_device) = match served(&lane) {
        Ok(served) => served,
        Err(refusal) => {
            let removed = lane == PhoneLane::Removed;
            tracing::info!(removed, "refused a phone's daemon lane");
            let _ = writer.write_all(Message::err(id, refusal).to_line().as_bytes()).await;
            return;
        }
    };
    let full_access = matches!(lane, PhoneLane::Phone { full_access: true, .. });
    let shown = if origin == Origin::Local { "local" } else { "web" };
    let answer = json!({"origin": shown, "fullAccess": full_access});
    if writer.write_all(Message::ok(id, answer).to_line().as_bytes()).await.is_err() {
        return;
    }
    let (in_tx, in_rx) = mpsc::channel::<String>(INBOUND_LINES);
    let (out_tx, out_rx) = mpsc::channel::<String>(4096);
    let (last_tx, last_rx) = oneshot::channel();
    let limits = Limits { line: MAX_LINE_BYTES, small: SMALL_LINE_BYTES };
    // The lane's own tasks, ended with it and, at the latest, with the hub.
    let scope = hub.scope.child("phone-lane");
    // No first-line take here: the lane is not a v2 upgrade or a pipe.
    let reader = scope.spawn_named("phone-lane-reader", async move {
        let piped = std::sync::atomic::AtomicBool::new(false);
        read_lines_inner(reader, in_tx, last_tx, limits, None, &piped, None, false).await;
    });
    let writer = scope.spawn_named("phone-lane-writer", async move {
        write_lines_fenced(writer, out_rx, last_rx, None).await;
    });
    let _open = match &lane {
        PhoneLane::Phone { id, .. } => Some(hub.pairing.opened(id)),
        _ => None,
    };
    // A change of the phone's state ends its read half, so the loop below returns.
    let ended = hub.pairing.lane_ended(&name, lane.clone());
    let pairing = hub.pairing.clone();
    let read_half = reader.abort_handle();
    // Served as the socket, it is the socket's caller; served as the Web, nobody's process.
    let (peer, socket_peer) = match origin {
        Origin::Local => (caller.peer, caller.socket_peer),
        _ => (None, crate::sender_harness::SocketPeer::Unknown),
    };
    let watcher = scope.spawn_named("phone-lane-watcher", async move {
        ended.await;
        tracing::info!("closing a phone's daemon lane: its access on this Mac changed");
        read_half.abort();
    });
    serve_connection_from(
        hub,
        in_rx,
        out_tx,
        origin,
        auth,
        peer,
        Transport::PhoneLane { name, served: lane, pairing },
        socket_peer,
        served_device,
        None,
        None,
        None,
        None,
        None,
    )
    .await;
    watcher.abort();
    reader.abort();
    let _ = writer.await;
    let _ = scope.close(CLOSE_WITHIN).await;
}
