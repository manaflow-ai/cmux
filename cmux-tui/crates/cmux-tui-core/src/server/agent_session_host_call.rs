//! `agent-session-host-call-v1` (cmux#66086): an agent in a chat on this machine asks the app
//! that shows the chat (a Cloud chat's Mac, attached over the Native owner carrier) for one
//! v2 operation on the chat's own place there: rename its workspace or tab, post a notification.
//!
//! This daemon only carries the call. It never decides what the app does: the app checks every
//! call against its own allowlist (`CloudCallerPolicy` in the Mac app), scoped to the workspace
//! and tab that show the chat, and refuses the rest. A call from this machine is a claim from an
//! untrusted machine, whatever it names.
//!
//! - `agent-session-host-call {agent_session, operation, params}`: from a process on this machine
//!   (a local unix client, never a remote link or a teammate's proxied one). It goes to the owner's
//!   live attachment of that session whose app echoed the capability in `set-client-info`, as the
//!   stream event `agent-session-host-call {surface, call: {callId, operation, params}}`, and
//!   answers `{result}` or `{refused: {code, message}}` once the app replied, or a refusal after
//!   [`HOST_CALL_WAIT`]. No app shows the chat: `host_call.no_app`.
//! - `agent-session-host-reply {surface, call_id, result | error}`: the app's answer, accepted only
//!   from the connection and tab the call went to.
use super::*;
use crate::server::MuxClientRegistryExt as _;
use crate::server::remote_relay::MuxRemoteRelayExt;
use std::sync::mpsc::{SyncSender, sync_channel};

pub const AGENT_SESSION_HOST_CALL_CAPABILITY: &str = "agent-session-host-call-v1";
/// How long a caller waits for the app's answer.
pub(super) const HOST_CALL_WAIT: Duration = Duration::from_secs(15);
/// Calls waiting at once, over every attachment.
const MAX_PENDING: usize = 64;
/// The largest params object a call carries.
const MAX_PARAMS_BYTES: usize = 16 * 1024;
/// The longest refusal code or message the app's answer passes on.
const MAX_TEXT: usize = 1024;

struct Pending {
    client: u64,
    surface: SurfaceId,
    reply: SyncSender<Value>,
}

/// The calls waiting for their app's answer.
#[derive(Default)]
pub(crate) struct HostCalls {
    next: AtomicU64,
    pending: Mutex<HashMap<u64, Pending>>,
}

impl HostCalls {
    fn lock(&self) -> std::sync::MutexGuard<'_, HashMap<u64, Pending>> {
        self.pending.lock().unwrap_or_else(|e| e.into_inner())
    }
}

#[derive(Deserialize)]
struct CallParams {
    agent_session: String,
    operation: String,
    #[serde(default)]
    params: Option<Value>,
}

#[derive(Deserialize)]
struct ReplyParams {
    surface: SurfaceId,
    call_id: u64,
    #[serde(default)]
    result: Option<Value>,
    #[serde(default)]
    error: Option<Value>,
}

/// A v2 operation name: lowercase words, `.` and `_`.
fn valid_operation(operation: &str) -> bool {
    !operation.is_empty()
        && operation.len() <= 64
        && operation.bytes().all(|b| b.is_ascii_lowercase() || b == b'.' || b == b'_')
}

fn refused(code: &str, message: &str) -> Value {
    json!({"refused": {"code": code, "message": message}})
}

fn capped(value: Option<&Value>, fallback: &str) -> String {
    let text = value.and_then(Value::as_str).unwrap_or(fallback);
    text.chars().take(MAX_TEXT).collect()
}

/// The owner's live attachment of `session` whose app hears host calls.
fn target(mux: &Mux, session: &str) -> Option<Arc<Attachment>> {
    let sessions = &mux.control_clients().agent_sessions;
    let state = sessions.lock();
    let mut found: Vec<&Arc<Attachment>> = state
        .attachments
        .values()
        .filter(|attachment| {
            attachment.author.is_none()
                && !attachment.ended.load(Ordering::Acquire)
                && !attachment.read_only.load(Ordering::Acquire)
                && (attachment.session == session || attachment.record_session == session)
                && mux
                    .control_clients()
                    .supports_capability(attachment.client, AGENT_SESSION_HOST_CALL_CAPABILITY)
        })
        .collect();
    // The same answer for the same attachments, whatever the map's order.
    found.sort_by_key(|attachment| (attachment.client, attachment.surface));
    found.first().map(|attachment| Arc::clone(attachment))
}

/// `agent-session-host-call`: the caller's connection gets its answer on a worker thread.
pub(super) fn call(
    mux: &Arc<Mux>,
    client: u64,
    id: Option<Value>,
    object: serde_json::Map<String, Value>,
    writer: &MessageWriter,
) -> bool {
    // A process on this machine only: never a remote link (the app itself) or a WebSocket.
    if !mux.control_clients().is_unix(client) || mux.is_remote_client(client) {
        return refuse(writer, id, Refusal::NotTrusted);
    }
    let Ok(params) = serde_json::from_value::<CallParams>(Value::Object(object)) else {
        return refuse(writer, id, Refusal::BadRequest);
    };
    let body = params.params.unwrap_or_else(|| json!({}));
    if params.agent_session.is_empty()
        || params.agent_session.len() > 256
        || !valid_operation(&params.operation)
        || !body.is_object()
        || serde_json::to_string(&body).map_or(true, |text| text.len() > MAX_PARAMS_BYTES)
    {
        return refuse(writer, id, Refusal::BadRequest);
    }
    let Some(attachment) = target(mux, &params.agent_session) else {
        return ok(
            writer,
            id,
            refused(
                // retry-prompt-ok: the call acts in the cmux app that shows the chat; someone opens
                // it there first, and the same call is refused until then.
                "host_call.no_app",
                "no cmux app shows this chat now, so it cannot act there; open the chat in cmux and try again",
            ),
        );
    };
    let calls = &mux.control_clients().agent_sessions.host_calls;
    let (sender, receiver) = sync_channel::<Value>(1);
    let call_id = {
        let mut pending = calls.lock();
        if pending.len() >= MAX_PENDING {
            drop(pending);
            return refuse(writer, id, Refusal::Limit);
        }
        let call_id = calls.next.fetch_add(1, Ordering::Relaxed).saturating_add(1);
        pending.insert(
            call_id,
            Pending { client: attachment.client, surface: attachment.surface, reply: sender },
        );
        call_id
    };
    let event = json!({
        "event": "agent-session-host-call",
        "surface": attachment.surface,
        "call": {"callId": call_id, "operation": params.operation, "params": body},
    });
    if attachment.writer.send_stream(&event, &attachment.outbound).is_err() {
        calls.lock().remove(&call_id);
        attachment.end_unsent();
        return ok(
            writer,
            id,
            refused("host_call.no_app", "the app that shows this chat stopped listening"),
        );
    }
    let weak = Arc::downgrade(mux);
    let writer = writer.clone();
    let spawned = std::thread::Builder::new()
        .name("agent-host-call".into())
        .stack_size(THREAD_STACK_BYTES)
        .spawn(move || {
            let answer = receiver.recv_timeout(HOST_CALL_WAIT).unwrap_or_else(|_| {
                if let Some(mux) = weak.upgrade() {
                    mux.control_clients().agent_sessions.host_calls.lock().remove(&call_id);
                }
                refused("host_call.timeout", "the app that shows this chat did not answer in time")
            });
            ok(&writer, id, answer);
        });
    if spawned.is_err() {
        calls.lock().remove(&call_id);
    }
    true
}

/// `agent-session-host-reply`: the app's answer to one call it was sent.
pub(super) fn reply(
    mux: &Arc<Mux>,
    client: u64,
    id: Option<Value>,
    object: serde_json::Map<String, Value>,
    writer: &MessageWriter,
) -> bool {
    let Ok(params) = serde_json::from_value::<ReplyParams>(Value::Object(object)) else {
        return refuse(writer, id, Refusal::BadRequest);
    };
    let calls = &mux.control_clients().agent_sessions.host_calls;
    let pending = {
        let mut pending = calls.lock();
        // Only the connection and tab the call went to answers it.
        match pending.get(&params.call_id) {
            Some(call) if call.client == client && call.surface == params.surface => {
                pending.remove(&params.call_id)
            }
            _ => None,
        }
    };
    let Some(pending) = pending else { return refuse(writer, id, Refusal::NotAttached) };
    let answer = match (params.result, params.error) {
        (_, Some(error)) => refused(
            &capped(error.get("code"), "host_call.refused"),
            &capped(error.get("message"), "the app refused this call"),
        ),
        (Some(result), None) => json!({"result": result}),
        (None, None) => json!({"result": {}}),
    };
    let _ = pending.reply.try_send(answer);
    ok(writer, id, json!({}))
}
