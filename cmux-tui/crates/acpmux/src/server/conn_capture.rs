//! A take-over moves a connection whose client already said `initialize` with the state it
//! built (RFD 0082 path 3; Leo 2026-11-23: "we ought to have more graceful handoffs... and
//! fundamentally be able to reconnect ... faster"). `conn_handover.rs` moves the sockets that
//! hold no state; this moves the ones that hold a little: the client's `initialize` and the chats
//! it attached with a live stream. Anything else on the connection (a prompt in flight, a watch,
//! a follow, a method this does not know to be stateless) keeps it with the old daemon, which
//! ends it as before: its client is told `daemon.restarting` and redials.
//!
//! At the stop, [`capture`] runs in the connection's own loop once its reader parked:
//!
//! 1. The loop waits for the requests it read to be answered, and checks that the connection
//!    holds nothing this cannot carry ([`frame`]). Else the reader reads on and the connection
//!    ends as before.
//! 2. It stops its fan-out, so the stream cursor of each attached chat (the seq of the last
//!    record queued to the client) is final, and queues [`FENCE`](super::conn_handover::FENCE)
//!    behind everything queued. The writer that reaches the fence has written every record the
//!    cursors count and writes no more; the socket then goes to the next daemon with the frame.
//! 3. The next daemon replays the frame on the connection ([`replay`]): the same `initialize`,
//!    and one `_acpmux/attach` per chat from its cursor, as its client sent them. The replies are
//!    kept from the client ([`filter`]); the records of each page go out as the `_acpmux/event`
//!    notifications they would have been, then what the daemon queued meanwhile. So the client
//!    sees every record once, in order, and never an end of the connection.

use super::conn_handover::{FENCE, Movable};
use super::*;
use std::time::Duration;

/// How long [`capture`] waits for the connection's requests to be answered.
// timeout: a request still running then keeps its connection with the old daemon (refused).
const IDLE_WITHIN: Duration = Duration::from_millis(40);
/// How long it waits for its writer to reach the fence.
// timeout: past it the connection ends as it would have; the stop goes on.
const FENCE_WITHIN: Duration = Duration::from_millis(300);
/// How long the next daemon waits for its replay's replies.
// timeout: past it the connection ends and its client redials.
const REPLAY_WITHIN: Duration = Duration::from_secs(10);
/// Lines of its client's the next daemon holds while it replays.
const HELD_MAX: usize = 20_000;
/// Chats one connection's frame carries.
const SUBS_MAX: usize = 64;
/// The largest `initialize` a frame carries.
const HELLO_MAX: usize = 32 << 10;

/// Methods whose requests leave nothing on the connection but what the frame carries.
fn stateless(method: &str) -> bool {
    matches!(
        method,
        method::INITIALIZE
            | method::MUX_STATUS
            | method::MUX_ATTACH
            | method::MUX_DETACH
            | method::MUX_VIEW
            | method::MUX_EVENTS
            | method::MUX_REQUEST_STATE
    )
}

/// The connection read a request of `method`.
pub(super) fn note_request(
    conn: &Conn,
    id: &crate::rpc::Id,
    method: &str,
    params: Option<&mut Value>,
) {
    if let Transport::LocalStream { movable: Some(movable), .. } = &conn.transport {
        if !stateless(method) {
            // A prompt runs on in the next daemon, which answers it (`prompt_carry.rs`).
            if !super::prompt_carry::note(movable, id, method, params) {
                movable.taint();
            }
        } else if method == method::INITIALIZE {
            // Without the host's sender token (`sender_token.rs`), as the connection keeps it.
            movable.note_hello(params.map(|p| p.clone()).unwrap_or(Value::Null));
        }
    }
}

/// The frame of `conn`'s state, or None when it holds something a frame does not carry.
fn frame(conn: &Conn, movable: &Movable) -> Option<Value> {
    let hello = movable.hello()?;
    if movable.tainted()
        || hello.to_string().len() > HELLO_MAX
        || conn.origin != Origin::Local
        || !matches!(conn.auth, ConnAuth::LocalSocket)
        || !matches!(conn.transport, Transport::LocalStream { provisioner: false, .. })
        || conn.is_person()
        || conn.is_trigger()
        || conn.watch_all.load(Ordering::SeqCst)
        || conn.watch_tools.load(Ordering::SeqCst)
        || *conn.watch_inventory.lock().unwrap_or_else(|e| e.into_inner())
        || conn.hidden.page.load(Ordering::SeqCst)
        || conn.is_list_hidden()
        || conn.rows_left_out.load(Ordering::SeqCst) != 0
        || conn.follows.any()
        || !conn.created.lock().unwrap_or_else(|e| e.into_inner()).is_empty()
        || !conn.preparation_cancels.lock().unwrap_or_else(|e| e.into_inner()).is_empty()
        || conn
            .peer_leases
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .is_some_and(|l| !l.is_empty())
        || conn
            .ephemeral
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .is_some_and(|l| !l.is_empty())
    {
        return None;
    }
    let subs = conn.subs.lock().unwrap_or_else(|e| e.into_inner());
    if subs.len() > SUBS_MAX {
        return None;
    }
    let mut chats = Vec::with_capacity(subs.len());
    for (id, sub) in subs.iter() {
        let kinds = sub.filter.kinds_value();
        let plain_filter = crate::hub::EventFilter::parse(Some(&kinds)).ok()? == sub.filter;
        // An ACP client's chat (`session/update`, as `session/prompt` attaches it): only a daemon
        // that takes prompts reads it again so (`PARAM_PROMPTS`).
        let acp = !sub.event_stream;
        if (acp && !crate::daemon::listener_handover::takes_prompts())
            || !plain_filter
            || sub.remote
            || sub.remote_peer.is_some()
            || sub.rows.is_some()
            || sub.left_out != 0
        {
            return None;
        }
        let cursor = conn.stream_cursors.at(id)?;
        chats.push(json!({
            "id": id, "cursor": cursor, "kinds": kinds, "hidden": sub.hidden, "idle": sub.idle,
            "quiet": sub.quiet_hidden, "omitTb": sub.omit_time_breakdown, "acp": acp,
        }));
    }
    drop(subs);
    let prompts = super::prompt_carry::frame(conn, movable);
    let acp = chats.iter().any(|c| c.get("acp") == Some(&Value::Bool(true)));
    if prompts.is_empty() && !acp {
        return Some(json!({"v": 1, "hello": hello, "chats": chats}));
    }
    // Only a daemon that asked for them reads a frame with prompts or ACP chats (`PARAM_PROMPTS`).
    Some(json!({"v": 2, "hello": hello, "chats": chats, "prompts": prompts}))
}

/// The connection's reader parked: capture it for the next daemon. True: the connection is
/// captured and its loop ends here; false: refused, it serves on.
pub(super) async fn capture(
    conn: &Arc<Conn>,
    movable: &Movable,
    fan: &mut tokio::task::JoinHandle<()>,
    inbound: &mpsc::Receiver<String>,
) -> bool {
    if !movable.begin() {
        return false;
    }
    let until = tokio::time::Instant::now() + IDLE_WITHIN;
    while !(inbound.is_empty() && super::prompt_carry::settled(conn, movable)) {
        if tokio::time::Instant::now() >= until {
            eprintln!(
                "TRACE-B srv {}: capture refused: not idle in 40ms (inbound {} owed {} idle {})",
                std::process::id(),
                inbound.len(),
                conn.in_flight.owed(),
                conn.in_flight.is_idle()
            );
            movable.refuse();
            return false;
        }
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
    if frame(conn, movable).is_none() {
        eprintln!("TRACE-B srv {}: capture refused: no frame", std::process::id());
        movable.refuse();
        return false;
    }
    // No record is queued after this: each cursor is the last one the client is owed.
    fan.abort();
    let _ = (&mut *fan).await;
    let Some(state) = frame(conn, movable) else {
        movable.refuse();
        return true;
    };
    movable.keep_state(state);
    eprintln!(
        "TRACE-B srv {}: fence pushed, in flight {:?} owed {}",
        std::process::id(),
        conn.in_flight.states(),
        conn.in_flight.owed()
    );
    conn.raise_gate();
    conn.out.push(FENCE.to_owned());
    let until = tokio::time::Instant::now() + FENCE_WITHIN;
    while !movable.is_captured() && tokio::time::Instant::now() < until {
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
    if !movable.is_captured() {
        eprintln!("TRACE-B srv {}: fence not reached in 300ms", std::process::id());
    }
    true
}

/// What the next daemon feeds a restored connection.
pub(super) struct Replay {
    /// The requests, as lines the reader would have given.
    pub lines: Vec<String>,
    /// The ids of their replies, which [`filter`] keeps from the client.
    pub expect: Vec<String>,
}

const INIT_ID: &str = "cst1:init";

pub(super) fn replay(state: &Value) -> Option<Replay> {
    if !matches!(state.get("v")?.as_u64()?, 1 | 2) {
        return None;
    }
    let mut lines = vec![
        json!({"jsonrpc": "2.0", "id": INIT_ID, "method": method::INITIALIZE, "params": state.get("hello")?})
            .to_string(),
    ];
    let mut expect = vec![INIT_ID.to_owned()];
    for (n, chat) in state.get("chats")?.as_array()?.iter().enumerate() {
        let cursor = chat.get("cursor")?.as_u64()?;
        let flag = |key: &str| chat.get(key).and_then(Value::as_bool).unwrap_or(false);
        let id = format!("{}{n}:{cursor}", if flag("acp") { ACP_ATTACH } else { STREAM_ATTACH });
        let mut params = json!({
            "sessionId": chat.get("id")?,
            "eventStream": !flag("acp"),
            "visible": !flag("hidden"),
            "quietHidden": flag("quiet"),
            "attending": !flag("idle"),
            "omitTimeBreakdown": flag("omitTb"),
            "afterSeq": cursor,
            "waitLogs": false,
            "limit": 2000,
        });
        if let (Some(kinds), Some(obj)) =
            (chat.get("kinds").filter(|k| !k.is_null()), params.as_object_mut())
        {
            obj.insert("kinds".into(), kinds.clone());
        }
        lines.push(
            json!({"jsonrpc": "2.0", "id": id, "method": method::MUX_ATTACH, "params": params})
                .to_string(),
        );
        expect.push(id);
    }
    // Not expected: their answers are the client's own.
    lines.extend(super::prompt_carry::replay(state)?);
    Some(Replay { lines, expect })
}

/// The replay's attach of an event-stream chat, and of an ACP client's (its id's prefix).
const STREAM_ATTACH: &str = "cst1:att:";
const ACP_ATTACH: &str = "cst1:acp:";

/// Whether `line` is a live `_acpmux/event` or `session/update` the replay's pages already
/// carried.
fn repeated(line: &str, through: &HashMap<String, u64>) -> bool {
    if through.is_empty()
        || !(line.contains(method::MUX_EVENT) || line.contains(method::SESSION_UPDATE))
    {
        return false;
    }
    let Ok(note) = serde_json::from_str::<Value>(line.trim()) else {
        return false;
    };
    let params = note.get("params");
    let seq = match note.get("method").and_then(Value::as_str) {
        Some(m) if m == method::MUX_EVENT => params.and_then(|p| p.get("seq")),
        Some(m) if m == method::SESSION_UPDATE => params
            .and_then(|p| p.get("_meta"))
            .and_then(|m| m.get("acpmux"))
            .and_then(|m| m.get("seq")),
        _ => return false,
    };
    let chat = params.and_then(|p| p.get("sessionId")).and_then(Value::as_str);
    let seq = seq.and_then(Value::as_u64);
    matches!((chat.and_then(|c| through.get(c)), seq), (Some(at), Some(seq)) if seq <= *at)
}

/// A page record as the `session/update` an ACP client hears it live (`delivery.rs`), or none
/// when it hears no such record.
fn acp_update(event: &Value) -> Option<String> {
    let kind = event.get("kind").and_then(Value::as_str)?;
    let msg = event.get("msg")?;
    if event.get("dir").and_then(Value::as_str) != Some("in")
        || kind.ends_with(".replay")
        || msg.get("method").and_then(Value::as_str) != Some(method::SESSION_UPDATE)
    {
        return None;
    }
    let mut params = msg.get("params").cloned().unwrap_or_else(|| json!({}));
    params.as_object_mut()?.insert("sessionId".into(), event.get("sessionId")?.clone());
    crate::hub::merge_mux_meta(
        &mut params,
        json!({"seq": event.get("seq")?, "at": event.get("at")?, "kind": kind}),
    );
    Some(Message::notification(method::SESSION_UPDATE, params).to_line())
}

// Compact JSON-RPC lines start with '{'. Use JSON whitespace so the durable gate can
// still parse the reply (e.g. to replace it with a disk-full error). Only the server
// marks a status reply, while it knows the method, never by inspecting a client's id.
const STATUS: char = '\t';

pub(super) fn mark_status(
    transport: &Transport,
    reply_to: Option<&str>,
    msg: &Message,
    mut line: String,
) -> String {
    if reply_to == Some(method::MUX_STATUS) {
        eprintln!(
            "TRACE-B srv {}: status reply queued {}",
            std::process::id(),
            &line[..line.len().min(60)]
        );
    }
    if reply_to == Some(method::MUX_STATUS)
        && matches!(msg, Message::Response { .. })
        && matches!(transport, Transport::LocalStream { filtered: true, .. })
    {
        line.insert(0, STATUS);
    }
    line
}

/// A sender in front of `out`, for a restored connection: the replies to its replay never reach
/// the client; the records of each attach page go out as notifications once every reply is in,
/// then what the connection queued meanwhile, then everything as it comes. A reply that is an
/// error or has more pages ends the connection (its client redials as it does at any end).
pub(super) fn filter(
    mut waiting: Vec<String>,
    out: mpsc::Sender<String>,
) -> (mpsc::Sender<String>, impl std::future::Future<Output = ()> + Send + 'static) {
    let (tx, mut rx) = mpsc::channel::<String>(4096);
    let task = async move {
        let mut ready: Vec<String> = Vec::new();
        // The highest record of each chat the replay's pages carry: a live record at or below
        // it was in a page, and goes no second time.
        let mut through: HashMap<String, u64> = HashMap::new();
        let mut held: Vec<String> = Vec::new();
        let until = tokio::time::Instant::now() + REPLAY_WITHIN;
        let began = std::time::Instant::now();
        while !waiting.is_empty() {
            let Ok(Some(mut line)) = tokio::time::timeout_at(until, rx.recv()).await else {
                eprintln!("TRACE-B srv {}: filter ended waiting {waiting:?}", std::process::id());
                return;
            };
            // Daemon status has no stream position. An attach can wait on host adoption
            // while the client already needs to know which daemon owns its socket.
            if line.starts_with(STATUS) {
                eprintln!(
                    "TRACE-B srv {}: status passes the replay at {:?}, waiting {waiting:?}",
                    std::process::id(),
                    began.elapsed()
                );
                line.remove(0);
                if out.send(line).await.is_err() {
                    return;
                }
                continue;
            }
            if !line.contains("\"cst1:") {
                if line.contains("\"result\"") || line.contains("\"error\"") {
                    eprintln!(
                        "TRACE-B srv {}: filter holds a reply {}",
                        std::process::id(),
                        &line[..line.len().min(160)]
                    );
                }
                if held.len() >= HELD_MAX {
                    return;
                }
                held.push(line);
                continue;
            }
            let Ok(reply) = serde_json::from_str::<Value>(line.trim()) else {
                held.push(line);
                continue;
            };
            let Some(id) = reply.get("id").and_then(Value::as_str).map(str::to_owned) else {
                held.push(line);
                continue;
            };
            let Some(at) = waiting.iter().position(|w| *w == id) else {
                held.push(line);
                continue;
            };
            waiting.swap_remove(at);
            let Some(result) = reply.get("result").filter(|_| reply.get("error").is_none()) else {
                tracing::warn!(id, "a restored connection's replay was refused; ending it");
                return;
            };
            if id == INIT_ID {
                continue;
            }
            if result.get("hasMore").and_then(Value::as_bool) != Some(false) {
                eprintln!("TRACE-B srv {}: filter ended: hasMore", std::process::id());
                return;
            }
            let acp = id.starts_with(ACP_ATTACH);
            let mut prev = id.rsplit(':').next().and_then(|c| c.parse::<u64>().ok()).unwrap_or(0);
            for mut event in
                result.get("events").and_then(Value::as_array).cloned().unwrap_or_default()
            {
                let seq = event.get("seq").and_then(Value::as_u64).unwrap_or(0);
                if acp {
                    // As `delivery.rs` sends an ACP client the agent's updates, and nothing else.
                    if let Some(chat) = event.get("sessionId").and_then(Value::as_str) {
                        let at = through.entry(chat.to_owned()).or_default();
                        *at = (*at).max(seq);
                    }
                    if let Some(update) = acp_update(&event) {
                        ready.push(update);
                    }
                    continue;
                }
                if let (true, Some(obj)) = (prev > 0, event.as_object_mut()) {
                    obj.insert("prev".into(), json!(prev));
                }
                prev = seq;
                if let Some(chat) = event.get("sessionId").and_then(Value::as_str) {
                    let at = through.entry(chat.to_owned()).or_default();
                    *at = (*at).max(seq);
                }
                ready.push(Message::notification(method::MUX_EVENT, event).to_line());
            }
        }
        eprintln!(
            "TRACE-B srv {}: replay done at {:?}, held {}",
            std::process::id(),
            began.elapsed(),
            held.len()
        );
        for line in ready.into_iter().chain(held.into_iter().filter(|l| !repeated(l, &through))) {
            if out.send(line).await.is_err() {
                return;
            }
        }
        while let Some(mut line) = rx.recv().await {
            if line.starts_with(STATUS) {
                line.remove(0);
            } else if repeated(&line, &through) {
                continue;
            }
            if out.send(line).await.is_err() {
                return;
            }
        }
    };
    (tx, task)
}

#[cfg(all(test, acpmux_tests_server, unix))]
#[path = "conn_capture_tests.rs"]
mod tests;
