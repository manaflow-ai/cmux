//! JSON-RPC 2.0 dispatcher for ACP & `_acpmux/*` methods on `cmuxd`.

use crate::acp_server::chats_rpc::{
    handle_archive, handle_chat_open, handle_chat_roots, handle_chats_list, handle_chats_search,
    handle_history, handle_kill, handle_permission_respond, handle_rename, handle_workspace_purge,
};
use crate::acp_server::format::{
    discover_harnesses, format_chat_row, format_session_info, parse_harness_kind,
    transcript_entry_to_notifications,
};
use crate::runtime::DaemonRuntime;
use cmuxd_agent::AgentStartSpec;
use cmuxd_proto::AgentSessionId;
use serde_json::{Value, json};
use std::collections::HashSet;
use std::sync::Arc;

/// Per-connection subscription state for an ACP / `_acpmux/*` JSON-RPC client.
#[derive(Debug, Default)]
pub(crate) struct AcpConnState {
    pub local_app: bool,
    pub watching_sessions: bool,
    pub watching_chats: bool,
    pub attached_sessions: HashSet<String>,
}

/// Result of dispatching one JSON-RPC 2.0 request.
pub(crate) struct AcpDispatchOutcome {
    pub reply: Option<Value>,
    pub extra_notifications: Vec<Value>,
    pub shutdown_requested: bool,
}

impl AcpDispatchOutcome {
    pub(crate) fn ok(id: Option<Value>, result: Value) -> Self {
        Self {
            reply: id.map(|req_id| json!({ "jsonrpc": "2.0", "id": req_id, "result": result })),
            extra_notifications: Vec::new(),
            shutdown_requested: false,
        }
    }

    pub(crate) fn err(id: Option<Value>, code: i64, message: impl Into<String>) -> Self {
        Self {
            reply: id.map(|req_id| {
                json!({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "error": { "code": code, "message": message.into() },
                })
            }),
            extra_notifications: Vec::new(),
            shutdown_requested: false,
        }
    }
}

/// Dispatch one JSON-RPC 2.0 ACP / `_acpmux/*` call against `DaemonRuntime`.
pub(crate) fn dispatch_acp_rpc(
    rt: &Arc<DaemonRuntime>,
    conn: &mut AcpConnState,
    expected_local_token: &str,
    web_url: &str,
    msg: &Value,
) -> AcpDispatchOutcome {
    let id = msg.get("id").cloned();
    let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
    let params = msg.get("params").cloned().unwrap_or_else(|| json!({}));

    match method {
        "initialize" => {
            if let Some(tok) = params
                .pointer("/_meta/acpmux/localAppToken")
                .and_then(Value::as_str)
                && !expected_local_token.is_empty()
                && tok == expected_local_token
            {
                conn.local_app = true;
            }
            AcpDispatchOutcome::ok(
                id,
                json!({
                    "protocolVersion": 1,
                    "agentCapabilities": {
                        "loadSession": true,
                        "promptCapabilities": { "image": false, "audio": false },
                    },
                    "serverInfo": {
                        "name": "cmuxd",
                        "version": env!("CARGO_PKG_VERSION"),
                        "engine": "cmuxd-v2",
                    },
                    "_meta": {
                        "acpmux": {
                            "version": env!("CARGO_PKG_VERSION"),
                            "engine": "cmuxd-v2",
                            "localApp": conn.local_app,
                            "pid": std::process::id(),
                        }
                    }
                }),
            )
        }
        "session/new" => handle_session_new(rt, conn, id, &params),
        "session/prompt" => handle_session_prompt(rt, id, &params),
        "session/cancel" => handle_session_cancel(rt, id, &params),
        "session/set_model" | "session/set_mode" | "session/set_config_option" => {
            handle_session_config(rt, id, method, &params)
        }
        "_acpmux/attach" => handle_attach(rt, conn, id, &params),
        "_acpmux/detach" => {
            if let Some(sid) = params.get("sessionId").and_then(Value::as_str) {
                conn.attached_sessions.remove(sid);
            }
            AcpDispatchOutcome::ok(id, json!({ "detached": true }))
        }
        "_acpmux/events" => handle_events(rt, id, &params),
        "_acpmux/info" => handle_info(rt, id, &params),
        "_acpmux/history" | "_acpmux/native_history" | "_acpmux/chat_transcript" => {
            handle_history(rt, id, &params)
        }
        "_acpmux/sessions" => {
            let list: Vec<Value> = rt
                .agents
                .list_sessions()
                .iter()
                .map(format_session_info)
                .collect();
            AcpDispatchOutcome::ok(id, json!({ "sessions": list }))
        }
        "_acpmux/watch" => {
            conn.watching_sessions = true;
            let list: Vec<Value> = rt
                .agents
                .list_sessions()
                .iter()
                .map(format_session_info)
                .collect();
            AcpDispatchOutcome::ok(id, json!({ "watching": true, "sessions": list }))
        }
        "_acpmux/chats" | "_acpmux/chats_window" => handle_chats_list(rt, id, &params),
        "_acpmux/chats_watch" => {
            conn.watching_chats = true;
            let chats: Vec<Value> = rt
                .agents
                .list_sessions()
                .iter()
                .filter(|s| !s.archived)
                .map(format_chat_row)
                .collect();
            AcpDispatchOutcome::ok(id, json!({ "watching": true, "chats": chats }))
        }
        "_acpmux/chats_window_close"
        | "_acpmux/view"
        | "_acpmux/seen"
        | "_acpmux/typing"
        | "_acpmux/prewarm"
        | "_acpmux/person_prove"
        | "_acpmux/person_enroll"
        | "_acpmux/permission_chat_revoke" => AcpDispatchOutcome::ok(id, json!({ "ok": true })),
        "_acpmux/chats_search" => handle_chats_search(rt, id, &params),
        "_acpmux/chat_projects" | "_acpmux/chat_roots" => handle_chat_roots(rt, id),
        "_acpmux/chat_open" | "_acpmux/chat_resolve" => handle_chat_open(rt, conn, id, &params),
        "_acpmux/rename" => handle_rename(rt, id, &params),
        "_acpmux/archive" => handle_archive(rt, id, &params),
        "_acpmux/kill" => handle_kill(rt, id, &params),
        "_acpmux/workspace_purge" => handle_workspace_purge(rt, id, &params),
        "_acpmux/permission_respond" | "_acpmux/permission_group_respond" => {
            handle_permission_respond(rt, id, &params)
        }
        "_acpmux/permission_groups" => AcpDispatchOutcome::ok(id, json!({ "groups": [] })),
        "_acpmux/person_holds" => AcpDispatchOutcome::ok(id, json!({ "holds": [] })),
        "_acpmux/status" => {
            let sessions = rt.agents.list_sessions();
            let active = sessions
                .iter()
                .filter(|s| s.active_turn_id.is_some())
                .count();
            let build_str = format!(
                "{}; protocol v2/v12; {}/{}",
                crate::compat_v12::tree::CMUXD_BUILD_ID,
                std::env::consts::OS,
                std::env::consts::ARCH
            );
            AcpDispatchOutcome::ok(
                id,
                json!({
                    "pid": std::process::id(),
                    "daemon": "cmuxd-v2",
                    "version": env!("CARGO_PKG_VERSION"),
                    "build": build_str,
                    "webUrl": web_url,
                    "socket": rt.socket_path.display().to_string(),
                    "store": { "mode": "local" },
                    "agentHosts": false,
                    "capabilities": ["chats_window", "file_put"],
                    "sessions": sessions.len(),
                    "activeTurns": active,
                    "uptimeMs": rt.uptime_ms(),
                }),
            )
        }
        "_acpmux/harnesses" => {
            AcpDispatchOutcome::ok(id, json!({ "harnesses": discover_harnesses() }))
        }
        "_acpmux/models" => AcpDispatchOutcome::ok(
            id,
            json!({
                "models": [
                    { "id": "claude-sonnet-4-6", "name": "Claude Sonnet 4.6", "harness": "claude" },
                    { "id": "claude-opus-4-6", "name": "Claude Opus 4.6", "harness": "claude" },
                    { "id": "gpt-5.3-codex", "name": "GPT-5.3 Codex", "harness": "codex" },
                ]
            }),
        ),
        "_acpmux/defaults" | "_acpmux/chat_settings" | "_acpmux/start_mode" => {
            AcpDispatchOutcome::ok(
                id,
                json!({
                    "harness": "claude",
                    "model": "claude-sonnet-4-6",
                    "permissionMode": "default",
                }),
            )
        }
        "_acpmux/web_modes" => AcpDispatchOutcome::ok(
            id,
            json!({
                "modes": ["default", "plan", "acceptEdits", "bypassPermissions"]
            }),
        ),
        "acp.trust.get" => AcpDispatchOutcome::ok(id, json!({ "trusted": true })),
        "acp.trust.set" => AcpDispatchOutcome::ok(id, json!({ "ok": true })),
        "_acpmux/shutdown" => {
            let mut out = AcpDispatchOutcome::ok(id, json!({ "shuttingDown": true }));
            out.shutdown_requested = true;
            out
        }
        other => AcpDispatchOutcome::err(id, -32601, format!("method not found: {other}")),
    }
}

pub(crate) fn handle_session_new(
    rt: &Arc<DaemonRuntime>,
    conn: &mut AcpConnState,
    id: Option<Value>,
    params: &Value,
) -> AcpDispatchOutcome {
    let harness = params
        .get("harness")
        .or_else(|| params.pointer("/_meta/acpmux/harness"))
        .and_then(Value::as_str);
    let kind = parse_harness_kind(harness);
    let cwd = params
        .get("cwd")
        .and_then(Value::as_str)
        .map(ToOwned::to_owned)
        .unwrap_or_else(default_cwd);
    let title = params
        .get("title")
        .and_then(Value::as_str)
        .unwrap_or("New Chat")
        .to_string();
    let mut spec = AgentStartSpec::minimal(AgentSessionId::new(""), kind, title, cwd);
    spec.model = params
        .get("model")
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);
    spec.effort = params
        .get("effort")
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);
    spec.permission_mode = params
        .get("permissionMode")
        .or_else(|| params.get("mode"))
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);
    spec.command = params
        .get("command")
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);
    spec.workspace_id = params
        .get("workspaceId")
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);
    spec.external_session_id = params
        .get("externalSessionId")
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);
    if let Some(arr) = params.get("args").and_then(Value::as_array) {
        spec.args = arr
            .iter()
            .filter_map(Value::as_str)
            .map(ToOwned::to_owned)
            .collect();
    }

    match rt.agents.start_session(spec) {
        Ok(st) => {
            let sid = st.session_id.as_str().to_string();
            conn.attached_sessions.insert(sid.clone());
            AcpDispatchOutcome::ok(
                id,
                json!({
                    "sessionId": sid,
                    "session": format_session_info(&st),
                    "chat": format_chat_row(&st),
                }),
            )
        }
        Err(e) => AcpDispatchOutcome::err(id, -32000, e),
    }
}

fn handle_session_prompt(
    rt: &Arc<DaemonRuntime>,
    id: Option<Value>,
    params: &Value,
) -> AcpDispatchOutcome {
    let Some(sid_str) = params.get("sessionId").and_then(Value::as_str) else {
        return AcpDispatchOutcome::err(id, -32602, "missing sessionId");
    };
    let prompt = extract_prompt_text(params);
    if prompt.is_empty() {
        return AcpDispatchOutcome::err(id, -32602, "missing prompt text");
    }
    let sid = AgentSessionId::new(sid_str);
    match rt.agents.send_prompt(&sid, prompt) {
        Ok(turn_id) => AcpDispatchOutcome::ok(
            id,
            json!({ "turnId": turn_id, "stopReason": "queued", "queued": true }),
        ),
        Err(e) => AcpDispatchOutcome::err(id, -32000, e),
    }
}

fn handle_session_cancel(
    rt: &Arc<DaemonRuntime>,
    id: Option<Value>,
    params: &Value,
) -> AcpDispatchOutcome {
    let Some(sid_str) = params.get("sessionId").and_then(Value::as_str) else {
        return AcpDispatchOutcome::err(id, -32602, "missing sessionId");
    };
    match rt.agents.cancel_turn(&AgentSessionId::new(sid_str)) {
        Ok(cancelled) => AcpDispatchOutcome::ok(id, json!({ "cancelled": cancelled })),
        Err(e) => AcpDispatchOutcome::err(id, -32000, e),
    }
}

fn handle_session_config(
    rt: &Arc<DaemonRuntime>,
    id: Option<Value>,
    method: &str,
    params: &Value,
) -> AcpDispatchOutcome {
    let Some(sid_str) = params.get("sessionId").and_then(Value::as_str) else {
        return AcpDispatchOutcome::err(id, -32602, "missing sessionId");
    };
    let mut model = params
        .get("modelId")
        .or_else(|| params.get("model"))
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);
    let mut effort = params
        .get("effort")
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);
    let mut mode = params
        .get("modeId")
        .or_else(|| params.get("mode"))
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);

    if method == "session/set_config_option"
        && let (Some(cid), Some(val)) = (
            params.get("configId").and_then(Value::as_str),
            params.get("value").and_then(Value::as_str),
        )
    {
        match cid {
            "model" => model = Some(val.to_string()),
            "effort" => effort = Some(val.to_string()),
            "mode" | "permissionMode" => mode = Some(val.to_string()),
            _ => {}
        }
    }

    match rt
        .agents
        .update_config(&AgentSessionId::new(sid_str), model, effort, mode)
    {
        Ok(st) => AcpDispatchOutcome::ok(id, format_session_info(&st)),
        Err(e) => AcpDispatchOutcome::err(id, -32000, e),
    }
}

fn handle_attach(
    rt: &Arc<DaemonRuntime>,
    conn: &mut AcpConnState,
    id: Option<Value>,
    params: &Value,
) -> AcpDispatchOutcome {
    let Some(sid_str) = params.get("sessionId").and_then(Value::as_str) else {
        return AcpDispatchOutcome::err(id, -32602, "missing sessionId");
    };
    let after_seq = params
        .get("afterSeq")
        .or_else(|| params.get("sinceSeq"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let sid = AgentSessionId::new(sid_str);
    let Ok(st) = rt.agents.status(&sid) else {
        return AcpDispatchOutcome::err(id, -32004, format!("session `{sid_str}` not found"));
    };
    conn.attached_sessions.insert(sid_str.to_string());
    let entries = rt
        .agents
        .transcript_after(&sid, after_seq)
        .unwrap_or_default();
    let mut out = AcpDispatchOutcome::ok(
        id,
        json!({
            "session": format_session_info(&st),
            "headSeq": st.transcript_head_seq,
        }),
    );
    for entry in &entries {
        out.extra_notifications
            .extend(transcript_entry_to_notifications(entry));
    }
    out
}

fn handle_events(rt: &Arc<DaemonRuntime>, id: Option<Value>, params: &Value) -> AcpDispatchOutcome {
    let Some(sid_str) = params.get("sessionId").and_then(Value::as_str) else {
        return AcpDispatchOutcome::err(id, -32602, "missing sessionId");
    };
    let after_seq = params
        .get("afterSeq")
        .or_else(|| params.get("sinceSeq"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    match rt
        .agents
        .transcript_after(&AgentSessionId::new(sid_str), after_seq)
    {
        Ok(entries) => {
            let events: Vec<Value> = entries
                .iter()
                .flat_map(transcript_entry_to_notifications)
                .collect();
            AcpDispatchOutcome::ok(id, json!({ "events": events, "entries": entries }))
        }
        Err(e) => AcpDispatchOutcome::err(id, -32004, e),
    }
}

fn handle_info(rt: &Arc<DaemonRuntime>, id: Option<Value>, params: &Value) -> AcpDispatchOutcome {
    let Some(sid_str) = params.get("sessionId").and_then(Value::as_str) else {
        return AcpDispatchOutcome::err(id, -32602, "missing sessionId");
    };
    match rt.agents.status(&AgentSessionId::new(sid_str)) {
        Ok(st) => AcpDispatchOutcome::ok(id, format_session_info(&st)),
        Err(e) => AcpDispatchOutcome::err(id, -32004, e),
    }
}

fn extract_prompt_text(params: &Value) -> String {
    if let Some(s) = params.get("prompt").and_then(Value::as_str) {
        return s.to_string();
    }
    if let Some(arr) = params.get("prompt").and_then(Value::as_array) {
        let mut parts = Vec::new();
        for item in arr {
            if let Some(t) = item.get("text").and_then(Value::as_str) {
                parts.push(t);
            }
        }
        return parts.join("\n");
    }
    params
        .get("text")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string()
}

fn default_cwd() -> String {
    std::env::var("HOME")
        .or_else(|_| std::env::var("USERPROFILE"))
        .unwrap_or_else(|_| "/tmp".to_string())
}
