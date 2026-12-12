//! `acpmux acpmux-mcp`: the `acpmux` MCP stdio server every local agent session gets
//! (`agent_tools.rs`), the same on every harness: message another session (a lane, a
//! coordinator, a chat on a peer) and read the sessions, instead of piping text into a shell,
//! which a chat draws as a command block. The public CLI front door is `cmux agent`; the acpmux
//! engine and its aliases remain available. Behind the `cmux` server its tools
//! are `acpmux_send`, `acpmux_ls`, `acpmux_last`, `acpmux_info`, `acpmux_search` (a
//! session's messages holding some words, `session_search.rs`) and the team mailbox tools
//! (`team_send`, `team_inbox`, `team_ack`, `team_listen`). It also runs the chat's
//! background tasks under the daemon (`bg_start`, `bg_list`, `bg_output`, `bg_stop`,
//! `acpmux_mcp_bg.rs`), so they outlive a hibernated agent, and reads a pull request's state
//! in one condensed call (`pr_state`, `acpmux_mcp_pr.rs`), and ends a turn with the next-step
//! box the person sees under the answer (`wrap_up`, `acpmux_mcp_wrap_up.rs`), and keeps the chat's
//! goal and its done-when on any harness (`goal_set`, `goal_update`, `goal_get`,
//! `acpmux_mcp_goal.rs`), reads its own packed history after a compaction (`chat_history`,
//! `acpmux_mcp_history.rs`), and wakes it when other sessions are done or blocked (`watch_add`,
//! `watch_ls`, `watch_rm`, `acpmux_mcp_watch.rs`), and waits on or stops another session's turn,
//! any session, not only its own sub-sessions (`wait`, `cancel`, `acpmux_mcp_control.rs`).
//! `github_status` names the GitHub account cmux can see, never a token (`github_status.rs`). With a cmux sign-in it also saves,
//! searches, lists and reads the person's cmux artifacts (`artifact_*`, `acpmux_mcp_artifacts.rs`).
//!
//! Each tool is the request the agent's own `acpmux` CLI makes, over a connection that carries
//! the session's caller token from this server's env (`hub/person.rs` (a)), on this daemon's
//! socket only. So it can do nothing that CLI cannot, and the daemon records a message it sends
//! as that session's (`session_message`, `prompt_provenance.rs`), never as the person's words.
//! `pr_state` and `pr_wait` read through the daemon's one GitHub poller for the machine
//! (`pr_poller.rs`); `pr_state` falls back to the agent's own `gh` (one `gh pr view`), with this
//! server's environment, which the agent gave it, when the daemon cannot answer.
//! A remote-origin session gets no tools at all (`agent_tools::left_out`). An app outside
//! acpmux (Claude desktop, Claude Code, Codex) linked with `acpmux desktop link` runs it in guest
//! mode (`acpmux_mcp_guest.rs`): the tools that need no session, plus `machines` and `new`.
//! A session's own chat gets `machines`, `machine_start`, `new` and `fork` too
//! (`acpmux_mcp_start.rs`): it starts machines and chats from the chat, as its CLI would.

use std::sync::Arc;
use std::time::Duration;

use crate::client::Client;
use crate::output::{PromptId, last_replies};
use crate::rpc::method;
use crate::secret_mcp::error_result;
use anyhow::Result;
use serde_json::{Value, json};

pub use crate::acpmux_mcp_names::{SERVER_NAME, SESSION_ENV};
/// How long `send` asks the outbox to wait for the delivery to settle before it answers that the
/// message is on its way: well under the shortest MCP tool timeout of the harnesses (Codex: 60 s).
/// The daemon's outbox (`server/outbox.rs`) goes on delivering after that, retrying a peer that
/// is down and across a restart; nothing in this server waits on it.
const STATUS_WAIT: Duration = Duration::from_secs(5);
/// What every chat with this server is told about background work: the Codex steer (its
/// unified exec background terminals end when the agent hibernates, and only the whole feature
/// can be turned off), and Claude Code's, behind the PreToolUse hook (`bg_hook.rs`).
const BG_STEER: &str = "Start long-running commands (dev servers, watchers, long builds or tests) \
with bg_start, not your own background shell, which ends when this chat hibernates after 2 idle \
minutes; bg_output reads it later.";
/// How every chat with the background tools is asked to pace its work: the reads and searches a
/// task already needs go out as one batch, and a bg_start task runs while the agent goes on.
/// Some chats did read early and concurrently and others went one call at a time on the same
/// model (Leo, 2026-11-04); the harness prompts allow both, so cmux says which it wants.
const PARALLEL_STEER: &str = "Run the reads and searches you know you need as one batch of \
independent tool calls, and keep working while a bg_start task runs.";
/// Most replies `last` returns.
const MAX_LAST: u64 = 20;
/// How many sessions `ls` lists unless asked for another `limit`, and the most it lists: a fleet
/// holds thousands of sessions (8,636 on one Mac, 29 MB as whole rows), and a reply that large
/// closed the MCP connection of every harness that asked for it. 50: an agent reads this list
/// every turn it calls it (29 KB at 100 whole-path rows), and the newest 50 name every live lane.
const LS_DEFAULT_LIMIT: usize = 50;
const LS_MAX_LIMIT: usize = 500;
/// The fields of a session `ls` answers with in `structuredContent`; `info` has the rest, and
/// `detail: true` adds [`LS_DETAIL_FIELDS`]. The folder and time were a third of each row and
/// the rows come newest first already.
const LS_FIELDS: &[&str] = &[
    "name",
    "status",
    "title",
    "peer",
    "sessionId",
    "harness",
    "asOfMs",
    "via",
    "agent_link",
    "tab_link",
];
const LS_DETAIL_FIELDS: &[&str] = &["cwd", "updatedAt"];

#[path = "acpmux_mcp_artifacts.rs"]
pub(crate) mod artifacts;
#[path = "acpmux_mcp_bg.rs"]
pub(crate) mod bg;
#[path = "acpmux_mcp_bg_list.rs"]
mod bg_list;
#[path = "acpmux_mcp_bridge.rs"]
pub(crate) mod bridge;
#[path = "acpmux_mcp_goal.rs"]
mod goal;
#[path = "acpmux_mcp_guest.rs"]
mod guest;
#[path = "acpmux_mcp_history.rs"]
mod history;
#[path = "acpmux_mcp_pr.rs"]
pub(crate) mod pr;
/// `pr_state`'s parse of a pull request, which the daemon's poller reads too (`pr_poller.rs`).
pub(crate) use pr::pr_state;
#[path = "acpmux_mcp_control.rs"]
mod control;
#[path = "acpmux_mcp_keep_warm.rs"]
mod keep_warm;
#[path = "acpmux_mcp_look.rs"]
mod look;
#[path = "acpmux_mcp_machine.rs"]
mod machine;
#[path = "acpmux_mcp_machine_preview.rs"]
mod machine_preview;
#[path = "acpmux_mcp_machine_request.rs"]
mod machine_request;
#[path = "acpmux_mcp_machine_resize.rs"]
mod machine_resize;
#[path = "acpmux_mcp_race.rs"]
mod race;
#[path = "acpmux_mcp_send.rs"]
mod send;
#[path = "acpmux_mcp_send_status.rs"]
mod send_status;
#[path = "acpmux_mcp_settings_ask.rs"]
mod settings_ask;
#[path = "acpmux_mcp_start.rs"]
mod start;
#[path = "acpmux_mcp_watch.rs"]
mod watch;
#[path = "acpmux_mcp_who_else.rs"]
mod who_else;
#[path = "acpmux_mcp_workspace_roster.rs"]
mod workspace_roster;
#[path = "acpmux_mcp_worktree.rs"]
mod worktree;
#[path = "acpmux_mcp_wrap_up.rs"]
mod wrap_up;
/// The most facts a wrap-up offers, and the longest one (`memory_inbox.rs`).
pub(crate) use crate::memory_inbox::{WRAP_UP_MAX_FACT, WRAP_UP_MAX_LEARNED};
/// The box a wrap-up call draws, built from the call's own input (`code_mode.rs` records it as a
/// folded call's `shown`; the call's answer echoes none of it).
pub use wrap_up::box_of as wrap_up_box;

pub(crate) fn tools() -> Value {
    let mut all = base_tools();
    if let Some(list) = all.as_array_mut() {
        list.extend(bg::tools());
        list.push(pr::tool());
        list.push(pr::wait_tool());
        list.push(wrap_up::tool());
        list.push(settings_ask::tool());
        list.push(who_else::tool());
        list.push(workspace_roster::tool());
        list.push(look::tool());
        list.extend(goal::tools());
        list.push(history::tool());
        list.extend(watch::tools());
        list.extend(race::tools());
        list.push(send_status::tool());
        list.extend(start::tools());
        list.extend(control::tools());
        list.extend(machine::tools());
        list.push(machine_request::tool());
        list.push(machine_resize::tool());
        list.push(keep_warm::tool());
        list.push(machine_preview::tool());
        list.push(worktree::tool());
        for tool in list.iter_mut() {
            let named = tool.get("name").and_then(Value::as_str);
            if named.is_some_and(|n| ALWAYS_LOADED.contains(&n)) {
                tool["_meta"] = json!({"anthropic/alwaysLoad": true});
            }
        }
    }
    all
}

/// The tools marked `_meta["anthropic/alwaysLoad"]` so Claude Code puts their schemas in the prompt
/// instead of deferring them behind ToolSearch. A schema here costs its tokens on every request; a
/// deferred one costs one ToolSearch round trip (about a whole context) in each session that
/// calls it, so a tool belongs here only while sessions calling it × context < its tokens ×
/// requests. Measured on one lane VM in the 24 h to 2026-11-26T12:00Z (351 sessions, 142.9k
/// requests, median context 73k), sessions calling each: bg_start 240 (563 tokens), bg_output 229
/// (535), wrap_up 197 (962), who_else 129 (596), inbox_read 93 (417), inbox_reply 90 (424):
/// ~500M tokens/day loaded (each counted alone) against ~71M/day deferred, so none stays (cut 1 of
/// cmuxterm-hq goals/agents-most-lane-tokens-land-prs.md). Every tool is still listed by name and
/// the instructions still name wrap_up and bg_start. Add one back only on that data.
pub(crate) const ALWAYS_LOADED: [&str; 0] = [];

/// What `tools/list` answers: [`tools`], and the artifact tools when this daemon has a cmux
/// sign-in for them (`artifacts::advertised`).
fn tools_with_artifacts(artifacts: bool) -> Value {
    let mut all = tools();
    if artifacts && let Some(list) = all.as_array_mut() {
        list.extend(artifacts::definitions());
    }
    all
}

fn base_tools() -> Value {
    let mut all = json!([
        {
            "name": "inbox_read",
            "description": "Inbox threads with unread counts; thread reads one's messages newest first and marks them read. Notices arrive at the next tool step and can wait.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "thread": {"type": "string", "description": "threadId from a notice or the thread list."},
                    "unread": {"type": "boolean", "description": "Only threads with unread messages."},
                    "from": {"type": "string", "description": "Only threads from this sender (name, HOST/NAME or id)."},
                    "limit": {"type": "integer", "minimum": 1, "description": "At most this many threads, newest first; the answer counts the rest."}
                }
            }
        },
        {
            "name": "inbox_reply",
            "description": "Reply to the thread's newest sender in their inbox without starting a turn.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "thread": {"type": "string", "description": "The threadId."},
                    "text": {"type": "string", "description": "The answer, self-contained."}
                },
                "required": ["thread", "text"]
            }
        },
        {
            "name": "ls",
            "description": "List agent sessions here and on peers, one line each: name, state and title, newest first. Closed ones only with status closed; stops at limit and says how many more match.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "status": {"type": "string", "description": "Only this state: running, ready, idle, waiting, disconnected or closed."},
                    "query": {"type": "string", "description": "Only sessions whose name, title or peer has this text (any case)."},
                    "limit": {"type": "integer", "minimum": 1, "maximum": LS_MAX_LIMIT, "description": "Most sessions listed (default 50)."},
                    "detail": {"type": "boolean", "description": "Also each session's folder and last update."}
                }
            }
        },
        {
            "name": "last",
            "description": "Another session's last replies, newest last: what a lane said after your message.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "name": {"type": "string", "description": "The session's name, id, or host/name."},
                    "count": {"type": "integer", "minimum": 1, "maximum": MAX_LAST, "description": "How many replies (default 1)."}
                },
                "required": ["name"]
            }
        },
        {
            "name": "info",
            "description": "One session's state: whether a turn runs, what is queued, pending permissions, its folder and agent.",
            "inputSchema": {
                "type": "object",
                "properties": {"name": {"type": "string", "description": "The session's name, id, or host/name."}},
                "required": ["name"]
            }
        },
        {
            "name": "machine_info",
            "description": "What this machine can do: identity (Cloud: size, idle pause), repo, background work, ports and previews, browser/display support, the verify command, and secret names with status (never values). Missing ones name the next step.",
            "inputSchema": {
                "type": "object",
                "properties": {}
            }
        },
        {
            "name": "team_send",
            "description": "Send an info message to a teammate's agent or a team role. Addresses are team-scoped (e.g. @lawrence/coordinator or @team/reviewer). The receipt says how the hub resolved it; it never starts work.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "to": {"type": "string", "description": "A team address such as @member/agent or @team/role."},
                    "body": {"type": "string", "description": "The information to deliver."}
                },
                "required": ["to", "body"]
            }
        },
        {
            "name": "team_inbox",
            "description": "List durable messages to this agent's team address: information by default, delivered at its next turn boundary.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "unreadOnly": {"type": "boolean", "description": "Only unread, unacknowledged messages (default true)."},
                    "before": {"type": "integer", "minimum": 0, "description": "A previous answer's next cursor."}
                }
            }
        },
        {
            "name": "team_ack",
            "description": "Acknowledge a team message after reading it; the team hub records it.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "id": {"type": "string", "description": "The hub message id from team_inbox."}
                },
                "required": ["id"]
            }
        },
        {
            "name": "team_listen",
            "description": "Listen on a teammate's agent address (@member/agent) once its owner granted your user. op open starts one (ttlSeconds 60..604800), ls lists them, close ends one by id, read pages its messages (newest first; before continues from next).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "op": {"type": "string", "enum": ["open", "ls", "close", "read"]},
                    "to": {"type": "string", "description": "The address, @member/agent (open, read)."},
                    "ttlSeconds": {"type": "integer", "minimum": 60, "maximum": 604800, "description": "How long the listen stays open (open)."},
                    "id": {"type": "string", "description": "The listen id, lsn_... (close)."},
                    "before": {"type": "integer", "minimum": 0, "description": "A previous read's next cursor (read)."}
                },
                "required": ["op"]
            }
        },
        {
            "name": "search",
            "description": "Find a session's messages (prompts, replies, tool titles) holding every word of a query, newest first, from acpmux's index, instead of grepping a transcript. Your own session unless name says another (across sessions: `cmux agent search`); role assistant finds what you wrote.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "query": {"type": "string", "description": "The words to find, in any case and order, within one message."},
                    "name": {"type": "string", "description": "The session's name, id, or host/name (default: this chat)."},
                    "role": {"type": "string", "enum": ["user", "assistant", "tool"], "description": "Only prompts, replies or tool titles."},
                    "limit": {"type": "integer", "minimum": 1, "maximum": crate::session_search::MAX_LIMIT, "description": "At most this many hits (default 20)."}
                },
                "required": ["query"]
            }
        }
    ]);
    if let Some(list) = all.as_array_mut() {
        list.insert(0, send::tool());
        list.push(crate::github_status::definition());
    }
    all
}

/// The tools a session may use here: every one, or under a `CMUX_MCP_TOOLS` allowlist (a
/// Chief turn's, `agent_tools::scoped`) only those it names as `acpmux_<tool>`, the name the
/// folding `cmux` server gives each. Folded, `cmux` applies the same list; standalone (cmux
/// off or missing) this is the only filter, so `bg_*` and `team_*` reach no turn that does not
/// list them, whatever the harness.
fn allowed(all: Value, allow: Option<&str>) -> Value {
    let Some(allow) = allow else { return all };
    let allow: Vec<String> = allow.split(',').map(|t| t.trim().to_owned()).collect();
    let keep = |tool: &Value| {
        tool["name"].as_str().is_some_and(|n| allow.contains(&format!("{SERVER_NAME}_{n}")))
    };
    Value::Array(all.as_array().into_iter().flatten().filter(|t| keep(t)).cloned().collect())
}

/// The server's instructions: the background and parallel steers where the background tools are
/// listed, and the GitHub one where `github_status` is.
fn instructions(tools: &Value) -> Option<String> {
    let mut parts = Vec::new();
    if crate::mcp_hint::names(tools).any(|n| bg::TOOLS.contains(&n)) {
        parts.push(BG_STEER);
        parts.push(PARALLEL_STEER);
    }
    if crate::mcp_hint::names(tools).any(|n| n == crate::github_status::TOOL) {
        parts.push(crate::github_status::STEER);
    }
    if crate::mcp_hint::names(tools).any(|n| n == wrap_up::NAME) {
        parts.push(wrap_up::STEER);
    }
    if crate::mcp_hint::names(tools).any(|n| n == settings_ask::NAME) {
        parts.push(settings_ask::STEER);
    }
    if crate::mcp_hint::names(tools).any(|n| n == who_else::NAME) {
        parts.push(who_else::STEER);
    }
    if crate::mcp_hint::names(tools).any(|n| goal::TOOLS.contains(&n)) {
        parts.push(goal::STEER);
    }
    if crate::mcp_hint::names(tools).any(|n| n == history::NAME) {
        parts.push(history::STEER);
    }
    if crate::mcp_hint::names(tools).any(|n| n == "watch_add") {
        parts.push(watch::STEER);
    }
    (!parts.is_empty()).then(|| parts.join(" "))
}

/// The instructions [`served`] gives with the env [`crate::tool_env`] reads: its tool allowlist
/// decides them (the artifact tools add none), so they are known without the server.
pub(crate) fn env_instructions() -> Option<String> {
    let allow = crate::tool_env::var(crate::agent_tools::MCP_TOOLS_ENV);
    instructions(&allowed(tools_with_artifacts(false), allow.as_deref()))
}

/// Runs the server on stdin and stdout.
pub async fn run() -> Result<()> {
    // Read once: a sign-in or `artifacts.enabled` change reaches the next chat's server.
    let artifacts = artifacts::from_config();
    // An app outside acpmux that `acpmux desktop link` gave this server (`acpmux_mcp_guest.rs`).
    if let Some(app) = std::env::var(crate::desktop_link::GUEST_ENV)
        .ok()
        .map(|a| a.trim().to_owned())
        .filter(|a| !a.is_empty())
    {
        return guest::run(app, artifacts).await;
    }
    crate::tools_mcp::serve(vec![served_with(&Arc::default(), artifacts)?]).await
}

/// The server for the session in its env, its calls on `daemon`'s connection
/// (`tools_mcp.rs`: one process serves it with acpmux's other servers).
pub(crate) fn served(daemon: &Arc<crate::tools_mcp::Daemon>) -> Result<crate::tools_mcp::Served> {
    served_with(daemon, artifacts::from_config())
}

fn served_with(
    daemon: &Arc<crate::tools_mcp::Daemon>,
    artifacts: Option<Arc<artifacts::Artifacts>>,
) -> Result<crate::tools_mcp::Served> {
    let allow = crate::tool_env::var(crate::agent_tools::MCP_TOOLS_ENV);
    let tools = allowed(tools_with_artifacts(artifacts.is_some()), allow.as_deref());
    // Under an allowlist, a call outside it is refused like an unknown tool.
    let names: Option<Arc<Vec<String>>> = allow
        .is_some()
        .then(|| Arc::new(crate::mcp_hint::names(&tools).map(str::to_owned).collect()));
    // The background steer only where the background tools are listed.
    let steer = instructions(&tools);
    crate::tools_mcp::served(
        SERVER_NAME,
        SESSION_ENV,
        tools,
        steer,
        daemon,
        move |daemon, session, params| {
            let artifacts = artifacts.clone();
            let names = names.clone();
            async move {
                let name = params.get("name").and_then(Value::as_str).unwrap_or_default();
                if let Some(names) = &names
                    && !names.iter().any(|n| n == name)
                {
                    return error_result(crate::mcp_hint::unknown_tool(
                        name,
                        names.iter().map(String::as_str),
                    ));
                }
                let args = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
                if artifacts::TOOLS.contains(&name) {
                    return match (&artifacts, args.is_object()) {
                        (_, false) => error_result("arguments must be an object".to_owned()),
                        (Some(client), true) => artifacts::call(client, name, &args).await,
                        (None, true) => error_result(
                            "the artifact tools need a cmux sign-in on this daemon (meshRelay), and artifacts.enabled not false".to_owned(),
                        ),
                    };
                }
                // The Claude Code subagent whose tool call this is, by its tool use id
                // (`subagent_call.rs`): a `send` names it, a `bg_start` or `run_wait` task runs as
                // it and brings its end to it. Else the subagent this server runs as: a workflow
                // runner a subagent started marks it (`cli::sender::SUBAGENT_ENV`, set by the
                // daemon in `hub/workflow_runs.rs`), as the Bash hook marks its commands. An
                // agent's own server never has it: the daemon removes every `ACPMUX_*` variable
                // of its own env from a harness's, and the mark from the harness profile's env
                // too (`agent/command.rs`), so only the runner's server can.
                let sub = crate::subagent_call::of_call(&crate::config::home(), &session, &params)
                    .or_else(|| crate::sender::subagent_of_this_process().map(|s| s.to_value()));
                if bg::TOOLS.contains(&name) {
                    let mut args = args;
                    // Every bg call names its caller: a start runs as it, and a list or stop
                    // acts on its own tasks (`hub::BgScope`). Never the agent's own value.
                    if let Some(fields) = args.as_object_mut() {
                        fields.remove("callerSubagent");
                        if let Some(sub) = &sub {
                            fields.insert("callerSubagent".to_owned(), sub.clone());
                        }
                    }
                    return bg::call(&daemon, &session, name, &args).await;
                }
                if name == pr::NAME {
                    return pr::call(&daemon, &session, &args).await;
                }
                if name == worktree::NAME {
                    return worktree::call(&daemon, &session, &args).await;
                }
                if name == pr::WAIT_NAME {
                    return pr::wait(&daemon, &session, &args).await;
                }
                if name == wrap_up::NAME {
                    return wrap_up::call(&args);
                }
                if name == settings_ask::NAME {
                    return settings_ask::call(&args);
                }
                if name == send_status::NAME {
                    return send_status::call(&daemon, &session, &args).await;
                }
                if name == workspace_roster::NAME {
                    return workspace_roster::call(&daemon, &session, &args).await;
                }
                if name == who_else::NAME {
                    return who_else::call(&daemon, &session, &args).await;
                }
                if name == look::NAME {
                    return look::call(&daemon, &session).await;
                }
                if goal::TOOLS.contains(&name) {
                    return goal::call(&daemon, &session, name, &args).await;
                }
                if name == history::NAME {
                    return history::call(&daemon, &session, &args).await;
                }
                if name == crate::github_status::TOOL {
                    let sources = crate::github_status::Sources::current();
                    let status = crate::github_status::resolve(&sources).await;
                    return crate::github_status::result(&status);
                }
                if matches!(name, "inbox_read" | "inbox_reply") {
                    return inbox_tool(&daemon, &session, name, &args).await;
                }
                if name == "search" {
                    return search_tool(&daemon, &session, &args).await;
                }
                if start::TOOLS.contains(&name) {
                    return start::call(&daemon, name, &args).await;
                }
                if name == "machine_info" {
                    return machine_request::machine_info(&daemon, &session).await;
                }
                if control::TOOLS.contains(&name) {
                    return control::call(&daemon, &session, name, &args).await;
                }
                call_as(&daemon, &params, sub.as_ref()).await
            }
        },
    )
}

fn ok(text: String, structured: Value) -> Value {
    json!({"content": [{"type": "text", "text": text}], "structuredContent": structured, "isError": false})
}

fn refusal(e: anyhow::Error) -> Value {
    error_result(format!("{e:#}"))
}

fn arg<'a>(args: &'a Value, key: &str) -> Option<&'a str> {
    args.get(key).and_then(Value::as_str).map(str::trim).filter(|v| !v.is_empty())
}

#[cfg(test)]
pub(crate) async fn call(daemon: &Arc<Client>, params: &Value) -> Value {
    call_as(daemon, params, None).await
}

/// A tool call of the acpmux tools below; `sub` is the subagent that makes it
/// (`subagent_call.rs`), which its `send` names.
async fn call_as(daemon: &Arc<Client>, params: &Value, sub: Option<&Value>) -> Value {
    let args = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
    if !args.is_object() {
        return error_result("arguments must be an object".to_owned());
    }
    match params["name"].as_str().unwrap_or_default() {
        "send" => send::send(daemon, &args, sub).await,
        "team_send" => team_send(daemon, &args).await,
        "team_inbox" => team_inbox(daemon, &args).await,
        "team_ack" => team_ack(daemon, &args).await,
        "team_listen" => team_listen(daemon, &args).await,
        "ls" => ls(daemon, &args).await,
        name if watch::TOOLS.contains(&name) => watch::call(daemon, name, &args).await,
        name if race::TOOLS.contains(&name) => race::call(daemon, name, &args).await,
        name if machine::TOOLS.contains(&name) => machine::call(daemon, name, &args).await,
        machine_request::NAME => machine_request::call(&args).await,
        machine_resize::NAME => machine_resize::call(daemon, &args).await,
        keep_warm::NAME => keep_warm::call(&args).await,
        machine_preview::NAME => machine_preview::call(&args).await,
        "last" => {
            let Some(name) = arg(&args, "name") else {
                return error_result("name is required".to_owned());
            };
            let count = args.get("count").and_then(Value::as_u64).unwrap_or(1).clamp(1, MAX_LAST);
            let id = match crate::cli::run::resolve_id(daemon, name).await {
                Ok(id) => id,
                Err(e) => return refusal(e),
            };
            match last_replies(daemon, &id, count as usize).await {
                Ok(replies) if replies.is_empty() => ok(
                    format!("{name} has not replied yet."),
                    json!({"sessionId": id, "replies": []}),
                ),
                Ok(replies) => {
                    ok(replies.join("\n\n---\n\n"), json!({"sessionId": id, "replies": replies}))
                }
                Err(e) => refusal(e),
            }
        }
        "info" => {
            let Some(name) = arg(&args, "name") else {
                return error_result("name is required".to_owned());
            };
            match crate::cli::run::session_info(daemon, name, false).await {
                Ok(r) => ok(serde_json::to_string_pretty(&r).unwrap_or_default(), r),
                Err(e) => refusal(e),
            }
        }
        other => {
            error_result(crate::mcp_hint::unknown_tool(other, crate::mcp_hint::names(&tools())))
        }
    }
}

/// Send a team-scoped message through the daemon's hub client. The daemon owns the
/// caller token and team-messaging gate, so this MCP surface cannot bypass either one.
/// How long `team_send` waits for the next daemon through an update or restart.
const TEAM_SEND_RESTART_WAIT: std::time::Duration = std::time::Duration::from_secs(20);

async fn team_send(daemon: &Arc<Client>, args: &Value) -> Value {
    let (Some(to), Some(body)) = (arg(args, "to"), args.get("body").and_then(Value::as_str)) else {
        return error_result("to and body are required".to_owned());
    };
    if body.trim().is_empty() {
        return error_result("body is empty".to_owned());
    }
    // One key for every attempt: sent again to the next daemon after an update or restart, the
    // mesh hub keeps the first (`server/team.rs` `idempotencyKey`), so it lands once.
    let params =
        json!({"to": to, "body": body, "idempotencyKey": uuid::Uuid::now_v7().to_string()});
    let deadline = tokio::time::Instant::now() + TEAM_SEND_RESTART_WAIT;
    let sent = crate::output::through_restart(daemon, deadline, |daemon, _resend| {
        let params = params.clone();
        async move { daemon.request(method::MUX_TEAM_SEND, params).await }
    })
    .await;
    match sent.map(|(_, result)| result) {
        Ok(result) => ok(team_result_text(&result), result),
        Err(e) => refusal(e),
    }
}

/// Read the durable team inbox. `unreadOnly` defaults to true so an agent does not
/// repeatedly receive old information unless it explicitly asks for all messages.
async fn team_inbox(daemon: &Arc<Client>, args: &Value) -> Value {
    let unread_only = args.get("unreadOnly").and_then(Value::as_bool).unwrap_or(true);
    let mut params = json!({"unreadOnly": unread_only});
    if let Some(before) = args.get("before").and_then(Value::as_u64)
        && let Some(object) = params.as_object_mut()
    {
        object.insert("before".to_owned(), json!(before));
    }
    match daemon.request(method::MUX_TEAM_INBOX, params).await {
        Ok(result) => ok(team_result_text(&result), result),
        Err(e) => refusal(e),
    }
}

async fn team_ack(daemon: &Arc<Client>, args: &Value) -> Value {
    let Some(id) = arg(args, "id") else {
        return error_result("id is required".to_owned());
    };
    match daemon.request(method::MUX_TEAM_ACK, json!({"id": id})).await {
        Ok(result) => ok(team_result_text(&result), result),
        Err(e) => refusal(e),
    }
}

/// `team_listen`: the daemon's `_acpmux/team/listen`, with only the params it takes.
async fn team_listen(daemon: &Arc<Client>, args: &Value) -> Value {
    let Some(op) = arg(args, "op") else {
        return error_result("op is required: open, ls, close or read".to_owned());
    };
    let mut params = serde_json::Map::new();
    params.insert("op".to_owned(), json!(op));
    for key in ["to", "ttlSeconds", "id", "before"] {
        if let Some(value) = args.get(key).filter(|value| !value.is_null()) {
            params.insert(key.to_owned(), value.clone());
        }
    }
    let params = Value::Object(params);
    match daemon.request(method::MUX_TEAM_LISTEN, params).await {
        Ok(result) => ok(team_result_text(&result), result),
        Err(e) => refusal(e),
    }
}

fn team_result_text(result: &Value) -> String {
    if result.is_string() {
        result.as_str().unwrap_or_default().to_owned()
    } else {
        serde_json::to_string_pretty(result).unwrap_or_else(|_| result.to_string())
    }
}

/// `search`: one session's messages holding every word of `query` (`session_search.rs`), this
/// server's own chat unless `name` names another.
pub(crate) async fn search_tool(daemon: &Arc<Client>, session: &str, args: &Value) -> Value {
    let Some(query) = arg(args, "query") else {
        return error_result("query is required".to_owned());
    };
    let id = match arg(args, "name") {
        Some(name) => match crate::cli::run::resolve_id(daemon, name).await {
            Ok(id) => id,
            Err(e) => return refusal(e),
        },
        None if session.is_empty() => {
            return error_result("this server runs in no acpmux chat: name a session".to_owned());
        }
        None => session.to_owned(),
    };
    let params = json!({
        "sessionId": id,
        "query": query,
        "role": args.get("role"),
        "limit": args.get("limit"),
    });
    match daemon.request(method::MUX_SESSION_SEARCH, params).await {
        Ok(r) => {
            let hits = r.get("hits").and_then(Value::as_array).cloned().unwrap_or_default();
            let text = if hits.is_empty() {
                "No message holds every word.".to_owned()
            } else {
                hits.iter()
                    .map(|h| {
                        format!(
                            "seq {} ({}): {}",
                            h.get("seq").and_then(Value::as_u64).unwrap_or(0),
                            h.get("role").and_then(Value::as_str).unwrap_or(""),
                            h.get("snippet").and_then(Value::as_str).unwrap_or(""),
                        )
                    })
                    .collect::<Vec<_>>()
                    .join("\n")
            };
            ok(text, r)
        }
        Err(e) => refusal(e),
    }
}

/// `inbox_read` and `inbox_reply`, for this server's own chat (`hub/inbox.rs`).
async fn inbox_tool(daemon: &Arc<Client>, session: &str, name: &str, args: &Value) -> Value {
    if session.is_empty() {
        return error_result("this server runs in no acpmux chat".to_owned());
    }
    let thread = arg(args, "thread");
    let reply = match (name, thread) {
        ("inbox_reply", Some(thread)) => {
            let Some(text) =
                args.get("text").and_then(Value::as_str).filter(|t| !t.trim().is_empty())
            else {
                return error_result("thread and text are required".to_owned());
            };
            let params = json!({"sessionId": session, "threadId": thread, "text": text});
            match daemon.request(method::MUX_INBOX_REPLY, params).await {
                Err(e) if format!("{e:#}").contains("inbox.no_sender") => {
                    return reply_by_name(daemon, session, thread, text, e).await;
                }
                answered => answered,
            }
        }
        // A reply that names whom it answers (`to`) rather than a thread is a send to them.
        ("inbox_reply", None) if arg(args, "to").is_some() && arg(args, "text").is_some() => {
            let result = send::send(daemon, args, None).await;
            return said(result, "inbox_reply named no thread; sent with send to `to`");
        }
        ("inbox_reply", None) => return error_result("thread and text are required".to_owned()),
        (_, Some(thread)) => return read_thread(daemon, session, thread, args).await,
        (_, None) => daemon.request(method::MUX_INBOX_THREADS, json!({"sessionId": session})).await,
    };
    match reply {
        Ok(mut v) => {
            // The text line is written from the whole answer, then the answer drops what it said.
            let more = filter_threads(&mut v, args);
            let mut text = crate::cli::session_inbox::describe(&v);
            if more > 0 {
                text.push_str(&format!("\n{more} more threads match; raise limit to see them."));
            }
            trim_threads(&mut v);
            ok(text, v)
        }
        Err(e) => refusal(e),
    }
}

/// `inbox_read` of one thread. The daemon answers a thread id it does not hold with no messages
/// and no error, so a mistyped id read as an empty thread: on 2026-11-27 seven lanes woken with
/// the person's asks called it with ids of the right shape and every letter changed
/// (`uegh:pew-yfka/jcoy-uf6-xrjkw` for `from:one-host/main-ask-coord`), read nothing,
/// and ended their turns. An id this inbox does not list is read as its one listed thread of the
/// same shape (`thread_like`), and said; with none, the answer is an error naming the threads.
async fn read_thread(daemon: &Arc<Client>, session: &str, thread: &str, args: &Value) -> Value {
    let read = |t: &str| {
        let params = json!({"sessionId": session, "threadId": t, "markRead": true});
        daemon.request(method::MUX_INBOX_THREAD, params)
    };
    let answer = |reply: anyhow::Result<Value>| match reply {
        Ok(mut v) => {
            filter_threads(&mut v, args);
            let text = crate::cli::session_inbox::describe(&v);
            trim_threads(&mut v);
            ok(text, v)
        }
        Err(e) => refusal(e),
    };
    let first = read(thread).await;
    let empty = matches!(&first, Ok(v) if v.get("messages").and_then(Value::as_array).is_none_or(Vec::is_empty));
    if !empty {
        return answer(first);
    }
    let listing = daemon.request(method::MUX_INBOX_THREADS, json!({"sessionId": session})).await;
    let Ok(listing) = listing else { return answer(first) };
    let ids: Vec<&str> = listing
        .get("threads")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|t| t.get("threadId").and_then(Value::as_str))
        .collect();
    if ids.contains(&thread) {
        return answer(first);
    }
    if let Some(real) = thread_like(thread, &ids) {
        let why = format!(
            "no thread {thread} here; read as {real}, this inbox's one thread of its shape"
        );
        return said(answer(read(real).await), &why);
    }
    let shown: Vec<&str> = ids.iter().take(20).copied().collect();
    let more = match ids.len() - shown.len() {
        0 => String::new(),
        n => format!(" (and {n} more)"),
    };
    error_result(match shown.is_empty() {
        true => format!("no thread {thread} here: this inbox has no threads"),
        false => format!(
            "no thread {thread} here; copy a threadId exactly from: {}{more}",
            shown.join(", ")
        ),
    })
}

/// The one id of `ids` with `thread`'s shape (letters, digits, everything else kept, each in its
/// place), or None when none or several have it. Short ids (`pr:12` and `pr:34` share a shape)
/// never match: under 12 characters an unknown id is an error, not a guess.
fn thread_like<'a>(thread: &str, ids: &[&'a str]) -> Option<&'a str> {
    let shape = |s: &str| -> String {
        s.chars()
            .map(|c| match c {
                c if c.is_ascii_alphabetic() => 'a',
                c if c.is_ascii_digit() => '0',
                c => c,
            })
            .collect()
    };
    if thread.chars().count() < 12 {
        return None;
    }
    let want = shape(thread);
    let mut same = ids.iter().copied().filter(|id| shape(id) == want);
    match (same.next(), same.next()) {
        (Some(one), None) => Some(one),
        _ => None,
    }
}

/// Keep the threads of a listing that `inbox_read`'s `unread`, `from` and `limit` ask for, and say
/// how many more match past the limit (also as `moreThreads`). A coordinator's whole inbox was
/// about 80 threads and tens of KB per call with no way to ask for less (2026-11-27). A thread
/// read (no `threads`) is left whole; a listing with none of the three is too.
fn filter_threads(answer: &mut Value, args: &Value) -> usize {
    let unread_only = args.get("unread").and_then(Value::as_bool) == Some(true);
    let from = arg(args, "from").map(str::trim).filter(|f| !f.is_empty());
    let limit = args.get("limit").and_then(Value::as_u64).filter(|n| *n > 0);
    let Some(threads) = answer.get_mut("threads").and_then(Value::as_array_mut) else { return 0 };
    let sent_by = |t: &Value, who: &str| {
        let names = t["from"].as_array().into_iter().flatten().filter_map(Value::as_str);
        let sender = ["label", "session", "machine"].map(|k| t["sender"][k].as_str());
        let host_name = match (t["sender"]["machine"].as_str(), t["sender"]["label"].as_str()) {
            (Some(m), Some(l)) => Some(format!("{m}/{l}")),
            _ => None,
        };
        names
            .chain(sender.into_iter().flatten())
            .any(|n| n.eq_ignore_ascii_case(who) || n.rsplit('/').next() == Some(who))
            || host_name.is_some_and(|h| h.eq_ignore_ascii_case(who))
    };
    threads.retain(|t| {
        (!unread_only || t["unread"].as_u64().unwrap_or(0) > 0)
            && from.is_none_or(|who| sent_by(t, who))
    });
    let more = limit.map_or(0, |n| threads.len().saturating_sub(n as usize));
    if more > 0 {
        threads.truncate(threads.len() - more);
        answer["moreThreads"] = json!(more);
    }
    more
}

/// What a thread listing says twice, dropped before the reader pays for it. The daemon's
/// `_acpmux/inbox_threads` answers the chat pane too, and the pane reads the whole sender record
/// (`laneNoticeBatches.ts`, `InboxNoticeCard.tsx`); an agent reading `inbox_read` has the sender's
/// shown name in `from` already, replies by `threadId`, and the thread's own read carries each
/// message's sender when it needs more. Measured over 38 real `inbox_read` answers in this host's
/// transcripts: `key` repeats `threadId`, and `threads[].sender` is 13 fields of which most are
/// null — together with this chat's own `sessionId` and the rows left at their default, an answer
/// of 8,470 B becomes 6,344 B, a 25.1% cut (`scripts/measure/inbox-listing-bytes.py`).
fn trim_threads(answer: &mut Value) {
    let Some(o) = answer.as_object_mut() else { return };
    o.remove("sessionId");
    // Not a listing: a thread's own messages keep every sender they name, less what is null,
    // off or said twice (`fromName` the same as `from`, `kind` as `class`, `read` after the read
    // that marked it). A thread read was this tool's large answer (p95 34 KB in a day's calls).
    if !o.contains_key("threads") {
        for m in o.get_mut("messages").and_then(Value::as_array_mut).into_iter().flatten() {
            let Some(m) = m.as_object_mut() else { continue };
            if m.get("fromName") == m.get("from") {
                m.remove("fromName");
            }
            if m.get("kind") == m.get("class") {
                m.remove("kind");
            }
            m.retain(|k, v| match (k.as_str(), &*v) {
                (_, Value::Null) => false,
                ("surgeHeld", v) => v.as_bool() != Some(false),
                ("read", v) => v.as_bool() != Some(true),
                _ => true,
            });
            if let Some(sender) = m.get_mut("sender").and_then(Value::as_object_mut) {
                sender.retain(|_, v| !v.is_null() && v != &json!(false));
            }
        }
        return;
    }
    for row in o.get_mut("threads").and_then(Value::as_array_mut).into_iter().flatten() {
        let Some(row) = row.as_object_mut() else { continue };
        if row.get("key") == row.get("threadId") {
            row.remove("key");
        }
        row.remove("sender");
        // A flag that is off, a count that is none: absence says it, in no bytes.
        row.retain(|k, v| match (k.as_str(), v) {
            ("surgeHeld" | "needYou", v) => v.as_bool() != Some(false),
            ("new" | "unread", v) => v.as_u64() != Some(0),
            _ => true,
        });
    }
}

/// The program relays among a thread's messages, newest first: `(by, machine)` of each relay
/// record that names no session (`sender.relay` with `by` and `machine` only). Such a message came
/// from a program outside any session (a notifier or a bot), so its shown name is the
/// machine alone, which is no mesh recipient: a send to it is refused 404
/// `mesh.unknown_recipient` and dead-lettered. 2026-11-28: five
/// answers to such notices bounced that way.
fn thread_program_relays(thread: &Value) -> Vec<(String, String)> {
    let mut relays: Vec<(String, String)> = Vec::new();
    for m in thread.get("messages").and_then(Value::as_array).into_iter().flatten() {
        let Some(relay) = m.pointer("/sender/relay").filter(|r| r.is_object()) else { continue };
        let text =
            |k: &str| relay.get(k).and_then(Value::as_str).map(str::trim).filter(|v| !v.is_empty());
        if text("session").is_some() {
            continue;
        }
        let (Some(by), Some(machine)) = (text("by"), text("machine")) else { continue };
        let pair = (by.to_owned(), machine.to_owned());
        if !relays.contains(&pair) {
            relays.push(pair);
        }
    }
    relays
}

/// The names an inbox thread's newest sender goes by, newest message first: its relayed
/// `HOST/NAME`, its shown name (`from`), then the name in the thread key (`from:NAME[/pr:N]`,
/// `declared:NAME`). `thread` is `_acpmux/inbox_thread`'s answer.
fn thread_sender_names(thread_key: &str, thread: &Value) -> Vec<String> {
    let mut names: Vec<String> = Vec::new();
    let mut add = |name: Option<&str>| {
        let Some(name) = name.map(str::trim).filter(|n| !n.is_empty()) else { return };
        if !names.iter().any(|n| n == name) {
            names.push(name.to_owned());
        }
    };
    for m in thread.get("messages").and_then(Value::as_array).into_iter().flatten() {
        let relay = m.pointer("/sender/relay");
        let machine = relay.and_then(|r| r.get("machine")).and_then(Value::as_str);
        let session = relay.and_then(|r| r.get("session")).and_then(Value::as_str);
        if let (Some(machine), Some(session)) = (machine, session) {
            add(Some(&format!("{machine}/{session}")));
        }
        // `from` is the shown sender (`hub/inbox.rs` `shown_sender`): a relayed `HOST/NAME`, a
        // declared label or the session's name.
        add(m.get("from").and_then(Value::as_str));
    }
    let key = thread_key.strip_prefix("from:").or_else(|| thread_key.strip_prefix("declared:"));
    add(key.map(|k| k.rsplit_once("/pr:").map_or(k, |(name, _)| name)));
    names
}

/// The names `inbox_reply` tries for `thread` (read as `read`): its sender's names less a program
/// relay's bare machine (`thread_program_relays`), or, when only such a relay sent it, the refusal
/// that names where that program reads its answer, so no send that is certain to bounce is queued.
fn reply_names(thread: &str, read: &Value) -> Result<Vec<String>, String> {
    let programs = thread_program_relays(read);
    let names: Vec<String> = thread_sender_names(thread, read)
        .into_iter()
        .filter(|n| !programs.iter().any(|(_, machine)| machine == n))
        .collect();
    match programs.first() {
        Some((by, machine)) if names.is_empty() => Err(format!(
            "inbox_reply: thread {thread} was relayed by the program {by} on {machine}, which names no session to answer, so a reply would bounce (mesh.unknown_recipient) and was not sent. A program reads no reply: act on the notice as its text says, or `send` to the session that asked for it."
        )),
        _ => Ok(names),
    }
}

/// `inbox_reply` to a thread whose messages name no session here (`inbox.no_sender`: a sender
/// on another machine, or one that declared only its name): the thread's sender is read from
/// the thread and the answer goes to it as `send` sends, and the result says so. The census of
/// 2026-11-23 (cmuxterm-hq docs/findings/2026-11-23-mcp-tool-error-census.md) counted 49 such
/// refusals in 48 h on one VM, 86% of inbox_reply's calls. Leo, 2026-11-21: "when you guys
/// encounter errors or whatnot, the tool itself should be improved and/or your thing should
/// also be acceptable input or rewritten to make stuff good".
async fn reply_by_name(
    daemon: &Arc<Client>,
    session: &str,
    thread: &str,
    text: &str,
    refused: anyhow::Error,
) -> Value {
    let params = json!({"sessionId": session, "threadId": thread, "markRead": false});
    let read = daemon.request(method::MUX_INBOX_THREAD, params).await.unwrap_or(Value::Null);
    let names = match reply_names(thread, &read) {
        Ok(names) => names,
        Err(why) => return error_result(why),
    };
    let mut tried = Vec::new();
    for name in names.into_iter().take(3) {
        let result = send::send(daemon, &json!({"to": name, "text": text}), None).await;
        if result.get("isError") != Some(&Value::Bool(true)) {
            let why = format!(
                "no message in thread {thread} names a session here, so the answer went to its sender {name} as send sends it"
            );
            return said(result, &why);
        }
        tried.push(format!("{name}: {}", first_text(&result)));
    }
    match tried.is_empty() {
        true => refusal(refused),
        false => error_result(format!(
            "{refused:#}; sending to the thread's sender by name failed too ({})",
            tried.join("; ")
        )),
    }
}

/// A tool result's first text.
fn first_text(result: &Value) -> &str {
    result.pointer("/content/0/text").and_then(Value::as_str).unwrap_or_default()
}

/// `result` with `why` as its first line and its `rewritten` field: what the call was read as.
fn said(mut result: Value, why: &str) -> Value {
    if let Some(first) = result.pointer_mut("/content/0/text")
        && let Some(text) = first.as_str()
    {
        *first = json!(format!("({why})\n{text}"));
    }
    if let Some(structured) = result.get_mut("structuredContent").and_then(Value::as_object_mut) {
        structured.insert("rewritten".to_owned(), json!(why));
    }
    result
}

/// `send`'s `class` (`prompt_class.rs`), checked here too, so a wrong one is this call's error and
/// not a failed delivery.
fn send_class(args: &Value) -> Result<Option<String>, String> {
    match args.get("class") {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(c)) if crate::prompt_class::PromptClass::parse(c).is_some() => {
            Ok(Some(c.clone()))
        }
        Some(_) => Err(format!("class must be one of {}", crate::prompt_class::VALUES)),
    }
}

/// `ls`: `acpmux ls` as one line per session.
async fn ls(daemon: &Arc<Client>, args: &Value) -> Value {
    ls_via(daemon, args, crate::cli::list_read::Via::daemon()).await
}

/// [`ls`], read `via` the v2 list (the live view's rows, or with `status: closed` the closed
/// rows of the whole view, each fetched as the list writes it) or the v1 list.
pub(crate) async fn ls_via(
    daemon: &Arc<Client>,
    args: &Value,
    via: crate::cli::list_read::Via,
) -> Value {
    use crate::cli::list_read;
    // Closed sessions are most of a fleet's list; the daemon leaves them out unless asked for.
    let closed = arg(args, "status") == Some("closed");
    let params = if closed { json!({}) } else { json!({"excludeStatus": ["closed"]}) };
    // The closed rows are of the whole view, which holds no other machine's closed row: v1 while
    // one is listed (decision 213).
    let local = async {
        let remote_closed = closed
            && list_read::closed_remote_listed(
                daemon.request(method::MUX_STATUS, json!({})).await.ok().as_ref(),
            );
        let source = if remote_closed { None } else { via.open(daemon).await? };
        match source {
            Some(mut source) => {
                let view = if closed {
                    acpmux_client::wire::ListView::All
                } else {
                    acpmux_client::wire::ListView::Live
                };
                let may_keep = |s: &acpmux_book::index::Summary| !closed || list_read::closed(s);
                source.rows(view, &may_keep).await.map(|rows| json!({"sessions": rows}))
            }
            None => daemon.whole_list(method::MUX_SESSIONS, params).await,
        }
    };
    let (mut all, far) =
        match tokio::try_join!(local, async { Ok(crate::ls_far::relay_rows().await) }) {
            Ok(rows) => rows,
            Err(e) => return refusal(e),
        };
    if !far.is_empty()
        && let Some(rows) = all.get_mut("sessions").and_then(Value::as_array_mut)
    {
        crate::send_relay::merge_rows(rows, far);
    }
    ls_result(&all, args)
}

/// What `ls` answers for the daemon's whole list: the sessions `status` and `query` keep (closed
/// ones only when `status` asks for them), newest first, at most `limit`, each as its
/// [`LS_FIELDS`], and how many more there were.
fn ls_result(all: &Value, args: &Value) -> Value {
    let status = arg(args, "status");
    let query = arg(args, "query").map(str::to_lowercase);
    let limit = args
        .get("limit")
        .and_then(Value::as_u64)
        .map_or(LS_DEFAULT_LIMIT, |n| (n as usize).clamp(1, LS_MAX_LIMIT));
    let field = |s: &Value, k: &str| s[k].as_str().unwrap_or_default().to_owned();
    let mut rows: Vec<&Value> = all["sessions"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|s| match status {
            Some(want) => s["status"].as_str() == Some(want),
            None => s["status"].as_str() != Some("closed"),
        })
        .filter(|s| {
            query.as_deref().is_none_or(|q| {
                ["name", "title", "peer"].iter().any(|k| field(s, k).to_lowercase().contains(q))
            })
        })
        .collect();
    if rows.is_empty() {
        return ok("No sessions.".to_owned(), json!({"sessions": [], "more": 0}));
    }
    rows.sort_by_key(|s| std::cmp::Reverse(s["updatedAt"].as_u64().unwrap_or(0)));
    let more = rows.len().saturating_sub(limit);
    rows.truncate(limit);
    let mut lines: Vec<String> = rows
        .iter()
        .map(|s| {
            let name = match (s["peer"].as_str(), field(s, "name")) {
                (Some(peer), name) if !peer.is_empty() && !name.contains('/') => {
                    format!("{peer}/{name}")
                }
                (_, name) => name,
            };
            let title = s["title"].as_str().filter(|t| !t.is_empty());
            match title {
                Some(title) => format!("{name}  [{}]  {title}", field(s, "status")),
                None => format!("{name}  [{}]", field(s, "status")),
            }
        })
        .collect();
    if more > 0 {
        lines.push(format!(
            "… {more} more: raise limit (up to {LS_MAX_LIMIT}), narrow with query, or pass status (closed lists the closed ones)."
        ));
    }
    let detail = args.get("detail").and_then(Value::as_bool).unwrap_or(false);
    let extra: &[&str] = if detail { LS_DETAIL_FIELDS } else { &[] };
    let slim: Vec<Value> = rows
        .iter()
        .map(|s| {
            let mut row: serde_json::Map<String, Value> = LS_FIELDS
                .iter()
                .chain(extra)
                .filter_map(|k| {
                    s.get(*k)
                        .filter(|v| !v.is_null() && v.as_str() != Some(""))
                        .map(|v| ((*k).to_owned(), v.clone()))
                })
                .collect();
            if !row.contains_key("agent_link")
                && let Some(link) = crate::workspace_roster::summary_agent_link(s)
            {
                row.insert("agent_link".into(), Value::String(link));
            }
            Value::Object(row)
        })
        .collect();
    ok(lines.join("\n"), json!({"sessions": slim, "more": more}))
}

// The proxy stands in front of the daemon on a unix socket.
#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "acpmux_mcp_restart_tests.rs"]
mod restart_tests;
#[cfg(all(test, acpmux_tests_rest))]
#[path = "acpmux_mcp_tests.rs"]
mod tests;
