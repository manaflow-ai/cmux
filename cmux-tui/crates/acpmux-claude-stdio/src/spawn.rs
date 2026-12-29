//! Spawn planning, model/effort choices, and raw stream-json log shaping.

use crate::model_ids::model_id;
use crate::runtime::LaunchProfile;
use acpmux_rpc::rpc::Message;
use serde_json::{Value, json};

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
pub const MODES: [(&str, &str, &str); 5] = [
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
pub fn bypass_allowed(profile: LaunchProfile<'_>) -> bool {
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
    for (id, short_name) in crate::runtime::runtime().bundled_claude_models() {
        if !models.iter().any(|(existing, _)| *existing == id) {
            models.push((id, short_name));
        }
    }
    models
});

/// The Reasoning choices: Claude Code's effort levels (`--effort` and the
/// live `apply_flag_settings` `effortLevel`). "default" leaves the model's
/// own level. The pane offers a model only the levels its `list_models` row
/// supports.
pub(crate) const EFFORTS: [(&str, &str); 6] = [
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
pub(crate) const ULTRACODE: &str = "ultracode";
pub const ULTRACODE_OPTION: &str = "ultracode";

/// A stored or sent effort as this translator keeps it. `ultrathink` was a
/// Reasoning choice that only prefixed each prompt with a keyword; a saved
/// pick of it now runs the model's own level.
pub(crate) fn effort_value(effort: &str) -> &str {
    match effort {
        "ultrathink" | "" => "default",
        other => other,
    }
}

/// The Reasoning select's value for a session effort: Ultracode runs at xhigh.
pub(crate) fn shown_level(effort: &str) -> &str {
    match effort_value(effort) {
        ULTRACODE => "xhigh",
        level => level,
    }
}

/// The `--effort` a session starts with: Ultracode runs at xhigh, "default"
/// passes none (the model's own level).
pub(crate) fn cli_effort(effort: &str) -> Option<&str> {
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
pub(crate) fn effort_settings(effort: &str) -> Value {
    match effort_value(effort) {
        ULTRACODE => json!({"effortLevel": "xhigh", "ultracode": true}),
        "default" => json!({"effortLevel": "auto", "ultracode": false}),
        level => json!({"effortLevel": level, "ultracode": false}),
    }
}

/// Settings a new process needs on the live channel before its first turn:
/// Ultracode and fast mode have no command-line flag of their own.
pub(crate) fn startup_settings(effort: &str, fast: bool) -> Option<Value> {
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
    profile: LaunchProfile<'_>,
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
    if !argv_names_mode(profile.argv) {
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

/// The mode a Claude Code process that `spawn_plan` starts for `mode` runs in: the mode the
/// profile's argv pins, else `mode`, with `bypassPermissions` moved to [`OWN_MODE`] when the
/// process could not take it. The translator starts in this mode, so a chat's first answer
/// (`session/new` is answered before Claude Code's `system/init`, which comes with the first
/// turn) already tells the truth: a profile pinned to Manual showed Auto until then.
pub fn spawn_mode<'a>(profile: LaunchProfile<'a>, mode: &'a str) -> &'a str {
    if let Some(pinned) = pinned_mode(profile.argv) {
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
