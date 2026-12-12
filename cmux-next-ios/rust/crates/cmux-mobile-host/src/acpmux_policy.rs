//! The `acpmux` service's session exposure: which chats the person shows the
//! phone (Settings on the Mac). A paired phone has the Mac's own rights over
//! every chat it sees: hostd forwards its requests as they are, any mode, any
//! config option, a prompt to a chat in any mode, and acpmux judges them by the
//! phone's own credential (`services::acpmux`). There is no phone-only mode
//! filter here (T45, Aziz, 2026-12-06: "remove every single thing that blocks
//! the phone from doing something on the mac").

use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};

use crate::control::SessionExposure;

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

/// The chat a request names, as acpmux reads it (`session_key`: `sessionId`, `session`, `name`).
enum Named {
    None,
    One(String),
    Conflicting,
}

fn named_session(request: &Value) -> Named {
    let Some(params) = request.get("params") else { return Named::None };
    let values = ["sessionId", "session", "name"]
        .iter()
        .filter_map(|key| params.get(*key).and_then(Value::as_str))
        .collect::<Vec<_>>();
    if values.windows(2).any(|pair| pair[0] != pair[1]) {
        return Named::Conflicting;
    }
    values.first().map_or(Named::None, |value| Named::One((*value).to_owned()))
}

fn request_session(request: &Value) -> Option<String> {
    match named_session(request) {
        Named::One(session) => Some(session),
        Named::None | Named::Conflicting => None,
    }
}

/// The person hid at least one chat from the phone (Settings on the Mac). Only then does a
/// request that names no chat need a closer look ([`exposure_refusal_with_replies`]).
pub fn restricted(state: &SessionExposure) -> bool {
    state.configured && !state.blocked.is_empty()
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
        let session = match named_session(request) {
            Named::One(session) => session,
            Named::Conflicting => return Some(exposure_error(id, "remote_control.session_conflict")),
            // T45 (Aziz, 2026-12-06: "remove every single thing that blocks the phone from doing
            // something on the mac"): a request that names no chat (a steer by brief, a catalog
            // or status query) is not refused for that. With every chat exposed (the default) it
            // passes as it is. When the person hid chats it is held to what it does reach: a chat
            // named anywhere in its params, and the brief or handoff it acts through, which
            // `services::canonicalize_requests` resolves from acpmux's own records. Its reply goes
            // through `filter_response` like every other.
            Named::None => {
                if !state.available
                    || restricted(state)
                        && request
                            .get("params")
                            .is_some_and(|params| contains_blocked_session(params, state, bound))
                {
                    return Some(exposure_error(id, "remote_control.session_not_exposed"));
                }
                continue;
            }
        };
        if !allowed(state, &session, bound) {
            return Some(exposure_error(id, "remote_control.session_not_exposed"));
        }
    }
    None
}

/// A machine peer keeps the rule every link had before T45: a request that acts on a chat names
/// exactly one (`remote_control.session_required`), so the person's exposure is judged on that
/// chat. Global requests and replies to the server's own requests pass; so does a line that is
/// no JSON (refused by [`exposure_refusal_with_replies`]).
pub fn machine_session_refusal(message: &str) -> Option<String> {
    let value: Value = serde_json::from_str(message).ok()?;
    let requests = match &value {
        Value::Array(items) => items.iter().collect::<Vec<_>>(),
        other => vec![other],
    };
    requests.into_iter().find_map(|request| {
        let acts = request.get("method").is_some() && !global_request(request);
        (acts && !matches!(named_session(request), Named::One(_))).then(|| {
            exposure_error(
                request.get("id").cloned().unwrap_or(Value::Null),
                "remote_control.session_required",
            )
        })
    })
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
                // A list's rows, and the rows a follow says went (`_acpmux/watch {afterSeq}`'s
                // `gone`): a hidden chat that was purged is left out, not a reason to drop the
                // whole reply, which left the phone's watch unanswered.
                for list in ["sessions", "gone"] {
                    if let Some(Value::Array(rows)) = object.get_mut(list) {
                        rows.retain(|row| !contains_blocked_session(row, state, bound));
                    }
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

fn daemon_chat_blocked(value: &Value, state: &SessionExposure, trusted_response: bool) -> bool {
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

#[cfg(test)]
mod tests {
    use super::*;

    fn exposure(blocked: &[&str]) -> SessionExposure {
        SessionExposure {
            available: true,
            configured: true,
            allowed: HashSet::new(),
            blocked: blocked.iter().map(|id| (*id).to_owned()).collect(),
        }
    }

    #[test]
    fn wrapped_chat_ids_and_legacy_daemon_rows_cannot_bypass_exposure() {
        let hidden = "00000000-0000-7000-8000-000000000001";
        let state = exposure(&[hidden]);
        for reply in [
            json!({"session":{"sessionId":hidden,"text":"private"}}),
            json!({"agent_session":{"sessionId":hidden,"text":"private"}}),
        ] {
            assert!(filter_response(&reply.to_string(), &state, &HashSet::new()).is_none());
        }
        for row in [
            json!({"agent_session":hidden,"title":"private"}),
            json!({"extra":{"conversation":{"agent_session":{"session":hidden}}},"title":"private"}),
        ] {
            let reply = json!({"data":{"tabs":[row,{"title":"terminal"}]}}).to_string();
            let filtered: Value =
                serde_json::from_str(&filter_daemon_response(&reply, &state).unwrap()).unwrap();
            assert_eq!(filtered["data"]["tabs"], json!([{"title":"terminal"}]));
        }
        assert!(daemon_request_blocked(&json!({"agent_session":hidden}).to_string(), &state));
    }

    #[test]
    fn catalog_queries_are_global_but_targeted_queries_are_checked() {
        for state in [SessionExposure::default(), exposure(&["00000000-0000-7000-8000-000000000001"])] {
            for method in GLOBAL_METHODS.iter().chain(["_acpmux/harnesses", "_acpmux/models"].iter()) {
                let global = json!({"id":1,"method":method,"params":{}}).to_string();
                assert!(exposure_refusal(&global, &state, &HashSet::new()).is_none());
                if state.configured {
                    for key in ["sessionId", "session", "name"] {
                        let targeted = json!({"id":2,"method":method,"params":{key:"00000000-0000-7000-8000-000000000001"}});
                        assert!(!global_request(&targeted));
                        assert!(exposure_refusal(&targeted.to_string(), &state, &HashSet::new()).is_some());
                        let malformed = json!({"id":3,"method":method,"params":{key:null}});
                        assert!(!global_request(&malformed));
                    }
                }
            }
        }
    }

    #[test]
    fn daemon_nested_projection_keeps_other_tabs_and_terminal_identity() {
        let blocked = "00000000-0000-7000-8000-000000000001";
        let visible = "sess-a";
        let state = exposure(&[blocked, "sess-blocked"]);
        let message = json!({"id":1,"data":{"session":"main","workspaces":[{"tabs":[
            {"id":"hidden","agent_session":{"session":blocked}},
            {"id":"short-hidden","extra":{"conversation":{"agent_session":{"session":"sess-blocked"}}}},
            {"id":"visible","agent_session":{"session":visible}},
            {"id":"terminal"}
        ]}]}})
        .to_string();
        let filtered: Value =
            serde_json::from_str(&filter_daemon_response(&message, &state).unwrap()).unwrap();
        assert_eq!(filtered["data"]["session"], "main");
        let tabs = filtered.pointer("/data/workspaces/0/tabs").unwrap().as_array().unwrap();
        assert_eq!(tabs.len(), 2);
        assert_eq!(tabs[0]["id"], "visible");
        assert_eq!(tabs[1]["id"], "terminal");
        let singleton = json!({"agent_session":{"session":blocked}}).to_string();
        assert_eq!(filter_daemon_response(&singleton, &state).as_deref(), Some("null"));
        let alias = json!({"cmd":"new-conversation-tab","agent_session":{"session":"alias"}}).to_string();
        assert!(daemon_request_blocked(&alias, &state));
    }

    #[test]
    fn daemon_agent_rosters_events_and_projections_hide_blocked_agents() {
        let blocked = "00000000-0000-7000-8000-000000000001";
        let visible = "0b6c3f8e";
        let state = exposure(&[blocked]);
        for (key, hidden, shown) in [
            (
                "agents",
                json!({"surface":7,"state":"idle","agent_session_id":blocked,"last_prompt":"private"}),
                json!({"surface":8,"state":"idle","agent_session_id":visible}),
            ),
            (
                "agents",
                json!({"id":"hidden","extra":{"agent_session_id":blocked},"state":"idle"}),
                json!({"id":"visible","extra":{"agent_session_id":visible},"state":"idle"}),
            ),
        ] {
            let terminal = json!({"id":"terminal","session":blocked,"session_id":"main"});
            let message = json!({"id":1,"data":{key:[hidden,shown.clone(),terminal.clone()]}});
            let filtered: Value =
                serde_json::from_str(&filter_daemon_response(&message.to_string(), &state).unwrap()).unwrap();
            assert_eq!(filtered["data"][key], json!([shown, terminal]));
        }
        let event = json!({"event":"agent-changed","surface":7,"agent_session_id":blocked,
                           "state":"idle","last_prompt":"private"});
        assert_eq!(filter_daemon_response(&event.to_string(), &state).as_deref(), Some("null"));
    }

    #[test]
    fn daemon_expected_agent_is_checked_independently_of_terminal_session() {
        let blocked = "00000000-0000-7000-8000-000000000001";
        let visible = "0b6c3f8e";
        let state = exposure(&[blocked]);
        let request = json!({"id":1,"cmd":"send","surface":7,"text":"private",
                             "expect_agent":{"session":blocked},"submit":true});
        assert!(daemon_request_blocked(&request.to_string(), &state));
        let visible_request = json!({"id":2,"cmd":"send","surface":8,"text":"hello",
                                     "expect_agent":{"session":visible},"submit":true});
        assert!(!daemon_request_blocked(&visible_request.to_string(), &state));
        let terminal = json!({"id":3,"cmd":"send","surface":9,"session":blocked,"text":"ls"});
        assert!(!daemon_request_blocked(&terminal.to_string(), &state));
    }

    #[test]
    fn exposure_keeps_unmentioned_chats_and_rejects_blocked_batches() {
        let state = exposure(&["00000000-0000-7000-8000-000000000001"]);
        let visible = r#"{"jsonrpc":"2.0","id":1,"method":"session/prompt","params":{"sessionId":"00000000-0000-7000-8000-000000000002"}}"#;
        assert_eq!(exposure_refusal(visible, &state, &HashSet::new()), None);
        let batch = format!(
            "[{visible},{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/prompt\",\"params\":{{\"sessionId\":\"00000000-0000-7000-8000-000000000001\"}}}}]"
        );
        assert!(exposure_refusal(&batch, &state, &HashSet::new()).is_some());
    }

    #[test]
    fn nested_lists_are_filtered_and_binary_is_not_used_as_json() {
        let state = exposure(&["00000000-0000-7000-8000-000000000001"]);
        let reply = r#"{"jsonrpc":"2.0","id":1,"result":{"data":{"sessions":[{"sessionId":"00000000-0000-7000-8000-000000000002"},{"sessionId":"00000000-0000-7000-8000-000000000001"}]}}}"#;
        let filtered = filter_response(reply, &state, &HashSet::new()).unwrap();
        assert!(filtered.contains("00000000-0000-7000-8000-000000000002"));
        assert!(!filtered.contains("00000000-0000-7000-8000-000000000001"));
        assert!(filter_response("not-json", &state, &HashSet::new()).is_none());
    }

    /// A follow of the chat list (`_acpmux/watch {afterSeq}`) names the rows that went by id. A
    /// hidden chat purged meanwhile used to drop the whole reply (its id is a blocked session),
    /// so the phone's watch was never answered; now that row alone is left out.
    #[test]
    fn a_follow_that_names_a_hidden_chat_gone_still_reaches_the_phone() {
        let state = exposure(&["00000000-0000-7000-8000-000000000001"]);
        let reply = r#"{"jsonrpc":"2.0","id":2,"result":{"follow":true,"listEpoch":"e","listSeq":9,"more":false,"gone":[{"sessionId":"00000000-0000-7000-8000-000000000001"},{"sessionId":"00000000-0000-7000-8000-000000000003"}],"sessions":[{"sessionId":"00000000-0000-7000-8000-000000000002"},{"sessionId":"00000000-0000-7000-8000-000000000001"}]}}"#;
        let filtered: Value =
            serde_json::from_str(&filter_response(reply, &state, &HashSet::new()).unwrap()).unwrap();
        assert_eq!(
            filtered["result"]["gone"],
            serde_json::json!([{"sessionId":"00000000-0000-7000-8000-000000000003"}])
        );
        assert_eq!(
            filtered["result"]["sessions"],
            serde_json::json!([{"sessionId":"00000000-0000-7000-8000-000000000002"}])
        );
        assert_eq!(filtered["result"]["listSeq"], 9);
    }

    #[test]
    fn server_approval_replies_are_allowed_only_when_correlated() {
        let state = exposure(&[]);
        let answer = r#"{"jsonrpc":"2.0","id":"approval-1","result":{"approved":true}}"#;
        assert!(exposure_refusal(answer, &state, &HashSet::new()).is_some());
        let mut replies = HashMap::new();
        replies.insert("\"approval-1\"".into(), "00000000-0000-7000-8000-000000000002".into());
        assert_eq!(exposure_refusal_with_replies(answer, &state, &HashSet::new(), &replies), None);
    }

    #[test]
    fn aliases_and_conflicting_target_keys_fail_closed() {
        let state = exposure(&["00000000-0000-7000-8000-000000000001"]);
        let alias = json!({"jsonrpc":"2.0","id":1,"method":"session/prompt","params":{"sessionId":"short"}})
            .to_string();
        assert!(exposure_refusal(&alias, &state, &HashSet::new()).is_some());
        let conflicting = json!({"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"00000000-0000-7000-8000-000000000002","name":"00000000-0000-7000-8000-000000000001"}}).to_string();
        assert!(exposure_refusal(&conflicting, &state, &HashSet::new()).is_some());
    }

    /// T45 (Aziz, 2026-12-06: "remove every single thing that blocks the phone from doing
    /// something on the mac"): a request naming no chat was refused `session_required`.
    #[test]
    fn t45_a_request_naming_no_chat_passes_unless_it_reaches_a_hidden_chat() {
        let hidden = "00000000-0000-7000-8000-000000000001";
        let steer =
            json!({"jsonrpc":"2.0","id":1,"method":"_acpmux/steer","params":{"briefId":"b","text":"go"}})
                .to_string();
        for state in [SessionExposure::default(), exposure(&[]), exposure(&[hidden])] {
            assert_eq!(exposure_refusal(&steer, &state, &HashSet::new()), None);
        }
        let nested = json!({"jsonrpc":"2.0","id":2,"method":"_acpmux/send_queue",
                            "params":{"request":{"sessionId":hidden}}})
        .to_string();
        assert_eq!(exposure_refusal(&nested, &SessionExposure::default(), &HashSet::new()), None);
        let refusal: Value =
            serde_json::from_str(&exposure_refusal(&nested, &exposure(&[hidden]), &HashSet::new()).unwrap())
                .unwrap();
        assert_eq!(refusal["error"]["data"]["reason"], "remote_control.session_not_exposed");
        let unavailable = SessionExposure { available: false, ..SessionExposure::default() };
        assert!(exposure_refusal(&steer, &unavailable, &HashSet::new()).is_some());
    }

    /// T45: a machine peer keeps the old refusal of a request that names no chat;
    /// a phone's goes on ([`t45_a_request_naming_no_chat_passes_unless_it_reaches_a_hidden_chat`]).
    #[test]
    fn a_machine_still_names_the_chat_it_acts_on() {
        let reason = |line: &str| -> Option<Value> {
            machine_session_refusal(line).map(|answer| {
                serde_json::from_str::<Value>(&answer).unwrap()["error"]["data"]["reason"].clone()
            })
        };
        let steer =
            json!({"jsonrpc":"2.0","id":1,"method":"_acpmux/steer","params":{"briefId":"b","text":"go"}});
        assert_eq!(reason(&steer.to_string()), Some(json!("remote_control.session_required")));
        let conflicting = json!({"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"a","session":"b"}});
        assert_eq!(reason(&conflicting.to_string()), Some(json!("remote_control.session_required")));
        let named = json!({"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"a"}});
        assert_eq!(reason(&named.to_string()), None);
        assert_eq!(
            reason(&json!([named, steer]).to_string()),
            Some(json!("remote_control.session_required"))
        );
        assert_eq!(reason(r#"{"jsonrpc":"2.0","id":4,"result":{}}"#), None);
        assert_eq!(reason("not json"), None);
        for state in [SessionExposure::default(), exposure(&[])] {
            assert_eq!(exposure_refusal(&steer.to_string(), &state, &HashSet::new()), None);
        }
    }

    #[test]
    fn session_new_batch_response_binds_each_returned_chat() {
        let reply = r#"[{"jsonrpc":"2.0","id":1,"result":{"sessionId":"00000000-0000-7000-8000-000000000003"}},{"jsonrpc":"2.0","id":2,"result":{"sessionId":"00000000-0000-7000-8000-000000000004"}}]"#;
        let mut sessions = returned_sessions(reply);
        sessions.sort();
        assert_eq!(
            sessions,
            vec![
                ("1".into(), "00000000-0000-7000-8000-000000000003".into()),
                ("2".into(), "00000000-0000-7000-8000-000000000004".into())
            ]
        );
    }
}
