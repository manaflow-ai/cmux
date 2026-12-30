//! A Cloud chat's own-place CLI and MCP calls go to the app that shows the chat (cmux#66086).
//!
//! An agent in a chat whose acpmux runs on this machine, while no app owns this daemon (a Cloud
//! machine: the person's Mac attaches to the chat over the Native owner carrier), has no terminal
//! here, so `current` named this daemon's active workspace, never the workspace that shows the
//! chat. For the calls that mean the chat's own place ([`FORWARDED`]: rename its workspace or
//! tab, post a notification, its workspace's status, progress and log, read its place), with no
//! explicit id, the CLI asks this daemon to carry the call to that app
//! (`agent-session-host-call`, cmux-tui-core `agent_session_host_call.rs`). The app decides:
//! its `CloudCallerPolicy` allows only these, on the chat's own workspace and tab, and refuses
//! everything else with a reason. With no app showing the chat (`host_call.no_app`), the call
//! runs here as before.
use std::io::{BufRead, BufReader, Write};
use std::path::Path;
use std::time::{Duration, Instant};

use serde_json::{Map, Value, json};

use super::command::plan::CALLER_SCOPES;
use super::command::{RequestPlan, WireOperation};

/// The operations that name the chat's own place when the caller names no id.
pub(in crate::cli) const FORWARDED: &[&str] = &[
    "workspace.rename",
    "tab.rename",
    "notification.create",
    "workspace_status.set",
    "workspace_status.clear",
    "workspace_progress.set",
    "workspace_progress.clear",
    "workspace_log.append",
    "workspace.get",
    "tab.get",
];
/// Longer than the daemon's own wait for the app (`HOST_CALL_WAIT`, 15 s).
const ANSWER_WAIT: Duration = Duration::from_secs(20);

/// The app's answer to one carried call.
#[derive(Debug, PartialEq)]
pub(in crate::cli) enum Answer {
    /// The app did it: its result (the chat's place and names).
    Done(Value),
    /// The app refused it, or it could not be carried: `{code, message}`.
    Refused(Value),
    /// No app shows the chat now: the call runs on this machine as before.
    NoApp,
}

/// The agent session a call is carried for: the caller is an agent (`CMUX_AGENT_SESSION`), not
/// in a terminal of this daemon (`CMUX_TUI_TERMINAL_ID`), and no app owns this daemon.
pub(in crate::cli) fn carried_session(
    env: impl Fn(&str) -> Option<String>,
    app_owns_daemon: bool,
) -> Option<String> {
    let set = |key: &str| env(key).filter(|value| !value.is_empty());
    if app_owns_daemon || set("CMUX_TUI_TERMINAL_ID").is_some() {
        return None;
    }
    set("CMUX_AGENT_SESSION")
}

/// The operation's wire name and its params when the call is one [`FORWARDED`] names and it
/// names no object by id: every caller scope is absent, `current` or `caller`, and no
/// `*_id` param (a notification's terminal) names one.
pub(in crate::cli) fn forwarded(
    operation: &str,
    params: &Map<String, Value>,
) -> Option<Map<String, Value>> {
    if !FORWARDED.contains(&operation) {
        return None;
    }
    let own = |value: &Value| matches!(value.as_str(), Some("current" | "caller"));
    for (key, value) in params {
        let scoped = CALLER_SCOPES.contains(&key.as_str()) || key.ends_with("_id");
        if scoped && !own(value) {
            return None;
        }
        if matches!(key.as_str(), "machine" | "session") && !own(value) {
            return None;
        }
    }
    Some(params.clone())
}

/// The answer object the daemon sent for a call (`{result}` or `{refused}`).
pub(in crate::cli) fn answer_of(data: &Value) -> Answer {
    if let Some(refused) = data.get("refused") {
        if refused.get("code").and_then(Value::as_str) == Some("host_call.no_app") {
            return Answer::NoApp;
        }
        return Answer::Refused(json!({
            "code": refused.get("code").and_then(Value::as_str).unwrap_or("host_call.refused"),
            "message": refused.get("message").and_then(Value::as_str).unwrap_or("the app refused this call"),
            "details": {},
            "retryable": false,
        }));
    }
    Answer::Done(data.get("result").cloned().unwrap_or_else(|| json!({})))
}

/// Carries one call over a fresh connection to the daemon at `socket`.
pub(in crate::cli) fn carry(
    socket: &Path,
    derived: bool,
    session: &str,
    operation: &str,
    params: Map<String, Value>,
) -> Answer {
    let failed = |message: String| {
        Answer::Refused(json!({"code": "transport.failed", "message": message, "details": {},
                               "retryable": true}))
    };
    let mut stream = match cmux_tui_core::server::connect_session_socket(socket, derived) {
        Ok(stream) => stream,
        Err(error) => return failed(format!("cmux: cannot reach this machine's daemon: {error}")),
    };
    let request = json!({"id": 1, "cmd": "agent-session-host-call", "agent_session": session,
                         "operation": operation, "params": params});
    if let Err(error) = writeln!(stream, "{request}").and_then(|()| stream.flush()) {
        return failed(format!("cmux: transport error: {error}"));
    }
    let _ = stream.set_read_timeout(Some(ANSWER_WAIT));
    let deadline = Instant::now() + ANSWER_WAIT;
    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    while Instant::now() < deadline {
        line.clear();
        match reader.read_line(&mut line) {
            Ok(0) | Err(_) => break,
            Ok(_) => {}
        }
        let Ok(value) = serde_json::from_str::<Value>(&line) else { continue };
        if super::resolve::is_refusal(&value) {
            return failed(format!("cmux: {}", super::resolve::REFUSED));
        }
        if value.get("id") != Some(&json!(1)) {
            continue;
        }
        if value.get("ok") == Some(&Value::Bool(true)) {
            return answer_of(value.get("data").unwrap_or(&Value::Null));
        }
        // An older daemon (no `agent-session-host-call-v1`) refuses the verb: run here as before.
        return Answer::NoApp;
    }
    failed("cmux: the app that shows this chat did not answer in time".into())
}

/// The CLI's carried call for `plan`, or `None` to send it to this daemon as before.
#[cfg(unix)]
pub(in crate::cli) fn run_cli(
    global: &super::GlobalArgs,
    plan: &RequestPlan,
    socket: &Path,
    derived: bool,
) -> Option<i32> {
    let operation = match &plan.operation {
        WireOperation::Typed(operation) => operation.wire_name(),
        WireOperation::Raw { name, .. } => name.as_str(),
    };
    let params = forwarded(operation, plan.params.as_object()?)?;
    let app = super::resolve::SocketRoute::new(socket, derived, global).app.is_some();
    let session = carried_session(|key| std::env::var(key).ok(), app)?;
    match carry(socket, derived, &session, operation, params) {
        Answer::NoApp => None,
        Answer::Done(result) => Some(super::wire::print_result(global, plan, result)),
        Answer::Refused(error) => Some(super::wire::print_operation_error(&error, global.output)),
    }
}

#[cfg(test)]
#[path = "cloud_host_call_tests.rs"]
mod tests;
