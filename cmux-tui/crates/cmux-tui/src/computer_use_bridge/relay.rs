//! Computer Use on the person's other machines, over `cmux link` (no agent daemon in between).
//!
//! ```text
//! agent -> cmux computer-use mcp (machine: "box")       this machine, A
//!       -> A's link: an overlay stream to box naming Service::ComputerUse
//!       -> box's link: owner check, then [`run_for`] there
//!       -> box's cmux-tui daemon (computer-use-endpoint) -> box's worker
//! ```
//!
//! Policy (default deny, the remote relay rule): box's link serves the service only to its owner
//! (the user and team of `owner_session` in its `server.json`, matched against the identity of
//! the WireGuard key's pairing record), the peer that already gets box's trusted session socket.
//! Two methods only, [`CALL`] and [`STATE`]; nothing here spawns a process, reads a path or takes
//! a command: a call names one catalog tool and its arguments, which box's worker validates and
//! runs under box's own Computer Use policy. The origin the worker sees is built on box from the
//! link's proof, never taken from the request: `{"kind":"remote","machine":<A's install>,
//! "same_account":true}`, and a remote origin never gets more than a local one (box's
//! `computerUse.allowOwnMachines` can refuse it). A call runs in a session of its own on box
//! (`remote:<machine>:<session>`) and never hops on to a third machine.

use std::path::Path;
use std::time::Duration;

use cmux_link::dial::Service;
use cmux_remote::provider::overlay::{OverlayDialError, OwnerServiceError, dial_owner_service};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt as _, AsyncReadExt as _, AsyncWriteExt as _};

use super::client::{Caller, DaemonError, ENDPOINT_CMD, Outcome, SocketDaemon};
use super::daemon_socket::Candidate;

/// One Computer Use tool call on the far machine.
pub(crate) const CALL: &str = "computer_use_call";
/// Whether Computer Use is on there.
pub(crate) const STATE: &str = "computer_use_state";
/// The longest request line a link reads: a tool's name and arguments.
pub(crate) const MAX_REQUEST_BYTES: usize = 16 << 20;
/// The longest answer line read back: a screenshot is a few MiB of base64.
const MAX_ANSWER_BYTES: usize = 64 << 20;
/// How long one call may take there (a recording with `seconds` runs that long).
const CALL_WAIT: Duration = Duration::from_secs(330);
/// How long `list_machines` waits for one machine's state.
const STATE_WAIT: Duration = Duration::from_secs(3);

fn refused(code: &str, message: impl Into<String>) -> (String, String) {
    (code.to_owned(), message.into())
}

/// A machine name as the person sees it, without control characters.
fn machine_label(name: &str) -> String {
    let name: String = name.chars().filter(|c| !c.is_control()).take(64).collect();
    if name.trim().is_empty() { "peer".into() } else { name }
}

/// The checked parts of a call: one catalog tool, object arguments, no `machine` or `origin`.
struct CallParams {
    name: String,
    arguments: Value,
    session: String,
    label: String,
    call_id: String,
    tag: String,
}

fn parse(params: &Value) -> Result<CallParams, (String, String)> {
    let text = |key: &str, max: usize| -> Result<String, (String, String)> {
        let value = params[key].as_str().unwrap_or_default().trim();
        if value.len() > max || value.chars().any(char::is_control) {
            return Err(refused("invalid_arguments", format!("{key} is not valid")));
        }
        Ok(value.to_owned())
    };
    if params.get("origin").is_some() || params.get("machine").is_some() {
        return Err(refused("computer_use_remote_denied", "a call runs on one machine only"));
    }
    let name = text("name", 64)?;
    let tool = super::tools::find(&name)
        .ok_or_else(|| refused("unknown_tool", format!("unknown Computer Use tool {name:?}")))?;
    if tool.name == "list_machines" {
        return Err(refused(
            "computer_use_remote_denied",
            "list_machines runs on the caller's machine",
        ));
    }
    let arguments = match params.get("arguments") {
        None | Some(Value::Null) => json!({}),
        Some(Value::Object(map)) => {
            if map.contains_key("machine") || map.contains_key("origin") {
                return Err(refused(
                    "computer_use_remote_denied",
                    "a call runs on one machine only",
                ));
            }
            Value::Object(map.clone())
        }
        Some(_) => return Err(refused("invalid_arguments", "arguments must be an object")),
    };
    let session = text("session", 256)?;
    let call_id = text("call_id", 128)?;
    if session.is_empty() || call_id.is_empty() {
        return Err(refused("invalid_arguments", "session and call_id are required"));
    }
    Ok(CallParams {
        name,
        arguments,
        session,
        label: text("label", 120)?,
        call_id,
        tag: text("tag", 240)?,
    })
}

/// This machine's daemon: the session socket the link serves, else the usual lookup.
fn local_daemon(session_socket: Option<&Path>) -> SocketDaemon {
    match session_socket {
        Some(path) => SocketDaemon::from_candidates(vec![Candidate {
            path: path.to_path_buf(),
            source: "the link's session socket",
        }]),
        None => SocketDaemon::from_env(),
    }
}

/// Run one call here for paired machine `machine`, which the link proved is this machine's
/// owner. Blocking: a link runs it on a blocking thread.
pub(crate) fn run_for(
    params: &Value,
    machine: &str,
    session_socket: Option<&Path>,
) -> Result<Value, (String, String)> {
    let call = parse(params)?;
    let machine = machine_label(machine);
    let origin = json!({"kind": "remote", "machine": machine, "same_account": true});
    let session = format!("remote:{machine}:{}", call.session);
    let label = if call.label.is_empty() {
        format!("An agent on {machine}")
    } else {
        format!("{} on {machine}", call.label)
    };
    let caller = Caller::new(local_daemon(session_socket), session, label).with_origin(origin);
    caller.set_cursor_tag(&call.tag);
    match caller.call(&call.name, &call.arguments, &call.call_id) {
        Outcome::Output(out) => Ok(json!({"result": out.to_json()})),
        Outcome::Off(reason) => Ok(json!({"state": "off", "reason": reason})),
        Outcome::Failed { code, message } => {
            let retry = code == "computer_use_unavailable";
            Err(refused(if retry { "unreachable" } else { &code }, message))
        }
    }
}

/// Whether Computer Use is on here, for a caller already admitted. Blocking.
pub(crate) fn state_here(session_socket: Option<&Path>) -> Value {
    match local_daemon(session_socket).request(ENDPOINT_CMD, json!({})) {
        Ok(data) => {
            json!({"state": data.get("state").and_then(Value::as_str).unwrap_or("unavailable")})
        }
        Err(_) => json!({"state": "unavailable"}),
    }
}

/// A failed dial as the bridge's refusal; `unreachable` is retried by the caller.
fn dial_refusal(machine: &str, error: OwnerServiceError) -> DaemonError {
    let (code, message) = match error {
        OwnerServiceError::Dial(OverlayDialError::LinkUnavailable(why)) => (
            "link_unavailable",
            format!(
                "this machine's cmux link is not running ({why}); `cmux link ensure` starts it"
            ),
        ),
        OwnerServiceError::Dial(OverlayDialError::Refused {
            error: Some(cmux_link::dial::DialError::UnknownHost),
            ..
        }) => ("unknown_machine", format!("this machine's running cmux link pairs no {machine}")),
        OwnerServiceError::Dial(error) => ("unreachable", error.to_string()),
        OwnerServiceError::Refused { reason, error } => {
            return DaemonError::Refused { code: reason, message: error };
        }
        closed @ OwnerServiceError::Closed => ("computer_use_remote_denied", closed.to_string()),
    };
    DaemonError::Refused { code: code.to_owned(), message }
}

/// One request to `install`'s link and its answer line.
async fn request(
    install: &str,
    method: &str,
    params: Value,
    wait: Duration,
) -> Result<Value, DaemonError> {
    let socket = crate::link::machines::link_socket();
    let stream = dial_owner_service(&socket, install, Service::ComputerUse, None)
        .await
        .map_err(|error| dial_refusal(install, error))?;
    let mut reader = tokio::io::BufReader::new(stream);
    let mut line = json!({"id": 1, "method": method, "params": params}).to_string();
    line.push('\n');
    let lost = |why: String| DaemonError::Refused { code: "unreachable".into(), message: why };
    reader.get_mut().write_all(line.as_bytes()).await.map_err(|e| lost(e.to_string()))?;
    let mut answer = Vec::new();
    let mut limited = (&mut reader).take(MAX_ANSWER_BYTES as u64 + 1);
    let read = limited.read_until(b'\n', &mut answer);
    match tokio::time::timeout(wait, read).await {
        Ok(Ok(_)) if answer.last() == Some(&b'\n') => {}
        Ok(Ok(_)) => return Err(lost(format!("{install} closed the call before answering"))),
        Ok(Err(error)) => return Err(lost(error.to_string())),
        Err(_) => return Err(lost(format!("{install} did not answer in {} s", wait.as_secs()))),
    }
    let answer: Value = serde_json::from_slice(&answer)
        .map_err(|_| lost(format!("{install} sent an answer this cmux cannot read")))?;
    if let Some(result) = answer.get("result") {
        return Ok(result.clone());
    }
    let error = &answer["error"];
    Err(DaemonError::Refused {
        code: error["code"].as_str().unwrap_or("refused").to_owned(),
        message: error["message"].as_str().unwrap_or("the machine refused the call").to_owned(),
    })
}

fn runtime() -> Result<tokio::runtime::Runtime, DaemonError> {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| DaemonError::Unreachable(format!("could not start Tokio: {e}")))
}

/// One call on the paired machine `params.machine` names (the bridge's `remote_call`).
pub(crate) fn call_machine(mut params: Value) -> Result<Value, DaemonError> {
    let machine = params
        .as_object_mut()
        .and_then(|map| map.remove("machine"))
        .and_then(|machine| machine.as_str().map(str::to_owned))
        .unwrap_or_default();
    let record = crate::link::machines::find(&machine).ok_or_else(|| DaemonError::Refused {
        code: "unknown_machine".into(),
        message: format!("no machine named {machine:?}; see list_machines"),
    })?;
    runtime()?.block_on(request(&record.install, CALL, params, CALL_WAIT))
}

/// The paired machines and whether Computer Use is on there (the bridge's `machines`).
pub(crate) fn machines() -> Result<Value, DaemonError> {
    let peers = crate::link::machines::paired();
    if peers.is_empty() {
        return Ok(json!({"machines": []}));
    }
    let rows = runtime()?.block_on(async {
        let mut asks = tokio::task::JoinSet::new();
        for record in peers {
            asks.spawn(async move {
                let state = request(&record.install, STATE, json!({}), STATE_WAIT).await;
                let (reachable, computer_use) = match state {
                    Ok(state) => (
                        true,
                        state.get("state").and_then(Value::as_str).unwrap_or("unknown").to_owned(),
                    ),
                    Err(DaemonError::Refused { code, .. }) if code == "unreachable" => {
                        (false, "unknown".to_owned())
                    }
                    Err(_) => (true, "refused".to_owned()),
                };
                json!({"name": record.install, "reachable": reachable, "via": "link",
                    "computer_use": computer_use})
            });
        }
        let mut rows = Vec::new();
        while let Some(row) = asks.join_next().await {
            if let Ok(row) = row {
                rows.push(row);
            }
        }
        rows
    });
    Ok(json!({"machines": rows}))
}

/// Read one request line of at most [`MAX_REQUEST_BYTES`] from `reader`: None at its end, at a
/// cut or longer line, or after `idle` with nothing.
pub(crate) async fn read_request<R>(reader: &mut R, idle: Duration) -> Option<Value>
where
    R: tokio::io::AsyncBufRead + Unpin,
{
    let mut bytes = Vec::new();
    let mut limited = (&mut *reader).take(MAX_REQUEST_BYTES as u64 + 1);
    let read = limited.read_until(b'\n', &mut bytes);
    match tokio::time::timeout(idle, read).await {
        Ok(Ok(_)) if bytes.last() == Some(&b'\n') => serde_json::from_slice(&bytes).ok(),
        _ => None,
    }
}
