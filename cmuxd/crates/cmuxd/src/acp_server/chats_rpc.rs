//! Chat-list, search, rename, archive, kill, workspace purge, and permission handlers for `_acpmux/*`.

use crate::acp_server::format::{format_chat_row, format_session_info};
use crate::acp_server::rpc::{AcpConnState, AcpDispatchOutcome, handle_session_new};
use crate::runtime::DaemonRuntime;
use cmuxd_agent::AgentEvent;
use cmuxd_proto::{AgentSessionId, PermissionDecision};
use serde_json::{Value, json};
use std::sync::Arc;

pub(crate) fn handle_history(
    rt: &Arc<DaemonRuntime>,
    id: Option<Value>,
    params: &Value,
) -> AcpDispatchOutcome {
    let Some(sid_str) = params
        .get("sessionId")
        .or_else(|| params.get("key"))
        .and_then(Value::as_str)
    else {
        return AcpDispatchOutcome::err(id, -32602, "missing sessionId");
    };
    match rt.agents.transcript_after(&AgentSessionId::new(sid_str), 0) {
        Ok(entries) => {
            let mut turns = Vec::new();
            for e in &entries {
                match &e.event {
                    AgentEvent::TurnStarted { turn_id, prompt } => {
                        turns.push(json!({
                            "turnId": turn_id,
                            "role": "user",
                            "text": prompt,
                            "seq": e.seq,
                        }));
                    }
                    AgentEvent::TurnCompleted { turn_id, summary } => {
                        turns.push(json!({
                            "turnId": turn_id,
                            "role": "assistant",
                            "text": summary,
                            "seq": e.seq,
                        }));
                    }
                    _ => {}
                }
            }
            AcpDispatchOutcome::ok(id, json!({ "entries": entries, "turns": turns }))
        }
        Err(e) => AcpDispatchOutcome::err(id, -32004, e),
    }
}

pub(crate) fn handle_chats_list(
    rt: &Arc<DaemonRuntime>,
    id: Option<Value>,
    params: &Value,
) -> AcpDispatchOutcome {
    let include_archived = params
        .get("includeArchived")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let query = params.get("query").and_then(Value::as_str).unwrap_or("");
    let limit = params.get("limit").and_then(Value::as_u64).unwrap_or(100) as usize;
    let offset = params.get("offset").and_then(Value::as_u64).unwrap_or(0) as usize;

    let mut rows: Vec<Value> = if !query.trim().is_empty() {
        let hits = rt.agents.search_sessions(query, limit + offset);
        hits.into_iter()
            .filter_map(|h| rt.agents.status(&h.session_id).ok())
            .filter(|s| include_archived || !s.archived)
            .map(|s| format_chat_row(&s))
            .collect()
    } else {
        rt.agents
            .list_sessions()
            .into_iter()
            .filter(|s| include_archived || !s.archived)
            .map(|s| format_chat_row(&s))
            .collect()
    };
    let total = rows.len();
    let sliced: Vec<Value> = rows.drain(..).skip(offset).take(limit).collect();
    AcpDispatchOutcome::ok(
        id,
        json!({
            "windowId": "win-1",
            "chats": sliced,
            "total": total,
            "hasMore": offset + limit < total,
        }),
    )
}

pub(crate) fn handle_chats_search(
    rt: &Arc<DaemonRuntime>,
    id: Option<Value>,
    params: &Value,
) -> AcpDispatchOutcome {
    let query = params.get("query").and_then(Value::as_str).unwrap_or("");
    let limit = params.get("limit").and_then(Value::as_u64).unwrap_or(50) as usize;
    let hits = rt.agents.search_sessions(query, limit);
    let chats: Vec<Value> = hits
        .iter()
        .filter_map(|h| rt.agents.status(&h.session_id).ok())
        .map(|s| format_chat_row(&s))
        .collect();
    AcpDispatchOutcome::ok(id, json!({ "chats": chats, "hits": hits }))
}

pub(crate) fn handle_chat_roots(rt: &Arc<DaemonRuntime>, id: Option<Value>) -> AcpDispatchOutcome {
    let mut roots: Vec<String> = rt
        .agents
        .list_sessions()
        .into_iter()
        .map(|s| s.cwd)
        .collect();
    roots.sort();
    roots.dedup();
    AcpDispatchOutcome::ok(id, json!({ "roots": roots, "projects": roots }))
}

pub(crate) fn handle_chat_open(
    rt: &Arc<DaemonRuntime>,
    conn: &mut AcpConnState,
    id: Option<Value>,
    params: &Value,
) -> AcpDispatchOutcome {
    let key = params
        .get("key")
        .or_else(|| params.get("sessionId"))
        .and_then(Value::as_str);
    if let Some(k) = key
        && let Ok(st) = rt.agents.status(&AgentSessionId::new(k))
    {
        conn.attached_sessions.insert(k.to_string());
        return AcpDispatchOutcome::ok(
            id,
            json!({
                "sessionId": st.session_id.as_str(),
                "session": format_session_info(&st),
                "chat": format_chat_row(&st),
            }),
        );
    }
    handle_session_new(rt, conn, id, params)
}

pub(crate) fn handle_rename(
    rt: &Arc<DaemonRuntime>,
    id: Option<Value>,
    params: &Value,
) -> AcpDispatchOutcome {
    let Some(sid) = params
        .get("sessionId")
        .or_else(|| params.get("key"))
        .and_then(Value::as_str)
    else {
        return AcpDispatchOutcome::err(id, -32602, "missing sessionId");
    };
    let title = params
        .get("title")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    match rt.agents.rename_session(&AgentSessionId::new(sid), title) {
        Ok(st) => AcpDispatchOutcome::ok(id, format_session_info(&st)),
        Err(e) => AcpDispatchOutcome::err(id, -32004, e),
    }
}

pub(crate) fn handle_archive(
    rt: &Arc<DaemonRuntime>,
    id: Option<Value>,
    params: &Value,
) -> AcpDispatchOutcome {
    let Some(sid) = params
        .get("sessionId")
        .or_else(|| params.get("key"))
        .and_then(Value::as_str)
    else {
        return AcpDispatchOutcome::err(id, -32602, "missing sessionId");
    };
    let archived = params
        .get("archived")
        .and_then(Value::as_bool)
        .unwrap_or(true);
    match rt.agents.set_archived(&AgentSessionId::new(sid), archived) {
        Ok(st) => AcpDispatchOutcome::ok(id, format_session_info(&st)),
        Err(e) => AcpDispatchOutcome::err(id, -32004, e),
    }
}

pub(crate) fn handle_kill(
    rt: &Arc<DaemonRuntime>,
    id: Option<Value>,
    params: &Value,
) -> AcpDispatchOutcome {
    let Some(sid) = params.get("sessionId").and_then(Value::as_str) else {
        return AcpDispatchOutcome::err(id, -32602, "missing sessionId");
    };
    let purge = params
        .get("purge")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    match rt.agents.delete_session(&AgentSessionId::new(sid), purge) {
        Ok(removed) => AcpDispatchOutcome::ok(id, json!({ "removed": removed })),
        Err(e) => AcpDispatchOutcome::err(id, -32004, e),
    }
}

pub(crate) fn handle_workspace_purge(
    rt: &Arc<DaemonRuntime>,
    id: Option<Value>,
    params: &Value,
) -> AcpDispatchOutcome {
    let ws_id = params.get("workspaceId").and_then(Value::as_str);
    let mut purged = 0usize;
    if let Some(ws) = ws_id {
        for st in rt.agents.list_sessions() {
            if st.workspace_id.as_deref() == Some(ws)
                && rt
                    .agents
                    .delete_session(&st.session_id, true)
                    .unwrap_or(false)
            {
                purged += 1;
            }
        }
    }
    AcpDispatchOutcome::ok(id, json!({ "purged": purged }))
}

pub(crate) fn handle_permission_respond(
    rt: &Arc<DaemonRuntime>,
    id: Option<Value>,
    params: &Value,
) -> AcpDispatchOutcome {
    let Some(sid) = params.get("sessionId").and_then(Value::as_str) else {
        return AcpDispatchOutcome::err(id, -32602, "missing sessionId");
    };
    let req_id = params
        .get("requestId")
        .or_else(|| params.get("request_id"))
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let dec_str = params
        .get("decision")
        .or_else(|| params.get("optionId"))
        .and_then(Value::as_str)
        .unwrap_or("deny");
    let decision = match dec_str {
        "allow" | "allow_once" | "accept" => PermissionDecision::Allow,
        "allow_session" | "allow_always" | "acceptForSession" => PermissionDecision::AllowSession,
        _ => PermissionDecision::Deny,
    };
    match rt
        .agents
        .resolve_permission(&AgentSessionId::new(sid), req_id, decision)
    {
        Ok(()) => AcpDispatchOutcome::ok(id, json!({ "resolved": true })),
        Err(e) => AcpDispatchOutcome::err(id, -32000, e),
    }
}
