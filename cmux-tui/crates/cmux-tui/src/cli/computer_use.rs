//! `cmux computer-use`: cmux Computer Use from a shell, through the same
//! daemon endpoint and worker the agents' bridge uses
//! (acpmux `computer_use/client.rs`). The CLI is a local caller with the
//! session key `cli` (or `cli:NAME`, [`SESSION_ENV`]) that outlives each
//! process, so ids from one call act in the next; a call with `--machine`
//! goes over the person's machine links like an agent's. Settings are not
//! here: they go through `cmux settings` (`computerUse.*`), which agents may
//! not change.

use acpmux::computer_use::client::{
    Caller, Daemon, DaemonError, ENDPOINT_CMD, Outcome, new_call_id,
};
use acpmux::computer_use::tools;
use base64::Engine as _;
use cmux_json::JsonSet as _;
use serde_json::{Value, json};

use super::app::cu_upgrade;
use super::{GlobalArgs, MachineFlag, scan_globals};

const HELP: &str = "Usage: cmux computer-use <status|doctor|displays|tools|call|screenshot|record|approvals|machines|alerts|upgrade>\n\ncmux Computer Use is built into cmux: agents get it in the cmux MCP server as the cu_* tools (scripted in cmux_exec as cu.click({...})). These commands reach the same worker.\n\n  cmux computer-use status [--machine M]        Platform, permissions, mode and denied apps\n  cmux computer-use tools                        The tools and their arguments\n  cmux computer-use mcp [--primary]              Serve the tools alone as an MCP stdio server (cmux-computer-use, for other MCP clients;\n                                                 --primary: the client's only Computer Use, never presented as a second choice)\n  cmux computer-use call TOOL [--args JSON] [--machine M]\n                                                 Run one tool (arguments as a JSON object). Element ids one call shows act in the next\n                                                 (session `cli`, or `cli:NAME` with CMUX_COMPUTER_USE_SESSION=NAME; ends after 30 min idle)\n  cmux computer-use screenshot --out FILE [--window ID | --display ID] [--machine M]\n                                                 Save a PNG of a window, or of a display (default: the main one)\n  cmux computer-use record --out FILE --seconds N [--display ID] [--fps N] [--machine M]\n                                                 Record a display to an MP4 (H.264) for N seconds\n  cmux computer-use record start [--max-seconds N] [--display ID] [--machine M]\n  cmux computer-use record stop --out FILE       Start a recording and return; stop it later and save the file\n  cmux computer-use displays [--machine M]      The displays: id (what --display takes), frame, scale, main\n  cmux computer-use doctor [--machine M] [--json]\n                                                 Whether capture and input would work, and what fixes each failure (read-only, no prompts; exit 0 when all pass)\n  cmux computer-use upgrade [--from nightly|PR|SHA] [--dry-run]\n                                                 Hot-upgrade only the Computer Use engine (the signed helper) to that build's; the app and its sessions keep running.\n                                                 A signed app is refused: it updates as a whole (`cmux nightly install latest`)\n  cmux computer-use upgrade --undo               Put back the helper from before the last upgrade (once)\n  cmux computer-use approvals list               Apps saved as Always allow or Never\n  cmux computer-use approvals forget APP         Forget APP's saved answer (needs the cmux app; use Settings > Computer Use)\n  cmux computer-use approvals revoke-sessions    End every agent session's approvals now\n  cmux computer-use machines                     Your other machines and whether Computer Use is on there\n  cmux computer-use alerts [--json] [--machine M]\n                                                 System alerts on screen: owner, text, buttons, class (needs computerUse.alerts)\n  cmux computer-use alerts dismiss ID --button TITLE [--machine M]\n                                                 Put one alert off with one of its put_off buttons (never one that allows or opens)\n\nSettings (mode, denied apps, other machines) are in Settings > Computer Use and `cmux settings get|set computerUse.<key>`.\n";

/// The daemon command for saved approvals (served with the worker's host).
const APPROVALS_CMD: &str = "computer-use-approvals";
/// Set in every agent's environment (acpmux `agent_tools::AGENT_SESSION_ENV`).
const AGENT_SESSION_ENV: &str = "CMUX_AGENT_SESSION";

/// Handles `cmux computer-use` before the normal daemon grammar.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, rest) = split(args)?;
    Some(run(&global, &rest))
}

/// The global options and the words after `computer-use`, or None for
/// another command. A `--machine` after `computer-use` stays the command's
/// own flag: the global option swallowed it, so `status --machine m` and
/// `call TOOL --machine m` ran on this machine instead of `m`.
fn split(args: &[String]) -> Option<(GlobalArgs, Vec<String>)> {
    let (global, command_args) = scan_globals(args, MachineFlag::Command).ok()?;
    let (first, rest) = command_args.split_first()?;
    (first == "computer-use").then(|| (global, rest.to_vec()))
}

/// Whether `verb` acts on the machine `--machine` names. The others read or change this one
/// whatever it says.
pub(super) fn takes_machine(verb: &str) -> bool {
    !matches!(verb, "mcp" | "tools" | "machines" | "approvals")
}

/// What the command asked for.
#[derive(Debug, Clone, PartialEq)]
pub(super) enum Request {
    Help,
    Mcp {
        primary: bool,
    },
    Tools,
    Call {
        tool: String,
        args: Value,
        machine: Option<String>,
    },
    Screenshot {
        out: String,
        window: Option<String>,
        display: Option<String>,
        machine: Option<String>,
    },
    Approvals {
        action: &'static str,
        app: Option<String>,
    },
    Machines,
    Doctor {
        machine: Option<String>,
        json: bool,
    },
    Record(record::RecordRequest),
    Upgrade(cu_upgrade::Request),
}

impl Request {
    /// `cmux --machine m computer-use status`: the global option names the
    /// machine when the command named none.
    fn on_machine(self, fallback: Option<&str>) -> Self {
        let pick = |own: Option<String>| own.or_else(|| fallback.map(str::to_owned));
        match self {
            Request::Call { tool, args, machine } => {
                Request::Call { tool, args, machine: pick(machine) }
            }
            Request::Screenshot { out, window, display, machine } => {
                Request::Screenshot { out, window, display, machine: pick(machine) }
            }
            Request::Doctor { machine, json } => Request::Doctor { machine: pick(machine), json },
            other => other,
        }
    }
}

pub(super) fn parse(args: &[String]) -> Result<Request, String> {
    let words: Vec<&str> = args.iter().map(String::as_str).collect();
    let (verb, rest) = words.split_first().map_or(("help", &[][..]), |(v, r)| (*v, r));
    let flags = |rest: &[&str], allowed: &[&str]| -> Result<Vec<(String, String)>, String> {
        let mut out = Vec::new();
        let mut words = rest.iter();
        while let Some(word) = words.next() {
            if let Some((flag, value)) = word.split_once('=')
                && allowed.contains(&flag)
            {
                out.push((flag.to_owned(), value.to_owned()));
                continue;
            }
            if !allowed.contains(word) {
                return Err(format!("unknown argument {word:?}"));
            }
            let value = words.next().ok_or_else(|| format!("{word} needs a value"))?;
            out.push(((*word).to_owned(), (*value).to_owned()));
        }
        Ok(out)
    };
    let get = |flags: &[(String, String)], key: &str| {
        flags.iter().rev().find(|(k, _)| k == key).map(|(_, v)| v.clone())
    };
    match verb {
        "help" | "--help" | "-h" => Ok(Request::Help),
        "tools" if rest.is_empty() => Ok(Request::Tools),
        "mcp" if rest.is_empty() => Ok(Request::Mcp { primary: false }),
        "mcp" if rest == ["--primary"] => Ok(Request::Mcp { primary: true }),
        "status" => {
            let f = flags(rest, &["--machine"])?;
            Ok(Request::Call {
                tool: "status".into(),
                args: json!({}),
                machine: get(&f, "--machine"),
            })
        }
        "machines" if rest.is_empty() => Ok(Request::Machines),
        // System alerts (`computerUse.alerts`): list them, or put one off.
        "alerts" => {
            // `--json` is the global flag; after the verb it means the same.
            let rest: Vec<&str> = rest.iter().copied().filter(|w| *w != "--json").collect();
            match rest.split_first() {
                Some((&"dismiss", rest)) => {
                    let (id, rest) = rest
                        .split_first()
                        .filter(|(id, _)| !id.starts_with('-'))
                        .ok_or("usage: cmux computer-use alerts dismiss ID --button TITLE")?;
                    let f = flags(rest, &["--button", "--machine"])?;
                    let button =
                        get(&f, "--button").ok_or("alerts dismiss needs --button TITLE")?;
                    Ok(Request::Call {
                        tool: "dismiss_alert".into(),
                        args: json!({"alert_id": id, "button": button}),
                        machine: get(&f, "--machine"),
                    })
                }
                _ => {
                    let f = flags(&rest, &["--machine"])?;
                    Ok(Request::Call {
                        tool: "list_alerts".into(),
                        args: json!({}),
                        machine: get(&f, "--machine"),
                    })
                }
            }
        }
        "displays" => {
            let f = flags(rest, &["--machine"])?;
            Ok(Request::Call {
                tool: "list_displays".into(),
                args: json!({}),
                machine: get(&f, "--machine"),
            })
        }
        "doctor" => {
            let json = rest.contains(&"--json");
            let rest: Vec<&str> = rest.iter().copied().filter(|w| *w != "--json").collect();
            let f = flags(&rest, &["--machine"])?;
            Ok(Request::Doctor { machine: get(&f, "--machine"), json })
        }
        "call" => {
            let (tool, rest) = rest.split_first().ok_or("call needs a tool name")?;
            if tools::find(tool).is_none() {
                return Err(format!("unknown tool {tool:?}; see `cmux computer-use tools`"));
            }
            let f = flags(rest, &["--args", "--machine"])?;
            let args = match get(&f, "--args") {
                None => json!({}),
                Some(text) => match serde_json::from_str::<Value>(&text) {
                    Ok(v @ Value::Object(_)) => v,
                    _ => return Err("--args must be a JSON object".into()),
                },
            };
            if args.get("machine").is_some() {
                return Err("pass the machine with --machine".into());
            }
            Ok(Request::Call { tool: (*tool).to_owned(), args, machine: get(&f, "--machine") })
        }
        "screenshot" => {
            let f = flags(rest, &["--out", "--window", "--display", "--machine"])?;
            let out = get(&f, "--out").ok_or("screenshot needs --out FILE")?;
            let (window, display) = (get(&f, "--window"), get(&f, "--display"));
            if window.is_some() && display.is_some() {
                return Err("pass --window or --display, not both".into());
            }
            Ok(Request::Screenshot { out, window, display, machine: get(&f, "--machine") })
        }
        "approvals" => match rest {
            ["list"] => Ok(Request::Approvals { action: "list", app: None }),
            ["forget", app] if !app.starts_with('-') => {
                Ok(Request::Approvals { action: "forget", app: Some((*app).to_owned()) })
            }
            ["revoke-sessions"] => Ok(Request::Approvals { action: "revoke_sessions", app: None }),
            _ => Err("usage: cmux computer-use approvals list|forget APP|revoke-sessions".into()),
        },
        "record" => record::parse(rest).map(Request::Record),
        "upgrade" => cu_upgrade::parse(rest).map(Request::Upgrade),
        other => Err(format!("unknown computer-use command {other:?}")),
    }
}

/// The CLI's daemons: the session daemon of `--socket`/`--session` (or the
/// default) for the worker endpoint, and acpmux for other machines.
struct CliDaemon {
    global: GlobalArgs,
}

fn legacy(global: &GlobalArgs, cmd: &str, params: Value) -> Result<Value, DaemonError> {
    let mut request = match params {
        Value::Object(map) => map,
        _ => serde_json::Map::new(),
    };
    request.insert("id".into(), json!(1));
    request.insert("cmd".into(), json!(cmd));
    super::remote_host::daemon_value(global, &Value::Object(request)).map_err(|error| {
        let code = error.get("code").and_then(Value::as_str).unwrap_or("refused").to_owned();
        let message =
            error.get("message").and_then(Value::as_str).unwrap_or("the daemon refused").to_owned();
        if code.starts_with("transport.") {
            DaemonError::Unreachable(message)
        } else {
            DaemonError::Refused { code, message }
        }
    })
}

impl Daemon for CliDaemon {
    fn endpoint(&self) -> Result<Value, DaemonError> {
        legacy(&self.global, ENDPOINT_CMD, json!({}))
    }
    fn remote_call(&self, params: Value) -> Result<Value, DaemonError> {
        acpmux::computer_use::client::acpmux_request(
            acpmux::rpc::method::MUX_COMPUTER_USE_CALL,
            params,
        )
    }
    fn machines(&self) -> Result<Value, DaemonError> {
        acpmux::computer_use::client::acpmux_request(
            acpmux::rpc::method::MUX_COMPUTER_USE_MACHINES,
            json!({}),
        )
    }
    /// No socket file where this CLI would connect: no app runs the daemon (cmux19 with
    /// NIGHTLY installed but not open, 2026-11-27: `status` waited out the 30 s budget, then
    /// said Computer Use "restarts by itself").
    fn not_running(&self) -> Option<String> {
        let (socket, _) = super::wire::resolve_socket_with_origin(&self.global).ok()?;
        let app = std::env::current_exe()
            .ok()
            .map(|exe| exe.canonicalize().unwrap_or(exe))
            .and_then(|exe| acpmux::computer_use::daemon_socket::bundle_name(&exe));
        acpmux::computer_use::client::not_running_message(app.as_deref(), &[socket.as_path()])
    }
}

/// `cmux computer-use upgrade`'s view of this machine: the daemon's own staging of the
/// helper, and the worker's `status` (a call, so a replaced worker hands over first).
struct CliHost<'a> {
    global: &'a GlobalArgs,
}

impl cu_upgrade::Host for CliHost<'_> {
    fn restage(&self, helper: &std::path::Path) -> Result<std::path::PathBuf, String> {
        cu_upgrade::system_restage(helper)
    }

    fn worker(&self) -> Result<Value, String> {
        match call_once(self.global, "status", &json!({})) {
            Outcome::Output(out) if !out.is_error => {
                out.body.get("worker").cloned().ok_or_else(|| "the worker named no pid".to_owned())
            }
            Outcome::Output(out) => {
                Err(out.body.get("error").and_then(Value::as_str).unwrap_or("refused").to_owned())
            }
            Outcome::Off(reason) => Err(format!("Computer Use is off {reason}").trim().to_owned()),
            Outcome::Failed { message, .. } => Err(message),
        }
    }
}

/// Names the CLI's Computer Use session (`cli:NAME`): scripts that set different names do not
/// share element ids or last looks. Unset, every CLI call on this machine is session `cli`.
const SESSION_ENV: &str = "CMUX_COMPUTER_USE_SESSION";

/// The CLI's session key: `cli`, or `cli:NAME` from [`SESSION_ENV`] (its first 64 printable
/// characters; empty or blank is `cli`).
pub(super) fn session_key(name: Option<&str>) -> String {
    let name: String =
        name.unwrap_or_default().trim().chars().filter(|c| !c.is_control()).take(64).collect();
    if name.is_empty() { "cli".into() } else { format!("cli:{name}") }
}

/// The CLI's caller. Detached: each `cmux computer-use` is its own process, and a presence
/// connection closing at its exit ended the session on the worker, so the element ids one call
/// showed were `stale_element` in the next. The session now outlives the process and the
/// worker ends it once idle (cmux-computer-use `server/detached.rs`).
fn caller(global: &GlobalArgs) -> Caller<CliDaemon> {
    let key = session_key(std::env::var(SESSION_ENV).ok().as_deref());
    Caller::new(CliDaemon { global: global.clone() }, key, "cmux CLI".into()).detached()
}

/// One tool call from this process. The worker auto-hides a detached CLI session's cursor after
/// `DETACHED_CURSOR_IDLE` (keeping its element ids and last looks until `DETACHED_IDLE`), instead
/// of immediately sending `session/idle` and wiping the cursor before its animation can render.
fn call_once(global: &GlobalArgs, tool: &str, args: &Value) -> Outcome {
    caller(global).call(tool, args, &new_call_id())
}

fn with_machine(mut args: Value, machine: Option<&str>) -> Value {
    if let (Some(machine), Some(map)) = (machine, args.as_object_mut()) {
        map.insert("machine".into(), json!(machine));
    }
    args
}

/// Formats a tool outcome body for CLI output: in human mode, a look result carrying a non-empty
/// `tree` outline prints that multi-line outline directly instead of flattening the nested JSON
/// `root` tree onto escaped single-line rows; JSON output keeps the full structured body.
pub(super) fn display_body(body: Value, output: super::OutputMode) -> Value {
    if output == super::OutputMode::Human
        && let Some(tree) = body.get("tree").and_then(Value::as_str)
        && !tree.trim().is_empty()
    {
        return Value::String(tree.to_owned());
    }
    body
}

/// Prints an outcome; exit 1 for a tool error or a failure.
fn print(global: &GlobalArgs, outcome: Outcome) -> i32 {
    match outcome {
        Outcome::Output(out) if !out.is_error => {
            let mut body = out.body;
            if out.png_base64.is_some() {
                body.set(
                    "image",
                    json!("png (use `cmux computer-use screenshot --out FILE` to save it)"),
                );
            }
            let body = display_body(body, global.output);
            super::wire::print_local_success(&body, global.output)
        }
        Outcome::Output(out) => {
            let message =
                out.body.get("error").and_then(Value::as_str).unwrap_or("refused").to_owned();
            let code = out.code.unwrap_or_else(|| "refused".into());
            super::wire::print_local_error(
                &json!({"code": code, "message": message}),
                global.output,
                1,
            )
        }
        Outcome::Off(reason) => super::wire::print_local_error(
            &json!({"code": "computer_use_off", "message": format!(
                "Computer Use is off{}. Turn it on in Settings > Computer Use.",
                if reason.is_empty() { String::new() } else { format!(" ({reason})") })}),
            global.output,
            1,
        ),
        Outcome::Failed { code, message } => super::wire::print_local_error(
            &json!({"code": code, "message": message}),
            global.output,
            1,
        ),
    }
}

fn run(global: &GlobalArgs, args: &[String]) -> i32 {
    // `alerts --json`: the global flag, also accepted after the verb.
    let mut global = global.clone();
    if args.first().is_some_and(|verb| verb == "alerts") && args.iter().any(|w| w == "--json") {
        global.output = super::OutputMode::Json;
    }
    let global = &global;
    let request = match parse(args).map(|r| r.on_machine(global.machine.as_deref())) {
        Ok(request) => request,
        Err(message) => {
            eprintln!("cmux computer-use: {message}\n\n{HELP}");
            return 2;
        }
    };
    match request {
        Request::Help => {
            print!("{HELP}");
            0
        }
        Request::Mcp { primary } => {
            // The same bridge acpmux gives every agent session, on stdio.
            let runtime = match tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
            {
                Ok(runtime) => runtime,
                Err(e) => {
                    eprintln!("cmux computer-use mcp: {e}");
                    return 1;
                }
            };
            match runtime.block_on(acpmux::computer_use::mcp::run(primary)) {
                Ok(()) => 0,
                Err(e) => {
                    eprintln!("cmux computer-use mcp: {e:#}");
                    1
                }
            }
        }
        Request::Tools => {
            let list = tools::mcp_list();
            super::wire::print_local_success(&list, global.output)
        }
        Request::Machines => print(global, call_once(global, "list_machines", &json!({}))),
        Request::Call { tool, args, machine } => {
            let args = with_machine(args, machine.as_deref());
            print(global, call_once(global, &tool, &args))
        }
        Request::Doctor { machine, json } => doctor::run(global, machine.as_deref(), json),
        Request::Screenshot { out, window, display, machine } => {
            let mut args = json!({"force": true});
            if let Some(window) = window {
                args.set("window_id", json!(window));
            }
            if let Some(display) = display {
                args.set("display", json!(display));
            }
            let args = with_machine(args, machine.as_deref());
            match call_once(global, "screenshot", &args) {
                Outcome::Output(shot) if !shot.is_error => {
                    let Some(png) = shot.png_base64.as_deref() else {
                        return super::wire::print_local_error(
                            &json!({"code": "no_image", "message": "the screenshot carried no image"}),
                            global.output,
                            1,
                        );
                    };
                    let bytes = match base64::engine::general_purpose::STANDARD.decode(png) {
                        Ok(bytes) => bytes,
                        Err(e) => {
                            return super::wire::print_local_error(
                                &json!({"code": "bad_image", "message": e.to_string()}),
                                global.output,
                                1,
                            );
                        }
                    };
                    if let Err(e) = std::fs::write(&out, &bytes) {
                        return super::wire::print_local_error(
                            &json!({"code": "write_failed", "message": format!("{out}: {e}")}),
                            global.output,
                            1,
                        );
                    }
                    let mut body = shot.body;
                    body.set("out", json!(out));
                    body.set("bytes", json!(bytes.len()));
                    super::wire::print_local_success(&body, global.output)
                }
                other => print(global, other),
            }
        }
        Request::Approvals { action, app } => {
            // Forgetting a "Never" lets an agent use that app again: only the person.
            if action == "forget"
                && std::env::var_os(AGENT_SESSION_ENV).is_some_and(|v| !v.is_empty())
            {
                return super::wire::print_local_error(
                    &json!({"code": "person_only", "message": "Only the person can forget a saved Computer Use answer. Ask them to do it in Settings > Computer Use."}),
                    global.output,
                    1,
                );
            }
            let mut params = json!({"action": action});
            if let Some(app) = app {
                params.set("app_id", json!(app));
            }
            match legacy(global, APPROVALS_CMD, params) {
                Ok(value) => super::wire::print_local_success(&value, global.output),
                Err(e) => super::wire::print_local_error(
                    &json!({"code": "computer_use_unavailable", "message": e.to_string()}),
                    global.output,
                    1,
                ),
            }
        }
        Request::Record(request) => record::run(global, request),
        // The upgrade swaps this Mac's own helper: a named machine would silently get none.
        Request::Upgrade(_) if global.machine.is_some() => super::wire::print_local_error(
            &json!({"code": "usage.invalid", "message": cu_upgrade::NOT_REMOTE}),
            global.output,
            2,
        ),
        Request::Upgrade(request) => cu_upgrade::run(global, &request, &CliHost { global }),
    }
}

#[path = "computer_use_doctor.rs"]
mod doctor;

#[path = "computer_use_record.rs"]
mod record;

#[cfg(test)]
#[path = "computer_use_tests.rs"]
mod tests;
