//! Native cmux NEXT workspace dispatch for top-level `cmux ssh [user@]host`.
//!
//! When `cmux ssh [user@]host` runs inside cmux NEXT (an app terminal pane, an
//! environment with `CMUX_SOCKET_PATH`, or an explicit `--app-socket`), it asks
//! the running cmux NEXT app to connect and open a new native workspace for the
//! SSH host instead of nesting `cmux-tui` inside the terminal pane.
//!
//! Explicit TUI attach stays available via `cmux ssh --tui ...` or
//! `cmux remote ssh ...`. TUI-only transport flags (such as `--headless`,
//! `--local-socket`, `--bench`, `--upgrade`, `--repo`, `--carrier`, `--ssh`,
//! `--ssh-arg`) and invocations outside cmux NEXT continue through
//! `remote_cli::run`.

use std::path::Path;

use serde_json::{Map, Value, json};

use super::{GlobalArgs, OutputMode, app, pane_context, parse_globals, wire};

/// Parsed native `cmux ssh` request for the cmux NEXT app.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct NativeSshRequest {
    pub destination: String,
    pub session: Option<String>,
    pub binary: Option<String>,
    pub state_dir: Option<String>,
    pub name: Option<String>,
    pub focus: bool,
}

/// Decision for a top-level `cmux ssh` invocation (pure, testable without sockets).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum SshPlan {
    /// Let normal CLI / remote_cli handling run unchanged.
    PassThrough,
    /// Strip `--tui` and run `remote_cli`.
    RunTui(Vec<String>),
    /// Open a native workspace in the running cmux NEXT app.
    OpenNative(NativeSshRequest),
}

/// Inspects `raw_args` before `normalize_remote_resource_args` strips `remote`.
///
/// For `--tui`, mutates `raw_args` in place to strip `--tui` and returns `None`
/// so normal `remote_cli::run` executes. For `cmux remote ssh ...`, returns `None`.
pub(crate) fn try_dispatch(raw_args: &mut Vec<String>) -> Option<i32> {
    let Ok((global, command_args)) = parse_globals(raw_args) else {
        return None;
    };
    if command_args.first().map(String::as_str) != Some("ssh") {
        return None;
    }
    let rest = command_args.get(1..).unwrap_or_default();
    let in_app = is_inside_cmux_next(&global)
        && pane_context::app_reachable(global.app_socket.as_deref());
    match plan_ssh(rest, in_app) {
        SshPlan::PassThrough => None,
        SshPlan::RunTui(stripped) => {
            let mut argv = Vec::with_capacity(stripped.len().saturating_add(1));
            argv.push("ssh".to_owned());
            argv.extend(stripped);
            *raw_args = argv;
            None
        }
        SshPlan::OpenNative(request) => Some(open_native(&global, &request)),
    }
}

/// Pure routing planner for the arguments after `cmux ssh`.
pub(super) fn plan_ssh(rest: &[String], inside_cmux_next: bool) -> SshPlan {
    if let Some(stripped) = strip_tui_flag(rest) {
        return SshPlan::RunTui(stripped);
    }
    if !inside_cmux_next {
        return SshPlan::PassThrough;
    }
    match parse_native_ssh(rest) {
        Some(request) => SshPlan::OpenNative(request),
        None => SshPlan::PassThrough,
    }
}

/// Removes `--tui` when present as a flag (not as the value of another option).
/// Returns `Some(stripped)` if `--tui` was found, or `None` otherwise.
fn strip_tui_flag(args: &[String]) -> Option<Vec<String>> {
    let mut found = false;
    let mut out = Vec::with_capacity(args.len());
    let mut skip_next = false;
    for arg in args {
        if skip_next {
            skip_next = false;
            out.push(arg.clone());
            continue;
        }
        if arg == "--" {
            out.push(arg.clone());
            // Everything after `--` is positional; copy verbatim.
            let remaining_start = out.len();
            if let Some(tail) = args.get(remaining_start..) {
                out.extend(tail.iter().cloned());
            }
            break;
        }
        if arg == "--tui" {
            found = true;
            continue;
        }
        if takes_next_value(arg) {
            skip_next = true;
        }
        out.push(arg.clone());
    }
    found.then_some(out)
}

fn takes_next_value(arg: &str) -> bool {
    matches!(
        arg,
        "--session"
            | "--remote-binary"
            | "--binary"
            | "--remote-state-dir"
            | "--state-dir"
            | "--name"
            | "--ssh-arg"
            | "--ssh-binary"
            | "--lanes"
            | "--agent-hooks"
            | "--repo"
            | "--local-socket"
            | "--connect-timeout-seconds"
            | "--reconnect-attempts"
            | "--reconnect-initial-ms"
            | "--reconnect-max-ms"
            | "--reconnect-attempt-timeout-ms"
            | "--reconnect-jitter"
            | "--heartbeat-interval-ms"
            | "--heartbeat-timeout-ms"
            | "--remote-mux-socket"
            | "--via-machine"
            | "--invite-file"
            | "--daemon"
            | "--device-name"
            | "--relay-route"
            | "--relay-slot"
            | "--relay-ticket-file"
            | "--relay-ticket-command"
            | "--relay-ticket-command-arg"
            | "--iroh-relay"
            | "--iroh-address"
            | "--iroh-path"
            | "--wireguard-config"
            | "--wireguard-hub"
    )
}

/// Parses `cmux ssh` arguments when they are compatible with native workspace opening.
/// Returns `None` for `--help`, missing destination, or any TUI/transport-only option.
fn parse_native_ssh(args: &[String]) -> Option<NativeSshRequest> {
    let mut destination: Option<String> = None;
    let mut session: Option<String> = None;
    let mut binary: Option<String> = None;
    let mut state_dir: Option<String> = None;
    let mut name: Option<String> = None;
    let mut focus = true;
    let mut index = 0;

    while let Some(arg) = args.get(index) {
        match arg.as_str() {
            "-h" | "--help" => return None,
            "--no-focus" => {
                focus = false;
                index += 1;
            }
            "--focus" => {
                focus = true;
                index += 1;
            }
            "--session" => {
                session = Some(args.get(index + 1)?.clone());
                index += 2;
            }
            "--remote-binary" | "--binary" => {
                binary = Some(args.get(index + 1)?.clone());
                index += 2;
            }
            "--remote-state-dir" | "--state-dir" => {
                state_dir = Some(args.get(index + 1)?.clone());
                index += 2;
            }
            "--name" => {
                name = Some(args.get(index + 1)?.clone());
                index += 2;
            }
            value if value.starts_with("--session=") => {
                session = value.split_once('=').map(|(_, v)| v.to_owned());
                index += 1;
            }
            value if value.starts_with("--remote-binary=") || value.starts_with("--binary=") => {
                binary = value.split_once('=').map(|(_, v)| v.to_owned());
                index += 1;
            }
            value if value.starts_with("--remote-state-dir=") || value.starts_with("--state-dir=") => {
                state_dir = value.split_once('=').map(|(_, v)| v.to_owned());
                index += 1;
            }
            value if value.starts_with("--name=") => {
                name = value.split_once('=').map(|(_, v)| v.to_owned());
                index += 1;
            }
            value if value.starts_with('-') => {
                // Any other flag (e.g. --headless, --bench, --ssh-arg, --repo, --upgrade,
                // --carrier, --ssh, --lanes, --local-socket) stays on the TUI/remote_cli path.
                return None;
            }
            value => {
                if destination.is_some() {
                    return None;
                }
                destination = Some(value.to_owned());
                index += 1;
            }
        }
    }

    let destination = destination.filter(|d| !d.trim().is_empty())?;
    Some(NativeSshRequest { destination, session, binary, state_dir, name, focus })
}

fn is_inside_cmux_next(global: &GlobalArgs) -> bool {
    if global.app_socket.is_some() {
        return true;
    }
    if matches!(pane_context::innermost(), pane_context::Innermost::AppPane) {
        return true;
    }
    std::env::var_os("CMUX_SOCKET_PATH")
        .is_some_and(|value| !value.to_string_lossy().trim().is_empty())
}

pub(super) fn rpc_params(request: &NativeSshRequest) -> Value {
    let mut params = Map::new();
    params.insert("destination".into(), json!(request.destination));
    params.insert("focus".into(), json!(request.focus));
    params.insert("new_workspace".into(), json!(true));
    if let Some(session) = &request.session {
        params.insert("session".into(), json!(session));
    }
    if let Some(binary) = &request.binary {
        params.insert("binary".into(), json!(binary));
    }
    if let Some(state_dir) = &request.state_dir {
        params.insert("state_dir".into(), json!(state_dir));
    }
    if let Some(name) = &request.name {
        params.insert("name".into(), json!(name));
    }
    Value::Object(params)
}

fn fallback_action_params(request: &NativeSshRequest) -> Value {
    let mut args = Map::new();
    args.insert("destination".into(), json!(request.destination));
    if let Some(session) = &request.session {
        args.insert("session".into(), json!(session));
    }
    if let Some(binary) = &request.binary {
        args.insert("binary".into(), json!(binary));
    }
    if let Some(state_dir) = &request.state_dir {
        args.insert("stateDir".into(), json!(state_dir));
    }
    if let Some(name) = &request.name {
        args.insert("name".into(), json!(name));
    }
    let mut params = app::action_run_params("remote.connect", app::ActionName::Any, "cli");
    params.insert("focus".into(), json!(request.focus));
    params.insert("arguments".into(), Value::Object(args));
    Value::Object(params)
}

fn open_native(global: &GlobalArgs, request: &NativeSshRequest) -> i32 {
    let mut stream = match app::connect_command(global) {
        Ok(stream) => stream,
        Err(error) => return wire::print_local_error(&error, global.output, 3),
    };
    let params = rpc_params(request);
    match app::exchange(&mut stream, "remote.ssh", params, app::WAITING_RUN_TIMEOUT) {
        Ok(Ok(result)) => print_success(global.output, request, &result),
        Ok(Err(error)) if is_method_not_found(&error) => {
            // Older cmux NEXT build without `remote.ssh`: fall back to `action.run remote.connect`.
            let mut retry_stream = match app::connect_command(global) {
                Ok(stream) => stream,
                Err(err) => return wire::print_local_error(&err, global.output, 3),
            };
            let action_params = fallback_action_params(request);
            match app::exchange(
                &mut retry_stream,
                "action.run",
                action_params,
                app::WAITING_RUN_TIMEOUT,
            ) {
                Ok(Ok(result)) => print_success(global.output, request, &result),
                Ok(Err(err)) => wire::print_local_error(&err, global.output, 1),
                Err(err) => wire::print_local_error(
                    &json!({"code": "app.transport", "message": err, "details": {}, "retryable": false}),
                    global.output,
                    3,
                ),
            }
        }
        Ok(Err(error)) => wire::print_local_error(&error, global.output, 1),
        Err(error) => wire::print_local_error(
            &json!({"code": "app.transport", "message": error, "details": {}, "retryable": false}),
            global.output,
            3,
        ),
    }
}

fn is_method_not_found(error: &Value) -> bool {
    error.get("code").and_then(Value::as_str) == Some("method_not_found")
}

fn print_success(output: OutputMode, request: &NativeSshRequest, result: &Value) -> i32 {
    match output {
        OutputMode::Json | OutputMode::JsonLines => wire::print_local_success(result, output),
        OutputMode::Quiet => 0,
        OutputMode::Human => {
            let label = result
                .get("name")
                .and_then(Value::as_str)
                .filter(|name| !name.is_empty())
                .unwrap_or(&request.destination);
            if label == request.destination {
                println!("Opening SSH workspace for {label}...");
            } else {
                println!("Opening SSH workspace for {label} ({})...", request.destination);
            }
            0
        }
    }
}

/// Checks whether a given socket path is connectable (used by tests).
#[cfg(test)]
#[allow(dead_code)]
fn _socket_exists(path: &Path) -> bool {
    path.exists()
}

#[cfg(test)]
#[path = "ssh_native_tests.rs"]
mod tests;
