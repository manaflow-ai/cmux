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
    CliError, CliRun, cli_outcome, machine_rows, machines_text, new_result, run_bounded,
    session_name, spawn_cli,
};
use super::*;
use cmux_json::JsonSet as _;

pub(super) const MACHINES: &str = "machines";
pub(super) const NEW: &str = "new";
pub(super) const FORK: &str = "fork";
pub(super) const MACHINE_START: &str = "machine_start";
pub(super) const TOOLS: &[&str] = &[MACHINES, NEW, FORK, MACHINE_START];
/// How long a start may take before the tool answers that it is still starting: under Codex's
/// 60 s MCP tool timeout. The command goes on.
const CLI_WAIT: Duration = Duration::from_secs(50);
// timeout: a read-only `machines` listing for the agent's tool call; past it the tool says so and nothing is lost
const MACHINES_WAIT: Duration = Duration::from_secs(20);
// timeout: how long a start that outlived `CLI_WAIT` is still waited on in the background before
// its starter is told it never came (`late_start`); the start itself goes on
const LATE_WAIT: Duration = Duration::from_secs(15 * 60);
// timeout: the one name lookup a late start's answer makes; past it the answer has no id yet
const LOOKUP_WAIT: Duration = Duration::from_secs(5);

pub(super) fn tools() -> Vec<Value> {
    vec![
        json!({
            "name": MACHINES,
            "description": "List the machines cmux reaches: this one, the person's paired machines and cmux Cloud machines, each with its connection state and live sessions. Name one as new's machine.",
            "inputSchema": {"type": "object", "properties": {}}
        }),
        json!({
            "name": MACHINE_START,
            "description": "Start a cmux Cloud machine: resume a paused one by name, or make one. Returns once it answers (or says it is still starting); then start chats on it with new. The cmux app may ask the person to confirm.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "machine": {"type": "string", "description": "A Cloud machine to resume, by name or id. Leave out to make a new one."},
                    "name": {"type": "string", "description": "The new machine's name (only without machine)."},
                    "size": {"type": "string", "enum": ["small", "medium", "large", "xlarge"], "description": "The new machine's size (default: the app's)."},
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
    ]
}

pub(super) async fn call(daemon: &Arc<Client>, name: &str, args: &Value) -> Value {
    match name {
        MACHINES => machines().await,
        NEW => new(daemon, args).await,
        FORK => fork(daemon, args).await,
        MACHINE_START => machine_start(args).await,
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

async fn new(daemon: &Arc<Client>, args: &Value) -> Value {
    let (name, argv, prompt) = match new_argv(args) {
        Ok(v) => v,
        Err(e) => return error_result(e),
    };
    let mut run = match spawn_acpmux(&argv, Some(&prompt)) {
        Ok(run) => run,
        Err(CliError::Failed(why)) => return error_result(why),
        Err(CliError::Late) => return still_starting(&name, None),
    };
    let done = match tokio::time::timeout(CLI_WAIT, &mut run).await {
        Ok(done) => done,
        Err(_) => {
            // The chat often exists by now (a placement past a lane cap took 28 s before the
            // start answered): its id is the answer. Either way the start is still waited on,
            // and the starter hears how it ended (`late_start`).
            let id = tokio::time::timeout(LOOKUP_WAIT, crate::cli::run::resolve_id(daemon, &name))
                .await
                .ok()
                .and_then(Result::ok);
            // Owned by this MCP server's process: its end ends the wait (its own bound: LATE_WAIT).
            static LATE: std::sync::OnceLock<cmux_scope::Scope> = std::sync::OnceLock::new();
            let late = LATE.get_or_init(|| cmux_scope::Scope::new("late new starts"));
            let _task =
                late.spawn_named("late new start", late_start(name.clone(), argv, run, id.clone()));
            return still_starting(&name, id.as_deref());
        }
    };
    match cli_outcome("acpmux", &argv, done) {
        Ok(out) => match serde_json::from_str::<Value>(out.trim()) {
            Ok(record) => new_result(&name, &record),
            Err(_) => ok(format!("Started {name}. {}", out.trim()), json!({"name": name})),
        },
        Err(CliError::Late) => still_starting(&name, None),
        Err(CliError::Failed(why)) => error_result(why),
    }
}

/// The answer to a start still going past `CLI_WAIT`: the chat's id once it exists (`id`).
fn still_starting(name: &str, id: Option<&str>) -> Value {
    let wait = CLI_WAIT.as_secs();
    match id {
        Some(id) => ok(
            format!(
                "{name} ({id}) exists and is still starting (over {wait} s). If its start fails, a message here says so."
            ),
            json!({"name": name, "sessionId": id, "starting": true}),
        ),
        None => ok(
            format!(
                "{name} is still starting (over {wait} s). A message here gives its id once it starts, or why it did not."
            ),
            json!({"name": name, "starting": true}),
        ),
    }
}

/// The starter's one message about a start `new` stopped waiting on, if it needs one (`None`):
/// a start that ended with no chat, one that never ended in `LATE_WAIT` (`done` is `None`), or
/// one whose id the answer did not have (`known` is false). Before it, a start that outlived
/// the wait was dropped: the starter had a name, no id, and heard nothing whatever came of it
/// (one starter noticed 1 h 50 min later).
pub(super) fn late_start_message(
    name: &str,
    done: Option<Result<String, CliError>>,
    known: bool,
) -> Option<String> {
    let started = |out: &str| {
        serde_json::from_str::<Value>(out.trim())
            .ok()
            .and_then(|r| r.get("sessionId").and_then(Value::as_str).map(str::to_owned))
            .filter(|id| !id.is_empty())
    };
    match done {
        Some(Ok(out)) => match started(&out) {
            Some(_) if known => None,
            Some(id) => Some(format!("{name} started late: its id is {id}.")),
            None => {
                Some(format!("{name} did not start: its start ended with no chat. {}", out.trim()))
            }
        },
        Some(Err(CliError::Failed(why))) => Some(format!("{name} did not start: {why}")),
        Some(Err(CliError::Late)) | None => Some(format!(
            "{name} has not started after {} min; check it with info or ls, or start it again.",
            LATE_WAIT.as_secs() / 60
        )),
    }
}

/// Waits on a start `new` answered before its end, and tells the starter how it ended when it
/// must ([`late_start_message`]), as one message into its own chat.
async fn late_start(name: String, argv: Vec<String>, run: CliRun, id: Option<String>) {
    let done =
        tokio::time::timeout(LATE_WAIT, run).await.ok().map(|d| cli_outcome("acpmux", &argv, d));
    let Some(text) = late_start_message(&name, done, id.is_some()) else { return };
    let Some(me) =
        std::env::var(crate::acpmux_mcp_names::SESSION_ENV).ok().filter(|s| !s.trim().is_empty())
    else {
        tracing::warn!(name, "a late start's outcome has no chat to go to: {text}");
        return;
    };
    let send = ["send", "--no-wait", me.as_str(), "-"].map(str::to_owned);
    if let Err(CliError::Failed(why)) = run_acpmux(&send, Some(&text), MACHINES_WAIT).await {
        tracing::warn!(name, "a late start's outcome was not sent ({why}): {text}");
    }
}

async fn machines() -> Value {
    let argv = ["--json", "machine", "ls"].map(str::to_owned);
    match run_acpmux(&argv, None, MACHINES_WAIT).await {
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
    let cmux = crate::login_env::cmux_cli();
    let mut command = cmux_process::Command::new(cmux);
    command.args(&argv).envs(crate::tool_env::scoped());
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
) -> Result<String, CliError> {
    let me = crate::self_command::SelfCommand::current()
        .map_err(|e| CliError::Failed(format!("{e}")))?;
    run_cli(&me, argv, stdin, wait).await
}

/// This binary's CLI with `argv` as [`run_acpmux`] runs it, not waited on.
fn spawn_acpmux(argv: &[String], stdin: Option<&str>) -> Result<CliRun, CliError> {
    let me = crate::self_command::SelfCommand::current()
        .map_err(|e| CliError::Failed(format!("{e}")))?;
    let mut command = me.process_command(argv);
    command.envs(crate::tool_env::scoped());
    spawn_cli(command, stdin)
}

/// [`run_bounded`] on `me` with `argv`.
async fn run_cli(
    me: &crate::self_command::SelfCommand,
    argv: &[String],
    stdin: Option<&str>,
    wait: Duration,
) -> Result<String, CliError> {
    // The chat's env, caller token included, as its own shell's `acpmux` would have: in the
    // daemon's gateway it is the request's scope, which a child does not inherit.
    let mut command = me.process_command(argv);
    command.envs(crate::tool_env::scoped());
    run_bounded(command, "acpmux", argv, stdin, wait).await
}

#[cfg(test)]
#[path = "acpmux_mcp_start_tests.rs"]
mod tests;
