//! The background-process methods (`hub/processes.rs`,
//! docs/background-processes.md): `_acpmux/process/list {sessionId?, limit?, cursor?}` (without
//! `limit`, the newest processes that fit one reply, and `omitted`: `Hub::list_processes_reply`),
//! `_acpmux/process/tail {processId, fromByte?, maxBytes?}` and
//! `_acpmux/process/kill {processId, sessionId?, signal?}` (a named chat must
//! be the process's),
//! `_acpmux/process/background {sessionId, toolCallId?}` (Ctrl-B),
//! `_acpmux/process/census {callerSession?}` (every process and lock acpmux owns on this machine,
//! what `acpmux ps --json` prints: [`census`]), and the
//! `_acpmux/process_update {process}` notification.
//!
//! Routed before every other method (`chats.rs`), like the secret methods:
//! they never reach a peer, and they check their own callers. Only this
//! machine's clients (the unix socket and the local app) get them: a
//! process's command line and output are local state, and a kill acts on
//! a local process (and Ctrl-B moves one), so a remote WebSocket device and
//! a peer daemon are refused before anything is read.

use super::{Conn, HubEvent, str_param};
use crate::hub::Hub;
use crate::hub::processes::{ProcessListOrder, ProcessListState};
use crate::protocol::process::ProcessBackgroundParams;
use crate::rpc::{Message, RpcError, method};
use serde_json::{Value, json};
use std::sync::Arc;
use std::sync::atomic::Ordering;

/// The reply to a process method, or None for any other method.
pub(super) async fn dispatch(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: &Value,
) -> Option<Result<Value, RpcError>> {
    if !matches!(
        m,
        method::MUX_PROCESS_LIST
            | method::MUX_PROCESS_TAIL
            | method::MUX_PROCESS_KILL
            | method::MUX_PROCESS_BACKGROUND
            | method::MUX_PROCESS_CENSUS
    ) {
        return None;
    }
    if conn.origin.web_class() {
        return Some(Err(RpcError::method_not_found(&format!(
            "{m} (not served to a remote WebSocket connection or a peer)"
        ))));
    }
    Some(handle(hub, m, params).await)
}

async fn handle(hub: &Arc<Hub>, m: &str, params: &Value) -> Result<Value, RpcError> {
    if m == method::MUX_PROCESS_CENSUS {
        return census(hub, params).await;
    }
    if m == method::MUX_PROCESS_LIST {
        let paging = process_page_params(params)?;
        let recent = recent_param(params)?;
        let within = byte_param(params, "endedWithin")?;
        let calls = calls_param(params)?;
        let order = order_param(params)?;
        let state_filter = state_param(params)?;
        let summary = summary_param(params)?;
        let has_page_options = order.is_some() || state_filter.is_some() || summary.is_some();
        if recent.is_some() && paging.is_some() {
            return Err(RpcError::invalid_params("recent does not take limit or cursor"));
        }
        if within.is_some() && recent.is_none() {
            return Err(RpcError::invalid_params("endedWithin requires recent"));
        }
        if calls.is_some() && (recent.is_some() || paging.is_some() || has_page_options) {
            return Err(RpcError::invalid_params(
                "calls takes no recent, limit, cursor, order, state or summary",
            ));
        }
        if has_page_options && paging.is_none() {
            return Err(RpcError::invalid_params("order, state and summary require limit"));
        }
        return match params.get("sessionId").filter(|v| !v.is_null()) {
            None if recent.is_some() || calls.is_some() => Err(RpcError::invalid_params(
                "a recent process list or one by calls requires a sessionId",
            )),
            None if paging.is_some() => {
                Err(RpcError::invalid_params("paged process lists require a sessionId"))
            }
            None => Ok(hub.list_processes_reply(None)),
            Some(key) => {
                let key = key
                    .as_str()
                    .ok_or_else(|| RpcError::invalid_params("sessionId must be a string"))?;
                let session = hub.resolve(key)?;
                if let Some(recent) = recent {
                    return hub.list_recent_processes(&session, recent, within);
                }
                if let Some(calls) = calls {
                    return Ok(hub.list_call_processes(&session, &calls));
                }
                match paging {
                    Some((limit, cursor)) if has_page_options => hub.list_processes_page_filtered(
                        &session,
                        limit,
                        cursor,
                        order.unwrap_or_default(),
                        state_filter.unwrap_or_default(),
                        summary.unwrap_or(false),
                    ),
                    Some((limit, cursor)) => hub.list_processes_page(&session, limit, cursor),
                    None => Ok(hub.list_processes_reply(Some(&session))),
                }
            }
        };
    }
    if m == method::MUX_PROCESS_BACKGROUND {
        let p: ProcessBackgroundParams = serde_json::from_value(params.clone())
            .map_err(|e| RpcError::invalid_params(format!("bad params: {e}")))?;
        return hub.background_work(&p.session_id, p.tool_call_id.as_deref()).await;
    }
    let id = str_param(params, "processId")
        .ok_or_else(|| RpcError::invalid_params("processId is required"))?;
    if m == method::MUX_PROCESS_TAIL {
        let from = byte_param(params, "fromByte")?;
        let max = byte_param(params, "maxBytes")?;
        return hub.tail_process(id, from, max).await;
    }
    // Claude Code's stop_task has no signal: both stop the task.
    match params.get("signal").filter(|v| !v.is_null()) {
        None => {}
        Some(signal) if matches!(signal.as_str(), Some("term" | "kill")) => {}
        Some(_) => return Err(RpcError::invalid_params("signal must be term or kill")),
    }
    // A kill that names its chat (the agent pane's, whose host lets it name only a chat in the
    // pane's scope) stops only a process of that chat.
    if let Some(key) = params.get("sessionId").filter(|v| !v.is_null()) {
        let key =
            key.as_str().ok_or_else(|| RpcError::invalid_params("sessionId must be a string"))?;
        let session = hub.resolve(key)?;
        if id.split_once('/').map(|(sid, _)| sid) != Some(session.id.as_str()) {
            return Err(RpcError::invalid_params("processId is not a process of sessionId")
                .with_data(json!({"reason": "process.other_session"})));
        }
    }
    hub.kill_process(id).await
}

/// `_acpmux/process/census {callerSession?}`: the census `acpmux ps --json` prints
/// (`cli/process_census.rs`), built by the same code, so an agent or the app reads acpmux's own
/// judgment of each process (whose it is now, and whether it is in use, idle or a proven orphan)
/// instead of guessing from a command line. Read-only: it ends nothing and removes nothing.
///
/// Each session's status comes from this hub, never from a connection to this daemon's own
/// socket. The process and lock reads block (every process's environment, each host's lock), so
/// they run on the blocking pool. `callerSession` names the asker's session, whose processes read
/// `yours` instead of `live` and are never `orphaned` or a gc candidate, as `acpmux ps` run in
/// that session reads them; it changes no state. Any local client may name any session, as any
/// local process may run `acpmux ps` with that session's environment.
///
/// A census too large for one reply has its longest command lines cut (`fit_census`); one that
/// still does not fit is refused with a pointer to `acpmux ps --json`, never sent over the cap.
#[cfg(not(unix))]
async fn census(_hub: &Arc<Hub>, _params: &Value) -> Result<Value, RpcError> {
    // `cli::process_census` reads /proc and ps, which this platform has no arm for yet.
    Err(RpcError::internal("the process census runs on unix only")
        .with_data(json!({"reason": "census.unsupported"})))
}

#[cfg(unix)]
async fn census(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    use crate::process_census::{self, SessionInfo, Sessions};
    let caller = match params.get("callerSession").filter(|v| !v.is_null()) {
        None => None,
        Some(Value::String(s)) if !s.is_empty() => Some(s.clone()),
        Some(_) => {
            return Err(RpcError::invalid_params("callerSession must be a nonempty session id"));
        }
    };
    let blocking_failed = |e: tokio::task::JoinError| RpcError::internal(format!("census: {e}"));
    let gathered = tokio::task::spawn_blocking(move || process_census::gather(caller.as_deref()))
        .await
        .map_err(blocking_failed)?;
    let wanted = gathered.session_ids();
    let mut sessions: Sessions =
        wanted.iter().map(|id| (id.clone(), SessionInfo::gone())).collect();
    for session in hub.session_handles() {
        if let Some(info) = sessions.get_mut(session.id.as_str()) {
            *info = session.read_meta(|m| SessionInfo {
                status: Some(m.status.to_string()),
                updated_at: Some(m.updated_at),
            });
        }
    }
    let mut census =
        tokio::task::spawn_blocking(move || process_census::build(&gathered, &sessions, true))
            .await
            .map_err(blocking_failed)?;
    if !process_census::fit_census(&mut census, crate::hub::reply_fit::REPLY_BYTES) {
        return Err(RpcError::internal(
            "census too large for one reply even with command lines cut; run `acpmux ps --json`",
        )
        .with_data(json!({"reason": "census.too_large"})));
    }
    Ok(census)
}

/// An opt-in process page. A bare cursor must never silently fall back to a full
/// list, and an unbounded requested limit is capped to a modest page size.
fn process_page_params(params: &Value) -> Result<Option<(usize, Option<&str>)>, RpcError> {
    let cursor = match params.get("cursor").filter(|v| !v.is_null()) {
        None => None,
        Some(Value::String(id)) if !id.is_empty() => Some(id.as_str()),
        Some(_) => return Err(RpcError::invalid_params("cursor must be a nonempty process ID")),
    };
    let Some(value) = params.get("limit").filter(|v| !v.is_null()) else {
        if cursor.is_some() {
            return Err(RpcError::invalid_params("cursor requires limit"));
        }
        return Ok(None);
    };
    let limit = value
        .as_u64()
        .filter(|&n| n > 0)
        .ok_or_else(|| RpcError::invalid_params("limit must be a positive integer"))?;
    let bounded = usize::try_from(limit).unwrap_or(usize::MAX).min(1_000);
    Ok(Some((bounded, cursor)))
}

/// `order`: `"oldest"` (default append order) or `"newest"` (reverse order).
fn order_param(params: &Value) -> Result<Option<ProcessListOrder>, RpcError> {
    match params.get("order").filter(|v| !v.is_null()) {
        None => Ok(None),
        Some(Value::String(s)) if s == "oldest" => Ok(Some(ProcessListOrder::Oldest)),
        Some(Value::String(s)) if s == "newest" => Ok(Some(ProcessListOrder::Newest)),
        Some(_) => Err(RpcError::invalid_params("order must be \"oldest\" or \"newest\"")),
    }
}

/// `state`: `"all"` (default), `"running"`, or `"finished"`.
fn state_param(params: &Value) -> Result<Option<ProcessListState>, RpcError> {
    match params.get("state").filter(|v| !v.is_null()) {
        None => Ok(None),
        Some(Value::String(s)) if s == "all" => Ok(Some(ProcessListState::All)),
        Some(Value::String(s)) if s == "running" => Ok(Some(ProcessListState::Running)),
        Some(Value::String(s)) if s == "finished" => Ok(Some(ProcessListState::Finished)),
        Some(_) => {
            Err(RpcError::invalid_params("state must be \"all\", \"running\", or \"finished\""))
        }
    }
}

/// `summary`: lightweight listing mode (skip output file stat() and heavy output metadata).
fn summary_param(params: &Value) -> Result<Option<bool>, RpcError> {
    match params.get("summary").filter(|v| !v.is_null()) {
        None => Ok(None),
        Some(Value::Bool(b)) => Ok(Some(*b)),
        Some(_) => Err(RpcError::invalid_params("summary must be a boolean")),
    }
}

/// `recent`: how many ended processes a chat's page holds beside the running ones
/// (`Hub::list_recent_processes`), a positive integer, at most 1,000.
fn recent_param(params: &Value) -> Result<Option<usize>, RpcError> {
    let Some(value) = params.get("recent").filter(|v| !v.is_null()) else { return Ok(None) };
    let recent = value
        .as_u64()
        .filter(|&n| n > 0)
        .ok_or_else(|| RpcError::invalid_params("recent must be a positive integer"))?;
    Ok(Some(usize::try_from(recent).unwrap_or(usize::MAX).min(1_000)))
}

/// `calls`: the tool calls whose processes to read (`Hub::list_call_processes`), 1 to 1,000
/// nonempty strings.
fn calls_param(params: &Value) -> Result<Option<Vec<String>>, RpcError> {
    let Some(value) = params.get("calls").filter(|v| !v.is_null()) else { return Ok(None) };
    let bad = || RpcError::invalid_params("calls must be 1 to 1,000 tool call ids");
    let list =
        value.as_array().filter(|list| !list.is_empty() && list.len() <= 1_000).ok_or_else(bad)?;
    list.iter()
        .map(|call| {
            call.as_str().filter(|call| !call.is_empty()).map(str::to_owned).ok_or_else(bad)
        })
        .collect::<Result<Vec<_>, _>>()
        .map(Some)
}

/// A byte count or offset: absent, null or a non-negative integer.
fn byte_param(params: &Value, key: &str) -> Result<Option<u64>, RpcError> {
    match params.get(key).filter(|v| !v.is_null()) {
        None => Ok(None),
        Some(v) => v
            .as_u64()
            .map(Some)
            .ok_or_else(|| RpcError::invalid_params(format!("{key} must be a byte count"))),
    }
}

/// A logged `process_update` as `_acpmux/process_update`, to a connection
/// attached to its session or watching every session, never to a remote
/// WebSocket device or a peer.
pub(super) fn push_update(conn: &Conn, ev: &HubEvent) {
    let rec = &ev.record;
    if rec.dir != "mux" || rec.kind != "process_update" || ev.remote.is_some() {
        return;
    }
    if conn.origin.web_class() {
        return;
    }
    if !conn.watch_all.load(Ordering::SeqCst) && conn.sub_opts(&ev.session_id).is_none() {
        return;
    }
    let process = rec.msg.get("process").cloned().unwrap_or(Value::Null);
    conn.send(&Message::notification(method::MUX_PROCESS_UPDATE, json!({"process": process})));
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "processes_process_page_params_tests.rs"]
mod process_page_params_tests;
