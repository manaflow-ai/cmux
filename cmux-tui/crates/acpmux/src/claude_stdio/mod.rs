//! Claude Code over its own stdio protocol, presented to the hub as an ACP
//! agent.
//!
//! `claude -p --input-format stream-json --output-format stream-json` keeps
//! one process alive for many turns. This module owns that process and
//! translates in both directions:
//!
//!   hub -> claude   ACP requests become user messages and control_requests
//!   claude -> hub   stream-json becomes session/update notifications,
//!                   session/request_permission requests, and responses to
//!                   the pending ACP request (session/prompt, initialize, ...)
//!
//! Nothing outside this file knows the Claude wire format.

use crate::config::HarnessProfile;
use crate::no_panic::JsonExt;
use crate::rpc::{Id, Message, RpcError, method};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering};
use tokio::sync::Mutex;

/// The session/update variants and ids this translator emits are plain ACP.
pub const AGENT_NAME: &str = "claude-stdio";

/// Whether a chat's saved `agentInfo` names this adapter, which always steers
/// (`_meta.steering.supported` at initialize). A chat saved without `steering`
/// and adopted since never initializes again, so its steering comes from this.
pub fn steers_by_info(info: Option<&Value>) -> bool {
    info.and_then(|i| i.get("name")).and_then(Value::as_str) == Some(AGENT_NAME)
}

/// Whether a chat's saved `agentInfo` names this adapter with its PreToolUse policy gate
/// (`policy_gate.rs`, registered on unix). An agent started by a build without it (a host
/// adopted after an upgrade) says nothing: false.
pub fn has_tool_gate(info: Option<&Value>) -> bool {
    steers_by_info(info)
        && info.and_then(|i| i.pointer("/_meta/acpmux/toolGate")).and_then(Value::as_bool)
            == Some(true)
}

/// Claude Code's own permission modes, offered as ACP session modes: id
/// (Claude Code's `--permission-mode` value), label and one-line description,
/// in the order Claude Code's mode menu lists them. acpmux names none of its
/// own: the menu reads these as they come. Auto is the one Claude Code
/// recommends.
/// bypassPermissions is the mode a new chat starts in
/// (`hub/start_mode.rs`, cx-wx93i): Claude Code itself skips every
/// permission check, so nothing asks. Claude Code accepts it only from a
/// process launched with `--allow-dangerously-skip-permissions`
/// (`spawn_plan`, `bypass_allowed`); elsewhere the switch is refused and
/// the chat keeps its mode.
pub(crate) const MODES: [(&str, &str, &str); 5] = [
    ("auto", "Auto", "Claude handles permission decisions"),
    ("default", "Manual", "Always ask before making changes"),
    ("acceptEdits", "Accept edits", "Automatically accept all file edits"),
    ("plan", "Plan", "Create a plan before making changes"),
    ("bypassPermissions", "Bypass permissions", "Accepts all permissions"),
];

/// Claude Code's own start mode, the one acpmux runs a chat in when it sets no other: Auto
/// (Claude handles permission decisions), which Claude Code recommends and its `defaultMode`
/// setting usually names. Never Manual (`default`): a chat whose start level is the harness's
/// own (`standard`), whose full access cannot run (a Claude Code that refuses bypassPermissions
/// as root) or that is pooled before its level is set started in Manual, and every tool call
/// then waited on the person (cmux 2026-11-05: "cmux is launching these workers in Manual"). A
/// chat that must ask still asks: a narrower policy or an asking starter moves it to Manual
/// (`hub/policy_mode.rs`, `hub/start_mode.rs`), a chat that leaves full access because
/// `sessions.allowFullAccess` is off goes to Manual (`start_mode::mode_below_full_access`), and
/// a Web start settles in an asking mode (`server/remote_guard.rs`).
pub const OWN_MODE: &str = "auto";

/// The launch flag that lets a running Claude Code switch to
/// bypassPermissions (it does not turn the mode on by itself).
pub const ALLOW_BYPASS_FLAG: &str = "--allow-dangerously-skip-permissions";

/// Whether Claude Code accepts `ALLOW_BYPASS_FLAG` for `profile`: it exits
/// at start when the flag comes as root, unless `IS_SANDBOX=1` or
/// `CLAUDE_CODE_BUBBLEWRAP` is set (Claude Code 2.1.296), and the profile
/// must not pass a skip flag of its own.
pub fn bypass_allowed(profile: &HarnessProfile) -> bool {
    let own = profile
        .argv
        .iter()
        .any(|a| a == ALLOW_BYPASS_FLAG || a == "--dangerously-skip-permissions");
    if own {
        return false;
    }
    let env = |k: &str| profile.env.get(k).cloned().or_else(|| std::env::var(k).ok());
    let sandboxed = env("IS_SANDBOX").as_deref() == Some("1")
        || env("CLAUDE_CODE_BUBBLEWRAP").is_some_and(|v| !v.is_empty());
    #[cfg(unix)]
    // SAFETY: geteuid has no preconditions.
    let root = unsafe { libc::geteuid() } == 0;
    #[cfg(not(unix))]
    let root = false;
    !root || sandboxed
}

/// Claude Code's own model aliases (`set_model` and `--model`). Only Claude
/// Code says what an alias runs; the `[1m]` suffix asks for the 1M context
/// window.
const ALIASES: [(&str, &str); 7] = [
    ("default", "Default (Claude Code's choice)"),
    ("opus", "Opus"),
    ("opus[1m]", "Opus · 1M context"),
    ("opusplan", "Opus plan · Sonnet execute"),
    ("sonnet", "Sonnet"),
    ("sonnet[1m]", "Sonnet · 1M context"),
    ("haiku", "Haiku"),
];

/// The choices offered until Claude Code's own list answers (cx-miuo): its
/// aliases, then every Claude release the bundled model catalog names
/// (`catalog/models-v1.json`), which pin a model regardless of alias drift.
static MODELS: std::sync::LazyLock<Vec<(String, String)>> = std::sync::LazyLock::new(|| {
    let mut models: Vec<(String, String)> =
        ALIASES.iter().map(|(id, name)| (id.to_string(), name.to_string())).collect();
    let catalog = crate::catalog::schema::parse(crate::catalog::BUNDLED.inflate().as_bytes());
    let releases =
        catalog.iter().flat_map(|catalog| &catalog.harnesses).filter(|h| h.id == "claude");
    for model in releases.flat_map(|harness| &harness.models) {
        if !models.iter().any(|(id, _)| *id == model.id) {
            models.push((model.id.clone(), model.short_name.clone()));
        }
    }
    models
});

/// The Reasoning choices: Claude Code's effort levels (`--effort` and the
/// live `apply_flag_settings` `effortLevel`). "default" leaves the model's
/// own level. The pane offers a model only the levels its `list_models` row
/// supports.
const EFFORTS: [(&str, &str); 6] = [
    ("default", "Default"),
    ("low", "Low"),
    ("medium", "Medium"),
    ("high", "High"),
    ("xhigh", "Extra High"),
    ("max", "Max"),
];

/// The session's effort may also be `ultracode`: Claude Code's workflow
/// orchestration setting, which runs at xhigh. It is not a level, so it is
/// its own On/Off option (`ULTRACODE_OPTION`), not a Reasoning choice.
const ULTRACODE: &str = "ultracode";
pub const ULTRACODE_OPTION: &str = "ultracode";

/// A stored or sent effort as this translator keeps it. `ultrathink` was a
/// Reasoning choice that only prefixed each prompt with a keyword; a saved
/// pick of it now runs the model's own level.
fn effort_value(effort: &str) -> &str {
    match effort {
        "ultrathink" | "" => "default",
        other => other,
    }
}

mod model_ids;
#[cfg(test)]
pub(crate) use model_ids::init_model;
pub use model_ids::model_id;

/// The Reasoning select's value for a session effort: Ultracode runs at xhigh.
fn shown_level(effort: &str) -> &str {
    match effort_value(effort) {
        ULTRACODE => "xhigh",
        level => level,
    }
}

/// The `--effort` a session starts with: Ultracode runs at xhigh, "default"
/// passes none (the model's own level).
fn cli_effort(effort: &str) -> Option<&str> {
    match effort_value(effort) {
        "default" => None,
        level => Some(shown_level(level)),
    }
}

/// Whether a new chat's `effort` can go on its command line (`--effort`) instead of the live
/// `apply_flag_settings` channel after `initialize` (`hub/lifecycle.rs` `effort_request`): a
/// plain Reasoning level. "default" stays live (it clears an effort the person's settings set,
/// which no flag does), as do Ultracode and the retired Ultrathink.
pub fn takes_effort_at_spawn(effort: &str) -> bool {
    effort != "default" && EFFORTS.iter().any(|(v, _)| *v == effort)
}

/// The `apply_flag_settings` settings for a session effort. Every level
/// clears `ultracode`.
fn effort_settings(effort: &str) -> Value {
    match effort_value(effort) {
        ULTRACODE => json!({"effortLevel": "xhigh", "ultracode": true}),
        "default" => json!({"effortLevel": "auto", "ultracode": false}),
        level => json!({"effortLevel": level, "ultracode": false}),
    }
}

/// Settings a new process needs on the live channel before its first turn:
/// Ultracode and fast mode have no command-line flag of their own.
fn startup_settings(effort: &str, fast: bool) -> Option<Value> {
    let mut settings = serde_json::Map::new();
    if effort_value(effort) == ULTRACODE {
        settings.insert("effortLevel".into(), json!("xhigh"));
        settings.insert("ultracode".into(), json!(true));
    }
    if fast {
        settings.insert("fastMode".into(), json!(true));
    }
    (!settings.is_empty()).then_some(Value::Object(settings))
}

/// The most items a workflow snapshot can hold and still be logged whole
/// (`logged_line`): a small run's snapshots stay as Claude sent them.
const LOGGED_SNAPSHOT_ITEMS: usize = 16;

/// A raw Claude stdout line as the session's event log keeps it, under its
/// own kind (`claude.<type>[.<subtype>]`). A workflow's `task_progress`
/// snapshot (`workflow_progress`) repeats every agent of the run so far,
/// about 1 KB each, and comes with every agent's start and end, so one run
/// of several hundred agents would log hundreds of megabytes. A snapshot of
/// more than `LOGGED_SNAPSHOT_ITEMS` items is logged as how many it held
/// (`_acpmux.workflowProgressItems`); the translated `subagent_progress`
/// keeps what changed (`workflows.rs`).
pub fn logged_line(raw: &Value) -> Message {
    let line = trimmed_snapshot(raw).unwrap_or_else(|| raw.clone());
    Message::notification(&logged_kind(raw), line)
}

/// [`logged_line`] that moves the line into its record instead of copying it
/// (the agent host logs every streamed line this way).
pub fn logged_line_owned(raw: Value) -> Message {
    let kind = logged_kind(&raw);
    let line = trimmed_snapshot(&raw).unwrap_or(raw);
    Message::notification(&kind, line)
}

fn logged_kind(raw: &Value) -> String {
    format!(
        "claude.{}{}",
        raw.get("type").and_then(Value::as_str).unwrap_or("?"),
        raw.get("subtype").and_then(Value::as_str).map(|s| format!(".{s}")).unwrap_or_default()
    )
}

/// The line without its workflow snapshot, when the snapshot is too long to log whole.
fn trimmed_snapshot(raw: &Value) -> Option<Value> {
    let fields = raw.as_object()?;
    let items = raw.get("workflow_progress").and_then(Value::as_array)?;
    if items.len() <= LOGGED_SNAPSHOT_ITEMS {
        return None;
    }
    let mut kept: serde_json::Map<String, Value> = fields
        .iter()
        .filter(|(key, _)| *key != "workflow_progress")
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    kept.insert("_acpmux".into(), json!({"workflowProgressItems": items.len()}));
    Some(Value::Object(kept))
}

/// The model choices offered in pickers before Claude Code's own list answers.
pub fn models() -> &'static [(String, String)] {
    &MODELS
}

pub(crate) mod agent_transcript;
#[cfg(all(test, acpmux_tests_rest))]
mod agent_transcript_tests;
#[cfg(all(test, acpmux_tests_rest))]
mod background_output_tests;
// A turn ends when Claude Code ends it; a steer it reads after is the next turn's (`carry.rs`).
mod carry;
pub use carry::HOLD_MAX as CARRY_HOLD_MAX;
#[cfg(all(test, acpmux_tests_rest))]
mod carry_tests;
#[cfg(all(test, acpmux_tests_rest))]
mod context_usage_tests;
mod early_calls;
#[cfg(all(test, acpmux_tests_rest))]
mod early_calls_tests;
#[cfg(all(test, acpmux_tests_rest))]
mod edit_diff_tests;
mod elicitation;
#[cfg(all(test, acpmux_tests_rest))]
mod elicitation_tests;
#[cfg(all(test, acpmux_tests_rest))]
mod subagent_title_tests;
// The chat's own tool calls running in the foreground, and for how long (`FOREGROUND_WORK`).
mod dedupe;
mod dedupe_search;
/// Whether dedupe is on now, for the harness-magic stamp (`hub/harness_magic.rs`).
pub(crate) use dedupe::enabled as dedupe_enabled;
#[cfg(test)]
pub(crate) use dedupe::enabled_with as dedupe_enabled_with;
pub(crate) use dedupe::{CodexShell as DedupeCodexShell, enabled_now as dedupe_enabled_now};
mod dedupe_shell;
mod dir_rules;
mod hook_bytes;
#[cfg(all(test, acpmux_tests_rest))]
mod hook_bytes_tests;
mod hook_runs;
#[cfg(all(test, acpmux_tests_rest))]
mod hook_runs_tests;
/// Whether path rules are on now, for the harness-magic stamp (`hub/harness_magic.rs`).
pub(crate) use dir_rules::enabled as dir_rules_enabled;
pub use hook_bytes::unlogged as hook_line_unlogged;
#[cfg(all(test, acpmux_tests_rest))]
mod dedupe_tests;
// Harness magic `pathRules`: a repo's rule loads when a session touches its paths.
#[cfg(all(test, acpmux_tests_rest))]
mod dir_rules_tests;
mod foreground_work;
#[cfg(all(test, acpmux_tests_rest))]
mod foreground_work_tests;
mod hook_callback;
#[cfg(all(test, acpmux_tests_rest))]
mod hook_callback_tests;
mod inbound;
#[cfg(all(test, acpmux_tests_rest))]
mod initialize_tests;
mod path_rules;
/// The feature name and its gate, for the harness-magic stamp (`hub/harness_magic.rs`).
pub(crate) use path_rules::{FEATURE as PATH_RULES_FEATURE, enabled as path_rules_enabled};
#[cfg(all(test, acpmux_tests_rest))]
mod path_rules_tests;
// What the log keeps of Claude's raw assistant and user lines (`logged_bodies.rs`).
mod logged_bodies;
pub use logged_bodies::{PROMPT_BODY_KEPT_UNDER, leave_out_bodies, leave_out_prompt_bodies};
// What the log keeps of Claude's raw system/init lines (`logged_init.rs`).
mod logged_init;
pub use logged_init::{InitSections, LoggedInit};
pub mod cache_faults;
mod live_name;
#[cfg(all(test, acpmux_tests_rest))]
mod live_name_tests;
mod loops;
#[cfg(all(test, acpmux_tests_rest))]
mod loops_tests;
// When each model call went out and came back, for the turn's Timeline (`model_calls.rs`).
mod model_calls;
#[cfg(all(test, acpmux_tests_rest))]
mod model_calls_tests;
pub(crate) mod native_messaging;
mod outbound;
mod policy_gate;
#[cfg(all(test, acpmux_tests_rest))]
mod policy_gate_tests;
pub mod prompt_cache;
pub mod prompt_suggestions;
#[cfg(all(test, acpmux_tests_rest))]
mod prompt_suggestions_tests;
// A tool result's images as ACP image blocks (`result_images.rs`).
mod result_images;
pub(crate) use result_images::result_images;
#[cfg(all(test, acpmux_tests_rest))]
mod result_images_tests;
// A prompt Claude Code queued behind a turn of its own (`queued_prompt_tests.rs`).
#[cfg(all(test, acpmux_tests_rest))]
mod queued_prompt_tests;
pub mod resume_cut;
#[cfg(all(test, acpmux_tests_rest))]
mod resume_cut_tests;
#[cfg(all(test, acpmux_tests_rest))]
mod steer_now_tests;
// A "success" result after Claude Code's own API error line is the turn's failure.
pub(crate) mod api_error;
#[cfg(all(test, acpmux_tests_rest))]
mod api_error_tests;
// Claude's background shells, a workflow agent's under its agent (`background_shells.rs`).
mod background_shells;
// Other sessions' messages steered into one step go in as one line (`steer_batch.rs`).
mod steer_batch;
#[cfg(all(test, acpmux_tests_rest))]
mod steer_batch_tests;
mod steer_withdraw;
#[cfg(all(test, acpmux_tests_rest))]
mod steer_withdraw_tests;
#[cfg(all(test, acpmux_tests_rest))]
mod stop_spares_background_tests;
mod subagent_route;
#[cfg(all(test, acpmux_tests_rest))]
mod subagent_tests;
#[cfg(all(test, acpmux_tests_rest))]
mod tests;
mod usage_limits;
#[cfg(all(test, acpmux_tests_rest))]
mod usage_limits_tests;
#[cfg(all(test, acpmux_tests_rest))]
mod workflow_shell_tests;
#[cfg(all(test, acpmux_tests_rest))]
mod workflow_tests;
mod workflows;
use background_shells::{BackgroundShell, background_task_update, origin, shell_update};
pub use usage_limits::{merge_usage_limits, usage_limit_reached};

/// Longest failure text a failed subagent's end carries, in characters.
const MAX_FAILURE_CHARS: usize = 600;

/// Most ended subagents remembered for a resume (`ended_agents`), and most resumes of agents this
/// harness never started remembered until their first line (`unplaced_resumes`); the oldest goes
/// first. A resume of one forgotten still streams under its own session (`subagent_route.rs`);
/// only its `running` again is not said.
const MAX_ENDED_AGENTS: usize = 64;

/// The internal ACP request that stops one of Claude Code's background
/// tasks (`hub/processes.rs`), `{sessionId, taskId}`: Claude Code's
/// `stop_task` control request. The answer is `{}` once Claude Code took it;
/// the task's end arrives as its own event.
pub const STOP_TASK: &str = "_acpmux/claude/stop_task";

/// The hub's `_meta` key on a steer sent now (`_meta.steerNow`) that is the person's own words
/// (`hub/steer_end.rs`): its line says nothing after them (`steer_batch.rs` `STEP_STOPPED_NOTE`
/// tells an agent no one asked for the stop, which only an agent's or acpmux's message may say).
pub const PERSON_STEER_NOW: &str = "personSteerNow";

/// The internal ACP request that moves Claude Code's running work to the
/// background (Ctrl-B, `hub/processes.rs`), `{sessionId, toolCallId?}`:
/// Claude Code's `background_tasks` control request, for the task the tool
/// call started or, without one, every foreground task. Answers
/// `{backgrounded}`; the shells it moved arrive as their own events, with
/// origin `user_backgrounded`.
pub const BACKGROUND_TASKS: &str = "_acpmux/claude/background_tasks";

/// The internal ACP request that lists the chat's own tool calls running in the foreground and
/// how long each has run (`foreground_work.rs`), so the hub moves the long ones when the
/// person's message waits behind them (`hub/auto_background.rs`). Answers `{work: [{toolCallId,
/// runningMs}]}`.
pub const FOREGROUND_WORK: &str = "_acpmux/claude/foreground_work";

/// `MUX_STEP_NOW`'s `by` when acpmux's watchdog for an unread blocker asks, not a person's Send
/// now (the urgent-steer watcher, removed by #75529). Such a stop never lands on a running tool call, and its turn ends
/// `end_turn` with `_meta.acpmux.stoppedBy` naming acpmux, never `cancelled` (Leo, 2026-12-01,
/// on "You stopped after 4m 39s" over a turn the watchdog stopped: "what stop? i never told you
/// to stop. wtf?").
pub const STEP_BY_WATCHDOG: &str = "steer_watchdog";

/// What a turn the watchdog's step stop ended says of it, in `_meta.acpmux.stoppedBy.text`.
pub const STEP_BY_WATCHDOG_TEXT: &str = "acpmux stopped a stalled step so the agent reads a blocker message; the person did not stop it";

/// The internal ACP request that reconnects one of the chat's MCP servers
/// (`hub/tools.rs`), `{sessionId, server}`: Claude Code's `mcp_reconnect`
/// control request. The answer is `{}` once Claude Code connected it again,
/// or Claude Code's error.
pub const MCP_RECONNECT: &str = "_acpmux/claude/mcp_reconnect";

/// The internal ACP request for Claude Code's `mcp_status` (`hub/mcp_swap.rs`), `{sessionId}`:
/// its answer, `{mcpServers: [{name, status, config, scope, transport, ...}]}`, as Claude Code
/// gave it, or Claude Code's error. A host before this build answers it `method_not_found`.
pub const MCP_STATUS: &str = "_acpmux/claude/mcp_status";

/// The internal ACP request for Claude Code's `mcp_set_servers` (`hub/mcp_swap.rs`),
/// `{sessionId, servers: {NAME: config}}`: the servers set this way, which replace every server
/// an earlier `mcp_set_servers` set (a name left out is removed), never one of the `--mcp-config`
/// files. A user-scope server of the same name is shadowed, its process left running. The answer
/// is Claude Code's `{added, removed, errors}`. Refused during a turn ([`MCP_SWAP_BUSY`]): a tool
/// call running on the server it replaces would lose its answer.
pub const MCP_SET_SERVERS: &str = "_acpmux/claude/mcp_set_servers";

/// `data.reason` of an [`MCP_SET_SERVERS`] refused because a turn runs: the next pass tries again.
pub const MCP_SWAP_BUSY: &str = "mcp.swap.busy";

/// The internal ACP request for Claude Code's native, transcript-free `/btw`
/// control request. The translator turns this into a `side_question`
/// `control_request` on Claude's running stream-json process.
pub const SIDE_QUESTION: &str = "_acpmux/claude/side_question";

/// The internal ACP request for a session recap (`hub/away_recap.rs`): Claude Code's own recap
/// prompt asked as a `side_question` on the idle process, so it reads the conversation from its
/// warm prompt cache, adds nothing to the transcript and may use no tool. Claude Code 2.1.310
/// makes its own recap (`away_summary`) only in its terminal UI, from the terminal's focus;
/// under `-p` it never does.
pub const RECAP: &str = "_acpmux/claude/recap";

/// The internal ACP request that warms a pooled Claude Code before a chat takes it
/// (`hub/pool/start.rs`): one tiny `side_question` on the idle process, so its first API
/// connection and first-call setup happen while it waits, not on the person's first prompt. A
/// side question adds nothing to the transcript, so the chat that takes it starts empty. On a
/// lane VM (Claude Code 2.1.332, haiku, n=10) the taken chat's first reply was 2081 ms at p50
/// against 2495 ms unwarmed (hq#35604).
pub const WARM: &str = "_acpmux/claude/warm";

/// What [`WARM`] asks: the shortest question with a one-word answer.
pub(crate) const WARM_QUESTION: &str = "Reply with the single word ok.";

/// The internal ACP request that gives the running Claude Code the session's new name
/// (`hub/live_name.rs`), `{sessionId, name}`: its `/rename` line between turns (`live_name.rs`).
/// The answer is `{renamed: true}`, or `RENAME_BUSY` while a turn runs.
pub const RENAME: &str = "_acpmux/claude/rename";

/// This backend -> hub: whether the PreToolUse gate lets one tool call run (`policy_gate.rs`,
/// `hub/policy_gate.rs`). Params as `session/request_permission`'s; the answer is
/// `{"decision": "none"|"allow"|"ask"|"deny", "reason"?}`. A backend that has the gate says so in
/// its `agentInfo` (`_meta.acpmux.toolGate`, [`has_tool_gate`]).
pub const TOOL_GATE: &str = "_acpmux/claude/tool_gate";
pub use live_name::{RENAME_BUSY, RENAME_IN_FLIGHT, RENAME_UNSUPPORTED};

/// The chat's own session recap switch (`hub/away_recap.rs`): `default` follows the app's
/// `agents.chats.sessionRecap`, `on` and `off` override it for this chat. acpmux keeps it; Claude
/// Code is never asked.
pub const RECAP_OPTION: &str = "session-recap";
/// What a recap costs, as its choices say (measured on Opus 5.5 with a 57k-token chat).
const RECAP_COST: &str = "One extra model call per recap, about $0.016 with a warm cache";

/// Claude Code's own recap prompt (2.1.310, its `/recap` and `away_summary`), word for word.
pub(crate) const RECAP_PROMPT: &str = "The user stepped away and is coming back. Recap in under 40 words, 1-2 plain sentences, no markdown. Lead with the overall goal and current task, then the one next action. Skip root-cause narrative, fix internals, secondary to-dos, and em-dash tangents.";

/// The refusal of a steered prompt when no turn is running (the turn ended
/// between the hub's check and the adapter).
pub const STEER_NO_TURN: &str = "steer: no turn is running";

/// The answer of a steered prompt taken back before Claude Code read it
/// (`MUX_STEER_WITHDRAW`, `steer_withdraw.rs`).
pub const STEER_WITHDRAWN: &str = "steer: withdrawn before the agent read it";

/// What the hub's request becomes: lines for claude's stdin, an immediate ACP
/// reply when claude need not be asked, or both: lines written, then answered
/// at once without waiting on Claude Code's answer (`initialize`).
pub enum Outbound {
    Lines(Vec<Value>),
    Reply(Message),
    LinesThenReply(Vec<Value>, Message),
}

#[derive(Debug, Clone)]
pub struct SpawnPlan {
    pub program: String,
    pub args: Vec<String>,
}

/// Moves Claude Code's per-machine system prompt sections into the first user message, so
/// every chat on every folder shares one cached system prompt (`spawn_plan`).
pub const EXCLUDE_DYNAMIC_FLAG: &str = "--exclude-dynamic-system-prompt-sections";
pub const HOOK_EVENTS_FLAG: &str = "--include-hook-events";

/// Build the claude command line. `resume` reopens an existing Claude
/// session (or forks it); `fresh_id` pins the id of a brand-new one so acpmux
/// knows it before the first turn.
/// `mode` is pinned with `--permission-mode` so the user's Claude settings
/// (often `auto`) cannot silently bypass acpmux's permission policy; the
/// mode chip then always tells the truth. `model` is the session's chosen
/// model, passed as `--model` so forks and respawns keep it.
pub fn spawn_plan(
    profile: &HarnessProfile,
    resume: Option<&str>,
    fork: bool,
    fresh_id: Option<&str>,
    effort: Option<&str>,
    mode: &str,
    model: Option<&str>,
) -> SpawnPlan {
    let program = profile.argv.first().cloned().unwrap_or_else(|| "claude".into());
    // Everything after the program in argv comes first: a wrapper such as
    // `sr claude proxy` needs its own words before Claude's flags, and a
    // plain profile can still pin --model, --settings, --mcp-config, ...
    let mut args: Vec<String> = profile.argv.iter().skip(1).cloned().collect();
    args.extend([
        "-p".into(),
        "--input-format".into(),
        "stream-json".into(),
        "--output-format".into(),
        "stream-json".into(),
        "--verbose".into(),
        "--include-partial-messages".into(),
        // Claude Code echoes each user line when it reads it: a steered
        // message (written during a turn) is confirmed by its echo.
        "--replay-user-messages".into(),
        "--permission-prompt-tool".into(),
        "stdio".into(),
    ]);
    if let Some(sid) = resume {
        args.push("--resume".into());
        args.push(sid.into());
        if fork {
            args.push("--fork-session".into());
        }
    } else if let Some(id) = fresh_id {
        args.push("--session-id".into());
        args.push(id.into());
    }
    if let Some(e) = effort.and_then(cli_effort) {
        args.push("--effort".into());
        args.push(e.into());
    }
    // In -p, Claude Code 2.1.310 streams thinking blocks empty (display
    // omitted) unless asked for summaries, so the chat showed no thinking
    // (Leo: "why is no thinking appearing for you?"). A profile may pin its own.
    if !profile.argv.iter().any(|a| a == "--thinking-display") {
        args.push("--thinking-display".into());
        args.push("summarized".into());
    }
    // Claude Code's default system prompt carries per-machine sections (cwd, env info, memory
    // paths, git status), so two chats in two folders shared no cached system prompt: every new
    // chat wrote its system prompt to the prompt cache again. This flag moves those sections into
    // the first user message, after the shared prefix. Measured with one harness (two fresh
    // `claude -p` chats in two repos, Claude Code 2.1.312): the second chat read 24,079 tokens
    // from cache and wrote 7,795 without it, read 25,595 and wrote 6,048 with it (Leo,
    // 2026-11-09: "if we're doing th eproper cutting edge stuff"). A profile may pin it itself.
    if !profile.argv.iter().any(|a| a == EXCLUDE_DYNAMIC_FLAG) {
        args.push(EXCLUDE_DYNAMIC_FLAG.into());
    }
    // Each command hook's run as a `system/hook_response` line, so a turn's result can say how
    // many bytes hooks added to its context (RFD 0179 build 10, hook_bytes.rs); the lines
    // themselves stay out of the log and the client stream.
    if !profile.argv.iter().any(|a| a == HOOK_EVENTS_FLAG) {
        args.push(HOOK_EVENTS_FLAG.into());
    }
    // A later --model wins over one the profile pins in its argv.
    if let Some(m) = model.filter(|m| !m.is_empty() && *m != "default") {
        args.push("--model".into());
        args.push(model_id(m));
    }
    // Lets the chat switch to bypassPermissions ("Bypass permissions") later; a
    // process that cannot take it is never given bypassPermissions at spawn.
    if bypass_allowed(profile) {
        args.push(ALLOW_BYPASS_FLAG.into());
    }
    if !argv_names_mode(&profile.argv) {
        let mode = spawn_mode(profile, mode);
        if !mode.is_empty() {
            args.push("--permission-mode".into());
            args.push(mode.into());
        }
    }
    SpawnPlan { program, args }
}

/// The profile's argv passes `--permission-mode` itself (`--permission-mode X` or
/// `--permission-mode=X`): `spawn_plan` then adds none.
fn argv_names_mode(argv: &[String]) -> bool {
    argv.iter().any(|a| a == "--permission-mode" || a.starts_with("--permission-mode="))
}

/// The `--permission-mode` value the profile's argv pins, if any.
fn pinned_mode(argv: &[String]) -> Option<&str> {
    argv.iter().enumerate().find_map(|(i, a)| match a.strip_prefix("--permission-mode") {
        Some("") => argv.get(i + 1).map(String::as_str),
        Some(rest) => rest.strip_prefix('='),
        None => None,
    })
}

/// The mode a Claude Code chat on `profile` starts in when nothing chose one (a pooled spare, a
/// fresh chat acpmux sets no start mode for, such as one at the harness's own start level,
/// Settings > Agents "Harness Default"): Bypass permissions when the profile's argv passes
/// `--dangerously-skip-permissions`, else the person's saved Claude Code "Default permission mode"
/// (`permissions.defaultMode` in its settings.json, `harness_config::claude_default_mode`), else
/// [`OWN_MODE`]. The skip flag is the profile pinning its mode (`hub/start_mode.rs`
/// `profile_sets_mode`), so acpmux sets no start mode over it; spawned with `--permission-mode
/// auto` beside it, a `claude-sr2` chat ran in Auto though the composer named Bypass permissions.
/// A `--permission-mode` the argv pins still wins (`spawn_mode`).
///
/// acpmux always passes `--permission-mode`, and Claude Code says of its saved choice "Command
/// line arguments override what you save here": before this read, a Harness Default chat ran in
/// Auto whatever the person saved, so their Claude Code setting was silently dropped in cmux.
pub fn unchosen_mode(profile: &HarnessProfile) -> &'static str {
    let saved = crate::harness_config::claude_default_mode(&[&profile.env]);
    unchosen_mode_given(profile, saved.as_deref())
}

/// [`unchosen_mode`] with the person's saved Claude Code default mode given: only a mode Claude
/// Code's menu lists ([`MODES`]) counts, anything else is [`OWN_MODE`].
pub fn unchosen_mode_given(profile: &HarnessProfile, saved: Option<&str>) -> &'static str {
    if profile.argv.iter().any(|a| a == "--dangerously-skip-permissions") {
        return "bypassPermissions";
    }
    saved
        .and_then(|saved| MODES.iter().find(|(id, _, _)| *id == saved).map(|(id, _, _)| *id))
        .unwrap_or(OWN_MODE)
}

/// The mode a Claude Code process that `spawn_plan` starts for `mode` runs in: the mode the
/// profile's argv pins, else `mode`, with `bypassPermissions` moved to [`OWN_MODE`] when the
/// process could not take it. The translator starts in this mode, so a chat's first answer
/// (`session/new` is answered before Claude Code's `system/init`, which comes with the first
/// turn) already tells the truth: a profile pinned to Manual showed Auto until then.
pub fn spawn_mode<'a>(profile: &'a HarnessProfile, mode: &'a str) -> &'a str {
    if let Some(pinned) = pinned_mode(&profile.argv) {
        return pinned;
    }
    // A profile that passes a skip flag itself takes the mode as it is.
    let own_skip = profile
        .argv
        .iter()
        .any(|a| a == ALLOW_BYPASS_FLAG || a == "--dangerously-skip-permissions");
    if mode == "bypassPermissions" && !bypass_allowed(profile) && !own_skip {
        OWN_MODE
    } else {
        mode
    }
}

/// Per-process translation state.
pub struct Translator {
    /// ACP request id -> what we are waiting on from claude.
    pending: Mutex<HashMap<String, Pending>>,
    /// claude control request_id -> ACP request id we issued to the hub.
    control_out: Mutex<HashMap<String, Id>>,
    /// claude control request_id -> the session rules made from what Claude
    /// suggested with its permission ask (`session_rules`), held until the
    /// answer: an "Allow for this session" hands them back.
    suggestions: Mutex<HashMap<String, Value>>,
    /// claude control request_id -> the tool input of its `can_use_tool`
    /// ask, held until the answer: Claude Code takes an allow only with
    /// `updatedInput` (its permission reply schema), so an allow the hub
    /// did not rewrite hands the input back as it came.
    inputs: Mutex<HashMap<String, Value>>,
    /// claude control request_id -> the MCP elicitation form it asked
    /// (`elicitation.rs`), held until the answer.
    elicitations: Mutex<HashMap<String, elicitation::Form>>,
    /// The PreToolUse gate that holds the chat's permission policy (`policy_gate.rs`).
    gate: policy_gate::PolicyGate,
    /// Harness magic `dedupe` (dedupe.rs).
    dedupe: Arc<dedupe::Dedupe>,
    /// Harness magic `continue` (`hub/stop_condition.rs`): this turn's stops.
    stop_continue: Mutex<crate::stop_continue::Continuation>,
    /// Harness magic `pathRules` (path_rules.rs).
    path_rules: Arc<path_rules::PathRules>,
    /// Harness magic `dirRules` (dir_rules.rs).
    dir_rules: Arc<dir_rules::DirRules>,
    /// RFD 0179 build 10: the bytes hooks added to this turn's context (hook_bytes.rs).
    hook_bytes: hook_bytes::HookBytes,
    /// The partial folders (RFD 0206) this session was told of, once each (`hook_callback.rs`).
    #[cfg(unix)]
    partial_said: Arc<std::sync::Mutex<std::collections::HashSet<std::path::PathBuf>>>,
    next_control: AtomicI64,
    pub session_id: Mutex<Option<String>>,
    pub acp_session_id: String,
    pub(crate) stop_condition: AtomicBool,
    /// Present only when this launch included cmux's local session plugin.
    pub(crate) plugin_hook_home: std::sync::OnceLock<std::path::PathBuf>,
    /// The person's hook providers this chat registered at `initialize` (`hook_providers.rs`).
    pub(crate) hook_providers: std::sync::OnceLock<Arc<Vec<crate::hook_providers::Provider>>>,
    /// The env the harness was started with, over the daemon's: what Claude Code would expand a
    /// provider's `${VAR}` header from.
    pub(crate) hook_env: std::sync::OnceLock<Vec<(String, String)>>,
    mode: Mutex<String>,
    model: Mutex<String>,
    effort: Mutex<String>,
    /// Claude Code's fast mode (`fastMode`), on or off.
    pub fast: Mutex<bool>,
    /// The chat's `prompt-suggestions` option (`prompt_suggestions.rs`), on unless set off.
    pub prompt_suggestions: AtomicBool,
    /// Whether this process asked Claude Code for prompt suggestions at `initialize`.
    suggestions_offered: AtomicBool,
    /// Whether Claude Code's suggestions are paused now, as acpmux last told it
    /// (`set_prompt_suggestions_paused`): the chat's pick, or a turn no person started.
    suggestions_paused: AtomicBool,
    /// This chat's `RECAP_OPTION`: `default`, `on` or `off`.
    recap: Mutex<&'static str>,
    in_turn: AtomicBool,
    /// Claude Code wrote something for the prompt (an assistant line, a
    /// conversation reset): its result ends the turn, never startup noise.
    turn_output: AtomicBool,
    /// The text of the turn's last assistant line when that line is Claude Code's own API
    /// error (`is_api_error_message`, or a `<synthetic>` line saying "API Error: ..."), else
    /// None. A result that follows it is the turn's failure even when Claude Code calls it a
    /// success (`api_error.rs`): "API Error: Repeated 529 Overloaded errors" left chats idle
    /// with no retry (Leo, 2026-11-24: "do they get stranded!?").
    api_error: Mutex<Option<String>>,
    /// The `uuid` of the turn's prompt line until Claude Code echoes it
    /// (`isReplay` carries the line's `uuid`).
    prompt_echo: Mutex<Option<String>>,
    /// Claude Code queued the turn's prompt line behind a turn of its own (`command_lifecycle`
    /// `queued` for the line's uuid) and has not started it yet: a model turn's result meanwhile
    /// is that other turn's, never the prompt's (`queued_prompt_tests.rs`).
    prompt_queued: AtomicBool,
    /// The `/rename` lines written and not yet answered, oldest first (`live_name.rs`).
    renaming: Mutex<std::collections::VecDeque<live_name::Rename>>,
    /// Prompts still unanswered when the next one went out: acpmux ended
    /// their turn itself (a Stop Claude Code answered late, `hub/cancel.rs`).
    /// Claude Code's result for them comes before it reads the next prompt,
    /// or after its echo but before any of its output.
    abandoned: Mutex<Vec<String>>,
    /// Steered prompts (user lines written during a turn) Claude Code has
    /// not echoed yet, oldest first, as (line uuid, ACP request id): each is
    /// answered at its echo.
    steers: Mutex<std::collections::VecDeque<(String, String)>>,
    /// Each steer's line uuid by the hub's promptId (`_meta.promptId`), so a
    /// withdraw names the line to drop (`steer_withdraw.rs`).
    steer_lines: Mutex<HashMap<String, String>>,
    /// The waiting lines of other sessions' messages, and those being written again with more
    /// (`steer_batch.rs`). Taken before `steers`.
    batches: Mutex<steer_batch::Batches>,
    /// Turns Claude Code runs on steers it read after its turn ended (`carry.rs`). Taken before
    /// `pending`, and after `batches`, `steers` and `steer_lines`.
    carry: Mutex<carry::Carry>,
    /// Carried turns whose prompt has not come yet, and the newest carry's number (`carry.rs`
    /// `holding`).
    carry_owed: tokio::sync::watch::Sender<(usize, u64)>,
    /// Text streamed so far in the current turn, to build the prompt result.
    pub cancelled: AtomicBool,
    /// A Send now stopped the current step (`step_interrupt`): its result ends the turn and
    /// carries the steer Claude Code has not read (`carry.rs`). Cleared at each result.
    step_stopped: AtomicBool,
    /// Who stopped the step `step_stopped` names, when no person did: acpmux's watchdog for an
    /// unread blocker (`STEP_BY_WATCHDOG`, the urgent-steer watcher, removed by #75529). Its turn ends `end_turn`
    /// with `_meta.acpmux.stoppedBy`, never `cancelled`, which every client draws as the
    /// person's Stop ("You stopped after 4m 39s"). Cleared with `step_stopped`.
    step_by: std::sync::Mutex<Option<&'static str>>,
    pub slash_commands: Mutex<Vec<Value>>,
    /// The skills Claude Code names in its system/init (`skills`, names
    /// without "/"): their slash commands are tagged as skills. None until
    /// the first system/init, which comes only with the first turn.
    skills: Mutex<Option<Vec<String>>>,
    /// The `availableCommands` list last sent, so a turn's system/init that
    /// changes nothing sends no new one.
    sent_commands: Mutex<Option<Vec<Value>>>,
    /// Lines for claude's stdin produced while reading its stdout (answers
    /// to control requests acpmux declines). The reader drains them after each line, and
    /// again whenever [`Translator::replies_ready`] fires: an answer worked out off the
    /// reader (`hook_callback.rs`) lands here later.
    stdin_replies: Arc<Mutex<Vec<Value>>>,
    /// Notified when a line lands in `stdin_replies` off the stdout reader.
    replies_ready: Arc<tokio::sync::Notify>,
    /// Owns the tasks that work out answers off the stdout reader, and the ones that write
    /// them (`hook_callback.rs`, [`Translator::scope`]): they end with the translator.
    scope: cmux_scope::Scope,
    /// Running Agent (Task) tool calls: tool_use id -> the subagent session
    /// id their lines stream under.
    subagents: Mutex<HashMap<String, String>>,
    /// Agent tool calls whose subagent runs in the background: their tool
    /// result is only the launch, and their `task_notification` ends them.
    background_subagents: Mutex<HashSet<String>>,
    /// Claude's task ids of running subagents -> their Agent tool call
    /// (`task_updated` names only the task).
    subagent_tasks: Mutex<HashMap<String, String>>,
    /// Plain agents that ended (completed, failed or stopped), oldest first: the agent id
    /// SendMessage resumes each by, its Agent call and its session, so a resume reports that
    /// subagent running again. Not only failed ones: a coordinator continues a helper that
    /// finished ("Good work. Next, ...") as often as one that failed, and a continued helper
    /// nobody counted read as no work below the chat, so the idle pass hibernated the harness
    /// 15 s after its turn ended and killed the helper (a coordinator's helper, 2026-12-09:
    /// 7 restarts in 8 h, each right after a SendMessage continue, `hub/idle.rs`).
    ended_agents: Mutex<std::collections::VecDeque<(String, String, String)>>,
    /// SendMessage resumes of agents this harness never started (one a harness before it ran,
    /// continued after a restart): agent id -> the SendMessage call. Its `task_started` names only
    /// that call; its first line names its Agent call (`parent_tool_use_id`), and then it is
    /// tracked and reported running as a background subagent under that call's session.
    unplaced_resumes: Mutex<std::collections::VecDeque<String>>,
    /// Running Workflow tool calls (`workflows.rs`): each run's transcript
    /// dir once its launch named it, and what was last sent of its agents.
    workflows: Mutex<HashMap<String, workflows::WorkflowRun>>,
    /// The chat model's context window as Claude Code last reported it (a
    /// result's `modelUsage`), 0 until then: `usage_update`'s `size`.
    context_window: AtomicU64,
    /// The tokens the chat's context last held (its last `message_delta`; a
    /// compaction resets it).
    context_used: AtomicU64,
    /// The context at the end of the main loop's last call: what it read plus
    /// what it wrote (a compaction sets it to what the compaction kept). The
    /// turn's result names it (`_meta.claude.contextTokens`), since Claude
    /// Code's own `usage` adds every call's reads up (hub/turn_usage.rs).
    context_end: AtomicU64,
    /// The main loop's model calls since the last result
    /// (`_meta.claude.modelCalls`); its subagents' calls are not counted, as
    /// the result's `usage` leaves them out.
    turn_calls: AtomicU64,
    /// The cached context count came from an untagged compaction boundary rather
    /// than a model message. The controller can fence its later result resend.
    context_from_compaction: AtomicBool,
    /// When the chat's prompt cache expires (`prompt_cache.rs`).
    cache: prompt_cache::CacheClock,
    /// When the main loop's model call went out and came back (`model_calls.rs`).
    model_clock: model_calls::ModelClock,
    /// A compaction just ended: the synthetic user line Claude writes next
    /// is its summary (`compaction_summary`).
    awaiting_summary: AtomicBool,
    /// Claude Code is compacting the active turn. Compaction can ignore the
    /// interrupt control request, so the hub ends that turn without waiting
    /// for the normal cancel grace period.
    compacting: AtomicBool,
    /// The cancelled compaction still owes its result. Its boundary/summary
    /// can follow the next prompt's echo, so that output cannot identify the
    /// result as belonging to the new prompt (`abandoned` holds the old IDs).
    cancelled_compaction: AtomicBool,
    /// A cancelled compaction produced its terminal output (boundary or failure status)
    /// after a later prompt began; its following result belongs to the abandoned compaction.
    cancelled_compaction_boundary: AtomicBool,
    /// Untagged compaction boundaries/summaries cannot be attributed after a cancelled
    /// compaction overlaps later work. Fence them until this translator is replaced;
    /// clearing on a new status or result would guess which compaction produced them.
    compaction_metadata_fenced: AtomicBool,
    /// The model id the chat's main loop last ran (its `message_start`): the
    /// `modelUsage` key for its window, which a picker alias is not.
    loop_model: Mutex<String>,
    /// The API message each stream writes now (its `message_start`), by the
    /// Agent tool call of a subagent's stream ("" for the chat's): its text
    /// chunks' `messageId`, so a steer's answer starts its own row (cx-f51kv).
    message_ids: Mutex<HashMap<String, String>>,
    /// The subagents (by Agent tool call) whose text or thinking came as
    /// stream events. Claude Code sends a subagent's output as whole
    /// `assistant` lines only, so for every other subagent those lines carry
    /// its text and thinking; one that streams is not sent them twice.
    streamed_subagents: Mutex<HashSet<String>>,
    /// Running file edits: tool_use id -> their ACP diff content, which their
    /// completion carries again so the diff outlives the tool's text result.
    edits: Mutex<HashMap<String, Value>>,
    /// Tool calls named as their block started (`early_calls.rs`), before
    /// their input streamed: tool_use id -> the session they run in.
    announced: Mutex<HashMap<String, (String, Option<String>)>>,
    /// Running shells by tool_use id (cx-ncc.84): each Bash call until its
    /// result (or, once a `local_bash` task names it, its `task_notification`),
    /// and those in the background (`run_in_background`, or moved there) until
    /// their `task_notification` or Claude's exit ends them.
    background_shells: Mutex<HashMap<String, BackgroundShell>>,
    /// When each of the chat's own foreground Bash and Agent calls came, by tool_use id, until
    /// its result or the turn's end (`foreground_work.rs`).
    foreground_since: Mutex<HashMap<String, std::time::Instant>>,
    /// The chat's own tool calls, of any tool, whose result has not come, by tool_use id
    /// (`foreground_work.rs` `open_call`).
    open_calls: Mutex<HashSet<String>>,
    /// The plan usage limit windows Claude Code reported, newest each, by id
    /// (`usage_limits.rs`).
    usage_limits: Mutex<std::collections::BTreeMap<&'static str, Value>>,
    /// Claude Code's /loop: its tools' calls and the loops armed, the chat's goal (`loops.rs`).
    loops: Mutex<loops::Loops>,
}

#[derive(Debug, Clone)]
enum Pending {
    NewOrLoad,
    Prompt,
    /// A setting change, applied to the cached value once claude accepts it.
    Control(Setting, String),
    /// A `stop_task` (`STOP_TASK`), answered when claude takes it.
    StopTask,
    /// Claude Code's native `side_question`, answered once its callback
    /// returns `{response, synthetic}` (or another response payload).
    SideQuestion,
    /// A `background_tasks` (`BACKGROUND_TASKS`), with the shells it marked
    /// `asked` and when the hub stops waiting for it (its `timeoutMs`):
    /// `end_background_asks` unmarks them when nothing moved, at that
    /// deadline, or when the turn ends.
    Background(Vec<String>, Option<std::time::Instant>),
    /// A steer's take-back (`MUX_STEER_WITHDRAW`) of this promptId, answered when claude takes it.
    Withdraw(String),
    /// A chat's prompt-suggestions pick (`prompt_suggestions.rs`), answered when claude answers.
    Suggestions,
}

#[derive(Debug, Clone, Copy)]
enum Setting {
    Mode,
    Model,
    Effort,
    Fast,
}

impl Translator {
    /// Starts this chat on its saved `RECAP_OPTION` choice (`default` for any other value).
    pub fn set_recap(&self, choice: Option<&str>) {
        let choice = match choice {
            Some("on") => "on",
            Some("off") => "off",
            _ => "default",
        };
        if let Ok(mut recap) = self.recap.try_lock() {
            *recap = choice;
        }
    }

    pub fn new(acp_session_id: String, mode: &str, model: &str, effort: &str) -> Arc<Self> {
        Arc::new(Self {
            pending: Mutex::new(HashMap::new()),
            control_out: Mutex::new(HashMap::new()),
            suggestions: Mutex::new(HashMap::new()),
            inputs: Mutex::new(HashMap::new()),
            elicitations: Mutex::new(HashMap::new()),
            gate: Default::default(),
            dedupe: Default::default(),
            stop_continue: Default::default(),
            path_rules: Default::default(),
            dir_rules: Default::default(),
            hook_bytes: Default::default(),
            #[cfg(unix)]
            partial_said: Default::default(),
            next_control: AtomicI64::new(1),
            session_id: Mutex::new(None),
            acp_session_id,
            plugin_hook_home: Default::default(),
            hook_providers: Default::default(),
            hook_env: Default::default(),
            stop_condition: AtomicBool::new(false),
            mode: Mutex::new(mode.to_owned()),
            model: Mutex::new(model_id(model)),
            effort: Mutex::new(effort_value(effort).to_owned()),
            fast: Mutex::new(false),
            prompt_suggestions: AtomicBool::new(true),
            suggestions_offered: AtomicBool::new(false),
            suggestions_paused: AtomicBool::new(false),
            recap: Mutex::new("default"),
            in_turn: AtomicBool::new(false),
            turn_output: AtomicBool::new(false),
            api_error: Mutex::new(None),
            prompt_echo: Mutex::new(None),
            prompt_queued: AtomicBool::new(false),
            renaming: Mutex::new(std::collections::VecDeque::new()),
            abandoned: Mutex::new(Vec::new()),
            steers: Mutex::new(std::collections::VecDeque::new()),
            steer_lines: Mutex::new(HashMap::new()),
            batches: Mutex::new(Default::default()),
            carry: Mutex::new(carry::Carry::new()),
            carry_owed: tokio::sync::watch::channel((0, 0)).0,
            cancelled: AtomicBool::new(false),
            step_stopped: AtomicBool::new(false),
            step_by: std::sync::Mutex::new(None),
            slash_commands: Mutex::new(Vec::new()),
            skills: Mutex::new(None),
            sent_commands: Mutex::new(None),
            stdin_replies: Arc::new(Mutex::new(Vec::new())),
            replies_ready: Arc::new(tokio::sync::Notify::new()),
            scope: cmux_scope::Scope::new("claude-translator"),
            subagents: Mutex::new(HashMap::new()),
            background_subagents: Mutex::new(HashSet::new()),
            subagent_tasks: Mutex::new(HashMap::new()),
            ended_agents: Mutex::new(Default::default()),
            unplaced_resumes: Mutex::new(Default::default()),
            workflows: Mutex::new(HashMap::new()),
            background_shells: Mutex::new(HashMap::new()),
            context_window: AtomicU64::new(0),
            context_used: AtomicU64::new(0),
            context_end: AtomicU64::new(0),
            turn_calls: AtomicU64::new(0),
            context_from_compaction: AtomicBool::new(false),
            cache: Default::default(),
            model_clock: Default::default(),
            awaiting_summary: AtomicBool::new(false),
            compacting: AtomicBool::new(false),
            cancelled_compaction: AtomicBool::new(false),
            cancelled_compaction_boundary: AtomicBool::new(false),
            compaction_metadata_fenced: AtomicBool::new(false),
            loop_model: Mutex::new(String::new()),
            message_ids: Mutex::new(HashMap::new()),
            streamed_subagents: Mutex::new(HashSet::new()),
            edits: Mutex::new(HashMap::new()),
            announced: Mutex::new(HashMap::new()),
            usage_limits: Mutex::new(Default::default()),
            foreground_since: Mutex::new(HashMap::new()),
            open_calls: Mutex::new(HashSet::new()),
            loops: Mutex::new(Default::default()),
        })
    }

    /// Whether Claude Code has reported that it is currently compacting.
    pub fn is_compacting(&self) -> bool {
        self.compacting.load(Ordering::SeqCst)
    }

    /// Called when Stop is accepted, before waiting for the cancellation writer.
    /// Untagged compaction metadata remains fenced for this translator instance.
    pub fn fence_compaction_metadata(&self) {
        self.compaction_metadata_fenced.store(true, Ordering::SeqCst);
        self.awaiting_summary.store(false, Ordering::SeqCst);
    }

    /// Take the lines `inbound` queued for claude's stdin.
    /// Error answers for every ACP request still waiting on Claude, which
    /// are dropped: used when Claude's answer cannot be carried (a line over
    /// the agent host's frame limit), so no turn waits forever.
    pub async fn fail_pending(&self, message: &str) -> Vec<Message> {
        // Under `batches` and `steers`, the order every steer path takes them, and only then
        // `pending`: a withdraw registers its pending entry while it holds `steers`
        // (`steer_withdraw.rs`), so it is either drained here or finds no steer left to take
        // back. A withdrawal reply holds neither lock while it removes its entry.
        let mut batches = self.batches.lock().await;
        // Hold steers while clearing its prompt-id index: an outbound steer either keeps both
        // records or waits until the stale index has been cleared.
        let mut steers = self.steers.lock().await;
        let mut held = Self::end_batches(&mut batches, message);
        let mut ids: Vec<String> = self.pending.lock().await.drain().map(|(id, _)| id).collect();
        ids.extend(steers.drain(..).map(|(_, id)| id));
        self.steer_lines.lock().await.clear();
        drop(steers);
        drop(batches);
        self.foreground_since.lock().await.clear();
        self.open_calls.lock().await.clear();
        // A carried turn whose prompt has not come yet lost its answer too (`carry.rs`).
        self.carry.lock().await.fail_owed(message);
        held.extend(ids.into_iter().map(|id| {
            let id: Id = serde_json::from_str(&id).unwrap_or(Value::String(id));
            Message::err(id, RpcError::internal(message))
        }));
        held
    }

    /// The answers of the steered prompts Claude Code never echoed: the turn ended
    /// without reading them (acpmux always asks for echoes, `--replay-user-messages`,
    /// and Claude Code echoes each line it reads). Each answers `STEER_NO_TURN`, so the
    /// hub runs it as the next prompt (`hub/steer_end.rs`), never "Not sent" (Leo,
    /// 2026-11-05: "What is this").
    async fn fail_steers(&self) -> Vec<Message> {
        let mut batches = self.batches.lock().await;
        let mut steers = self.steers.lock().await;
        // Held for a line being written again, never written: they go in the next turn.
        let held = Self::end_batches(&mut batches, STEER_NO_TURN);
        let failed: Vec<_> = steers.drain(..).collect();
        self.steer_lines.lock().await.clear();
        // None of them is read after a carry now.
        self.carry.lock().await.steers.clear();
        drop(steers);
        drop(batches);
        let failed = failed.into_iter().map(|(_, id)| {
            let id: Id = serde_json::from_str(&id).unwrap_or(Value::String(id));
            Message::err(id, RpcError::invalid_params(STEER_NO_TURN))
        });
        held.into_iter().chain(failed).collect()
    }

    /// Ends the `background_tasks` requests `ended` picks by ACP id and
    /// deadline (Ctrl-B). When Claude Code `moved` their work, their shells
    /// stay the person's: no other request's end unmarks them. Otherwise
    /// each loses its `asked` mark, unless it is in the background already
    /// (it moved while asked) or a request still waiting names it.
    async fn end_background_asks(
        &self,
        moved: bool,
        ended: impl Fn(&str, Option<std::time::Instant>) -> bool,
    ) {
        let mut pending = self.pending.lock().await;
        let mut shells = Vec::new();
        pending.retain(|id, p| match p {
            Pending::Background(asked, deadline) if ended(id.as_str(), *deadline) => {
                shells.append(asked);
                false
            }
            _ => true,
        });
        let waiting = pending.values_mut().filter_map(|p| match p {
            Pending::Background(asked, _) => Some(asked),
            _ => None,
        });
        if moved {
            for asked in waiting {
                asked.retain(|tool| !shells.contains(tool));
            }
            return;
        }
        let waiting: HashSet<String> = waiting.flat_map(|asked| asked.iter().cloned()).collect();
        drop(pending);
        let mut all = self.background_shells.lock().await;
        for tool in shells.iter().filter(|tool| !waiting.contains(*tool)) {
            if let Some(shell) = all.get_mut(tool).filter(|s| !s.background) {
                shell.asked = false;
            }
        }
    }

    /// Whether Claude Code runs a subagent or a background shell: work an agent host whose
    /// daemon is gone keeps its harness for (`agent_host::OrphanExit`).
    pub async fn runs_background_work(&self) -> bool {
        !self.subagents.lock().await.is_empty()
            || self.background_shells.lock().await.values().any(|shell| shell.background)
    }

    pub async fn take_stdin_replies(&self) -> Vec<Value> {
        let replies = std::mem::take(&mut *self.stdin_replies.lock().await);
        // What acpmux's own callback hooks add to the context (hook_bytes.rs).
        for reply in &replies {
            if let Some(counted) = hook_bytes::reply_bytes(reply) {
                self.hook_bytes.add(counted);
            }
        }
        replies
    }

    /// Fires (keeping a permit when nobody waits) each time an answer worked out off the
    /// stdout reader lands in the stdin replies: whoever writes claude's stdin then takes
    /// them with [`Translator::take_stdin_replies`] without waiting for its next stdout line.
    pub fn replies_ready(&self) -> Arc<tokio::sync::Notify> {
        self.replies_ready.clone()
    }

    /// The owner of this translator's background tasks, which its drop cancels. A task
    /// spawned here holds no strong handle to the translator (that would keep it alive).
    pub fn scope(&self) -> &cmux_scope::Scope {
        &self.scope
    }

    /// The `available_commands_update` for Claude's slash commands, an entry
    /// per command with `_meta.kind: "skill"` on a skill's (the pane's picker
    /// labels it "Skill", and lists it mid-prompt too). Without `always`, a
    /// list that is unchanged, or empty before any was sent, sends nothing.
    ///
    /// Before the first system/init names the skills (a chat with no turn
    /// yet, such as the New Tab's deferred one), a command that Claude Code's
    /// `initialize` answer does not mark `builtin` is a skill: the person's,
    /// a project's or a plugin's, when the answer marks any command at all
    /// (an older Claude Code marks none, and gets no tags until its init).
    /// Its bundled skills are `builtin`, so they are tagged once the init
    /// names them.
    async fn commands_update(&self, always: bool) -> Option<Value> {
        let skills = self.skills.lock().await.clone();
        let commands = self.slash_commands.lock().await;
        // Only a Claude Code that marks its own commands `builtin` says which are skills before its
        // init: an older one marks none, and then nothing is tagged until the init names the skills.
        let marks_builtins = commands.iter().any(|c| c.get("builtin").is_some());
        let list: Vec<Value> = commands
            .iter()
            .map(|c| {
                let mut entry = json!({"name": c.get("name"), "description": c.get("description")});
                let name = c.get("name").and_then(Value::as_str).unwrap_or("");
                let name = name.strip_prefix('/').unwrap_or(name);
                let skill = match &skills {
                    Some(skills) => {
                        skills.iter().any(|s| s.strip_prefix('/').unwrap_or(s.as_str()) == name)
                    }
                    None => {
                        marks_builtins && c.get("builtin").and_then(Value::as_bool) != Some(true)
                    }
                };
                if !name.is_empty() && skill {
                    entry.set("_meta", json!({"kind": "skill"}));
                }
                entry
            })
            .collect();
        drop(commands);
        let mut sent = self.sent_commands.lock().await;
        let unchanged = match sent.as_ref() {
            Some(before) => *before == list,
            None => list.is_empty(),
        };
        if !always && unchanged {
            return None;
        }
        *sent = Some(list.clone());
        Some(json!({"sessionUpdate": "available_commands_update", "availableCommands": list}))
    }

    pub async fn modes_value(&self) -> Value {
        json!({
            "currentModeId": *self.mode.lock().await,
            "availableModes": MODES.iter().map(|(id, name, description)| json!({"id": id, "name": name, "description": description})).collect::<Vec<_>>(),
        })
    }

    pub async fn config_options_value(&self) -> Value {
        let effort = self.effort.lock().await.clone();
        let mut options = json!([
            {"id": "model", "name": "Model", "type": "select", "category": "model", "currentValue": *self.model.lock().await,
             "options": models().iter().map(|(v, n)| json!({"value": v, "name": n})).collect::<Vec<_>>()},
            {"id": "mode", "name": "Permission mode", "type": "select", "category": "mode", "currentValue": *self.mode.lock().await,
             "options": MODES.iter().map(|(v, n, d)| json!({"value": v, "name": n, "description": d})).collect::<Vec<_>>()},
            {"id": "effort", "name": "Reasoning", "type": "select", "category": "thought_level", "currentValue": shown_level(&effort),
             "options": EFFORTS.iter().map(|(v, n)| json!({"value": v, "name": n})).collect::<Vec<_>>()},
            {"id": ULTRACODE_OPTION, "name": "Ultracode", "type": "select", "category": "model_config",
             "currentValue": if effort_value(&effort) == ULTRACODE { "on" } else { "off" },
             "options": [
                 {"value": "off", "name": "Off"},
                 {"value": "on", "name": "On", "description": "Extra High effort plus multi-agent workflow orchestration"},
             ]},
            {"id": "fast-mode", "name": "Fast mode", "type": "select", "category": "model_config",
             "currentValue": if *self.fast.lock().await { "on" } else { "off" },
             "options": [
                 {"value": "off", "name": "Off", "description": "Default speed, normal usage"},
                 {"value": "on", "name": "On", "description": "Faster output, increased usage"},
             ]},
            {"id": RECAP_OPTION, "name": "Session recap", "type": "select", "category": "model_config",
             "currentValue": *self.recap.lock().await,
             "options": [
                 {"value": "default", "name": "Default", "description": format!("As in Settings > Chats. {RECAP_COST}")},
                 {"value": "on", "name": "On", "description": RECAP_COST},
                 {"value": "off", "name": "Off", "description": "No recap when you come back"},
             ]},
        ]);
        if let (Some(list), Some(option)) = (options.as_array_mut(), self.suggestion_option()) {
            list.push(option);
        }
        options
    }
}

/// A Claude Code `tool_use` as the fields of the ACP `tool_call` a turn sends for it (without
/// its id and status): kind, title, input, and an edit's diffs and file. A live turn
/// (`inbound.rs`) and an adopted chat's past turns (`adopt_tools.rs`) both draw calls from it.
pub(crate) fn tool_call_fields(name: &str, input: &Value) -> Value {
    // The transcript can describe a command in prose; permission requests still identify
    // the command itself. Other tools keep the title identifying them (e.g. an MCP name)
    // and carry any authored description alongside it in rawInput.
    let title = match name {
        "Bash" => input
            .get("description")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|description| !description.is_empty())
            .map(str::to_owned),
        "Grep" => input
            .get("pattern")
            .and_then(Value::as_str)
            .filter(|pattern| !pattern.is_empty())
            .map(|pattern| format!("Search for {pattern}")),
        _ => None,
    };
    let mut call = json!({
        "title": title.unwrap_or_else(|| tool_title(name, input)),
        "kind": tool_kind(name),
        "rawInput": input,
        "_meta": {"claude": {"tool": name}}
    });
    with_edit(&mut call, name, input);
    call
}

/// Adds a file edit's diff and location to its ACP tool call.
fn with_edit(call: &mut Value, name: &str, input: &Value) {
    if let Some(diffs) = edit_diffs(name, input) {
        call.set("content", diffs);
        if let Some(locations) = tool_locations(input) {
            call.set("locations", locations);
        }
    }
}

fn tool_kind(name: &str) -> &'static str {
    match name {
        "Read" | "Glob" | "Grep" | "NotebookRead" => "read",
        "Write" | "Edit" | "MultiEdit" | "NotebookEdit" => "edit",
        "Bash" | "BashOutput" | "KillShell" => "execute",
        "WebFetch" | "WebSearch" => "fetch",
        "Task" | "Agent" => "think",
        "AskUserQuestion" | "ExitPlanMode" => "other",
        _ => "other",
    }
}

/// A file edit's ACP `diff` content: one diff per Edit or MultiEdit
/// replacement, and Write as the whole file (no old text). None for any other
/// tool, or input without a path. A Write is marked a fragment until its result
/// says what it did (`settle_write`): a diff with no old text reads as a file the
/// turn created, which Undo moves to the Trash, and a Write over a file that was
/// there, or one whose result never arrives, must not read that way.
fn edit_diffs(name: &str, input: &Value) -> Option<Value> {
    let path = input.get("file_path").and_then(Value::as_str)?;
    let diff = |old: Option<&Value>, new: Option<&Value>| json!({"type": "diff", "path": path, "oldText": old.cloned().unwrap_or(Value::Null), "newText": new.cloned().unwrap_or_else(|| json!(""))});
    let diffs: Vec<Value> = match name {
        "Edit" => vec![diff(input.get("old_string"), input.get("new_string"))],
        "MultiEdit" => input
            .get("edits")
            .and_then(Value::as_array)?
            .iter()
            .map(|e| diff(e.get("old_string"), e.get("new_string")))
            .collect(),
        "Write" => {
            let mut write = diff(None, input.get("content"));
            write.set("_meta", json!({"acpmux": {"fragment": true}}));
            vec![write]
        }
        _ => return None,
    };
    Some(Value::Array(diffs))
}

/// The most of a Write's old text a settled diff carries: a bigger file stays a
/// fragment rather than doubling a multi-megabyte update (as adopt's limit).
const MAX_WRITE_OLD_TEXT: usize = 64_000;

/// A finished Write's diff, sent as a fragment with no old text (`edit_diffs`)
/// before Claude Code said whether the file was there. `result` is Claude Code's
/// structured result (`tool_use_result` live, `toolUseResult` in a transcript),
/// `text` the tool_result's text. A Write that created its file loses the
/// fragment mark: it reads as new, and Undo may trash it. An overwrite whose
/// result names this file and holds its old text (`originalFile`, within the
/// limit) takes that text and loses the mark. Anything else stays a fragment, so
/// nothing is written back from it.
pub(crate) fn settle_write(mut diffs: Value, text: &str, result: Option<&Value>) -> Value {
    let field = |key: &str| result.and_then(|r| r.get(key)).and_then(Value::as_str);
    let Some(items) = diffs.as_array_mut() else { return diffs };
    let held = |d: &Value| {
        d.get("oldText").is_some_and(Value::is_null)
            && d.pointer("/_meta/acpmux/fragment") == Some(&json!(true))
    };
    for diff in items.iter_mut().filter(|d| held(d)) {
        let ours = field("filePath").is_some()
            && field("filePath") == diff.get("path").and_then(Value::as_str);
        let created = if ours && field("type").is_some() {
            field("type") == Some("create")
        } else {
            text.trim_start().starts_with("File created successfully")
        };
        let original = field("originalFile").filter(|o| ours && o.len() <= MAX_WRITE_OLD_TEXT);
        if !created && original.is_none() {
            continue;
        }
        if let Some(original) = original.filter(|_| !created) {
            diff.set("oldText", json!(original));
        }
        if let Some(fields) = diff.as_object_mut() {
            fields.remove("_meta");
        }
    }
    diffs
}

/// The file a tool reads or writes, as ACP `locations`.
fn tool_locations(input: &Value) -> Option<Value> {
    let path = input.get("file_path").and_then(Value::as_str)?;
    Some(json!([{"path": path}]))
}

fn tool_title(name: &str, input: &Value) -> String {
    let s = |k: &str| input.get(k).and_then(Value::as_str).map(str::to_owned);
    match name {
        "Bash" => s("command")
            .map(|c| {
                // A subagent's command shows as it was written, without the hook's mark line.
                let c = crate::bg_hook::without_subagent_mark(&c);
                c.lines().next().unwrap_or("").chars().take(120).collect()
            })
            .unwrap_or_else(|| "Bash".into()),
        "Read" | "Write" | "Edit" | "MultiEdit" => format!(
            "{name} {}",
            s("file_path")
                .map(|p| Path::new(&p)
                    .file_name()
                    .map(|f| f.to_string_lossy().into_owned())
                    .unwrap_or(p))
                .unwrap_or_default()
        ),
        "Glob" | "Grep" => format!("{name} {}", s("pattern").unwrap_or_default()),
        "WebFetch" => format!("Fetch {}", s("url").unwrap_or_default()),
        "WebSearch" => format!("Search {}", s("query").unwrap_or_default()),
        "Task" | "Agent" => format!("Agent: {}", s("description").unwrap_or_default()),
        "AskUserQuestion" => input
            .pointer("/questions/0/question")
            .and_then(Value::as_str)
            .map(|q| format!("Question: {q}"))
            .unwrap_or_else(|| "Question".into()),
        "ExitPlanMode" => "Approve plan".into(),
        _ => name.to_owned(),
    }
}

/// Whether a raw Claude line answers the `get_context_usage` a turn's result
/// asked (`ctx-*`); its trimmed breakdown is what acpmux keeps.
pub fn is_context_answer(line: &Value) -> bool {
    line.pointer("/response/request_id")
        .and_then(Value::as_str)
        .is_some_and(|id| id.starts_with("ctx-"))
}

/// Claude Code's answer to `get_context_usage` (its `/context`), retaining
/// every reported category, memory file, MCP tool and skill with token counts.
/// Detail rows are sorted by size; presentation-only grid and colors are omitted.
/// None without categories: a
/// Claude Code too old to answer, or one that answered something else.
pub(super) fn context_breakdown(usage: &Value) -> Option<Value> {
    let categories = usage.get("categories")?.as_array()?;
    let count = |v: &Value, key: &str| v.get(key).and_then(Value::as_u64).unwrap_or(0);
    let tokens = |v: &Value| count(v, "tokens");
    let rows = |list: Option<&Value>, fields: &[&str]| -> Vec<Value> {
        let mut rows: Vec<Value> = list
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .map(|row| {
                let mut kept = serde_json::Map::new();
                for field in fields {
                    if let Some(v) = row.get(*field).filter(|v| v.is_string()) {
                        kept.insert((*field).into(), v.clone());
                    }
                }
                kept.insert("tokens".into(), json!(tokens(row)));
                Value::Object(kept)
            })
            .collect();
        rows.sort_by_key(|row| std::cmp::Reverse(tokens(row)));
        rows
    };
    let categories: Vec<Value> = categories
        .iter()
        .map(|c| {
            let mut kept =
                json!({"name": c.get("name"), "tokens": tokens(c), "kind": c.get("kind")});
            if let Some(id) = c.get("id").filter(|id| id.is_string()) {
                kept.set("id", id.clone());
            }
            kept
        })
        .collect();
    let mut breakdown = json!({
        "categories": categories,
        "memoryFiles": rows(usage.get("memoryFiles"), &["path", "type"]),
        "mcpTools": rows(usage.get("mcpTools"), &["name", "serverName"]),
        "totalTokens": count(usage, "totalTokens"),
        "maxTokens": count(usage, "maxTokens"),
    });
    // Claude Code names its skills only when they take context.
    if let Some(skills) = usage.pointer("/skills/skillFrontmatter").filter(|s| s.is_array()) {
        breakdown.set("skills", json!(rows(Some(skills), &["name"])));
    }
    Some(breakdown)
}

/// Claude's permission suggestions as session-only permission updates: each
/// allow rule kept, its destination `session`. None when none is an allow.
pub(super) fn session_rules(suggestions: &Value) -> Option<Value> {
    let rules: Vec<Value> = suggestions
        .as_array()?
        .iter()
        .filter(|s| {
            s.get("type").and_then(Value::as_str) == Some("addRules")
                && s.get("behavior").and_then(Value::as_str) == Some("allow")
        })
        .map(|s| {
            let mut s = s.clone();
            s.set("destination", json!("session"));
            s
        })
        .collect();
    (!rules.is_empty()).then_some(Value::Array(rules))
}
