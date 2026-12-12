//! `acpmux bg start|list|output|stop`: the command-line spelling of the
//! session-owned background task RPCs used by the acpmux MCP server.
//!
//! The daemon remains the authority for caller identity and task ownership.
//! This client only supplies the current session id, so a command run from an
//! agent keeps the same checks as `bg_start`, `bg_list`, `bg_output` and
//! `bg_stop` in `acpmux_mcp_bg.rs`: a list or a stop reaches only the tasks its
//! caller started (`hub::BgScope`), and this CLI never widens a stop.
//!
//! Why the CLI has every verb: an agent's shell always has it, while the MCP
//! tools depend on which cmux tools its chat lists. A Chief subagent whose Bash
//! call acpmux moved into a daemon task (`bg_hook.rs`) had no tool that could
//! stop it: Claude Code's TaskStop does not know `bg-` ids, and its cmux tools
//! had no `bg_stop`, so duplicate CI waiters piled up (2026-12-03).

use anyhow::{Result, anyhow};
use clap::Subcommand;
use serde_json::{Value, json};

use crate::client::Client;
use crate::errors::AppError;
use crate::output::print_json;
use crate::rpc::method;

#[derive(Subcommand, Debug, Clone, PartialEq, Eq)]
pub enum BgCmd {
    /// Start a shell command under this session's background-task owner.
    Start {
        /// One shell command string. Quote it once when it contains spaces.
        #[arg(required = true, trailing_var_arg = true, allow_hyphen_values = true)]
        command: Vec<String>,
        /// Treat the positional values as argv and quote each for the daemon's shell.
        #[arg(long)]
        argv: bool,
        /// The folder in which to run it.
        #[arg(long)]
        cwd: Option<String>,
        /// A short title shown in `bg list` and the completion notice.
        #[arg(long)]
        description: Option<String>,
        /// Ask the daemon to notify this session when the task ends.
        #[arg(long, default_value_t = true, action = clap::ArgAction::Set)]
        notify: bool,
    },
    /// List this session's background tasks.
    List {
        /// Include tasks started by other subagents or the lead.
        #[arg(long)]
        all: bool,
        /// Only tasks still running (the daemon leaves the ended ones out).
        #[arg(long)]
        running: bool,
        /// Only this task (repeat for more), whatever its state.
        #[arg(long = "id", value_name = "ID")]
        ids: Vec<String>,
    },
    /// Print a background task's output (the last 64 KiB by default).
    Output {
        /// The task's id (`bg-…`, or its reference `bg:…`), from `bg start` or `bg list`.
        id: String,
        /// Start at this byte (the `nextByte` of an earlier read, with --json).
        #[arg(long)]
        from_byte: Option<u64>,
        /// Read at most this many bytes (at most 1 MiB).
        #[arg(long)]
        max_bytes: Option<u64>,
    },
    /// Stop a background task you started: SIGTERM, then SIGKILL after 5 s.
    /// Another caller's task is refused and left running.
    Stop {
        /// The task's id (`bg-…`, or its reference `bg:…`), from `bg start` or `bg list`.
        id: String,
    },
}

fn current_session() -> Result<String> {
    std::env::var(crate::acpmux_mcp::SESSION_ENV)
        .ok()
        .filter(|id| !id.trim().is_empty())
        .ok_or_else(|| {
            AppError::usage(
                "bg commands need the current agent session (ACPMUX_SESSION_ID is not set)",
            )
            .into()
        })
}

fn text<'a>(v: &'a Value, key: &str) -> &'a str {
    v.get(key).and_then(Value::as_str).unwrap_or_default()
}

fn print_task(v: &Value) {
    let id = text(v, "id");
    let state = text(v, "state");
    let title = v
        .get("description")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| text(v, "command"));
    println!("{id}  [{state}]  {title}");
}

fn shell_quote(word: &str) -> String {
    if !word.is_empty()
        && word.bytes().all(|b| b.is_ascii_alphanumeric() || b"_@%+=:,./-".contains(&b))
    {
        word.to_owned()
    } else {
        format!("'{}'", word.replace('\'', "'\\''"))
    }
}

/// What this command tells the daemon of who runs it beside a subagent's mark
/// (`server/bg_tasks.rs` `caller_of`): `(callerLead, callerUnknown)`. A Codex thread is the lead
/// only when it matched the session's own thread; one that could not be matched (no proven
/// session, or the info call did not answer in 2 s) says so, so it acts on no one's tasks rather
/// than the lead's (a1435's review, 2026-12-03).
pub(crate) fn caller_flags(sending: &crate::sender::SendingAs) -> (bool, bool) {
    use crate::sender::CodexThread;
    if sending.subagent.is_some() {
        return (false, false);
    }
    (sending.codex == CodexThread::Lead, sending.codex == CodexThread::Unknown)
}

/// A daemon from before `running`/`ids` answers every task: keep only what was asked, so the
/// command means the same on either.
fn narrow_old_reply(params: &Value, reply: &mut Value) {
    if reply.get("filteredOut").is_some() {
        return;
    }
    let running = params.get("running").and_then(Value::as_bool).unwrap_or(false);
    let ids: Option<Vec<&str>> = params
        .get("ids")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_str).collect());
    if !running && ids.is_none() {
        return;
    }
    let Some(tasks) = reply.get_mut("tasks").and_then(Value::as_array_mut) else { return };
    tasks.retain(|t| {
        (!running || text(t, "state") == "running")
            && ids.as_ref().is_none_or(|ids| ids.contains(&text(t, "id")))
    });
}

pub async fn run(client: &Client, cmd: BgCmd, json_out: bool) -> Result<()> {
    let session = current_session()?;
    let sending = crate::sender::sending_as_on(client, None).await;
    let caller_subagent = sending.subagent.as_ref().map(|s| s.to_value());
    let (caller_lead, caller_unknown) = caller_flags(&sending);
    let (method, params) = match cmd {
        BgCmd::Start { command, argv, cwd, description, notify } => {
            if command.is_empty() {
                return Err(anyhow!("bg start needs COMMAND"));
            }
            let command = if argv {
                command.iter().map(|word| shell_quote(word)).collect::<Vec<_>>().join(" ")
            } else if let [only] = command.as_slice() {
                only.clone()
            } else {
                return Err(anyhow!(
                    "bg start takes one shell COMMAND string; pass --argv to quote multiple argv values"
                ));
            };
            (
                method::MUX_BG_START,
                json!({
                    "sessionId": session,
                    "command": command,
                    "cwd": cwd,
                    "description": description,
                    "notify": notify,
                    "callerSubagent": caller_subagent,
                    "callerLead": caller_lead,
                    "callerUnknown": caller_unknown,
                }),
            )
        }
        BgCmd::List { all, running, ids } => {
            let ids: Vec<String> =
                ids.iter().map(|i| crate::bg_hook::task_id_from_ref(i)).collect();
            (
                method::MUX_BG_LIST,
                json!({
                    "sessionId": session,
                    "all": all,
                    "running": running.then_some(true),
                    "ids": (!ids.is_empty()).then_some(ids),
                    "callerSubagent": caller_subagent,
                    "callerLead": caller_lead,
                    "callerUnknown": caller_unknown,
                }),
            )
        }
        BgCmd::Output { id, from_byte, max_bytes } => (
            method::MUX_BG_OUTPUT,
            json!({
                "sessionId": session,
                "id": crate::bg_hook::task_id_from_ref(&id),
                "fromByte": from_byte,
                "maxBytes": max_bytes,
                "callerSubagent": caller_subagent,
                "callerLead": caller_lead,
                "callerUnknown": caller_unknown,
            }),
        ),
        BgCmd::Stop { id } => (
            method::MUX_BG_STOP,
            json!({
                "sessionId": session,
                "id": crate::bg_hook::task_id_from_ref(&id),
                "callerSubagent": caller_subagent,
                "callerLead": caller_lead,
                "callerUnknown": caller_unknown,
            }),
        ),
    };
    let mut reply = client.request(method, params.clone()).await?;
    if method == method::MUX_BG_LIST {
        narrow_old_reply(&params, &mut reply);
    }
    if json_out {
        print_json(&reply);
        return Ok(());
    }
    match method {
        method::MUX_BG_LIST => {
            let tasks = reply.get("tasks").and_then(Value::as_array).cloned().unwrap_or_default();
            if tasks.is_empty() {
                println!("No background tasks.");
            } else {
                for task in &tasks {
                    print_task(task);
                }
            }
        }
        method::MUX_BG_OUTPUT => print!("{}", text(&reply, "text")),
        _ => print_task(&reply),
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "bg_tests.rs"]
mod tests;
