//! The background-task methods (`hub/bg_tasks.rs`, docs/hibernation.md):
//! `_acpmux/bg/start {sessionId, command, cwd?, description?, notify?}`, `_acpmux/bg/list {sessionId, running?, ids?}`,
//! `_acpmux/bg/output {sessionId, id, fromByte?, maxBytes?}` and `_acpmux/bg/stop {sessionId, id}`.
//! The agent's list and stop also take `callerSubagent` (set by its MCP server), and `all` or
//! `force_other_owner`: see `handle`.
//!
//! Like the process methods (`processes.rs`) they are local: a task's command line, output and
//! stop never leave the machine, so a remote WebSocket device and a peer are refused. Only the
//! chat's own agent (a connection that proved it runs in that chat, `hub/person.rs` (a): the
//! `acpmux` MCP server) and the person reach a chat's tasks.

use super::{Conn, str_param};
use crate::hub::{BgListFilter, BgScope, Hub};
use crate::rpc::{RpcError, method};
use serde_json::{Value, json};
use std::sync::Arc;

/// The reply to a background-task method, or None for any other method.
pub(super) async fn dispatch(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: &Value,
) -> Option<Result<Value, RpcError>> {
    if !matches!(
        m,
        method::MUX_BG_START | method::MUX_BG_LIST | method::MUX_BG_OUTPUT | method::MUX_BG_STOP
    ) {
        return None;
    }
    if conn.origin.web_class() {
        return Some(Err(RpcError::method_not_found(&format!(
            "{m} (not served to a remote WebSocket connection or a peer)"
        ))));
    }
    Some(handle(hub, conn, m, params).await)
}

async fn handle(hub: &Arc<Hub>, conn: &Conn, m: &str, params: &Value) -> Result<Value, RpcError> {
    let key = str_param(params, "sessionId")
        .ok_or_else(|| RpcError::invalid_params("sessionId is required"))?;
    let session = hub.resolve(key)?;
    // The chat's own agent (its proven caller token) or the person; nothing else.
    if conn.caller() != Some(session.id.as_str()) && !conn.is_person() {
        return Err(RpcError::invalid_params("a chat reaches only its own background tasks"));
    }
    let byte = |k: &str| match params.get(k).filter(|v| !v.is_null()) {
        None => Ok(None),
        Some(v) => v
            .as_u64()
            .map(Some)
            .ok_or_else(|| RpcError::invalid_params(format!("{k} must be a byte count"))),
    };
    let id = || str_param(params, "id").ok_or_else(|| RpcError::invalid_params("id is required"));
    let subagent = caller_subagent(params);
    // A list or stop by the chat's own agent (its caller-token connection, the `acpmux` MCP
    // server) acts on the tasks its caller started: that subagent's, or with none the lead's
    // (`hub::BgScope`). `wide` (`all` for a list, `force_other_owner` for a stop) widens it to
    // every task. The person, on its own connection, always reaches every task.
    let own_agent = conn.caller() == Some(session.id.as_str());
    let scope = |wide: &str| -> Result<BgScope, RpcError> {
        let widened = match params.get(wide).filter(|v| !v.is_null()) {
            None => false,
            Some(v) => v
                .as_bool()
                .ok_or_else(|| RpcError::invalid_params(format!("{wide} must be true or false")))?,
        };
        Ok(if own_agent && !widened { BgScope::Caller(subagent.clone()) } else { BgScope::Every })
    };
    match m {
        method::MUX_BG_START => {
            let command = str_param(params, "command")
                .ok_or_else(|| RpcError::invalid_params("command is required"))?;
            let cwd = str_param(params, "cwd").filter(|c| !c.is_empty()).map(Into::into);
            let description = str_param(params, "description").map(str::to_owned);
            // Off unless asked: the `acpmux` MCP server's `bg_start` asks by default.
            let notify = match params.get("notify").filter(|v| !v.is_null()) {
                None => false,
                Some(v) => v
                    .as_bool()
                    .ok_or_else(|| RpcError::invalid_params("notify must be true or false"))?,
            };
            // The task prints its outcome last (`run_wait`): its summary line once it ended.
            let result_line = params.get("resultLine").and_then(Value::as_bool).unwrap_or(false);
            // `filler`: its scope runs at `CPUWeight=idle` where CPU classes are on (RFD 0182 B2).
            let class = crate::session_budget::TaskClass::parse(str_param(params, "class"))
                .map_err(RpcError::invalid_params)?;
            // The Claude Code subagent whose MCP call starts it (`subagent_call.rs`), `{id, type}`:
            // a label its commands carry, as its Bash calls do; the session's token is the proof.
            // The Bash call acpmux's hook rewrote into this start (`bg_hook.rs`): the process
            // registry lists the task under it.
            let tool_call = str_param(params, "toolCallId").map(str::to_owned);
            hub.bg_start(
                &session,
                command,
                cwd,
                description,
                notify,
                result_line,
                subagent,
                tool_call,
                class,
            )
            .await
        }
        method::MUX_BG_LIST => {
            Ok(hub.bg_list_where(&session, &scope("all")?, &list_filter(params)?))
        }
        // The chat's own agent reading a task's end (`bg_output`, or `run_wait` given a task)
        // is told it (`hub::Hub::bg_output_as`); `all` reads no wider, so it takes no part.
        method::MUX_BG_OUTPUT => {
            let scope = if own_agent { BgScope::Caller(subagent.clone()) } else { BgScope::Every };
            hub.bg_output_as(&session, id()?, byte("fromByte")?, byte("maxBytes")?, &scope)
        }
        _ => hub.bg_stop_as(&session, id()?, &scope("force_other_owner")?).await,
    }
}

/// The Claude Code subagent a call names (`callerSubagent`, `{id, type}`, plain words), which
/// the `acpmux` MCP server sets from the call's tool use id and never takes from the agent.
/// A list's `running: true` (only running tasks) and `ids: [...]` (only those tasks): a caller
/// that asks after its live tasks or one task gets those, not every task the chat ever ran.
fn list_filter(params: &Value) -> Result<BgListFilter, RpcError> {
    let running = match params.get("running").filter(|v| !v.is_null()) {
        None => false,
        Some(v) => {
            v.as_bool().ok_or_else(|| RpcError::invalid_params("running must be true or false"))?
        }
    };
    let ids = match params.get("ids").filter(|v| !v.is_null()) {
        None => None,
        Some(v) => Some(
            v.as_array()
                .and_then(|a| a.iter().map(|i| i.as_str().map(str::to_owned)).collect())
                .ok_or_else(|| RpcError::invalid_params("ids must be a list of task ids"))?,
        ),
    };
    Ok(BgListFilter { running, ids })
}

fn caller_subagent(params: &Value) -> Option<Value> {
    let sub = params.get("callerSubagent")?;
    let word = |key: &str| {
        sub.get(key).and_then(Value::as_str).filter(|w| crate::cli::sender::subagent_word(w))
    };
    Some(json!({"id": word("id")?, "type": word("type")?}))
}
