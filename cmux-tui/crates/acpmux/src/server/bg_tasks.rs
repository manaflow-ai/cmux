//! The background-task methods (`hub/bg_tasks.rs`, docs/hibernation.md):
//! `_acpmux/bg/start {sessionId, command, cwd?, description?, notify?}`, `_acpmux/bg/list {sessionId, running?, ids?}`,
//! `_acpmux/bg/output {sessionId, id, fromByte?, maxBytes?}`,
//! `_acpmux/bg/wait {sessionId, id, waitMs}` and `_acpmux/bg/stop {sessionId, id}`.
//! The agent's list and stop also take `callerSubagent` (set by its MCP server), and `all` or
//! `force_other_owner`: see `handle`.
//!
//! Like the process methods (`processes.rs`) they are local: a task's command line, output and
//! stop never leave the machine, so a remote WebSocket device and a peer are refused. Only the
//! chat's own agent (a connection that proved it runs in that chat, `hub/person.rs` (a): the
//! `acpmux` MCP server) and the person reach a chat's tasks.

#[path = "bg_wait_command.rs"]
mod wait_command;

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
        method::MUX_BG_START
            | method::MUX_BG_LIST
            | method::MUX_BG_OUTPUT
            | method::MUX_BG_WAIT
            | method::MUX_BG_STOP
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
    // Who of the chat's agent calls (`caller_of`): a subagent, the lead, or a caller no one can
    // tell (a Codex thread whose lead is not proven), which never counts as the lead.
    let own_agent = conn.caller() == Some(session.id.as_str());
    let caller = caller_of(params, &crate::web_modes::family_of(&session.meta()));
    // A list or stop by the chat's own agent (its caller-token connection) acts on the tasks its
    // caller started (`hub::BgScope`); `wide` (`all` for a list, `force_other_owner` for a stop)
    // widens it to every task. The person, on its own connection, always reaches every task.
    let scope = |wide: &str| -> Result<BgScope, RpcError> {
        let widened = match params.get(wide).filter(|v| !v.is_null()) {
            None => false,
            Some(v) => v
                .as_bool()
                .ok_or_else(|| RpcError::invalid_params(format!("{wide} must be true or false")))?,
        };
        scope_for(&caller, own_agent, widened)
    };
    match m {
        method::MUX_BG_START => {
            let command = str_param(params, "command")
                .ok_or_else(|| RpcError::invalid_params("command is required"))?;
            if let Some(reason) = wait_command::polling_refusal(command) {
                return Err(RpcError::invalid_params(reason));
            }
            // Shell and folded calls also reach this launcher without the MCP adapter.
            let (command, default_timeout) = wait_command::prepare_wait(command);
            let timeout_seconds = params
                .get("timeoutSeconds")
                .filter(|value| !value.is_null())
                .map(|value| {
                    value
                        .as_u64()
                        .filter(|seconds| {
                            *seconds > 0 && *seconds <= crate::bg_run::MAX_TIMEOUT_SECONDS
                        })
                        .ok_or_else(|| {
                            RpcError::invalid_params(format!(
                                "timeoutSeconds must be a positive whole number up to {}",
                                crate::bg_run::MAX_TIMEOUT_SECONDS
                            ))
                        })
                })
                .transpose()?
                .or(default_timeout);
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
                &command,
                cwd,
                description,
                notify,
                result_line,
                // A start by a caller no one can tell runs as the lead's: it names no owner it
                // could act for, and the lead (or the person) can stop it.
                caller.subagent(),
                tool_call,
                class,
                timeout_seconds,
            )
            .await
        }
        method::MUX_BG_LIST => {
            Ok(hub.bg_list_where(&session, &scope("all")?, &list_filter(params)?))
        }
        // The chat's own agent reading a task's end (`bg_output`, or `run_wait` given a task)
        // is told it (`hub::Hub::bg_output_as`); `all` reads no wider, so it takes no part.
        method::MUX_BG_OUTPUT | method::MUX_BG_WAIT => {
            let scope = output_scope(&caller, own_agent);
            let (id, from, max) = (id()?, byte("fromByte")?, byte("maxBytes")?);
            if m == method::MUX_BG_WAIT {
                let wait_ms =
                    params.get("waitMs").and_then(Value::as_u64).filter(|ms| *ms > 0).ok_or_else(
                        || {
                            RpcError::invalid_params(
                                "waitMs must be a positive duration in milliseconds",
                            )
                        },
                    )?;
                let bound = std::time::Duration::from_millis(wait_ms)
                    .min(crate::acpmux_mcp::bg::TASK_WAIT_MAX);
                hub.bg_wait_for_output(&session, id, bound).await?;
            }
            hub.bg_output_as(&session, id, from, max, &scope)
        }
        _ => hub.bg_stop_as(&session, id()?, &scope("force_other_owner")?).await,
    }
}

/// Who of a chat's agent makes a background-task call.
#[derive(Clone, Debug, PartialEq)]
pub(super) enum Caller {
    /// The lead agent itself.
    Lead,
    /// A subagent (`{id, type}`): a Claude Code subagent its tool use or the Bash hook marks, or
    /// a Codex thread that is not the session's own.
    Subagent(Value),
    /// A caller that cannot be told from a subagent: it acts on no one's tasks.
    Unknown,
}

impl Caller {
    fn subagent(&self) -> Option<Value> {
        match self {
            Caller::Subagent(sub) => Some(sub.clone()),
            Caller::Lead | Caller::Unknown => None,
        }
    }
}

/// Who calls, from `params` in a chat of harness family `family`. A named subagent
/// (`callerSubagent`) is that subagent; a client that says it cannot tell (`callerUnknown`) is
/// believed. Else a Claude Code chat's call is its lead's, as the hook marks each subagent's Bash
/// call and the `acpmux` MCP server each subagent's tool call (`subagent_call.rs`). A Codex chat's
/// subagents have no such mark: its call is the lead's only when the CLI proved it runs in the
/// session's own thread (`callerLead`, `cli/sender.rs` `CodexThread::Lead`); a CLI that could not
/// read the lead's thread, and the MCP server, which never knows the thread, are no one.
pub(super) fn caller_of(params: &Value, family: &str) -> Caller {
    let flag = |key: &str| params.get(key).and_then(Value::as_bool) == Some(true);
    if let Some(sub) = caller_subagent(params) {
        return Caller::Subagent(sub);
    }
    if flag("callerUnknown") || (family == "codex" && !flag("callerLead")) {
        return Caller::Unknown;
    }
    Caller::Lead
}

/// What the chat's own agent (`own_agent`) as `caller` reaches with a list or stop, unless it
/// asked for every task (`widened`): its own tasks. A caller no one can tell is refused, never
/// taken for the lead (a1435's review, 2026-12-03: a Codex subagent stopped the lead's tasks).
pub(super) fn scope_for(
    caller: &Caller,
    own_agent: bool,
    widened: bool,
) -> Result<BgScope, RpcError> {
    if !own_agent || widened {
        return Ok(BgScope::Every);
    }
    match caller {
        Caller::Lead => Ok(BgScope::Caller(None)),
        Caller::Subagent(sub) => Ok(BgScope::Caller(Some(sub.clone()))),
        Caller::Unknown => Err(RpcError::invalid_params(UNKNOWN_CALLER)),
    }
}

/// A read of a task's output: a caller no one can tell reads it as the person does, and never
/// takes its end as told (the lead still gets it).
pub(super) fn output_scope(caller: &Caller, own_agent: bool) -> BgScope {
    match caller {
        Caller::Lead | Caller::Subagent(_) if own_agent => BgScope::Caller(caller.subagent()),
        _ => BgScope::Every,
    }
}

/// The refusal of a list or stop whose caller no one can tell.
const UNKNOWN_CALLER: &str = "Not run: this call cannot tell whether the chat's lead or one of \
    its subagents makes it (a Codex chat's tool call never names its thread), so it acts on no \
    one's tasks. From your shell, `acpmux bg list` lists the tasks you started and \
    `acpmux bg stop ID` stops one (Codex names the thread that runs it); `all` or \
    `force_other_owner` acts on every task of the chat on purpose.";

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
        sub.get(key).and_then(Value::as_str).filter(|w| crate::sender::subagent_word(w))
    };
    Some(json!({"id": word("id")?, "type": word("type")?}))
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "bg_tasks_tests.rs"]
mod tests;
