//! The `acpmux` service's one narrowing on top of acpmux's own remote guard:
//! an agent a phone drives runs only in a mode that asks before each change.
//!
//! acpmux holds a remote (Web) connection to its reviewed asking modes, except
//! on the Codex bridge, where an authenticated Web connection may pick any
//! mode (acpmux `web_modes::any_mode_for_web`). A phone-started Codex chat
//! starts in the bridge's `ask` mode (acpmux `settle_web_session_mode`); this
//! filter keeps the phone from moving it, or any chat, to a mode that skips
//! asking (`agent`, `agent-full-access`, `acceptEdits`, `bypassPermissions`).
//! Every tool approval then reaches the person, and an Allow needs the
//! phone's Face ID signature.

use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};

use crate::control::SessionExposure;

/// The modes a phone may switch an agent to: Claude Code's `default` and
/// `plan`, the Codex bridge's `ask` (acpmux `ASKING_MODES`,
/// `BRIDGE_ASKING_MODES`). acpmux still checks each against the session's
/// family.
pub const PHONE_MODES: &[&str] = &["default", "plan", "ask"];

const GLOBAL_METHODS: &[&str] = &[
    "initialize",
    "session/new",
    "acp.session.new",
    "session/list",
    "acp.session.list",
    "_acpmux/status",
    "_acpmux/sessions",
    "_acpmux/watch",
];

/// Catalog queries are global when they do not ask about an existing chat.
/// Requests that carry a target still pass through canonical session checks.
pub(crate) fn global_request(request: &Value) -> bool {
    let Some(method) = request.get("method").and_then(Value::as_str) else { return false };
    (GLOBAL_METHODS.contains(&method) || matches!(method, "_acpmux/harnesses" | "_acpmux/models"))
        && !["sessionId", "session", "name"]
            .iter()
            .any(|key| request.get("params").and_then(|params| params.get(*key)).is_some())
}

/// The JSON-RPC error a phone gets for a refused message (code -32602,
/// `data.reason` `phone.mode_not_asking`), or None to forward it. A batch is
/// judged as a whole.
pub fn refusal(message: &str) -> Option<String> {
    let value: Value = serde_json::from_str(message).ok()?;
    let requests = match &value {
        Value::Array(items) => items.iter().collect::<Vec<_>>(),
        other => vec![other],
    };
    let bad = requests.iter().find(|r| !asks(r))?;
    Some(
        json!({
            "jsonrpc": "2.0",
            "id": bad.get("id").cloned().unwrap_or(Value::Null),
            "error": {
                "code": -32602,
                "message": "From iPhone, an agent runs only in a mode that asks before each change",
                "data": {"reason": "phone.mode_not_asking"},
            },
        })
        .to_string(),
    )
}

/// Config options a phone may set to any value: they choose a model or how hard
/// it thinks (acpmux `FREE_CONFIG_IDS`). `mode` is held to `PHONE_MODES`; any other
/// option (one that could carry an approval or sandbox setting) is refused.
pub const FREE_CONFIG_IDS: &[&str] = &["model", "effort", "reasoning_effort", "thought_level", "thinking"];

/// Methods that prompt a chat named only indirectly, so this filter cannot read its mode:
/// `_acpmux/steer` names a brief, and acpmux turns it into a `session/prompt` to the brief's
/// chat (`server/requests/briefs.rs`). The iPhone app never sends one; it is held to the
/// Full-access rule (refused here, or marked on a phone's own credential).
pub const INDIRECT_PROMPT_METHODS: &[&str] = &["_acpmux/steer"];

/// Whether one request keeps its agent asking: a mode set names a phone mode, a
/// config set names a free option or the mode, and no request prompts a chat this
/// filter cannot check.
fn asks(request: &Value) -> bool {
    let params = request.get("params");
    let field = |k: &str| params.and_then(|p| p.get(k));
    match request.get("method").and_then(Value::as_str) {
        Some(m) if INDIRECT_PROMPT_METHODS.contains(&m) => false,
        Some("session/set_mode") => mode_ok(field("modeId")),
        Some("session/set_config_option") => match field("configId").and_then(Value::as_str) {
            Some("mode") => mode_ok(field("value")),
            Some(id) => FREE_CONFIG_IDS.contains(&id),
            None => false,
        },
        _ => true,
    }
}

/// Methods that make an existing session act for the phone (or copy it): the
/// session's CURRENT mode must ask too. acpmux lets an authenticated remote
/// connection drive a Codex bridge session in any mode, so a session the Mac
/// started in `agent` or `agent-full-access` would run a phone's prompt without
/// asking. Answering a pending permission is not here: that is the asking.
pub const SESSION_CONTROL_METHODS: &[&str] = &[
    "session/prompt",
    "_acpmux/retry",
    "session/fork",
    "acp.session.fork",
    "session/load",
    "session/resume",
    "_acpmux/queue_edit",
    "_acpmux/handoff_prepare",
    "_acpmux/handoff_start",
];

/// The session a control request acts on (`sessionId`), for the mode check.
pub fn controlled_session(message: &str) -> Option<(Value, String)> {
    let value: Value = serde_json::from_str(message).ok()?;
    let method = value.get("method").and_then(Value::as_str)?;
    if !SESSION_CONTROL_METHODS.contains(&method) {
        return None;
    }
    // acpmux's own key order (`server::session_key`): sessionId, then session, then name.
    let params = value.get("params")?;
    let session = ["sessionId", "session", "name"]
        .iter()
        .find_map(|k| params.get(*k).and_then(Value::as_str))?
        .to_owned();
    Some((value.get("id").cloned().unwrap_or(Value::Null), session))
}

fn request_session(request: &Value) -> Option<String> {
    let params = request.get("params")?;
    let values = ["sessionId", "session", "name"]
        .iter()
        .filter_map(|key| params.get(*key).and_then(Value::as_str))
        .collect::<Vec<_>>();
    if values.windows(2).any(|pair| pair[0] != pair[1]) {
        return None;
    }
    values.first().map(|value| (*value).to_owned())
}

/// Every request id and target session in a JSON-RPC message, including batch
/// items. The service uses this to bind responses and revoke a live link.
pub fn request_targets(message: &str) -> Vec<(String, String)> {
    let Ok(value) = serde_json::from_str::<Value>(message) else { return Vec::new() };
    let requests = match &value {
        Value::Array(items) => items.iter().collect::<Vec<_>>(),
        other => vec![other],
    };
    requests
        .into_iter()
        .filter_map(|request| {
            let id = request.get("id")?.to_string();
            Some((id, request_session(request)?))
        })
        .collect()
}

pub fn response_id(message: &str) -> Option<String> {
    serde_json::from_str::<Value>(message).ok()?.get("id").map(Value::to_string)
}

pub fn response_ids(message: &str) -> Vec<String> {
    let Ok(value) = serde_json::from_str::<Value>(message) else { return Vec::new() };
    match value {
        Value::Array(items) => items.iter().filter_map(|v| v.get("id").map(Value::to_string)).collect(),
        value => value.get("id").map(Value::to_string).into_iter().collect(),
    }
}

fn exposure_error(id: Value, reason: &str) -> String {
    json!({"jsonrpc":"2.0", "id": id, "error": {"code": -32602,
        "message": "This chat is not exposed to iPhone Remote Control",
        "data": {"reason": reason}}})
    .to_string()
}

fn allowed(state: &SessionExposure, session: &str, _bound: &HashSet<String>) -> bool {
    if !state.available {
        return false;
    }
    if state.blocked.contains(session) {
        return false;
    }
    // The acpmux resolver accepts aliases (`name` and short IDs). Until a
    // trusted response binds a canonical ID, reject short aliases under a
    // configured policy rather than guessing which chat they denote.
    if state.configured && uuid::Uuid::parse_str(session).is_err() && !_bound.contains(session) {
        return false;
    }
    // `bound` carries the successful result of session/new for this live link.
    // Missing sessions inherit the Mac-wide setting until explicitly revoked.
    true
}

/// Refuse a request that is not explicitly global or that names a blocked chat.
/// This runs before Full Access marking; credentials never bypass exposure.
pub fn exposure_refusal(message: &str, state: &SessionExposure, bound: &HashSet<String>) -> Option<String> {
    exposure_refusal_with_replies(message, state, bound, &HashMap::new())
}

/// As [`exposure_refusal`], while accepting method-less JSON-RPC replies to
/// requests the server already issued on this link (approval answers).
pub fn exposure_refusal_with_replies(
    message: &str,
    state: &SessionExposure,
    bound: &HashSet<String>,
    replies: &HashMap<String, String>,
) -> Option<String> {
    let value: Value = match serde_json::from_str(message) {
        Ok(value) => value,
        Err(_) => return Some(exposure_error(Value::Null, "remote_control.invalid_json")),
    };
    let requests = match &value {
        Value::Array(items) => items.iter().collect::<Vec<_>>(),
        other => vec![other],
    };
    for request in requests {
        let id = request.get("id").cloned().unwrap_or(Value::Null);
        let Some(_method) = request.get("method").and_then(Value::as_str) else {
            if let Some(session) = replies.get(&id.to_string()) {
                if !allowed(state, session, bound) {
                    return Some(exposure_error(id, "remote_control.session_not_exposed"));
                }
                continue;
            }
            return Some(exposure_error(id, "remote_control.invalid_request"));
        };
        if global_request(request) {
            continue;
        }
        let Some(session) = request_session(request) else {
            return Some(exposure_error(id, "remote_control.session_required"));
        };
        if !allowed(state, &session, bound) {
            return Some(exposure_error(id, "remote_control.session_not_exposed"));
        }
    }
    None
}

/// Record session IDs returned by `session/new` so the live link retains the
/// newly-created chat even when the server response contains no other fields.
pub fn returned_session_id(message: &str) -> Option<String> {
    let value: Value = serde_json::from_str(message).ok()?;
    value.get("result")?.get("sessionId").and_then(Value::as_str).map(str::to_owned)
}

pub fn returned_sessions(message: &str) -> Vec<(String, String)> {
    let Ok(value) = serde_json::from_str::<Value>(message) else { return Vec::new() };
    let replies = match &value {
        Value::Array(items) => items.iter().collect::<Vec<_>>(),
        other => vec![other],
    };
    replies
        .into_iter()
        .filter_map(|reply| {
            Some((reply.get("id")?.to_string(), reply.get("result")?.get("sessionId")?.as_str()?.to_owned()))
        })
        .collect()
}

fn contains_blocked_session(value: &Value, state: &SessionExposure, bound: &HashSet<String>) -> bool {
    match value {
        Value::Object(object) => object.iter().any(|(key, value)| {
            if matches!(key.as_str(), "sessionId" | "session" | "agent_session")
                && let Some(id) = value.as_str()
            {
                return !allowed(state, id, bound);
            }
            // A recognized key can hold a wrapper object. Its nested sessionId
            // is still authority-bearing; matching the outer key never stops traversal.
            contains_blocked_session(value, state, bound)
        }),
        Value::Array(values) => values.iter().any(|value| contains_blocked_session(value, state, bound)),
        _ => false,
    }
}

/// Filter a server reply/notification. Session-list rows are removed one by
/// one; an opaque reply naming a blocked session is dropped fail closed.
pub fn filter_response(message: &str, state: &SessionExposure, bound: &HashSet<String>) -> Option<String> {
    if !state.available {
        return None;
    }
    if !state.configured {
        return Some(message.to_owned());
    }
    let mut value: Value = serde_json::from_str(message).ok()?;
    fn filter_lists(value: &mut Value, state: &SessionExposure, bound: &HashSet<String>) {
        match value {
            Value::Object(object) => {
                if let Some(Value::Array(rows)) = object.get_mut("sessions") {
                    rows.retain(|row| !contains_blocked_session(row, state, bound));
                }
                for child in object.values_mut() {
                    filter_lists(child, state, bound);
                }
            }
            Value::Array(items) => {
                for item in items {
                    filter_lists(item, state, bound);
                }
            }
            _ => {}
        }
    }
    filter_lists(&mut value, state, bound);
    if contains_blocked_session(&value, state, bound) {
        return None;
    }
    Some(value.to_string())
}

pub(crate) fn daemon_chat_blocked(value: &Value, state: &SessionExposure, trusted_response: bool) -> bool {
    // Phone-supplied conversation aliases require canonical authorization;
    // trusted daemon rows already name their actual chat, including valid
    // short IDs. Bare daemon `session`/`session_id` fields instead name a
    // terminal registry or source label and must remain untouched.
    [
        "/agent_session",
        "/conversation/agent_session",
        "/extra/conversation/agent_session",
    ]
    .iter()
    .any(|path| {
        value
            .pointer(path)
            .and_then(|agent| agent.as_str().or_else(|| agent.get("session").and_then(Value::as_str)))
            .is_some_and(|id| {
                if trusted_response { state.blocked.contains(id) } else { !allowed(state, id, &HashSet::new()) }
            })
    })
        // Terminal hooks use native harness IDs, not acpmux aliases. The
        // daemon compares expect_agent.session exactly; a short native ID
        // must keep working when an unrelated chat's exposure changes.
        || ["/agent_session_id", "/extra/agent_session_id", "/expect_agent/session"].iter().any(|path| {
            value.pointer(path).and_then(Value::as_str).is_some_and(|id| state.blocked.contains(id))
        })
}

/// Remove daemon rows with a blocked agent identity, preserving unrelated
/// terminal rows and their daemon/registry `session` fields.
pub fn filter_daemon_response(message: &str, state: &SessionExposure) -> Option<String> {
    if !state.available {
        return None;
    }
    if !state.configured {
        return Some(message.to_owned());
    }
    let mut value: Value = serde_json::from_str(message).ok()?;
    fn clean(value: &mut Value, state: &SessionExposure) {
        if daemon_chat_blocked(value, state, true) {
            *value = Value::Null;
            return;
        }
        match value {
            Value::Object(object) => {
                for rows in object.values_mut() {
                    clean(rows, state);
                }
            }
            Value::Array(items) => {
                for item in items.iter_mut() {
                    clean(item, state);
                }
                items.retain(|item| !item.is_null());
            }
            _ => {}
        }
    }
    clean(&mut value, state);
    Some(value.to_string())
}

pub fn daemon_request_blocked(message: &str, state: &SessionExposure) -> bool {
    if !state.available {
        return true;
    }
    state.configured
        && serde_json::from_str::<Value>(message)
            .ok()
            .is_some_and(|value| daemon_chat_blocked(&value, state, false))
}

/// The refusal for a control request on a session whose current mode (acpmux
/// `_acpmux/info` `currentModeId`) does not ask; None when it asks or is unknown
/// (acpmux's own guard decides then).
pub fn mode_refusal(id: &Value, current_mode: Option<&str>) -> Option<String> {
    let mode = current_mode?;
    if PHONE_MODES.contains(&mode) {
        return None;
    }
    Some(
        json!({
            "jsonrpc": "2.0",
            "id": id,
            "error": {
                "code": -32602,
                "message": format!("This chat runs in a mode that doesn't ask before each change ({mode}). Switch it to a mode that asks on the Mac to use it from your iPhone."),
                "data": {"reason": "phone.mode_not_asking", "mode": mode},
            },
        })
        .to_string(),
    )
}

/// `message` with every request marked `_meta.acpmux.requireFullAccess` (acpmux
/// `server/remote_guard.rs`): what this filter refuses, sent on a phone's own acpmux
/// credential, which acpmux runs only when that phone's Full-access setting (set on the
/// Mac, off by default) covers it. None when a request has no params object to mark: it
/// is refused here then.
pub fn marked(message: &str) -> Option<String> {
    let mut value: Value = serde_json::from_str(message).ok()?;
    let requests: Vec<&mut Value> = match &mut value {
        Value::Array(items) => items.iter_mut().collect(),
        other => vec![other],
    };
    for request in requests {
        if request.get("method").is_none() {
            continue;
        }
        let meta = request.get_mut("params")?.as_object_mut()?.entry("_meta").or_insert_with(|| json!({}));
        let acpmux = meta.as_object_mut()?.entry("acpmux").or_insert_with(|| json!({}));
        acpmux.as_object_mut()?.insert("requireFullAccess".into(), Value::Bool(true));
    }
    Some(value.to_string())
}

fn mode_ok(mode: Option<&Value>) -> bool {
    mode.and_then(Value::as_str).is_some_and(|m| PHONE_MODES.contains(&m))
}

#[cfg(test)]
#[path = "acpmux_policy_tests.rs"]
mod tests;
