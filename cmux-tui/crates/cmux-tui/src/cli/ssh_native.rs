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

use std::fs;
use std::io::IsTerminal;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;

use cmux_process::{Command, Stdio};
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};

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
    let in_app =
        is_inside_cmux_next(&global) && pane_context::app_reachable(global.app_socket.as_deref());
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
            value
                if value.starts_with("--remote-state-dir=")
                    || value.starts_with("--state-dir=") =>
            {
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

/// Names the workspace the command ran in, so the new one goes right below that one.
pub(super) fn name_caller(params: &mut Value, workspace: Option<String>) {
    if let Some(workspace) = workspace.filter(|id| !id.trim().is_empty())
        && let Some(params) = params.as_object_mut()
    {
        params.insert("workspace".into(), json!(workspace));
    }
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
    if global.output == OutputMode::Human
        && std::io::stdin().is_terminal()
        && let Err(code) = ensure_ssh_authenticated(&request.destination)
    {
        return code;
    }
    let mut stream = match app::connect_command(global) {
        Ok(stream) => stream,
        Err(error) => return wire::print_local_error(&error, global.output, 3),
    };
    let mut params = rpc_params(request);
    if matches!(pane_context::innermost(), pane_context::Innermost::AppPane) {
        name_caller(&mut params, std::env::var("CMUX_WORKSPACE_ID").ok());
    }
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

/// Parses `[user@]host[:port]` or `ssh://[user@]host[:port]` into `(ssh_arg, port, canonical_lower)`.
/// Matches Swift's `SSHDestination.description.lowercased()` so both sides compute the same ControlPath.
pub(super) fn split_ssh_destination(raw: &str) -> (String, Option<u16>, String) {
    let trimmed = raw.trim();
    let without_scheme = if trimmed.len() >= 6
        && trimmed.get(..6).is_some_and(|p| p.eq_ignore_ascii_case("ssh://"))
    {
        let rest = trimmed.get(6..).unwrap_or_default();
        rest.strip_suffix('/').unwrap_or(rest)
    } else {
        trimmed
    };
    let (user, host_port) = match without_scheme.rsplit_once('@') {
        Some((u, hp)) => (Some(u), hp),
        None => (None, without_scheme),
    };
    let (host, port) = if let Some(rest) = host_port.strip_prefix('[') {
        match rest.split_once(']') {
            Some((v6, tail)) => {
                let port = tail.strip_prefix(':').and_then(|p| p.parse::<u16>().ok());
                (v6, port)
            }
            None => (host_port, None),
        }
    } else if let Some((h, p)) = host_port.rsplit_once(':')
        && let Ok(port) = p.parse::<u16>()
    {
        (h, Some(port))
    } else {
        (host_port, None)
    };
    let ssh_arg = match user {
        Some(u) => format!("{u}@{host}"),
        None => host.to_owned(),
    };
    let host_canon =
        if host.contains(':') && port.is_some() { format!("[{host}]") } else { host.to_owned() };
    let canonical = match (user, port) {
        (Some(u), Some(p)) => format!("{u}@{host_canon}:{p}"),
        (Some(u), None) => format!("{u}@{host_canon}"),
        (None, Some(p)) => format!("{host_canon}:{p}"),
        (None, None) => host_canon,
    }
    .to_ascii_lowercase();
    (ssh_arg, port, canonical)
}

/// Deterministic owner-only ControlMaster socket path shared with cmux NEXT's `SSHCommandLine`.
pub(super) fn control_socket_path(destination: &str) -> PathBuf {
    let (_, _, canonical) = split_ssh_destination(destination);
    let uid = unsafe { libc::geteuid() };
    let digest = Sha256::digest(canonical.as_bytes());
    let mut hex = String::with_capacity(12);
    for byte in digest.iter().take(6) {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{byte:02x}");
    }
    std::env::temp_dir().join(format!("sshctl-{uid}")).join(format!("{hex}.sock"))
}

/// Ensures the SSH host is reachable without a prompt before handing off to the GUI app
/// (whose `SSHCommandLine` uses `-oBatchMode=yes`). If passwordless/key auth fails in an
/// interactive terminal, runs `ssh -M -f -N` in this terminal so the user can enter their
/// password, passphrase, 2FA, or host-key confirmation, leaving a ControlMaster socket
/// that cmux NEXT reuses automatically.
fn ensure_ssh_authenticated(destination: &str) -> Result<(), i32> {
    let (ssh_arg, port, _) = split_ssh_destination(destination);
    let ctl = control_socket_path(destination);
    if let Some(parent) = ctl.parent() {
        let _ = fs::create_dir_all(parent);
        let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
    }
    let ctl_str = ctl.to_string_lossy();
    let ctl_opt = format!("-oControlPath={ctl_str}");

    // 1. Reuse an already-open ControlMaster if alive.
    if ctl.exists() {
        let mut check = Command::new("ssh");
        check.args(["-O", "check", &ctl_opt]);
        if let Some(p) = port {
            check.args(["-p", &p.to_string()]);
        }
        if check
            .args(["--", &ssh_arg])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success())
        {
            return Ok(());
        }
        let _ = fs::remove_file(&ctl);
    }

    // 2. Fast non-interactive probe: if key/agent auth already works, no prompt needed.
    let mut probe = Command::new("ssh");
    probe.args(["-T", "-oBatchMode=yes", "-oConnectTimeout=5"]);
    if let Some(p) = port {
        probe.args(["-p", &p.to_string()]);
    }
    if probe
        .args(["--", &ssh_arg, "true"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
    {
        return Ok(());
    }

    // 3. Interactive auth in this terminal: opens a persistent ControlMaster socket.
    let mut master = Command::new("ssh");
    master.args(["-M", "-f", "-N", "-oControlMaster=yes", &ctl_opt, "-oControlPersist=yes"]);
    if let Some(p) = port {
        master.args(["-p", &p.to_string()]);
    }
    let status = master
        .args(["--", &ssh_arg])
        .stdin(Stdio::inherit())
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit())
        .status();
    match status {
        Ok(s) if s.success() => Ok(()),
        Ok(s) => Err(s.code().unwrap_or(1)),
        Err(_) => Ok(()),
    }
}

#[cfg(test)]
#[path = "ssh_native_tests.rs"]
mod tests;
