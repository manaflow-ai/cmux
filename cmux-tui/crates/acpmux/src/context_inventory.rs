//! Structured effective prompt context for the Context viewer.
//!
//! Harnesses expose different levels of detail. This module deliberately keeps the
//! inventory honest: token counts reported by a harness are retained, while text is
//! returned only for cmux-owned additions (or a verified local preset file).

use crate::config::Config;
use crate::store::{SessionMeta, SharedText};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::path::Path;

/// A token count plus its origin. `text` is absent when the harness did not expose
/// the underlying bytes (for example Claude's built-in system prompt).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ContextPart {
    pub id: String,
    pub source: String,
    pub label: String,
    pub tokens: u64,
    pub included: bool,
    pub editable: bool,
    /// `measured` comes from the harness, `estimated` is derived by cmux, and
    /// `unavailable` means the provider did not expose this part.
    pub measurement: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_bytes: Option<u64>,
    /// Delivery channel, when known. Describing a source never injects it again.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel: Option<String>,
    /// One copy for every chat that captured the same text (guidance, rules, a preset's prompt).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<SharedText>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct ContextInventory {
    pub parts: Vec<ContextPart>,
    /// Provider total when reported; otherwise the cmux-only estimate. Detail rows overlap.
    pub total_tokens: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_total_tokens: Option<u64>,
    pub cmux_tokens: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_tokens: Option<u64>,
    pub can_edit_overrides: bool,
    pub overrides: ContextOverrideView,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct ContextOverrideView {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_text: Option<String>,
    pub user: Option<String>,
    pub project: Option<String>,
    pub project_key: String,
    pub cwd: String,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub parts: BTreeMap<String, ContextPromptOverrideView>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ContextPromptOverrideView {
    pub label: String,
    pub default_text: String,
    pub user: Option<String>,
    pub project: Option<String>,
}

/// Approximate tokens for text we own. A harness-reported count is always preferred.
pub fn estimated_tokens(text: &str) -> u64 {
    text.chars().count().saturating_add(3).checked_div(4).unwrap_or(0) as u64
}

fn push_breakdown(parts: &mut Vec<ContextPart>, breakdown: &Value) {
    for (index, category) in
        breakdown.get("categories").and_then(Value::as_array).into_iter().flatten().enumerate()
    {
        let id = category
            .get("id")
            .and_then(Value::as_str)
            .or_else(|| category.get("name").and_then(Value::as_str))
            .unwrap_or("category");
        let label = category.get("name").and_then(Value::as_str).unwrap_or(id);
        let kind = category.get("kind").and_then(Value::as_str).unwrap_or("used");
        let tokens = category.get("tokens").and_then(Value::as_u64).unwrap_or(0);
        parts.push(ContextPart {
            id: format!("harness-category-{index}-{id}"),
            source: "harness".into(),
            label: label.into(),
            tokens,
            included: kind != "free",
            editable: false,
            measurement: "measured".into(),
            source_bytes: None,
            channel: None,
            text: None,
        });
    }
    for (index, file) in
        breakdown.get("memoryFiles").and_then(Value::as_array).into_iter().flatten().enumerate()
    {
        let path = file.get("path").and_then(Value::as_str).unwrap_or("memory file");
        parts.push(ContextPart {
            id: format!("memory-{index}"),
            source: "memory".into(),
            label: path.into(),
            tokens: file.get("tokens").and_then(Value::as_u64).unwrap_or(0),
            included: true,
            editable: false,
            measurement: "measured".into(),
            source_bytes: None,
            channel: None,
            text: None,
        });
    }
    for (index, tool) in
        breakdown.get("mcpTools").and_then(Value::as_array).into_iter().flatten().enumerate()
    {
        let name = tool.get("name").and_then(Value::as_str).unwrap_or("MCP tool");
        parts.push(ContextPart {
            id: format!("mcp-tool-{index}"),
            source: "mcp".into(),
            label: name.into(),
            tokens: tool.get("tokens").and_then(Value::as_u64).unwrap_or(0),
            included: tool.get("isLoaded").and_then(Value::as_bool).unwrap_or(true),
            editable: false,
            measurement: "measured".into(),
            source_bytes: None,
            channel: None,
            text: None,
        });
    }
    if let Some(skills) = breakdown.get("skills") {
        for (index, skill) in skills.as_array().into_iter().flatten().enumerate() {
            let name = skill.get("name").and_then(Value::as_str).unwrap_or("skill");
            parts.push(ContextPart {
                id: format!("skill-{index}"),
                source: "skill".into(),
                label: name.into(),
                tokens: skill.get("tokens").and_then(Value::as_u64).unwrap_or(0),
                included: true,
                editable: false,
                measurement: "measured".into(),
                source_bytes: None,
                channel: None,
                text: None,
            });
        }
    }
}

fn verified_prompt_text(meta: &SessionMeta, cfg: &Config) -> Option<String> {
    if meta.remote_origin
        || cfg.harnesses.get(&meta.harness)?.kind != crate::config::HarnessKind::ClaudeStdio
    {
        return None;
    }
    let name = meta.preset.as_deref()?;
    let preset = cfg.presets.get(name)?;
    let sha = preset.system_prompt_sha256.as_deref()?;
    let dir = cfg.presets_dir()?;
    let path = crate::config::checked_system_prompt(&dir, name, sha).ok()?;
    std::fs::read_to_string(path).ok()
}

/// Select an override only for a verified local preset. The session stores this
/// selection so editing settings cannot change a running chat's next respawn.
pub fn preset_override(meta: &SessionMeta, cfg: &Config) -> Option<String> {
    verified_prompt_text(meta, cfg)?;
    cfg.context_overrides
        .preset_prompts
        .get(meta.preset.as_deref()?)?
        .for_project(&meta.cwd)
        .map(str::to_owned)
}

pub fn preset_is_editable(meta: &SessionMeta, cfg: &Config) -> bool {
    verified_prompt_text(meta, cfg).is_some()
}

/// What a remote viewer (a WebSocket or peer link) gets: harness-reported counts, never cmux-owned
/// prompt text, the saved override contents or this machine's paths (a memory file keeps only its file name).
pub fn redact_for_remote(inventory: &mut ContextInventory) {
    inventory.can_edit_overrides = false;
    for part in &mut inventory.parts {
        part.text = None;
        if part.source == "memory" {
            let name = Path::new(&part.label).file_name().and_then(|n| n.to_str());
            part.label = name.unwrap_or("Memory file").to_owned();
        }
    }
    inventory.overrides.project_key.clear();
    inventory.overrides.cwd.clear();
    inventory.overrides.default_text = None;
    inventory.overrides.user = None;
    inventory.overrides.project = None;
    inventory.overrides.parts.clear();
}

/// Build an inventory from the latest harness report and cmux-owned state.
pub fn inventory(meta: &SessionMeta, cfg: &Config) -> ContextInventory {
    let mut parts = Vec::new();
    let breakdown = meta.context_breakdown.as_ref().map(crate::store::CompactJson::to_value);
    if let Some(breakdown) = breakdown.as_ref() {
        push_breakdown(&mut parts, breakdown);
    }
    let project_key = crate::config::ContextOverrides::project_key(&meta.cwd);
    let user = cfg.context_overrides.user.clone();
    let project = cfg.context_overrides.projects.get(&project_key).cloned();
    let mut override_parts = BTreeMap::new();
    if let Some(default_text) = verified_prompt_text(meta, cfg) {
        let values =
            meta.preset.as_deref().and_then(|name| cfg.context_overrides.preset_prompts.get(name));
        override_parts.insert(
            "cmux-system-prompt".into(),
            ContextPromptOverrideView {
                label: "Preset system prompt".into(),
                default_text,
                user: values.and_then(|v| v.user.clone()),
                project: values.and_then(|v| v.projects.get(&project_key).cloned()),
            },
        );
    }
    // These are the additions captured at creation, not settings edited since then.
    if let Some(snapshot) = &meta.cmux_context {
        parts.extend(snapshot.iter().cloned());
    }
    for part in parts.iter_mut().filter(|p| p.id == "cmux-system-prompt") {
        part.editable = override_parts.contains_key("cmux-system-prompt");
    }
    if breakdown.is_none() {
        parts.push(ContextPart {
            id: "harness-context-unavailable".into(),
            source: "harness".into(),
            label: "Harness context report unavailable".into(),
            tokens: 0,
            included: false,
            editable: false,
            measurement: "unavailable".into(),
            source_bytes: None,
            channel: None,
            text: None,
        });
    }
    let provider_total_tokens = breakdown
        .as_ref()
        .and_then(|v| v.get("totalTokens").and_then(Value::as_u64))
        .or_else(|| meta.usage.as_ref().and_then(|v| v.get("used")).and_then(Value::as_u64));
    // Category rows and their memory/tool/skill detail rows overlap. Never sum them.
    let cmux_tokens = parts
        .iter()
        .filter(|p| p.included && p.source.starts_with("cmux-"))
        .map(|p| p.tokens)
        .sum();
    let total_tokens = provider_total_tokens.unwrap_or(cmux_tokens);
    let max_tokens = breakdown
        .as_ref()
        .and_then(|v| v.get("maxTokens").and_then(Value::as_u64))
        .or_else(|| meta.usage.as_ref().and_then(|v| v.get("size")).and_then(Value::as_u64));
    ContextInventory {
        parts,
        total_tokens,
        provider_total_tokens,
        cmux_tokens,
        max_tokens,
        can_edit_overrides: true,
        overrides: ContextOverrideView {
            default_text: (!crate::agent_tools::CONCURRENT_WORK_RULE.is_empty())
                .then(|| crate::agent_tools::CONCURRENT_WORK_RULE.into()),
            user,
            project,
            project_key: project_key.clone(),
            cwd: meta.cwd.to_string_lossy().into_owned(),
            parts: override_parts,
        },
    }
}

/// A prompt block that is hidden from the transcript but delivered to the harness.
pub fn override_block(text: &str, scope: &str) -> Value {
    json!({"type":"text", "text": format!("<cmux-{scope}-context>{text}</cmux-{scope}-context>"),
        "_meta":{"acpmux":{"context":true,"contextSource":format!("cmux-{scope}")}}})
}

/// Capture preset bytes as well as the injected addition so later config edits do not
/// change the effective text reported for an existing chat.
pub fn snapshot_session(meta: &SessionMeta, cfg: &Config) -> Vec<ContextPart> {
    let mut parts = snapshot_with(cfg, &meta.cwd, &meta.harness, meta.remote_origin, false);
    // A folder set up for another harness: its instructions, which this one does not read itself.
    let family = family_for_folder(cfg, &meta.harness);
    parts.extend(crate::folder_instructions::part(&family, &meta.cwd));
    // A partial copy of a Mac folder (a Cloud chat's first pass): what stayed on the Mac.
    parts.extend(crate::left_on_mac::part(&meta.cwd));
    // A Cloud machine whose create found GitHub not usable here: why, and how to connect it.
    parts.extend(crate::github_arrival::part());
    if let Some(default) = verified_prompt_text(meta, cfg) {
        let text = meta.cmux_preset_prompt.clone().unwrap_or(default);
        parts.push(ContextPart {
            id: "cmux-system-prompt".into(),
            source: "cmux-preset".into(),
            label: "Preset system prompt".into(),
            tokens: estimated_tokens(&text),
            included: true,
            editable: true,
            measurement: "estimated".into(),
            source_bytes: Some(text.len() as u64),
            channel: Some("system-prompt-file".into()),
            text: Some(text.into()),
        });
    }
    parts
}

fn preset_part(text: String) -> ContextPart {
    ContextPart {
        id: "cmux-system-prompt".into(),
        source: "cmux-preset".into(),
        label: "Preset system prompt".into(),
        tokens: estimated_tokens(&text),
        included: true,
        editable: false,
        measurement: "estimated".into(),
        source_bytes: Some(text.len() as u64),
        channel: Some("system-prompt-file".into()),
        text: Some(text.into()),
    }
}

/// Refresh only the preset part from the actual launch argv, after preset
/// resolution. Reading later settings would describe a future launch instead.
pub fn preset_source(argv: &[String]) -> Option<ContextPart> {
    let file = argv.windows(2).rev().find_map(|words| match words {
        [flag, file] if flag == "--system-prompt-file" => Some(file),
        _ => None,
    })?;
    std::fs::read_to_string(file).ok().map(preset_part)
}

pub fn record_preset_source(meta: &mut SessionMeta, part: Option<ContextPart>) {
    let snapshot = meta.cmux_context.get_or_insert_with(Vec::new);
    snapshot.retain(|part| part.source != "cmux-preset");
    if let Some(part) = part {
        snapshot.push(part);
    }
}

/// The first message of a chat, as hidden blocks beside the person's words: the channel of
/// a harness with no system-level one, of folder instructions, and of a chat made before
/// cmux's rules moved into the system prompt (its snapshot still names this channel).
pub const USER_CONTEXT: &str = "user-context";
/// Claude Code's `--append-system-prompt`, given at every spawn: part of the system prompt,
/// so of the prefix every chat shares and the prompt cache reuses, and never in the transcript.
pub const APPEND_SYSTEM_PROMPT: &str = "append-system-prompt";
/// Codex's `developer_instructions` (`codex app-server -c developer_instructions=...`): the
/// developer message Codex puts ahead of the first user message of each thread it starts.
pub const DEVELOPER_INSTRUCTIONS: &str = "developer-instructions";
/// Antigravity's system prompt addition, given once with `session/new`
/// (`_meta.antigravity.systemPrompt.append`): `agy` keeps it with the conversation, so a later
/// `session/load` and a resume in a terminal have it again, and it is never in the transcript.
/// In the first message it was part of the person's prompt as `agy` draws it, so a chat handed
/// to a terminal showed all of it there (checked on Antigravity 1.5.23).
pub const SESSION_SYSTEM_PROMPT: &str = "session-system-prompt";

/// The channel cmux's rules (the default rule or its override, and the chat guidance) take
/// for a new chat of profile `harness` in `cwd`: the harness's own system-level instructions
/// when it has one acpmux can set, else the first message. A profile that passes Claude's
/// `--append-system-prompt` itself, or a Codex whose command line or config sets
/// `developer_instructions`, keeps the first message: the harness takes one value, so cmux's
/// would replace theirs. The spawn checks again with the profile as it really starts
/// ([`launch_args`]), and a start that did not carry the rules owes them to the next message
/// ([`append_owed_rules`]).
pub fn rules_channel(cfg: &Config, cwd: &Path, harness: &str) -> &'static str {
    let Some(profile) = cfg.harnesses.get(harness) else { return USER_CONTEXT };
    if profile.kind == crate::config::HarnessKind::ClaudeStdio {
        let own = profile.argv.iter().any(|a| a.starts_with("--append-system-prompt"));
        return if own { USER_CONTEXT } else { APPEND_SYSTEM_PROMPT };
    }
    if crate::codex_app_server::is_profile_launch(&profile.argv)
        && !codex_has_own(profile, cwd, false)
    {
        return DEVELOPER_INSTRUCTIONS;
    }
    if takes_session_rules(harness, profile) {
        return SESSION_SYSTEM_PROMPT;
    }
    USER_CONTEXT
}

/// Whether profile `harness` takes cmux's rules with its `session/new`
/// ([`SESSION_SYSTEM_PROMPT`]): Antigravity.
fn takes_session_rules(harness: &str, profile: &crate::config::HarnessProfile) -> bool {
    profile.kind == crate::config::HarnessKind::Acp
        && crate::config::store_family(harness, profile) == "antigravity"
}

/// The rules a `session/new` of profile `harness` carries for a chat that captured `parts`
/// ([`SESSION_SYSTEM_PROMPT`]): one text, which has no length bound as a launch argument has.
pub fn session_rules(
    parts: Option<&[ContextPart]>,
    harness: &str,
    profile: &crate::config::HarnessProfile,
) -> Option<String> {
    takes_session_rules(harness, profile)
        .then(|| rules_text(parts.unwrap_or_default(), SESSION_SYSTEM_PROMPT))
        .flatten()
}

/// The rules the `session/new` of `meta`'s chat carries ([`session_rules`]), once and never in a
/// message. A remote-origin chat captures none, and one whose transcript has them keeps them
/// there, as a launch does (`spawn_profile_with`).
pub fn new_session_rules(
    meta: &SessionMeta,
    profile: &crate::config::HarnessProfile,
) -> Option<String> {
    (!meta.remote_origin && !meta.cmux_rules_in_transcript)
        .then(|| session_rules(meta.cmux_context.as_deref(), &meta.harness, profile))
        .flatten()
}

/// Puts `rules` into the params of a `session/new` ([`session_rules`]).
pub fn send_session_rules(params: &mut Value, rules: String) {
    /// The object at `key` in `parent`, made when it is missing or null; None when it holds another value.
    fn object_at<'a>(parent: &'a mut Value, key: &str) -> Option<&'a mut Value> {
        if parent.is_null() {
            *parent = json!({});
        }
        let child = parent.as_object_mut()?.entry(key).or_insert(Value::Null);
        if child.is_null() {
            *child = json!({});
        }
        child.is_object().then_some(child)
    }
    if let Some(antigravity) =
        object_at(params, "_meta").and_then(|meta| object_at(meta, "antigravity"))
        && let Some(fields) = antigravity.as_object_mut()
    {
        fields.insert("systemPrompt".into(), json!({"append": rules}));
    }
}

/// Whether the params of a `session/new` carry the rules ([`send_session_rules`]).
pub fn sends_session_rules(params: &Value) -> bool {
    params.pointer("/_meta/antigravity/systemPrompt/append").is_some()
}

/// Whether a Codex `profile` started in `cwd` may set `developer_instructions` itself: on its
/// command line, or in any config file it may read, trusted or not, so cmux never decides for
/// Codex which of them counts. Every home it may start with is checked: the profile's
/// `CODEX_HOME` (as given, and with its `${env:…}` references resolved: `resolved`), the
/// daemon's, the login shell's, else `~/.codex`. A home that is not the one it starts with
/// only sends the rules to the first message, which reaches it all the same.
fn codex_has_own(profile: &crate::config::HarnessProfile, cwd: &Path, resolved: bool) -> bool {
    let key = "developer_instructions";
    let mut homes: Vec<Option<std::path::PathBuf>> = vec![None];
    let mut add = |home: Option<String>| {
        if let Some(home) = home.filter(|h| !h.is_empty()) {
            homes.push(Some(home.into()));
        }
    };
    add(profile.env.get("CODEX_HOME").cloned());
    if resolved {
        add(crate::agent::resolved_profile_env(profile)
            .ok()
            .and_then(|e| e.get("CODEX_HOME").cloned()));
    }
    add(std::env::var("CODEX_HOME").ok());
    add(crate::login_env::reference_var("CODEX_HOME"));
    homes.into_iter().any(|home| crate::harness_limits::codex_sets(&profile.argv, cwd, home, key))
}

/// The most text cmux's rules put in one launch argument. Linux refuses any one argument over
/// 128 KiB (`E2BIG`), and the rules share the command line with everything else; longer rules
/// (a long saved override) stay in the first message, which has no such bound.
pub const MAX_LAUNCH_RULES_BYTES: usize = 32 * 1024;

/// The included rules on `channel`, joined as the harness reads them.
fn rules_text(parts: &[ContextPart], channel: &str) -> Option<String> {
    let texts: Vec<&str> = parts
        .iter()
        .filter(|p| p.included && is_rule(p) && p.channel.as_deref() == Some(channel))
        .filter_map(|p| p.text.as_deref())
        .filter(|t| !t.trim().is_empty())
        .collect();
    (!texts.is_empty()).then(|| texts.join("\n\n"))
}

/// Whether `part` is one of cmux's rules: the default rule or the person's override of it,
/// or the chat guidance.
fn is_rule(part: &ContextPart) -> bool {
    RULE_SOURCES.contains(&part.source.as_str())
}

/// Every `contextSource` of a hidden cmux block: each goes out as `<SOURCE-context>` and the
/// transcript hides it. The acpmux test fakes strip exactly these, from each fake's own
/// `GUIDANCE_SOURCES` line; `context_inventory_tests` fails when one differs, so a new
/// block cannot reach the fakes unstripped (cmux#56653 added `cmux-card` and the session-move
/// matrix went red after merge).
pub const RULE_SOURCES: [&str; 5] =
    ["cmux-default", "cmux-user", "cmux-project", GUIDANCE_SOURCE, crate::agent_card::SOURCE];

/// The words a spawn of `profile` (as resolved for this start: its presets, route and
/// expanded env) in `cwd` adds for the captured rules on a system-level channel
/// (`APPEND_SYSTEM_PROMPT`, `DEVELOPER_INSTRUCTIONS`), at every spawn: a resumed chat's
/// harness takes them as its system prompt again, never as a second copy in the transcript.
/// None when that start has its own value (a Claude `--append-system-prompt`, a Codex
/// `developer_instructions`: the harness takes one, and theirs stays), for a profile that is not
/// the kind the channel names, or for words longer than one launch argument may carry. The
/// rules such a start did not carry go in its next message ([`append_owed_rules`]).
pub fn launch_args(
    parts: Option<&[ContextPart]>,
    profile: &crate::config::HarnessProfile,
    cwd: &Path,
) -> Vec<String> {
    let parts = parts.unwrap_or_default();
    let fits = |t: &String| t.len() <= MAX_LAUNCH_RULES_BYTES;
    if profile.kind == crate::config::HarnessKind::ClaudeStdio {
        if profile.argv.iter().any(|a| a.starts_with("--append-system-prompt")) {
            return Vec::new();
        }
        if let Some(text) = rules_text(parts, APPEND_SYSTEM_PROMPT).filter(fits) {
            return claude_args(text);
        }
    } else if crate::codex_app_server::is_profile_launch(&profile.argv)
        && !codex_has_own(profile, cwd, true)
        && let Some(text) = rules_text(parts, DEVELOPER_INSTRUCTIONS).filter(fits)
    {
        return codex_args(text);
    }
    Vec::new()
}

fn claude_args(text: String) -> Vec<String> {
    vec!["--append-system-prompt".into(), text]
}

/// A TOML string, so Codex reads the text as given (`-c` parses its value as TOML).
fn codex_args(text: String) -> Vec<String> {
    vec!["-c".into(), format!("developer_instructions={}", toml::Value::String(text))]
}

/// Whether the agent started with `argv` (the chat's `spawn_argv`) carries `parts`' rules on
/// their system-level channel, as [`launch_args`] gives them. `in_session`: the agent's session
/// has them from its `session/new` (`SessionMeta::rules_in_session`).
fn carried(parts: &[ContextPart], argv: &[String], in_session: bool) -> bool {
    let has = |words: Vec<String>| argv.windows(2).any(|w| w == words.as_slice());
    let claude = rules_text(parts, APPEND_SYSTEM_PROMPT).is_none_or(|t| has(claude_args(t)));
    let codex = rules_text(parts, DEVELOPER_INSTRUCTIONS).is_none_or(|t| has(codex_args(t)));
    let session = in_session || rules_text(parts, SESSION_SYSTEM_PROMPT).is_none();
    claude && codex && session
}

/// The rules captured on a system-level channel that the running agent's start (`spawn_argv`)
/// did not carry, appended as hidden blocks like the first message's: a start with its own
/// value, rules too long for one argument, a chat moved under a guard (`transfer_guard.rs`,
/// which starts with no cmux words), an agent session no `session/new` of this chat made
/// (`in_session` false: a conversation taken from a terminal). True when it appended any; the
/// caller records that they are in the transcript (`cmux_rules_in_transcript`), so they go once.
pub fn append_owed_rules(
    parts: Option<&[ContextPart]>,
    spawn_argv: Option<&[String]>,
    in_session: bool,
    blocks: &mut Vec<Value>,
) -> bool {
    let parts = parts.unwrap_or_default();
    if carried(parts, spawn_argv.unwrap_or_default(), in_session) {
        return false;
    }
    let before = blocks.len();
    let system = |p: &&ContextPart| {
        matches!(
            p.channel.as_deref(),
            Some(APPEND_SYSTEM_PROMPT | DEVELOPER_INSTRUCTIONS | SESSION_SYSTEM_PROMPT)
        )
    };
    push_blocks(parts.iter().filter(|p| p.included && is_rule(p)).filter(system), blocks);
    blocks.len() > before
}

/// Records that a written message, the turn at `turn_seq`, carried the rules
/// ([`append_owed_rules`]): the first such turn is where they entered the transcript.
pub fn record_rules_in_transcript(meta: &mut SessionMeta, turn_seq: u64) {
    if !meta.cmux_rules_in_transcript {
        meta.cmux_rules_in_transcript = true;
        meta.cmux_rules_seq = Some(turn_seq);
    }
}

/// Whether a native fork cut at `fork_seq` keeps a transcript that carries the rules its parent
/// recorded (`cmux_rules_in_transcript`, `cmux_rules_seq`): only when the turn that carried them
/// is at or before the cut. A record with no seq (made before it was kept) counts as kept, as
/// it did then.
pub fn fork_keeps_rules(recorded: bool, seq: Option<u64>, fork_seq: u64) -> bool {
    recorded && seq.is_none_or(|seq| seq <= fork_seq)
}

/// The captured parts on the first-message channel ([`USER_CONTEXT`]), as hidden blocks.
/// Preset text and the rules on a system-level channel are given by the harness's launch
/// arguments instead (`--system-prompt-file`, [`launch_args`]).
pub fn append_snapshot(parts: Option<&[ContextPart]>, blocks: &mut Vec<Value>) {
    push_blocks(
        parts.into_iter().flatten().filter(|p| {
            p.included
                && (is_rule(p)
                    || p.source == crate::folder_instructions::SOURCE
                    || p.source == crate::left_on_mac::SOURCE
                    || p.source == crate::github_arrival::SOURCE)
                && p.channel.as_deref().is_none_or(|channel| channel == USER_CONTEXT)
        }),
        blocks,
    );
}

fn push_blocks<'a>(parts: impl Iterator<Item = &'a ContextPart>, blocks: &mut Vec<Value>) {
    for part in parts {
        if let Some(text) = part.text.as_deref() {
            let scope = part.source.strip_prefix("cmux-").unwrap_or("user");
            blocks.push(override_block(text, scope));
        }
    }
}

/// Refresh launch-derived rows while preserving creation-time guidance/preset bytes.
pub fn record_tool_sources(meta: &mut SessionMeta, parts: Vec<ContextPart>) {
    let snapshot = meta.cmux_context.get_or_insert_with(Vec::new);
    snapshot.retain(|part| !part.id.starts_with("cmux-source-"));
    snapshot.extend(parts);
}

/// The source of cmux's built-in chat guidance and the person's skill index
/// (`agent_guidance.rs`), sent as `<cmux-guidance-context>`.
pub const GUIDANCE_SOURCE: &str = "cmux-guidance";

/// [`snapshot`] plus the chat guidance for a session of profile `harness`. The guidance is
/// its own part, so a person's guidance override (which replaces the default rule) keeps it;
/// the `agents.guidance.*` settings turn it off.
/// Both take the channel [`rules_channel`] picks for the harness, or the first message when
/// that channel is a launch argument and they are longer than one may carry
/// ([`MAX_LAUNCH_RULES_BYTES`]).
/// The "where you are" card ([`crate::agent_card`]) comes last, so its numbers end the text.
pub fn snapshot_for(
    cfg: &Config,
    cwd: &Path,
    harness: &str,
    remote_origin: bool,
) -> Vec<ContextPart> {
    snapshot_with(cfg, cwd, harness, remote_origin, false)
}

/// [`snapshot_for`] for a chat whose Auto is `auto` (an AutoCloud chat's card says so).
pub fn snapshot_with(
    cfg: &Config,
    cwd: &Path,
    harness: &str,
    remote_origin: bool,
    auto: bool,
) -> Vec<ContextPart> {
    let default_rule = family_for_folder(cfg, harness) != "antigravity";
    let guidance = crate::agent_guidance::for_session(cfg, harness, remote_origin);
    let card = crate::agent_card::for_session(cfg, harness, cwd, remote_origin, auto);
    let on = |channel: &str| {
        let mut parts = snapshot_on_with(cfg, cwd, channel, default_rule);
        parts.extend(guidance.clone().map(|t| guidance_part_on(t, channel)));
        parts.extend(card.clone().map(|t| crate::agent_card::part_on(t, channel)));
        parts
    };
    let channel = rules_channel(cfg, cwd, harness);
    let parts = on(channel);
    let too_long = rules_text(&parts, channel).is_some_and(|t| t.len() > MAX_LAUNCH_RULES_BYTES);
    let argument = matches!(channel, APPEND_SYSTEM_PROMPT | DEVELOPER_INSTRUCTIONS);
    if argument && too_long { on(USER_CONTEXT) } else { parts }
}

/// The guidance part on the first-message channel.
pub fn guidance_part(text: String) -> ContextPart {
    guidance_part_on(text, USER_CONTEXT)
}

/// Where the Context viewer says a part goes.
fn channel_label(channel: &str) -> &'static str {
    match channel {
        APPEND_SYSTEM_PROMPT | SESSION_SYSTEM_PROMPT => "system prompt",
        DEVELOPER_INSTRUCTIONS => "developer instructions",
        _ => "first-turn context",
    }
}

pub fn guidance_part_on(text: String, channel: &str) -> ContextPart {
    ContextPart {
        id: "cmux-guidance".into(),
        source: GUIDANCE_SOURCE.into(),
        label: format!("cmux chat guidance and your skills ({})", channel_label(channel)),
        tokens: estimated_tokens(&text),
        included: true,
        editable: false,
        measurement: "estimated".into(),
        source_bytes: Some(text.len() as u64),
        channel: Some(channel.into()),
        text: Some(text.into()),
    }
}

/// The family whose own instruction files a profile reads: a Claude Code
/// profile under its own family name (`claude-sr2`) still reads `CLAUDE.md`.
pub fn family_for_folder(cfg: &Config, harness: &str) -> String {
    cfg.harnesses
        .get(harness)
        .map(|p| crate::config::store_family(harness, p))
        .unwrap_or_else(|| harness.to_string())
}

/// Capture settings once when the session is created. Project text replaces user text.
/// On the first-message channel; [`snapshot_for`] picks the harness's own.
pub fn snapshot(cfg: &Config, cwd: &Path) -> Vec<ContextPart> {
    snapshot_on(cfg, cwd, USER_CONTEXT)
}

fn snapshot_on(cfg: &Config, cwd: &Path, channel: &str) -> Vec<ContextPart> {
    snapshot_on_with(cfg, cwd, channel, true)
}

fn snapshot_on_with(
    cfg: &Config,
    cwd: &Path,
    channel: &str,
    include_default: bool,
) -> Vec<ContextPart> {
    let default_rule = if include_default { crate::agent_tools::CONCURRENT_WORK_RULE } else { "" };
    let (scope, text) = cfg.context_overrides.for_project(cwd).unwrap_or(("default", default_rule));
    let whose = match scope {
        "project" => "Project guidance",
        "user" => "User guidance",
        _ => "cmux guidance",
    };
    vec![ContextPart {
        id: format!("cmux-{scope}-override"),
        source: format!("cmux-{scope}"),
        label: format!("{whose} ({})", channel_label(channel)),
        tokens: estimated_tokens(text),
        included: !text.is_empty(),
        editable: true,
        measurement: "estimated".into(),
        source_bytes: Some(text.len() as u64),
        channel: Some(channel.into()),
        text: Some(text.into()),
    }]
}

impl SessionMeta {
    /// Whether the agent session this chat runs has cmux's rules from its `session/new`
    /// (`cmux_rules_session`).
    pub fn rules_in_session(&self) -> bool {
        self.cmux_rules_session.is_some() && self.cmux_rules_session == self.agent_session_id
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "context_inventory_tests.rs"]
mod tests;
