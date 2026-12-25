//! The `_acpmux/permission_pending` notifications a connection gets: a
//! prompt of this daemon's session, or a peer's (`hub/person.rs` (c)).

use super::*;
use crate::no_panic::JsonExt;
use crate::store::EventRecord;

/// Whether [`redact_message_hosts`] would change `v`, without copying it: a peer link checks
/// every message it sends, and nearly none carry a sender host.
pub fn has_message_hosts(v: &Value) -> bool {
    match v {
        Value::Array(items) => items.iter().any(has_message_hosts),
        Value::Object(map) => {
            let has_host = |sender: Option<&Value>| {
                sender.and_then(Value::as_object).is_some_and(|s| s.contains_key("host"))
            };
            (map.get("kind").and_then(Value::as_str) == Some("_acpmux/message")
                && has_host(map.get("msg").and_then(|msg| msg.get("sender"))))
                || (map.get("messageId").is_some() && has_host(map.get("sender")))
                || map.values().any(has_message_hosts)
        }
        _ => false,
    }
}

/// A peer may receive message records, but never the sender host attached by the owning daemon.
/// This is shared by live notifications, replay and event-page responses.
pub fn redact_message_hosts(v: &mut Value) -> bool {
    let mut changed = false;
    match v {
        Value::Array(items) => {
            for item in items {
                changed |= redact_message_hosts(item);
            }
        }
        Value::Object(map) => {
            if map.get("kind").and_then(Value::as_str) == Some("_acpmux/message")
                && let Some(sender) = map
                    .get_mut("msg")
                    .and_then(|msg| msg.get_mut("sender"))
                    .and_then(Value::as_object_mut)
            {
                changed |= sender.remove("host").is_some();
            }
            if map.get("messageId").is_some()
                && map.get("sender").is_some()
                && let Some(sender) = map.get_mut("sender").and_then(Value::as_object_mut)
            {
                changed |= sender.remove("host").is_some();
            }
            for child in map.values_mut() {
                changed |= redact_message_hosts(child);
            }
        }
        _ => {}
    }
    changed
}

/// The `_acpmux/permission_pending` notification. The record's
/// `decisionNonce` and `personInstance` (the daemon run that asks, also for a
/// peer's session) are what a relayed allow's decision proof covers
/// (`hub/person.rs`, cx-0q7o). `macLocked`, for this daemon's own session only (`local`), says
/// this Mac's screen was locked when it was sent:
/// nobody can answer the Mac's own prompt, so the request waits for the person (their phone or
/// the unlocked Mac), and nothing answers it for them (design/lock-bridge.md, item 3). A peer's
/// session runs on another Mac, whose lock this daemon cannot read, so it gets no `macLocked`.
pub(super) fn permission_pending(
    session_id: &str,
    rec: &EventRecord,
    via: &str,
    local: bool,
) -> Value {
    let mut p = rec.msg.clone();
    p.set("sessionId", Value::String(session_id.to_owned()));
    p.set("seq", json!(rec.seq));
    p.set("via", Value::String(via.to_owned()));
    if local {
        p.set("macLocked", Value::Bool(crate::mac_lock::locked()));
    }
    p
}

/// A peer's `_acpmux/permission_pending` for a watcher of this daemon that
/// did not attach the session (`hub/person.rs` (c)): the peer's own
/// notification (its `decisionNonce` and `personInstance` included), for the
/// session it was checked for (`hub/peers.rs`), with which peer asks and the
/// session's id as this daemon's list row names it (`qualifiedSessionId`).
pub(super) fn peer_permission_pending(
    session_id: &str,
    rec: &EventRecord,
    remote: &crate::hub::RemoteRef,
) -> Value {
    let mut p = rec.msg.clone();
    p.set("sessionId", Value::String(session_id.to_owned()));
    p.set("qualifiedSessionId", Value::String(remote.qualified_id(session_id)));
    p.set("peer", Value::String(remote.peer.clone()));
    p.set("via", Value::String("peer".into()));
    p
}

/// A record as `_acpmux/event` sends it.
/// A prompt record whose images predate their kept size gets it here (`hub/image_size.rs`), so
/// every view draws each image at its final shape from the first frame.
pub fn event_value(session_id: &str, rec: &EventRecord) -> Value {
    let mut msg = rec.msg.clone();
    crate::hub::image_size::fill_record_sizes(&rec.kind, &mut msg);
    json!({
        "sessionId": session_id,
        "seq": rec.seq,
        "at": rec.at,
        "dir": rec.dir,
        "kind": rec.kind,
        "msg": msg,
    })
}

/// Serializes one local `_acpmux/event` JSON-RPC notification line directly from `rec` without
/// cloning `rec.msg` (except when missing image dimensions must be filled in) or building an
/// intermediate `Value` tree. Returns `None` when the line exceeds `MAX_MESSAGE_BYTES`.
pub(super) fn event_notification_line(session_id: &str, rec: &EventRecord) -> Option<String> {
    #[derive(serde::Serialize)]
    #[serde(rename_all = "camelCase")]
    struct BorrowedEvent<'a> {
        session_id: &'a str,
        seq: u64,
        at: u64,
        dir: &'a str,
        kind: &'a str,
        msg: &'a Value,
    }
    #[derive(serde::Serialize)]
    struct EventNotice<'a> {
        jsonrpc: &'static str,
        method: &'static str,
        params: BorrowedEvent<'a>,
    }
    let filled = crate::hub::image_size::needs_record_sizes(&rec.kind, &rec.msg).then(|| {
        let mut msg = rec.msg.clone();
        crate::hub::image_size::fill_record_sizes(&rec.kind, &mut msg);
        msg
    });
    let msg = filled.as_ref().unwrap_or(&rec.msg);
    let notice = EventNotice {
        jsonrpc: "2.0",
        method: crate::rpc::method::MUX_EVENT,
        params: BorrowedEvent {
            session_id,
            seq: rec.seq,
            at: rec.at,
            dir: &rec.dir,
            kind: &rec.kind,
            msg,
        },
    };
    write_capped_json_line(&notice, crate::rpc::MAX_MESSAGE_BYTES)
}

/// Serializes `value` as a single newline-terminated JSON line when it fits within `cap` bytes,
/// refusing as soon as a write would pass `cap`.
fn write_capped_json_line<T: serde::Serialize>(value: &T, cap: usize) -> Option<String> {
    struct Capped {
        buf: Vec<u8>,
        cap: usize,
    }
    impl std::io::Write for Capped {
        fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
            if self.buf.len().saturating_add(data.len()) > self.cap {
                return Err(std::io::Error::other("past the cap"));
            }
            self.buf.extend_from_slice(data);
            Ok(data.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    // One byte of the cap is the newline.
    let mut out = Capped { buf: Vec::with_capacity(256.min(cap)), cap: cap.saturating_sub(1) };
    serde_json::to_writer(&mut out, value).ok()?;
    out.buf.push(b'\n');
    let slack = out.buf.capacity() - out.buf.len();
    if slack > 4096 && slack > out.buf.len() / 8 {
        out.buf.shrink_to_fit();
    }
    String::from_utf8(out.buf).ok()
}

/// [`event_value`] that takes the record, so its message moves instead of being copied.
pub fn into_event_value(session_id: &str, mut rec: EventRecord) -> Value {
    crate::hub::image_size::fill_record_sizes(&rec.kind, &mut rec.msg);
    json!({
        "sessionId": session_id,
        "seq": rec.seq,
        "at": rec.at,
        "dir": rec.dir,
        "kind": rec.kind,
        "msg": rec.msg,
    })
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "pending_tests.rs"]
mod tests;
