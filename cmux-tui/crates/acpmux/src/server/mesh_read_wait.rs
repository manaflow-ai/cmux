//! A wait (`_acpmux/wait`) on a chat only the mesh hub reaches, carried as reads.
//!
//! Before this the hub carried no wait, so a caller waiting for a far turn asked `last` or
//! `info` again and again, each a full hub round trip, with sleeps between. Leo: "offloading
//! anything instantly to our cloud and back".
//!
//! Now a wait goes across like any read and the far daemon holds it until the chat matches, so
//! the answer comes back one hub round trip after the turn ends. A read holds a relay slot and
//! the hub's receipt, so the far side holds one wait at most [`SLICE`]: under the receiver's
//! read bound (45 s, `RelayOptions::read_bound`) and one receipt long-poll (`ANSWER_WAIT`).
//! The asker sends slice after slice until its own `timeoutMs`, or for as long as it waits
//! when it named none.

use super::*;

/// The params of a wait that go across. The session is the target's (`sessions` is set to it
/// there); `afterSeq` is the target's whatever key the caller named it by.
pub(super) const CROSSING: &[&str] = &["until", "all", "afterSeq", "turnEnded", "timeoutMs"];

/// The longest the far daemon holds one wait.
// timeout: one slice of a hub wait; the asker sends the next until its own deadline.
pub(crate) const SLICE: Duration = Duration::from_secs(20);

/// The one chat a wait names, else `None` (a wait on several chats, or on every running one,
/// runs here on the listed rows as before).
pub(super) fn key(params: &Value) -> Option<&str> {
    match params.get("sessions").and_then(Value::as_array).map(Vec::as_slice) {
        Some([only]) => only.as_str(),
        Some(_) => None,
        None => params.get("sessionId").and_then(Value::as_str),
    }
}

/// The receiving side: the wait is on this session, keyed by its id, for at most [`SLICE`].
pub(super) fn receive(params: &mut Value, session: &str) {
    set(params, "sessions", json!([session]));
    let asked = params.get("timeoutMs").and_then(Value::as_u64);
    set(params, "timeoutMs", json!(slice_ms(asked)));
    // One chat is waited on, so whatever key the asker named it by is this one.
    if let Some(seq) = params
        .get("afterSeq")
        .and_then(Value::as_object)
        .and_then(|after| after.values().find_map(Value::as_u64))
    {
        set(params, "afterSeq", json!({session: seq}));
    }
}

/// The longest a slice may hold, of `asked` ms (none asked: a whole slice).
pub(super) fn slice_ms(asked: Option<u64>) -> u64 {
    let most = u64::try_from(SLICE.as_millis()).unwrap_or(u64::MAX);
    asked.map_or(most, |ms| ms.min(most))
}

/// Sets `key` on an object `params`; anything else is left as it is (a read's params are an
/// object, `read` builds them so).
fn set(params: &mut Value, key: &str, value: Value) {
    if let Some(object) = params.as_object_mut() {
        object.insert(key.to_owned(), value);
    }
}

/// Whether `e` is a far build's refusal of a wait it does not take.
fn unsupported(e: &RpcError) -> bool {
    e.message.starts_with("mesh.read_unsupported")
}

/// Waits through the hub in slices until the chat matches or the caller's `timeoutMs` passes.
/// `None` when the far build carries no wait.
pub(super) async fn slices(
    mesh: &dyn crate::mesh::MeshHub,
    host: &str,
    rest: &str,
    key: &str,
    params: &Value,
) -> Option<Result<Value, RpcError>> {
    let started = tokio::time::Instant::now();
    let total = params.get("timeoutMs").and_then(Value::as_u64).map(Duration::from_millis);
    let mut asked = params.clone();
    // The caller's `afterSeq` is keyed by its own name for the chat; the far side rekeys it.
    if let Some(seq) = params.pointer("/afterSeq").and_then(Value::as_object).and_then(|after| {
        after.get(key).or_else(|| after.get(rest)).or_else(|| after.values().next())
    }) {
        set(&mut asked, "afterSeq", json!({rest: seq}));
    }
    loop {
        let left = total.map(|t| t.saturating_sub(started.elapsed()));
        let slice = slice_ms(left.map(|l| u64::try_from(l.as_millis()).unwrap_or(u64::MAX)));
        set(&mut asked, "timeoutMs", json!(slice));
        let reply = match read(mesh, host, rest, method::MUX_WAIT, &asked).await {
            Err(e) if unsupported(&e) => return None,
            other => other,
        };
        let again = reply.as_ref().is_ok_and(|r| r.get("timedOut") == Some(&json!(true)))
            && left.is_none_or(|l| l > Duration::from_millis(slice));
        if !again {
            return Some(reply);
        }
    }
}

/// Keep a forward event page on the holder until its cursor has something to read.
/// Subscribe first so a record appended during the cursor check wakes this read.
pub(super) async fn after_event(
    hub: &Hub,
    session: &crate::hub::Session,
    after: u64,
    asked_ms: u64,
) {
    let mut events = hub.subscribe();
    let newer = async {
        while session.read_meta(|meta| meta.last_seq) <= after {
            loop {
                match events.recv().await {
                    Ok(event) if event.session_id == session.id && event.record.seq > after => {
                        return;
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => return,
                    // After lag the cursor check reads the newest sequence from the session.
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => break,
                    Ok(_) => {}
                }
            }
        }
    };
    let _ = tokio::time::timeout(Duration::from_millis(slice_ms(Some(asked_ms))), newer).await;
}
