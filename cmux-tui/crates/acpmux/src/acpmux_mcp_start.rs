//! The chat's own start tools (ask-b2eab8745d): list the machines this one reaches (`machines`),
//! start a Cloud machine or resume a paused one (`machine_start`), start a chat on any of them
//! (`new`) and fork a chat, here or on a peer (`fork`). Leo, 2026-11-20: "these paths ought to be
//! first class inside of the cmux chat blah blah cli commands that we can do / starting machines,
//! starting chats, all that, after you've connected to whatever or something".
//!
//! Each is the command the chat's agent could run in its shell, run here instead so the chat
//! draws a tool call with a typed answer, not a command block: `machines` and `new` run this
//! binary's own CLI (`acpmux --json machine ls`, `acpmux --json new --detach ... --prompt-file -`)
//! with the session's env, caller token included, so the daemon takes them as this session's
//! own, as from its Bash tool, and places, names and admits the chat exactly as the CLI does.
//! `fork` is the request `acpmux session fork` makes (`session/fork`) on this server's
//! connection, which carries the same caller token. `machine_start` runs `cmux vm resume NAME` or
//! `cmux vm new` (`CMUX_BIN`, else `cmux` on PATH): with the cmux app the app makes the machine
//! and asks the person to confirm an agent's create, as it does for that command in a shell.
//! None can do anything its CLI cannot. Unlike a guest's `new` (`acpmux_mcp_guest.rs`), a
//! session's start takes the policy and harness its CLI would: the session is the person's
//! agent, not an outside app.

use super::guest::{
    CliError, OnLateEnd, late_outcome_path, machine_rows, machines_text, new_result, run_bounded,
    run_bounded_telling, session_name,
};
use super::*;
use cmux_json::JsonSet as _;

#[path = "acpmux_mcp_move.rs"]
pub(crate) mod move_chat;

pub(super) const MACHINES: &str = "machines";
pub(super) const NEW: &str = "new";
pub(super) const FORK: &str = "fork";
pub(super) const MACHINE_START: &str = "machine_start";
pub(super) const MOVE_CHAT: &str = move_chat::NAME;
pub(super) const TOOLS: &[&str] = &[MACHINES, NEW, FORK, MACHINE_START, MOVE_CHAT];
/// How long a start may take before the tool refuses it as giving no session id: under Codex's
/// 60 s MCP tool timeout. The command goes on.
const CLI_WAIT: Duration = Duration::from_secs(50);
// timeout: a read-only `machines` listing for the agent's tool call; past it the tool says so and nothing is lost
const MACHINES_WAIT: Duration = Duration::from_secs(20);

pub(super) fn tools() -> Vec<Value> {
    vec![
        json!({
            "name": MACHINES,
            "description": "List the machines cmux reaches (this one, paired ones, Cloud ones), each with its connection state and live sessions. Name one as new's machine.",
            "inputSchema": {"type": "object", "properties": {}}
        }),
        json!({
            "name": MACHINE_START,
            "description": "Start a cmux Cloud machine: resume a paused one by name, or make one. Returns once it answers or is still starting; then use new on it. The app may ask the person to confirm.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "machine": {"type": "string", "description": "A Cloud machine to resume, by name or id. Leave out to make a new one."},
                    "name": {"type": "string", "description": "The new machine's name (only without machine)."},
                    "size": {"type": "string", "pattern": "^(small|medium|large|xlarge|[0-9]{1,2}[xX][0-9]{1,3})$", "description": "Size (default: the app's): small, medium, large, xlarge, or VCPUxGIB like 6x12 (2 vCPU floor; the plan caps it)."},
                    "repo": {"type": "string", "description": "OWNER/NAME[@REF] to clone on the new machine."}
                }
            }
        }),
        json!({
            "name": NEW,
            "description": "Start an agent chat with a task, here or on another machine (machines lists them); returns at once with its name and link. Use it, not acpmux new in a shell. It keeps working after this turn; read it with last or info, message it with send.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "prompt": {"type": "string", "description": "The task, self-contained: the new chat has none of this context."},
                    "machine": {"type": "string", "description": "A machine from machines, local for this one, or auto for the most room. Default: as acpmux new places it."},
                    "harness": {"type": "string", "description": "Harness, optionally with model (claude/opus, codex/gpt-5.5). Default: as acpmux new picks."},
                    "folder": {"type": "string", "description": "The folder there. Default: a scratch folder."},
                    "name": {"type": "string", "description": "A short readable name, 2 to 5 words (spaces become -)."}
                },
                "required": ["prompt"]
            }
        }),
        json!({
            "name": FORK,
            "description": "Fork a chat into a new one sharing its history so far, on the chat's machine: a name here, or HOST/CHAT on a peer. Returns the fork's name.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "chat": {"type": "string", "description": "The chat to fork: name, id or HOST/CHAT."},
                    "name": {"type": "string", "description": "The fork's name."},
                    "folder": {"type": "string", "description": "The fork's folder (default: the chat's)."},
                    "harness": {"type": "string", "description": "Continue on another harness (a family or profile)."}
                },
                "required": ["chat"]
            }
        }),
        move_chat::tool(),
    ]
}

pub(super) async fn call(daemon: &Arc<Client>, name: &str, args: &Value) -> Value {
    match name {
        MACHINES => machines().await,
        NEW => new(args).await,
        FORK => fork(daemon, args).await,
        MACHINE_START => machine_start(args).await,
        MOVE_CHAT => move_chat::call(args).await,
        other => error_result(format!("unknown start tool {other}")),
    }
}

/// A word an argv takes from the agent: never one a parser reads as a flag.
fn word<'a>(args: &'a Value, key: &str) -> Result<Option<&'a str>, String> {
    match arg(args, key) {
        Some(v) if v.starts_with('-') => Err(format!("{key} may not start with -")),
        v => Ok(v),
    }
}

/// What `new` runs: the session's name, the argv after the binary, and the prompt, which goes
/// on stdin so a detached `--json new` returns once the chat exists.
pub(super) fn new_argv(args: &Value) -> Result<(String, Vec<String>, String), String> {
    let Some(prompt) = args.get("prompt").and_then(Value::as_str).filter(|p| !p.trim().is_empty())
    else {
        return Err("prompt is required".to_owned());
    };
    let name =
        word(args, "name")?.map(session_name).filter(|n| !n.is_empty()).unwrap_or_else(|| {
            let id = uuid::Uuid::now_v7().simple().to_string();
            format!("chat-{}", id.get(24..).unwrap_or_default())
        });
    if name.starts_with('-') {
        return Err("name may not start with -".to_owned());
    }
    let mut argv: Vec<String> =
        ["--json", "new", "--detach", "--name", &name].map(str::to_owned).to_vec();
    for (key, flag) in [("harness", "--model"), ("machine", "--machine"), ("folder", "--cwd")] {
        if let Some(value) = word(args, key)? {
            argv.extend([flag.to_owned(), value.to_owned()]);
        }
    }
    argv.extend(["--prompt-file".to_owned(), "-".to_owned()]);
    Ok((name, argv, prompt.to_owned()))
}

async fn new(args: &Value) -> Value {
    let (name, argv, prompt) = match new_argv(args) {
        Ok(v) => v,
        Err(e) => return error_result(e),
    };
    let outcome = late_outcome_path(&name);
    let told = tell_starter(name.clone());
    match run_acpmux(&argv, Some(&prompt), CLI_WAIT, Some((outcome.clone(), told))).await {
        Ok(out) => match serde_json::from_str::<Value>(out.trim()) {
            Ok(record) => new_result(&name, &record),
            Err(_) => ok(format!("Started {name}. {}", out.trim()), json!({"name": name})),
        },
        Err(CliError::Late) => super::guest::no_session_id(&name, &outcome, CLI_WAIT),
        Err(CliError::Failed(why)) => error_result(why),
    }
}

/// The starter's one message when a start `new` stopped waiting on ends: its session id, or why
/// it did not start. Before it, the end went only to a file the starter had to think to read: a
/// start held 28 s at a lane cap answered with no id, and its starter heard nothing more.
pub(super) fn late_start_message(name: &str, outcome: &Value) -> String {
    let why = outcome.get("why").and_then(Value::as_str).unwrap_or("its start ended");
    match outcome.get("sessionId").and_then(Value::as_str) {
        Some(id) if outcome["state"] == "started" => {
            format!("{name} started late: its id is {id}.")
        }
        _ => format!("{name} did not start: {why}"),
    }
}

/// What a late start's end does besides its file: one message into the starter's own chat (its
/// `ACPMUX_SESSION_ID`), on a task this MCP server's process owns. `None` with no chat to tell.
fn tell_starter(name: String) -> Option<OnLateEnd> {
    let me = std::env::var(crate::acpmux_mcp_names::SESSION_ENV).ok();
    let me = me.filter(|s| !s.trim().is_empty())?;
    // The caller token the send needs is the request's scope, gone by the time the start ends.
    let env: std::collections::HashMap<_, _> = crate::tool_env::scoped().into_iter().collect();
    Some(Box::new(move |outcome: &Value| {
        let text = late_start_message(&name, outcome);
        static LATE: std::sync::OnceLock<cmux_scope::Scope> = std::sync::OnceLock::new();
        let late = LATE.get_or_init(|| cmux_scope::Scope::new("late new starts"));
        let send = ["send", "--no-wait", me.as_str(), "-"].map(str::to_owned);
        let _task = late.spawn_named("late new told", async move {
            let sent = run_acpmux(&send, Some(&text), MACHINES_WAIT, None);
            match crate::tool_env::scope(env, sent).await {
                Ok(_) => {}
                Err(CliError::Failed(why)) => {
                    tracing::warn!(name, "a late start's outcome was not sent ({why}): {text}");
                }
                Err(CliError::Late) => {
                    tracing::warn!(name, "a late start's outcome send did not answer: {text}");
                }
            }
        });
    }))
}

async fn machines() -> Value {
    let argv = ["--json", "machine", "ls"].map(str::to_owned);
    match run_acpmux(&argv, None, MACHINES_WAIT, None).await {
        Ok(out) => match serde_json::from_str::<Value>(out.trim()) {
            Ok(list) => {
                let rows = machine_rows(&list);
                ok(machines_text(&rows), json!({"machines": rows}))
            }
            Err(_) => ok(out.trim().to_owned(), json!({})),
        },
        Err(CliError::Late) => error_result(format!(
            "machine ls did not answer in {} s; try again",
            MACHINES_WAIT.as_secs()
        )),
        Err(CliError::Failed(why)) => error_result(why),
    }
}

/// The `session/fork` params `acpmux session fork` sends for `args`, with the resolved `id`.
pub(super) fn fork_params(id: &str, args: &Value) -> Value {
    let mut acpmux = json!({});
    for key in ["name", "harness"] {
        if let Some(v) = arg(args, key) {
            acpmux.set(key, json!(v));
        }
    }
    let mut p = json!({"sessionId": id, "mcpServers": [], "_meta": {"acpmux": acpmux}});
    if let Some(cwd) = arg(args, "folder") {
        p.set("cwd", json!(cwd));
    }
    p
}

async fn fork(daemon: &Arc<Client>, args: &Value) -> Value {
    let Some(chat) = arg(args, "chat") else {
        return error_result("chat is required".to_owned());
    };
    let id = match crate::cli::run::resolve_id(daemon, chat).await {
        Ok(id) => id,
        Err(e) => return refusal(e),
    };
    match daemon.request(method::SESSION_FORK, fork_params(&id, args)).await {
        Ok(v) => {
            let name = v.pointer("/_meta/acpmux/name").and_then(Value::as_str).unwrap_or("?");
            let session = v.get("sessionId").and_then(Value::as_str).unwrap_or_default();
            let peer = chat.split_once('/').map(|(host, _)| host);
            let at = peer.map(|p| format!(" on {p}")).unwrap_or_default();
            let mut structured = json!({"name": name, "sessionId": session, "from": chat});
            if let Some(peer) = peer {
                structured.set("machine", json!(peer));
            }
            ok(format!("Forked {chat} into {name}{at} ({session})."), structured)
        }
        Err(e) => refusal(e),
    }
}

/// What `machine_start` runs after `cmux`: `vm resume NAME` for a named machine, else `vm new`
/// with the name, size and repo given.
pub(super) fn machine_start_argv(args: &Value) -> Result<Vec<String>, String> {
    let mut argv: Vec<String> = vec!["vm".to_owned()];
    if let Some(machine) = word(args, "machine")? {
        argv.extend(["resume".to_owned(), machine.to_owned()]);
    } else {
        argv.push("new".to_owned());
        for (key, flag) in [("name", "--name"), ("size", "--size"), ("repo", "--repo")] {
            if let Some(value) = word(args, key)? {
                argv.extend([flag.to_owned(), value.to_owned()]);
            }
        }
    }
    argv.push("--json".to_owned());
    Ok(argv)
}

async fn machine_start(args: &Value) -> Value {
    let argv = match machine_start_argv(args) {
        Ok(v) => v,
        Err(e) => return error_result(e),
    };
    let cmux = crate::login_env::cmux_cli_or(crate::tool_env::var("CMUX_BIN"));
    let mut command = cmux_process::Command::new(cmux);
    let mut pins = crate::tool_env::chief_app_args().peekable();
    if crate::tool_env::var("CMUX_CHIEF_OWNER_SOCKET").is_some_and(|v| !v.is_empty()) {
        if pins.peek().is_none() {
            return error_result("the Chief owner app is unavailable".into());
        }
        // Older CLIs cannot interpret this as a headless VM action.
        command.args(pins).args(["vm", "--require-app-socket"]).args(argv.iter().skip(1));
    } else {
        command.args(&argv);
    }
    crate::tool_env::bounded_child(&mut command);
    match run_bounded(command, "cmux", &argv, None, CLI_WAIT).await {
        Ok(out) => {
            let record = serde_json::from_str::<Value>(out.trim()).unwrap_or(json!({}));
            let shown = ["name", "id", "machine"]
                .iter()
                .find_map(|k| record.get(*k).and_then(Value::as_str))
                .or_else(|| arg(args, "machine"))
                .unwrap_or("the machine")
                .to_owned();
            let verb = if arg(args, "machine").is_some() { "Resumed" } else { "Started" };
            ok(
                format!("{verb} {shown}. Start a chat on it with new (machine: {shown})."),
                json!({"machine": shown, "record": record}),
            )
        }
        Err(CliError::Late) => ok(
            format!(
                "the machine is still starting (over {} s); machines lists it once it is up.",
                CLI_WAIT.as_secs()
            ),
            json!({"starting": true}),
        ),
        Err(CliError::Failed(why)) => error_result(why),
    }
}

/// This binary's CLI with `argv`, in the session's own env (its caller token: the daemon takes
/// the call as this session's, as from its shell).
async fn run_acpmux(
    argv: &[String],
    stdin: Option<&str>,
    wait: Duration,
    late: Option<(std::path::PathBuf, Option<OnLateEnd>)>,
) -> Result<String, CliError> {
    let me = crate::self_command::SelfCommand::current()
        .map_err(|e| CliError::Failed(format!("{e}")))?;
    run_cli(&me, argv, stdin, wait, late).await
}

/// [`run_bounded`] on `me` with `argv`.
async fn run_cli(
    me: &crate::self_command::SelfCommand,
    argv: &[String],
    stdin: Option<&str>,
    wait: Duration,
    late: Option<(std::path::PathBuf, Option<OnLateEnd>)>,
) -> Result<String, CliError> {
    // The chat's env, caller token included, as its own shell's `acpmux` would have: in the
    // daemon's gateway it is the request's scope, which a child does not inherit.
    let mut command = me.process_command(argv);
    crate::tool_env::bounded_child(&mut command);
    // In the chat's folder, as its own shell's `acpmux` runs: in the daemon's gateway the
    // process folder is the daemon's state directory, which a `new` with no folder took as its
    // own (sessions in `~/.acpmux`, a trust card for it).
    if let Some(dir) = crate::tool_env::caller_cwd() {
        command.current_dir(dir);
    }
    run_bounded_telling(command, "acpmux", argv, stdin, wait, late).await
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "acpmux_mcp_start_tests.rs"]
mod tests;
