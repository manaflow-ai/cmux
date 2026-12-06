//! The acpmux MCP server's guest mode: the server an app outside acpmux runs because `acpmux
//! desktop link` gave it one (`desktop_link.rs`): the Claude desktop app, Claude Code, Codex.
//! Leo, 2026-11-09: "even if somebody say still wants to keep using [the Codex desktop app] and/or claude
//! desktop, to be always saying "yeah i want to keep using cmux-next :) they give a good
//! transport between everybody :)"".
//!
//! A guest chat is no acpmux session, so it gets the tools that need none: read and message the
//! sessions on this machine, its paired machines and Cloud machines (`ls`, `last`, `info`,
//! `search`, `send`, `send_status`), list those machines (`machines`), start a session on one of
//! them (`new`), and the person's cmux artifacts when signed in. The session-bound tools (inbox,
//! background tasks, goal, wrap-up, watch, `machine_info`, `who_else`) are left out: each
//! refuses without a session.
//!
//! Who a guest is: it connects with no caller token, so the daemon never takes it for an acpmux
//! session or for the person (`hub/person.rs`). Its MCP client's own name (`clientInfo`) goes
//! beside each message it sends, self-reported (`sender_harness.rs`), and a session it starts
//! carries `origin=<app>`, so the chat that came from Claude desktop reads that way in cmux.
//!
//! The same entry reaches a session acpmux runs, because Claude Code and Codex read their
//! user-scope config there too. That session has its own `cmux` server, which replaces this
//! entry by name; and if one ever does not, the guest lists no tools inside an acpmux session.
//!
//! Every session a guest starts runs under the `ask` policy ([`POLICY`]), on every machine, so
//! the hub holds Claude in `default` and Codex in `ask` and each question goes to the person in
//! cmux NEXT or on the phone. Only the harnesses named exactly `claude` or `codex` may be
//! started, and with `--require-asking` the daemon refuses, before anything exists, a start
//! whose resolved harness has no reviewed asking mode (`hub/require_asking.rs`), and the CLI
//! refuses a daemon too old to check. A paired or Cloud machine starts a forwarded session
//! from the same asking table.
//!
//! `machines` and `new` run this binary's own CLI (`acpmux --json machine ls`, `acpmux --json new
//! --detach --policy ask --require-asking --from APP --prompt-file -`), bounded under the
//! shortest harness tool timeout, so they place, name and start a session exactly as the CLI
//! does and can do nothing it cannot.
//! That CLI runs with [`crate::desktop_link::GUEST_ENV`] set, so it declares a guest at
//! `initialize` (`cli_caller::KIND_GUEST`), and the task goes as the app's message (`--from`,
//! `fromAgent`): the daemon never records it as the person's words, and the session's agent
//! reads who sent it.

use super::*;
use cmux_json::JsonSet as _;

#[path = "acpmux_mcp_guest_handoff.rs"]
mod handoff;

/// The tools of the full server a guest keeps, by name.
const KEPT: &[&str] = &["send", "send_status", "ls", "last", "info", "search"];
pub(super) const NEW: &str = "new";
pub(super) const MACHINES: &str = "machines";
/// How long a CLI call may take: under Codex's 60 s MCP tool timeout.
const CLI_WAIT: Duration = Duration::from_secs(50);
// timeout: a read-only `machines` listing for the agent's tool call; past it the tool says so and nothing is lost
const MACHINES_WAIT: Duration = Duration::from_secs(20);

/// What a guest chat is told.
pub(super) const STEER: &str = "These tools are cmux's transport: they reach the agent sessions \
(Claude, Codex and others) on this machine, on the person's paired machines and on their cmux \
Cloud machines. machines lists the machines; new starts a session on one with a task and returns \
at once (it keeps working after this chat ends, and asks the person in cmux NEXT or on their \
phone before anything risky); ls, info and last read sessions; send messages one; search finds \
words in one. Give the person the session's link so they can follow it in cmux. If a tool says \
there is no acpmux daemon, cmux NEXT is not running on this machine: ask the person to open it.";

/// The guest's tools: [`KEPT`] of `all` (the full server's list, artifacts included when signed
/// in), then `machines` and `new`.
pub(super) fn tools(all: &Value) -> Value {
    tools_with_preview(all, false)
}

fn tools_with_preview(all: &Value, preview: bool) -> Value {
    let mut out: Vec<Value> = all
        .as_array()
        .into_iter()
        .flatten()
        .filter(|t| {
            let name = t["name"].as_str().unwrap_or_default();
            KEPT.contains(&name) || artifacts::TOOLS.contains(&name)
        })
        .cloned()
        .collect();
    out.push(machines_tool());
    out.push(new_tool());
    if preview {
        out.push(handoff::tool());
    }
    Value::Array(out)
}

fn machines_tool() -> Value {
    json!({
        "name": MACHINES,
        "description": "List the machines cmux reaches from here: this machine, the person's paired machines and their cmux Cloud machines, each with its connection state. Name one as new's machine.",
        "inputSchema": {"type": "object", "properties": {}}
    })
}

fn new_tool() -> Value {
    json!({
        "name": NEW,
        "description": "Start an agent session with a task, on this machine or another, and return at once with its name and link. The session keeps working after this chat ends; read it with last or info, message it with send. It starts asking the person before risky actions; they answer in cmux NEXT or on their phone.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "prompt": {"type": "string", "description": "The task, self-contained: the session has none of this chat's context."},
                "harness": {"type": "string", "description": "claude or codex, optionally with a model (claude/opus, codex/gpt-5.5). Default: claude."},
                "machine": {"type": "string", "description": "A machine from machines, or auto for the one with the most room. Default: as cmux agent new places it."},
                "folder": {"type": "string", "description": "The folder to work in, on that machine. Default: a scratch folder there."},
                "name": {"type": "string", "description": "A short readable name, 2 to 5 words (spaces become -). Default: made from the app's name."},
                "showInCmux": {"type": "boolean", "description": "Also open it in cmux NEXT's sidebar on this Mac now (default false)."}
            },
            "required": ["prompt"]
        }
    })
}

/// The asking policy every session a guest starts runs under, on every machine: acpmux's
/// policy answers each question, and the hub holds the harness in its mode that asks before
/// each change (`hub/policy_mode.rs`: Claude `default`, the Codex bridge `ask`). A guest is not
/// the person, so it never starts a session that acts without asking.
pub(super) const POLICY: &str = "ask";
/// The harness names a guest may start, exactly (a `claude-foo` or `codex-acp` profile is
/// none of them). The daemon then checks what the name resolves to against the reviewed
/// asking table (`--require-asking`, `hub/require_asking.rs`) and refuses a start that would
/// not ask, such as a `codex` the person's config points at the legacy adapter.
const HARNESSES: &[&str] = &["claude", "codex"];

/// A session name as acpmux keeps it: lowercase, spaces and `/` as `-`.
pub(super) fn session_name(name: &str) -> String {
    name.trim()
        .to_lowercase()
        .split(|c: char| c.is_whitespace() || c == '/')
        .filter(|w| !w.is_empty())
        .collect::<Vec<_>>()
        .join("-")
}

/// What `new` runs for guest `app`: the session's name, the argv after the binary, and the
/// prompt, which goes on stdin (`--prompt-file -`) so a detached `--json new` returns once the
/// session exists instead of waiting for its reply (`cli/run/standard.rs` `one_shot`). Or the
/// refusal.
pub(super) fn new_argv(app: &str, args: &Value) -> Result<(String, Vec<String>, String), String> {
    let Some(prompt) = args.get("prompt").and_then(Value::as_str).filter(|p| !p.trim().is_empty())
    else {
        return Err("prompt is required".to_owned());
    };
    let name = match arg(args, "name").map(session_name).filter(|n| !n.is_empty()) {
        Some(name) => name,
        None => {
            let id = uuid::Uuid::now_v7().simple().to_string();
            format!("{app}-{}", id.get(24..).unwrap_or_default())
        }
    };
    if name.starts_with('-') {
        return Err("name may not start with -".to_owned());
    }
    let harness = arg(args, "harness").unwrap_or("claude");
    let head = harness.split('/').next().unwrap_or_default();
    if !HARNESSES.contains(&head) {
        return Err(format!(
            "{harness} cannot be held to asking before each change; start claude or codex"
        ));
    }
    let mut argv: Vec<String> = ["--json", "new", "--detach", "--name", &name, "--model", harness]
        .iter()
        .map(|s| (*s).to_owned())
        .collect();
    for (key, flag) in [("machine", "--machine"), ("folder", "--cwd")] {
        if let Some(value) = arg(args, key) {
            if value.starts_with('-') {
                return Err(format!("{key} may not start with -"));
            }
            argv.extend([flag.to_owned(), value.to_owned()]);
        }
    }
    argv.extend(["--policy".to_owned(), POLICY.to_owned(), "--require-asking".to_owned()]);
    argv.extend(["--tag".to_owned(), format!("origin={app}")]);
    let label = crate::desktop_link::App::parse(app).map_or(app, |a| a.label());
    if args.get("showInCmux").and_then(Value::as_bool) == Some(true) {
        argv.extend(["--group".to_owned(), label.to_owned()]);
    }
    // The task is the app's message, never the person's words (`cli/run/standard.rs`
    // `first_prompt_id`): the session's agent reads who sent it.
    argv.extend(["--from".to_owned(), label.to_owned()]);
    argv.extend(["--prompt-file".to_owned(), "-".to_owned()]);
    Ok((name, argv, prompt.to_owned()))
}

/// The harness a link names for a session's harness or profile name (`claude-opus` is Claude).
fn link_harness(harness: &str) -> &str {
    ["claude", "codex"].into_iter().find(|h| harness.starts_with(h)).unwrap_or(harness)
}

/// What `new` answers for the CLI's `--json` record of the created session.
pub(super) fn new_result(name: &str, record: &Value) -> Value {
    let id = record["sessionId"].as_str().unwrap_or_default();
    let peer = record["peer"].as_str().filter(|p| !p.is_empty());
    let shown = record["name"].as_str().unwrap_or(name);
    let harness = record["harness"].as_str().or_else(|| record["agent"].as_str()).unwrap_or("");
    let link = record["agentSessionId"].as_str().and_then(|session| {
        crate::agent_link::AgentLink {
            harness: link_harness(harness).to_owned(),
            session: session.to_owned(),
            host: peer.map(str::to_owned),
            name: Some(shown.to_owned()),
            ..Default::default()
        }
        .web_url()
    });
    let at = peer.map(|p| format!(" on {p}")).unwrap_or_default();
    let mut text = format!("Started {shown}{at} ({id}).");
    match &link {
        Some(link) => text.push_str(&format!(" Follow it in cmux: {link}")),
        None => text.push_str(" It is in cmux NEXT's chat list; read it here with last."),
    }
    let mut structured = json!({"name": shown, "sessionId": id});
    if let Some(peer) = peer {
        structured.set("machine", json!(peer));
    }
    if let Some(link) = link {
        structured.set("link", json!(link));
    }
    ok(text, structured)
}

pub(super) async fn new(app: &str, args: &Value) -> Value {
    let (name, argv, prompt) = match new_argv(app, args) {
        Ok(v) => v,
        Err(e) => return error_result(e),
    };
    let outcome = late_outcome_path(&name);
    match run_cli(app, &argv, Some(&prompt), CLI_WAIT, Some(outcome.clone())).await {
        Ok(out) => match serde_json::from_str::<Value>(out.trim()) {
            Ok(record) => new_result(&name, &record),
            Err(_) => ok(format!("Started {name}. {}", out.trim()), json!({"name": name})),
        },
        Err(CliError::Late) => no_session_id(&name, &outcome, CLI_WAIT),
        Err(CliError::Failed(why)) => error_result(why),
    }
}

/// A `new` whose start gave no session id within `wait`: a refusal that names why, never a
/// success. `{"name": NAME, "starting": true}` with no `sessionId` read as started to its caller,
/// which sent to `NAME` twice (lane-b, 2026-11-29, `cmux-hosted-full-base-red`); no session of
/// that name ever came, and each send waited 9 minutes for it. The start goes on: `ls` lists the
/// session if it comes, a send to the name is kept while the start runs
/// (`mesh_control_send::starting`), and one the start then fails bounces once with its reason.
pub(super) fn no_session_id(name: &str, outcome: &std::path::Path, wait: Duration) -> Value {
    let file = outcome.display();
    let text = format!(
        "{name} was not started: its start gave no session id within {} s, so this could not \
         judge it yet. How the start ends (its session id, or why it failed) is written to \
         {file}; `ls` lists {name} if it comes up, and a send to {name} is kept while its start \
         runs and bounces with the reason if the start fails. Do not treat {name} as running \
         until that file, `ls` or `info` shows it.",
        wait.as_secs()
    );
    json!({
        "content": [{"type": "text", "text": text}],
        "isError": true,
        "structuredContent": {"name": name, "sessionId": null, "reason": "new.no_session_id",
            "outcome": file.to_string()},
    })
}

/// Where a `new` the tool stopped waiting on ([`CliError::Late`]) writes how it ended: one file
/// per name in acpmux's home, `{"state": "pending"}` at once, then `started` with its
/// `sessionId` or `failed` with why ([`run_bounded_noting`]).
pub(super) fn late_outcome_path(name: &str) -> std::path::PathBuf {
    let safe: String = name
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.') { c } else { '_' })
        .collect();
    crate::config::home().join("new-outcomes").join(format!("{safe}.json"))
}

/// How a late `new` ended, as [`late_outcome_path`]'s file holds it: the CLI's JSON record when
/// it exited 0 (`started`), else its last stderr line (`failed`).
pub(super) fn late_outcome(out: &std::io::Result<std::process::Output>) -> Value {
    let at = crate::store::now_ms();
    match out {
        Ok(out) if out.status.success() => {
            let text = String::from_utf8_lossy(&out.stdout);
            let record = serde_json::from_str::<Value>(text.trim()).unwrap_or(Value::Null);
            match record.get("sessionId").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                Some(id) => {
                    json!({"state": "started", "at": at, "sessionId": id, "record": record})
                }
                None => json!({"state": "failed", "at": at, "record": record,
                    "why": "the start ended with no session id"}),
            }
        }
        Ok(out) => {
            let err = String::from_utf8_lossy(&out.stderr);
            let why = err.lines().rfind(|l| !l.trim().is_empty()).unwrap_or("").to_owned();
            json!({"state": "failed", "at": at, "exit": out.status.code(), "why": why})
        }
        Err(e) => json!({"state": "failed", "at": at, "why": e.to_string()}),
    }
}

fn write_outcome(path: &std::path::Path, outcome: &Value) {
    let write = || -> anyhow::Result<()> {
        if let Some(dir) = path.parent() {
            crate::home_fs::create_dirs(dir)?;
        }
        crate::config::write_atomic(path, outcome.to_string().as_bytes())
    };
    if let Err(e) = write() {
        tracing::warn!(path = %path.display(), "could not write a late new's outcome: {e:#}");
    }
}

pub(super) async fn machines(app: &str) -> Value {
    let argv = ["--json", "machine", "ls"].map(str::to_owned);
    match run_cli(app, &argv, None, MACHINES_WAIT, None).await {
        Ok(out) => match serde_json::from_str::<Value>(out.trim()) {
            Ok(list) => {
                let rows = machine_rows(&list);
                ok(machines_text(&rows), json!({"machines": rows}))
            }
            Err(_) => ok(out.trim().to_owned(), json!({})),
        },
        Err(CliError::Late) => error_result(format!(
            "machine ls did not answer in {} s: this machine's acpmux daemon is busy or not running",
            MACHINES_WAIT.as_secs()
        )),
        Err(CliError::Failed(why)) => error_result(why),
    }
}

/// The machines of `acpmux --json machine ls` (`peers`, each with its health and paths), each as
/// the few fields a guest needs: name, link state, OS and live sessions.
pub(super) fn machine_rows(list: &Value) -> Vec<Value> {
    list["peers"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|m| {
            let name = m["name"].as_str()?;
            let mut row =
                json!({"name": name, "connected": m["connected"].as_bool().unwrap_or(false)});
            for (key, at) in
                [("link", "/link"), ("os", "/health/os"), ("liveSessions", "/health/liveSessions")]
            {
                if let Some(v) = m.pointer(at).filter(|v| !v.is_null()) {
                    row.set(key, v.clone());
                }
            }
            // A connected machine `new` should not be sent to by the pick, and why
            // (`placement::reach::mark_unplaceable`); one reached only through the hub says so.
            if let Some(why) = m.get(crate::placement::reach::PASSED_OVER).filter(|v| !v.is_null())
            {
                row.set("placeable", json!(false));
                row.set("notPlaceable", why.clone());
            }
            if m["via"] == "hub" {
                row.set("via", json!("hub"));
            }
            Some(row)
        })
        .collect()
}

/// One line per machine, this machine first.
pub(super) fn machines_text(rows: &[Value]) -> String {
    let mut lines = vec!["this machine  [local]".to_owned()];
    lines.extend(rows.iter().map(|m| {
        let name = m["name"].as_str().unwrap_or("?");
        let state =
            m["link"].as_str().unwrap_or(if m["connected"] == true { "connected" } else { "down" });
        let via = if m["via"] == "hub" { ", via hub" } else { "" };
        let line = match m["liveSessions"].as_u64() {
            Some(n) => format!("{name}  [{state}{via}]  {n} live sessions"),
            None => format!("{name}  [{state}{via}]"),
        };
        match m["notPlaceable"].as_str() {
            Some(why) => format!("{line}  (not placeable now: {why})"),
            None => line,
        }
    }));
    lines.join("\n")
}

pub(super) enum CliError {
    /// Past the wait; the command goes on.
    Late,
    Failed(String),
}

/// The env the CLI a guest for `app` runs gets over this process's own (`None`: removed): never
/// a session's (a guest is none), and the guest's app in [`crate::desktop_link::GUEST_ENV`], so
/// the CLI declares a guest at `initialize` (`cli_caller::KIND_GUEST`) and the daemon never
/// takes what it sends for the owner's terminal send.
pub(super) fn child_env(app: &str) -> [(&'static str, Option<String>); 4] {
    [
        (SESSION_ENV, None),
        (crate::hub::person::CALLER_TOKEN_ENV, None),
        (crate::hub::person::CALLER_SOCKET_ENV, None),
        (crate::desktop_link::GUEST_ENV, Some(app.to_owned())),
    ]
}

/// Run this binary with `argv` (and `stdin` on its stdin) as the guest for `app`, its stdout on
/// success, else its last stderr line.
async fn run_cli(
    app: &str,
    argv: &[String],
    stdin: Option<&str>,
    wait: Duration,
    late: Option<std::path::PathBuf>,
) -> Result<String, CliError> {
    let me = crate::self_command::SelfCommand::current()
        .map_err(|e| CliError::Failed(format!("{e}")))?;
    let mut command = me.process_command(argv);
    for (key, value) in child_env(app) {
        match value {
            Some(value) => command.env(key, value),
            None => command.env_remove(key),
        };
    }
    run_bounded_noting(command, "acpmux", argv, stdin, wait, late).await
}

/// Run `command` (its argv `argv`, for the refusal's verb) with `stdin` on its stdin, its stdout
/// on success, else its last stderr line; [`CliError::Late`] past `wait`, the command going on
/// (its owned child is waited to its end on a blocking thread, then dropped).
pub(super) async fn run_bounded(
    command: cmux_process::Command,
    program: &str,
    argv: &[String],
    stdin: Option<&str>,
    wait: Duration,
) -> Result<String, CliError> {
    run_bounded_noting(command, program, argv, stdin, wait, None).await
}

/// [`run_bounded`], and past `wait` with `late` named: `{"state": "pending"}` is written there at
/// once and the command's end ([`late_outcome`]) once it exits, so the result of a command the
/// caller stopped waiting on is kept, not dropped.
pub(super) async fn run_bounded_noting(
    command: cmux_process::Command,
    program: &str,
    argv: &[String],
    stdin: Option<&str>,
    wait: Duration,
    late: Option<std::path::PathBuf>,
) -> Result<String, CliError> {
    run_bounded_telling(command, program, argv, stdin, wait, late.map(|path| (path, None))).await
}

/// What a late command's end is handed to, besides its file: the caller's own word to whoever
/// waits on it (`acpmux_mcp_start.rs` messages the starter). Runs once, on the command's own
/// blocking task, with the outcome [`late_outcome`] wrote.
pub(super) type OnLateEnd = Box<dyn FnOnce(&Value) + Send>;

/// [`run_bounded_noting`], and past `wait` the late end also goes to `late`'s [`OnLateEnd`].
pub(super) async fn run_bounded_telling(
    mut command: cmux_process::Command,
    program: &str,
    argv: &[String],
    stdin: Option<&str>,
    wait: Duration,
    late: Option<(std::path::PathBuf, Option<OnLateEnd>)>,
) -> Result<String, CliError> {
    use cmux_process::Stdio;
    command
        .stdin(if stdin.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = command.spawn().map_err(|e| CliError::Failed(format!("{e}")))?;
    let text = stdin.map(str::to_owned);
    // Who writes the end: the waiter that gave up hands `late` to the command's own blocking
    // task, which writes how it ended after the wait. No second task outlives the call: the
    // blocking task the child already ends with does it.
    let phase = Arc::new(std::sync::Mutex::new(Phase::Waiting));
    let ends = phase.clone();
    let run = crate::heap_future::spawn_blocking(move || {
        let out = (|| {
            if let (Some(text), Some(mut pipe)) = (text, child.stdin.take()) {
                use std::io::Write as _;
                // Dropping the pipe after the write is the end of the prompt.
                pipe.write_all(text.as_bytes())?;
            }
            child.wait_with_output()
        })();
        let mut phase = ends.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Phase::Late(path, told) = std::mem::replace(&mut *phase, Phase::Ended) {
            let outcome = late_outcome(&out);
            write_outcome(&path, &outcome);
            if let Some(told) = told {
                told(&outcome);
            }
        }
        out
    });
    let mut run = run;
    match tokio::time::timeout(wait, &mut run).await {
        Err(_) => {
            if let Some((path, told)) = late {
                let mut phase = phase.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                // Ended between the timeout and this lock: its answer is the caller's, below.
                if matches!(*phase, Phase::Waiting) {
                    write_outcome(
                        &path,
                        &json!({"state": "pending", "at": crate::store::now_ms()}),
                    );
                    *phase = Phase::Late(path, told);
                    return Err(CliError::Late);
                }
            } else {
                return Err(CliError::Late);
            }
            match run.await {
                Ok(out) => answer(out, program, argv),
                Err(e) => Err(CliError::Failed(format!("{e}"))),
            }
        }
        Ok(Err(e)) => Err(CliError::Failed(format!("{e}"))),
        Ok(Ok(out)) => answer(out, program, argv),
    }
}

enum Phase {
    Waiting,
    Late(std::path::PathBuf, Option<OnLateEnd>),
    Ended,
}

fn answer(
    out: std::io::Result<std::process::Output>,
    program: &str,
    argv: &[String],
) -> Result<String, CliError> {
    match out {
        Err(e) => Err(CliError::Failed(format!("{e}"))),
        Ok(out) if out.status.success() => Ok(String::from_utf8_lossy(&out.stdout).into_owned()),
        Ok(out) => {
            let err = String::from_utf8_lossy(&out.stderr);
            let why = err.lines().rfind(|l| !l.trim().is_empty()).unwrap_or("").to_owned();
            let verb = argv.iter().find(|w| !w.starts_with('-')).map_or("", String::as_str);
            Err(CliError::Failed(format!("{program} {verb} failed ({}): {why}", out.status)))
        }
    }
}

/// Runs the guest server for `app` on stdin and stdout.
pub(super) async fn run(app: String, artifacts: Option<Arc<artifacts::Artifacts>>) -> Result<()> {
    let inside = std::env::var(SESSION_ENV).is_ok_and(|s| !s.trim().is_empty());
    let preview = handoff::enabled(&crate::user_settings::read());
    let tools = if inside {
        json!([])
    } else {
        tools_with_preview(&tools_with_artifacts(artifacts.is_some()), preview)
    };
    let steer = (!inside).then(|| STEER.to_owned());
    // Outside acpmux, this server is the chat's own child: acpmux's messages into a Claude Code
    // chat go through it, so the chat does not hold them (`claude_inbox_relay.rs`). It ends with
    // the server, or at once where no Claude Code session runs it.
    let server =
        crate::secret_mcp::serve_as(SERVER_NAME, String::new(), tools, steer, move |_, params| {
            let artifacts = artifacts.clone();
            let app = app.clone();
            async move {
                if inside {
                    return error_result(
                        "this chat runs in acpmux: use its own cmux tools".to_owned(),
                    );
                }
                let name = params.get("name").and_then(Value::as_str).unwrap_or_default();
                let args = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
                if !args.is_object() {
                    return error_result("arguments must be an object".to_owned());
                }
                if artifacts::TOOLS.contains(&name) {
                    return match &artifacts {
                        Some(client) => artifacts::call(client, name, &args).await,
                        None => error_result(
                            "the artifact tools need a cmux sign-in on this machine".to_owned(),
                        ),
                    };
                }
                match name {
                    NEW => return new(&app, &args).await,
                    handoff::NAME => {
                        // Recheck on use: disabling Labs also stops clients with a cached tool list.
                        let enabled = preview && handoff::enabled(&crate::user_settings::read());
                        return match handoff::arguments(&args, enabled) {
                            Ok(args) => new(&app, &args).await,
                            Err(why) => error_result(why),
                        };
                    }
                    MACHINES => return machines(&app).await,
                    "search" | "send_status" => {}
                    n if KEPT.contains(&n) => {}
                    other => {
                        return error_result(crate::mcp_hint::unknown_tool(
                            other,
                            crate::mcp_hint::names(&tools_list()),
                        ));
                    }
                }
                // Only a tool that reads the daemon connects, and with no caller token, even one
                // left in its env: the daemon takes a guest for no session (module docs).
                let daemon = match crate::daemon::connect_without_caller(false).await {
                    Ok(daemon) => daemon,
                    Err(e) => return error_result(format!("{e:#}")),
                };
                match name {
                    "search" => search_tool(&daemon, "", &args).await,
                    "send_status" => send_status::call(&daemon, "", &args).await,
                    _ => call_as(&daemon, &params, None).await,
                }
            }
        });
    if inside { server.await } else { crate::claude_inbox_relay::beside(server).await }
}

fn tools_list() -> Value {
    tools(&tools_with_artifacts(false))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "acpmux_mcp_guest_tests.rs"]
mod tests;
