//! Claude Code's stream-json stdio as an ACP agent: one long-lived `claude -p
//! --input-format stream-json --output-format stream-json`. ACP becomes user messages and
//! control_requests; output becomes session/update, request_permission and responses.
//! Only this file knows the wire format.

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

/// Saved `agentInfo` names this always-steering adapter; adopted chats never reinitialize.
pub fn steers_by_info(info: Option<&Value>) -> bool {
    info.and_then(|i| i.get("name")).and_then(Value::as_str) == Some(AGENT_NAME)
}

/// Saved `agentInfo` has the PreToolUse gate (`policy_gate.rs`, unix); older builds: false.
pub fn has_tool_gate(info: Option<&Value>) -> bool {
    steers_by_info(info)
        && info.and_then(|i| i.pointer("/_meta/acpmux/toolGate")).and_then(Value::as_bool)
            == Some(true)
}

/// Claude Code's permission modes as ACP modes: (`--permission-mode` id, label, blurb), menu
/// order, none of acpmux's. Auto is recommended. New chats start in bypassPermissions
/// (`hub/start_mode.rs`, cx-wx93i), which needs `--allow-dangerously-skip-permissions`
/// (`spawn_plan`, `bypass_allowed`); else refused, mode kept.
pub(crate) const MODES: [(&str, &str, &str); 5] = [
    ("auto", "Auto", "Claude handles permission decisions"),
    ("default", "Manual", "Always ask before making changes"),
    ("acceptEdits", "Accept edits", "Automatically accept all file edits"),
    ("plan", "Plan", "Create a plan before making changes"),
    ("bypassPermissions", "Bypass permissions", "Accepts all permissions"),
];

/// Default start mode: Auto. Never Manual (`default`): chats at `standard`, with unrunnable
/// full access (root) or pooled pre-level started there and every tool call waited (cmux
/// 2026-11-05: "cmux is launching these workers in Manual"). Askers still ask: narrower
/// policy, asking starter (`hub/policy_mode.rs`, `hub/start_mode.rs`), `sessions.allowFullAccess`
/// off (`start_mode::mode_below_full_access`), Web (`server/remote_guard.rs`).
pub const OWN_MODE: &str = "auto";

/// Permits a later switch to bypassPermissions; doesn't enable it.
pub const ALLOW_BYPASS_FLAG: &str = "--allow-dangerously-skip-permissions";

/// Root needs `IS_SANDBOX=1` or `CLAUDE_CODE_BUBBLEWRAP` or it exits (2.1.296); the
/// profile may not have its own skip flag.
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

/// Claude Code's model aliases; only it resolves them. `[1m]` = 1M context.
const ALIASES: [(&str, &str); 7] = [
    ("default", "Default (Claude Code's choice)"),
    ("opus", "Opus"),
    ("opus[1m]", "Opus · 1M context"),
    ("opusplan", "Opus plan · Sonnet execute"),
    ("sonnet", "Sonnet"),
    ("sonnet[1m]", "Sonnet · 1M context"),
    ("haiku", "Haiku"),
];

/// Pre-list choices (cx-miuo): aliases, then pinned releases from `catalog/models-v1.json`.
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

/// `--effort`/live `effortLevel` levels; "default" = model's own; per model's `list_models` row.
const EFFORTS: [(&str, &str); 6] = [
    ("default", "Default"),
    ("low", "Low"),
    ("medium", "Medium"),
    ("high", "High"),
    ("xhigh", "Extra High"),
    ("max", "Max"),
];

/// `ultracode`: Claude Code's workflow orchestration, run at xhigh. Not a level, so its own
/// On/Off option.
const ULTRACODE: &str = "ultracode";
pub const ULTRACODE_OPTION: &str = "ultracode";

/// Normalized effort. Retired `ultrathink` (a prompt keyword) runs the model's own level.
fn effort_value(effort: &str) -> &str {
    match effort {
        "ultrathink" | "" => "default",
        other => other,
    }
}

/// Claude Code's id for `value`. Prefixless family names (`opus-5-5`) get `claude-` as
/// `launch_id` does; raw, every turn fails. Aliases, full ids, other providers pass. Other
/// catalog spellings (`fable-5.2`: `unrecognized_model`) map via `model_catalog.rs`.
pub fn model_id(value: &str) -> String {
    let value = value.trim();
    if let Some(found) = crate::model_catalog::bundled_harness("claude")
        .and_then(|entry| crate::model_catalog::canonical_model(&entry, value).ok())
        .filter(|c| c.changed())
    {
        return found.model;
    }
    let versioned = ["opus-", "sonnet-", "haiku-", "fable-"].iter().any(|family| {
        value
            .strip_prefix(family)
            .is_some_and(|rest| rest.starts_with(|c: char| c.is_ascii_digit()))
    });
    if versioned { format!("claude-{value}") } else { value.to_owned() }
}

/// The Reasoning select's value for a session effort: Ultracode runs at xhigh.
fn shown_level(effort: &str) -> &str {
    match effort_value(effort) {
        ULTRACODE => "xhigh",
        level => level,
    }
}

/// Ultracode is xhigh; "default" passes none.
fn cli_effort(effort: &str) -> Option<&str> {
    match effort_value(effort) {
        "default" => None,
        level => Some(shown_level(level)),
    }
}

/// Plain levels go on `--effort`, not live (`hub/lifecycle.rs` `effort_request`). "default"
/// (clears a settings effort), Ultracode, Ultrathink stay live.
pub fn takes_effort_at_spawn(effort: &str) -> bool {
    effort != "default" && EFFORTS.iter().any(|(v, _)| *v == effort)
}

/// Every level clears `ultracode`.
fn effort_settings(effort: &str) -> Value {
    match effort_value(effort) {
        ULTRACODE => json!({"effortLevel": "xhigh", "ultracode": true}),
        "default" => json!({"effortLevel": "auto", "ultracode": false}),
        level => json!({"effortLevel": level, "ultracode": false}),
    }
}

/// Ultracode, fast mode: no CLI flag, so live before turn one.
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

/// Largest workflow snapshot `logged_line` logs whole.
const LOGGED_SNAPSHOT_ITEMS: usize = 16;

/// A Claude stdout line logged as `claude.<type>[.<subtype>]`. `task_progress` snapshots
/// repeat every agent (~1 KB each) per start/end: hundreds of MB per big run. Over
/// `LOGGED_SNAPSHOT_ITEMS`, log a count (`_acpmux.workflowProgressItems`); `workflows.rs` keeps changes.
pub fn logged_line(raw: &Value) -> Message {
    let line = trimmed_snapshot(raw).unwrap_or_else(|| raw.clone());
    Message::notification(&logged_kind(raw), line)
}

/// [`logged_line`] without a copy (every streamed line).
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

/// Line minus an overlong snapshot.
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
#[cfg(test)]
mod agent_transcript_tests;
#[cfg(test)]
mod background_output_tests;
// Late steers go to the next turn.
mod carry;
pub use carry::HOLD_MAX as CARRY_HOLD_MAX;
#[cfg(test)]
mod carry_tests;
#[cfg(test)]
mod context_usage_tests;
mod early_calls;
#[cfg(test)]
mod early_calls_tests;
#[cfg(test)]
mod edit_diff_tests;
mod elicitation;
#[cfg(test)]
mod elicitation_tests;
#[cfg(test)]
mod subagent_title_tests;
// Foreground tool calls and their age.
mod dedupe;
mod dedupe_search;
/// Gate for `hub/harness_magic.rs`.
pub(crate) use dedupe::enabled as dedupe_enabled;
#[cfg(test)]
pub(crate) use dedupe::enabled_with as dedupe_enabled_with;
pub(crate) use dedupe::{CodexShell as DedupeCodexShell, enabled_now as dedupe_enabled_now};
mod dedupe_shell;
mod dir_rules;
/// Gate for `hub/harness_magic.rs`.
pub(crate) use dir_rules::enabled as dir_rules_enabled;
#[cfg(test)]
mod dedupe_tests;
// `pathRules`: touched repos load rules.
#[cfg(test)]
mod dir_rules_tests;
mod foreground_work;
#[cfg(test)]
mod foreground_work_tests;
mod hook_callback;
#[cfg(test)]
mod hook_callback_tests;
mod inbound;
#[cfg(test)]
mod initialize_tests;
mod path_rules;
/// For `hub/harness_magic.rs`.
pub(crate) use path_rules::{FEATURE as PATH_RULES_FEATURE, enabled as path_rules_enabled};
#[cfg(test)]
mod path_rules_tests;
// Log trimming of assistant/user lines.
mod logged_bodies;
pub use logged_bodies::{PROMPT_BODY_KEPT_UNDER, leave_out_bodies, leave_out_prompt_bodies};
// What the log keeps of Claude's raw system/init lines (`logged_init.rs`).
mod logged_init;
pub use logged_init::{InitSections, LoggedInit};
pub mod cache_faults;
mod live_name;
#[cfg(test)]
mod live_name_tests;
mod loops;
#[cfg(test)]
mod loops_tests;
// Model call times for the Timeline.
mod model_calls;
#[cfg(test)]
mod model_calls_tests;
pub(crate) mod native_messaging;
mod outbound;
mod policy_gate;
#[cfg(test)]
mod policy_gate_tests;
pub mod prompt_cache;
pub mod prompt_suggestions;
#[cfg(test)]
mod prompt_suggestions_tests;
// A tool result's images as ACP image blocks (`result_images.rs`).
mod result_images;
pub(crate) use result_images::result_images;
#[cfg(test)]
mod result_images_tests;
// Prompts queued behind Claude's turns.
#[cfg(test)]
mod queued_prompt_tests;
pub mod resume_cut;
#[cfg(test)]
mod resume_cut_tests;
#[cfg(test)]
mod steer_now_tests;
// Success after API error = failure.
mod api_error;
#[cfg(test)]
mod api_error_tests;
// Background shells, grouped by agent.
mod background_shells;
// One step's steers go in as one line.
mod steer_batch;
#[cfg(test)]
mod steer_batch_tests;
mod steer_withdraw;
#[cfg(test)]
mod steer_withdraw_tests;
#[cfg(test)]
mod stop_spares_background_tests;
mod subagent_route;
#[cfg(test)]
mod subagent_tests;
#[cfg(test)]
mod tests;
mod usage_limits;
#[cfg(test)]
mod usage_limits_tests;
#[cfg(test)]
mod workflow_shell_tests;
#[cfg(test)]
mod workflow_tests;
mod workflows;
use background_shells::{BackgroundShell, background_task_update, origin, shell_update};
pub use usage_limits::{merge_usage_limits, usage_limit_reached};

/// Longest failure text a failed subagent's end carries, in characters.
const MAX_FAILURE_CHARS: usize = 600;

/// Failed subagents kept; a forgotten one resumes unannounced (`subagent_route.rs`).
const MAX_FAILED_AGENTS: usize = 64;

/// `stop_task` a background task (`hub/processes.rs`), `{sessionId, taskId}` -> `{}`;
/// its end is an event.
pub const STOP_TASK: &str = "_acpmux/claude/stop_task";

/// `_meta` key: a steer-now in the person's words (`hub/steer_end.rs`) gets no
/// `STEP_STOPPED_NOTE` (`steer_batch.rs`); only agents' or acpmux's may.
pub const PERSON_STEER_NOW: &str = "personSteerNow";

/// Ctrl-B (`hub/processes.rs`) `{sessionId, toolCallId?}` -> `background_tasks` (that call,
/// else all) -> `{backgrounded}`; shells arrive as `user_backgrounded`.
pub const BACKGROUND_TASKS: &str = "_acpmux/claude/background_tasks";

/// Lists foreground calls (`foreground_work.rs`) so `hub/auto_background.rs` moves long
/// ones. `{work: [{toolCallId, runningMs}]}`.
pub const FOREGROUND_WORK: &str = "_acpmux/claude/foreground_work";

/// `mcp_reconnect` (`hub/tools.rs`), `{sessionId, server}` -> `{}` once back, or the error.
pub const MCP_RECONNECT: &str = "_acpmux/claude/mcp_reconnect";

/// Native `/btw` (no transcript), sent as a `side_question` `control_request`.
pub const SIDE_QUESTION: &str = "_acpmux/claude/side_question";

/// Recap (`hub/away_recap.rs`): its prompt as an idle `side_question`, warm cache, no
/// transcript or tools. Claude Code 2.1.310 `away_summary` never runs under `-p`.
pub const RECAP: &str = "_acpmux/claude/recap";

/// Warms a pooled Claude Code (`hub/pool/start.rs`) with one tiny `side_question`, so first
/// connection setup isn't on the first prompt; the chat starts empty. Lane VM (2.1.332, haiku,
/// n=10): first reply p50 2081 ms vs 2495 ms (hq#35604).
pub const WARM: &str = "_acpmux/claude/warm";

/// What [`WARM`] asks: the shortest question with a one-word answer.
pub(crate) const WARM_QUESTION: &str = "Reply with the single word ok.";

/// Rename (`hub/live_name.rs`) `{sessionId, name}`: `/rename` between turns ->
/// `{renamed: true}`, else `RENAME_BUSY`.
pub const RENAME: &str = "_acpmux/claude/rename";

/// PreToolUse check to hub (`hub/policy_gate.rs`), `request_permission` params ->
/// `{decision: none|allow|ask|deny, reason?}`; [`has_tool_gate`].
pub const TOOL_GATE: &str = "_acpmux/claude/tool_gate";
pub use live_name::{RENAME_BUSY, RENAME_IN_FLIGHT, RENAME_UNSUPPORTED};

/// Chat recap: `default` follows `agents.chats.sessionRecap`; `on`/`off` override.
pub const RECAP_OPTION: &str = "session-recap";
/// Measured: Opus 5.5, 57k-token chat.
const RECAP_COST: &str = "One extra model call per recap, about $0.016 with a warm cache";

/// Verbatim 2.1.310 `/recap` prompt.
pub(crate) const RECAP_PROMPT: &str = "The user stepped away and is coming back. Recap in under 40 words, 1-2 plain sentences, no markdown. Lead with the overall goal and current task, then the one next action. Skip root-cause narrative, fix internals, secondary to-dos, and em-dash tangents.";

/// The turn ended between the hub's check and here.
pub const STEER_NO_TURN: &str = "steer: no turn is running";

/// See `MUX_STEER_WITHDRAW` (`steer_withdraw.rs`).
pub const STEER_WITHDRAWN: &str = "steer: withdrawn before the agent read it";

/// A request's result: stdin lines, an immediate ACP reply, or both (`initialize`).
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

/// Puts per-machine sections in the first message: one shared cached prompt.
pub const EXCLUDE_DYNAMIC_FLAG: &str = "--exclude-dynamic-system-prompt-sections";

/// The claude command line. `resume` reopens or forks; `fresh_id` pins a new id up front.
/// `mode` is pinned so user settings (often `auto`) can't bypass acpmux policy; `model`
/// survives forks and respawns.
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
    // Profile argv first: a wrapper (`sr claude proxy`) needs its words before Claude's.
    let mut args: Vec<String> = profile.argv.iter().skip(1).cloned().collect();
    args.extend([
        "-p".into(),
        "--input-format".into(),
        "stream-json".into(),
        "--output-format".into(),
        "stream-json".into(),
        "--verbose".into(),
        "--include-partial-messages".into(),
        // The echo of a steered line confirms it.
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
    // 2.1.310 -p streams thinking empty without summaries (Leo: "why is no thinking appearing for you?").
    if !profile.argv.iter().any(|a| a == "--thinking-display") {
        args.push("--thinking-display".into());
        args.push("summarized".into());
    }
    // Per-machine sections (cwd, env, memory paths, git status) kept folders from sharing a cached
    // system prompt; this moves them after the shared prefix. Two fresh chats, two repos, 2.1.312:
    // second read 24,079/wrote 7,795 cached tokens without, 25,595/6,048 with (Leo, 2026-11-09:
    // "if we're doing th eproper cutting edge stuff").
    if !profile.argv.iter().any(|a| a == EXCLUDE_DYNAMIC_FLAG) {
        args.push(EXCLUDE_DYNAMIC_FLAG.into());
    }
    // A later --model wins over one the profile pins in its argv.
    if let Some(m) = model.filter(|m| !m.is_empty() && *m != "default") {
        args.push("--model".into());
        args.push(model_id(m));
    }
    // Enables a later switch to bypassPermissions.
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

/// Argv pins `--permission-mode`; `spawn_plan` adds none.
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

/// Spawned process's mode: argv's pin, else `mode` (untakeable `bypassPermissions` ->
/// [`OWN_MODE`]). Starting here keeps `session/new`, answered pre-`system/init`, true.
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
    /// request_id -> rules from Claude's suggestions, returned on "Allow for this session".
    suggestions: Mutex<HashMap<String, Value>>,
    /// request_id -> `can_use_tool` input: an allow needs `updatedInput`, so an
    /// unrewritten allow sends it back.
    inputs: Mutex<HashMap<String, Value>>,
    /// request_id -> pending MCP elicitation form.
    elicitations: Mutex<HashMap<String, elicitation::Form>>,
    /// Holds the chat's permission policy.
    gate: policy_gate::PolicyGate,
    /// Harness magic `dedupe` (dedupe.rs).
    dedupe: Arc<dedupe::Dedupe>,
    /// Harness magic `continue` (`hub/stop_condition.rs`): this turn's stops.
    stop_continue: Mutex<crate::hub::stop_condition::Continuation>,
    /// Harness magic `pathRules` (path_rules.rs).
    path_rules: Arc<path_rules::PathRules>,
    /// Harness magic `dirRules` (dir_rules.rs).
    dir_rules: Arc<dir_rules::DirRules>,
    next_control: AtomicI64,
    pub session_id: Mutex<Option<String>>,
    pub acp_session_id: String,
    pub(crate) stop_condition: AtomicBool,
    /// Present only when this launch included cmux's local session plugin.
    pub(crate) plugin_hook_home: std::sync::OnceLock<std::path::PathBuf>,
    mode: Mutex<String>,
    model: Mutex<String>,
    effort: Mutex<String>,
    /// Claude Code's fast mode (`fastMode`), on or off.
    pub fast: Mutex<bool>,
    /// `prompt-suggestions`, on by default.
    pub prompt_suggestions: AtomicBool,
    /// Suggestions asked at `initialize`.
    suggestions_offered: AtomicBool,
    /// Last pause sent: the chat's pick, or a turn no person started.
    suggestions_paused: AtomicBool,
    /// This chat's `RECAP_OPTION`: `default`, `on` or `off`.
    recap: Mutex<&'static str>,
    in_turn: AtomicBool,
    /// Real output seen: its result ends the turn.
    turn_output: AtomicBool,
    /// The text of the turn's last assistant line when that line is Claude Code's own API
    /// error (`is_api_error_message`, or a `<synthetic>` line saying "API Error: ..."), else
    /// None. A result that follows it is the turn's failure even when Claude Code calls it a
    /// success (`api_error.rs`): "API Error: Repeated 529 Overloaded errors" left chats idle
    /// with no retry (Leo, 2026-11-24: "do they get stranded!?").
    api_error: Mutex<Option<String>>,
    /// Prompt line `uuid` until its `isReplay` echo.
    prompt_echo: Mutex<Option<String>>,
    /// Prompt queued (`command_lifecycle` `queued`) and unstarted: a result now is the other
    /// turn's (`queued_prompt_tests.rs`).
    prompt_queued: AtomicBool,
    /// Unanswered `/rename`s, oldest first.
    renaming: Mutex<std::collections::VecDeque<live_name::Rename>>,
    /// Prompts acpmux ended (late Stop, `hub/cancel.rs`); their result comes before the next
    /// prompt is read, or before its first output.
    abandoned: Mutex<Vec<String>>,
    /// Unechoed steers, oldest first, (line uuid, ACP request id); answered at echo.
    steers: Mutex<std::collections::VecDeque<(String, String)>>,
    /// promptId -> steer line uuid, for withdraws.
    steer_lines: Mutex<HashMap<String, String>>,
    /// Other sessions' batched lines (`steer_batch.rs`); lock before `steers`.
    batches: Mutex<steer_batch::Batches>,
    /// Lock after `batches`, `steers`, `steer_lines`; before `pending`.
    carry: Mutex<carry::Carry>,
    /// Owed carried turns, newest carry number.
    carry_owed: tokio::sync::watch::Sender<(usize, u64)>,
    /// Text streamed so far in the current turn, to build the prompt result.
    pub cancelled: AtomicBool,
    /// Send now stopped the step; its result carries the unread steer. Reset per result.
    step_stopped: AtomicBool,
    pub slash_commands: Mutex<Vec<Value>>,
    /// system/init `skills`, tagging slash commands; None before the first turn.
    skills: Mutex<Option<Vec<String>>>,
    /// Last `availableCommands` sent, to skip resends.
    sent_commands: Mutex<Option<Vec<Value>>>,
    /// Stdin replies, drained per stdout line and on [`Translator::replies_ready`]
    /// (`hook_callback.rs`).
    stdin_replies: Arc<Mutex<Vec<Value>>>,
    /// Notified when a line lands in `stdin_replies` off the stdout reader.
    replies_ready: Arc<tokio::sync::Notify>,
    /// Off-reader answer tasks (`hook_callback.rs`); they end with the translator.
    scope: cmux_scope::Scope,
    /// Agent tool_use id -> subagent session id.
    subagents: Mutex<HashMap<String, String>>,
    /// Background Agent calls: ended by `task_notification`.
    background_subagents: Mutex<HashSet<String>>,
    /// Task id -> Agent call (`task_updated`).
    subagent_tasks: Mutex<HashMap<String, String>>,
    /// Failed subagents (agent id, call, session), so a resume reports them running.
    failed_agents: Mutex<std::collections::VecDeque<(String, String, String)>>,
    /// Workflow runs (`workflows.rs`): transcript dir, last sent.
    workflows: Mutex<HashMap<String, workflows::WorkflowRun>>,
    /// From `modelUsage`, 0 until then: `usage_update`'s `size`.
    context_window: AtomicU64,
    /// Last `message_delta` tokens; compaction resets.
    context_used: AtomicU64,
    /// Last main-loop call read+write (or compaction kept), `_meta.claude.contextTokens`: `usage`
    /// sums reads (hub/turn_usage.rs).
    context_end: AtomicU64,
    /// `_meta.claude.modelCalls`: main loop only, as `usage`.
    turn_calls: AtomicU64,
    /// Context count is from an untagged compaction boundary; fence its resend.
    context_from_compaction: AtomicBool,
    /// When the chat's prompt cache expires (`prompt_cache.rs`).
    cache: prompt_cache::CacheClock,
    /// When the main loop's model call went out and came back (`model_calls.rs`).
    model_clock: model_calls::ModelClock,
    /// Next synthetic user line is the `compaction_summary`.
    awaiting_summary: AtomicBool,
    /// Compacting; it may ignore interrupt, so the hub ends the turn without grace.
    compacting: AtomicBool,
    /// Cancelled compaction still owes a result that may follow the next echo
    /// (`abandoned` holds its IDs).
    cancelled_compaction: AtomicBool,
    /// Cancelled compaction ended after a later prompt; next result is its.
    cancelled_compaction_boundary: AtomicBool,
    /// Untagged compaction output can't be attributed once a cancelled one
    /// overlaps work; fenced for this translator.
    compaction_metadata_fenced: AtomicBool,
    /// Main loop's model id: the `modelUsage` key, not an alias.
    loop_model: Mutex<String>,
    /// `messageId` by stream (Agent call; "" = chat): a steer's answer gets
    /// its own row (cx-f51kv).
    message_ids: Mutex<HashMap<String, String>>,
    /// Subagents (by Agent call) that streamed output; others' comes only in
    /// whole `assistant` lines, so these aren't sent it twice.
    streamed_subagents: Mutex<HashSet<String>>,
    /// Running edits' ACP diffs by tool_use id, resent on completion.
    edits: Mutex<HashMap<String, Value>>,
    /// Calls named at block start (`early_calls.rs`): id -> session.
    announced: Mutex<HashMap<String, (String, Option<String>)>>,
    /// Shells by tool_use id (cx-ncc.84), until their result, their
    /// `task_notification` or Claude's exit.
    background_shells: Mutex<HashMap<String, BackgroundShell>>,
    /// Foreground Bash/Agent call starts by id (`foreground_work.rs`).
    foreground_since: Mutex<HashMap<String, std::time::Instant>>,
    /// Plan usage windows (`usage_limits.rs`).
    usage_limits: Mutex<std::collections::BTreeMap<&'static str, Value>>,
    /// Claude Code's /loop state (`loops.rs`).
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
    /// Native `side_question`; answered when its callback returns.
    SideQuestion,
    /// A `background_tasks` ask: its `asked` shells and `timeoutMs` deadline,
    /// for `end_background_asks`.
    Background(Vec<String>, Option<std::time::Instant>),
    /// `MUX_STEER_WITHDRAW` of this promptId.
    Withdraw(String),
    /// `prompt_suggestions.rs` pick.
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
    /// Saved `RECAP_OPTION` (else `default`).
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
            next_control: AtomicI64::new(1),
            session_id: Mutex::new(None),
            acp_session_id,
            plugin_hook_home: Default::default(),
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
            slash_commands: Mutex::new(Vec::new()),
            skills: Mutex::new(None),
            sent_commands: Mutex::new(None),
            stdin_replies: Arc::new(Mutex::new(Vec::new())),
            replies_ready: Arc::new(tokio::sync::Notify::new()),
            scope: cmux_scope::Scope::new("claude-translator"),
            subagents: Mutex::new(HashMap::new()),
            background_subagents: Mutex::new(HashSet::new()),
            subagent_tasks: Mutex::new(HashMap::new()),
            failed_agents: Mutex::new(Default::default()),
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
            loops: Mutex::new(Default::default()),
        })
    }

    /// Whether Claude Code has reported that it is currently compacting.
    pub fn is_compacting(&self) -> bool {
        self.compacting.load(Ordering::SeqCst)
    }

    /// On accepted Stop; fences untagged compaction metadata for good.
    pub fn fence_compaction_metadata(&self) {
        self.compaction_metadata_fenced.store(true, Ordering::SeqCst);
        self.awaiting_summary.store(false, Ordering::SeqCst);
    }

    /// Fails every ACP request waiting on Claude (an answer over the frame
    /// limit), so no turn waits forever.
    pub async fn fail_pending(&self, message: &str) -> Vec<Message> {
        // Order `batches`, `steers`, `pending`: a withdraw registers under `steers`
        // (`steer_withdraw.rs`), so it's drained here or finds no steer.
        let mut batches = self.batches.lock().await;
        // Under steers, so a steer never keeps a stale prompt-id index.
        let mut steers = self.steers.lock().await;
        let mut held = Self::end_batches(&mut batches, message);
        let mut ids: Vec<String> = self.pending.lock().await.drain().map(|(id, _)| id).collect();
        ids.extend(steers.drain(..).map(|(_, id)| id));
        self.steer_lines.lock().await.clear();
        drop(steers);
        drop(batches);
        self.foreground_since.lock().await.clear();
        // Owed carried turns (`carry.rs`).
        self.carry.lock().await.fail_owed(message);
        held.extend(ids.into_iter().map(|id| {
            let id: Id = serde_json::from_str(&id).unwrap_or(Value::String(id));
            Message::err(id, RpcError::internal(message))
        }));
        held
    }

    /// Unechoed steers answer `STEER_NO_TURN`, run next (`hub/steer_end.rs`),
    /// never "Not sent" (Leo, 2026-11-05: "WTF IS THIS").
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

    /// Ends picked `background_tasks` asks (Ctrl-B). `moved`: shells stay the
    /// person's; else unbackgrounded, unasked ones lose `asked`.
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

    /// Subagent or background shell running (`agent_host::OrphanExit`).
    pub async fn runs_background_work(&self) -> bool {
        !self.subagents.lock().await.is_empty()
            || self.background_shells.lock().await.values().any(|shell| shell.background)
    }

    pub async fn take_stdin_replies(&self) -> Vec<Value> {
        std::mem::take(&mut *self.stdin_replies.lock().await)
    }

    /// Fires (permit kept) when off-reader answers land: the stdin writer
    /// takes them via [`Translator::take_stdin_replies`].
    pub fn replies_ready(&self) -> Arc<tokio::sync::Notify> {
        self.replies_ready.clone()
    }

    /// Owns background tasks, cancelled on drop; tasks hold no strong handle.
    pub fn scope(&self) -> &cmux_scope::Scope {
        &self.scope
    }

    /// `available_commands_update` for the slash commands; skills carry
    /// `_meta.kind: "skill"` (picker label, mid-prompt too). Without `always`,
    /// an unchanged list, or empty before any, sends nothing.
    ///
    /// Before init names skills, a non-`builtin` command in the `initialize`
    /// answer is a skill, if any is marked (an older Claude Code marks none).
    async fn commands_update(&self, always: bool) -> Option<Value> {
        let skills = self.skills.lock().await.clone();
        let commands = self.slash_commands.lock().await;
        // Older Claude Code marks no `builtin`: then no tags until init.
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

/// A `tool_use` as ACP `tool_call` fields (no id/status), for live turns
/// (`inbound.rs`) and adopted chats (`adopt_tools.rs`).
pub(crate) fn tool_call_fields(name: &str, input: &Value) -> Value {
    // Bash may use its description; others keep their title (e.g. an MCP
    // name), description in rawInput.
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

/// ACP `diff`s per Edit/MultiEdit replacement; Write as the whole file. None
/// otherwise. Writes stay fragments until `settle_write`, since no old text
/// reads as created (Undo trashes it).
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

/// Bigger old text keeps a Write a fragment (adopt's limit).
const MAX_WRITE_OLD_TEXT: usize = 64_000;

/// Settles a Write's fragment (`edit_diffs`) from `result` (`tool_use_result`
/// live, `toolUseResult` in transcripts) or `text`. Created: unmarked (Undo
/// may trash it). Overwrite with this file's `originalFile` within the limit:
/// takes it. Else stays a fragment.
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

/// Is this the `get_context_usage` answer (`ctx-*`)?
pub fn is_context_answer(line: &Value) -> bool {
    line.pointer("/response/request_id")
        .and_then(Value::as_str)
        .is_some_and(|id| id.starts_with("ctx-"))
}

/// `/context` answer: categories, memory files, MCP tools, skills with
/// tokens, by size, no grid/colors. None without categories (old Claude Code).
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

/// Allow suggestions as `session` rules; None if no allow.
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
