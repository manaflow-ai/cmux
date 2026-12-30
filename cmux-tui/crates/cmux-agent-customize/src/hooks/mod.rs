//! Claude Code and Codex hooks, read and edited where each CLI keeps them.
//!
//! Claude Code reads `hooks` (event -> matcher groups -> handlers) from
//! `<config>/settings.json`, `<config>/settings.local.json`, the project's
//! `.claude/settings.json` and `.claude/settings.local.json`, and the
//! `hooks/hooks.json` of each enabled plugin. Codex reads `hooks.json` in
//! `$CODEX_HOME` and in the project's `.codex/`, plus `[hooks]` tables in
//! `config.toml`, and keeps a per-handler state in the user
//! `config.toml` (`[hooks.state."<file>:<event>:<group>:<handler>"]`, with
//! `enabled` and `trusted_hash`).
//!
//! Disabling: Codex has a per-handler `enabled = false`, which is what cmux
//! writes. Claude Code has only the all-or-nothing `disableAllHooks`, so a
//! disabled Claude handler is moved out of the settings file into a cmux-owned
//! store (`<store>/claude-disabled-hooks.json`) with the event's layout as it
//! was before the first one went (its groups and handlers, and the order of
//! the events), and enabling puts it back there, in any order. Every write keeps the file's other keys
//! and their order, goes through a temp file and rename, and leaves the prior
//! file in `<store>/backups/`.
//!
//! Handlers cmux installs itself (cmux-tui-hooks' journal hooks, classic
//! cmux's `~/.cmux/hooks/cmux-*-hook-*` scripts) are labelled `cmux` and
//! refuse edits unless the caller passes `allow_cmux`.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Instant;

use anyhow::{Context as _, bail};
use indexmap::IndexMap;
use serde::Serialize;
use sha2::Digest as _;

use crate::hooks_ojson::OJson;
use crate::hooks_paths::AgentPaths;

/// Which coding agent a hook belongs to.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Agent {
    Claude,
    Codex,
}

impl Agent {
    pub fn parse(text: &str) -> anyhow::Result<Self> {
        match text {
            "claude" | "claude-code" => Ok(Self::Claude),
            "codex" => Ok(Self::Codex),
            other => bail!("unknown agent {other:?} (expected claude or codex)"),
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Claude => "claude",
            Self::Codex => "codex",
        }
    }
}

/// Which config layer a hook comes from.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum Scope {
    /// `~/.claude/settings.json`, `$CODEX_HOME/hooks.json`.
    User,
    /// `~/.claude/settings.local.json`.
    UserLocal,
    /// `$CODEX_HOME/config.toml` `[hooks]` tables (listed; edited in place
    /// only through `enabled`).
    UserConfig,
    /// `<project>/.claude/settings.json`, `<project>/.codex/hooks.json`.
    Project,
    /// `<project>/.claude/settings.local.json`.
    ProjectLocal,
    /// An enabled Claude Code plugin's `hooks/hooks.json` (read-only).
    Plugin,
}

impl Scope {
    pub fn parse(text: &str) -> anyhow::Result<Self> {
        match text {
            "user" => Ok(Self::User),
            "user-local" => Ok(Self::UserLocal),
            "project" => Ok(Self::Project),
            "project-local" => Ok(Self::ProjectLocal),
            other => bail!(
                "unknown scope {other:?} (expected user, user-local, project or project-local)"
            ),
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::User => "user",
            Self::UserLocal => "user-local",
            Self::UserConfig => "user-config",
            Self::Project => "project",
            Self::ProjectLocal => "project-local",
            Self::Plugin => "plugin",
        }
    }
}

/// Who wrote the hook.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Owner {
    /// The person (or a tool other than cmux).
    User,
    /// cmux's own journal and session hooks.
    Cmux,
    /// A Claude Code plugin.
    Plugin,
}

/// One hook handler.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct HookEntry {
    /// Stable id: a hash of agent, scope, event, matcher and handler, with
    /// `-N` for the Nth identical handler. It survives disable/enable and
    /// edits elsewhere in the file.
    pub id: String,
    pub agent: Agent,
    pub scope: Scope,
    /// The file the handler lives in (for a disabled Claude handler: the
    /// file it goes back to).
    pub file: PathBuf,
    pub event: String,
    pub matcher: Option<String>,
    /// `command`, `prompt`, `agent`, `http`, ...
    #[serde(rename = "type")]
    pub kind: String,
    /// The command (or prompt / URL for other handler types).
    pub command: String,
    pub timeout: Option<u64>,
    pub enabled: bool,
    pub owner: Owner,
    /// cmux and plugin entries are read-only unless forced.
    pub read_only: bool,
    /// Codex only: `trusted`, `untrusted` (never approved, Codex skips it)
    /// or `modified` (changed since it was approved, Codex skips it).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub trust: Option<&'static str>,
    /// Codex only: the `hooks.state` key.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub state_key: Option<String>,
    /// Plugin entries: the plugin's name.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plugin: Option<String>,
    /// Handler fields Codex's trust hash covers.
    #[serde(skip)]
    asynchronous: bool,
    #[serde(skip)]
    status_message: Option<String>,
    #[serde(skip)]
    additional_context_limit: Option<u64>,
    #[serde(skip)]
    location: Location,
}

#[derive(Clone, Debug, PartialEq, Default)]
struct Location {
    group: usize,
    handler: usize,
    /// Index in the Claude disabled store.
    disabled_index: Option<usize>,
}

/// One config file the listing read.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct SourceFile {
    pub agent: Agent,
    pub scope: Scope,
    pub path: PathBuf,
    pub exists: bool,
    pub hooks: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// Claude: the file sets `disableAllHooks: true`.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub disable_all_hooks: bool,
}

/// Everything `list` found.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct HookList {
    pub hooks: Vec<HookEntry>,
    pub files: Vec<SourceFile>,
    /// Claude: the disabled store's path.
    pub disabled_store: PathBuf,
    /// Codex: whether `[features] hooks` is on in config.toml (Codex runs no
    /// hook while it is off).
    pub codex_hooks_feature: Option<bool>,
    pub elapsed_micros: u64,
}

impl HookList {
    pub fn count(&self, agent: Agent) -> usize {
        self.hooks.iter().filter(|hook| hook.agent == agent).count()
    }
}

/// What `add` writes.
#[derive(Clone, Debug)]
pub struct NewHook {
    pub agent: Agent,
    pub scope: Scope,
    pub event: String,
    pub matcher: Option<String>,
    pub command: String,
    pub timeout: Option<u64>,
}

/// Claude Code hook events (code.claude.com/docs/en/hooks).
pub const CLAUDE_EVENTS: &[&str] = &[
    "PreToolUse",
    "PostToolUse",
    "PostToolUseFailure",
    "PermissionRequest",
    "Notification",
    "UserPromptSubmit",
    "Stop",
    "StopFailure",
    "SubagentStart",
    "SubagentStop",
    "PreCompact",
    "PostCompact",
    "SessionStart",
    "SessionEnd",
    "Setup",
    "TeammateIdle",
    "TaskCompleted",
    "ConfigChange",
    "WorktreeCreate",
    "WorktreeRemove",
    "InstructionsLoaded",
    "Elicitation",
    "ElicitationResult",
];

/// Codex hook events (codex-rs/config/src/hook_config.rs `HookEventsToml`).
pub const CODEX_EVENTS: &[&str] = &[
    "PreToolUse",
    "PermissionRequest",
    "PostToolUse",
    "PreCompact",
    "PostCompact",
    "SessionStart",
    "SessionEnd",
    "UserPromptSubmit",
    "SubagentStart",
    "SubagentStop",
    "Stop",
];

const DISABLED_STORE_FILE: &str = "claude-disabled-hooks.json";

/// Whether `command` is one cmux installed: cmux-tui-hooks' journal hooks or
/// classic cmux's per-agent hook scripts in `~/.cmux/hooks/`.
pub fn is_cmux_command(command: &str) -> bool {
    cmux_tui_hooks::is_owned_hook_command(command)
        || command.contains("/.cmux/hooks/cmux-")
        || command.contains("cmux-claude-hook")
        || command.contains("cmux-codex-hook")
}

// ---------------------------------------------------------------- listing

/// Every Claude Code and Codex hook under `paths`, enabled or not.
pub fn list(paths: &AgentPaths) -> HookList {
    let started = Instant::now();
    let mut hooks = Vec::new();
    let mut files = Vec::new();
    list_claude(paths, &mut hooks, &mut files);
    let codex_hooks_feature = list_codex(paths, &mut hooks, &mut files);
    assign_ids(&mut hooks);
    HookList {
        hooks,
        files,
        disabled_store: disabled_store_path(paths),
        codex_hooks_feature,
        elapsed_micros: started.elapsed().as_micros() as u64,
    }
}

fn claude_files(paths: &AgentPaths) -> Vec<(Scope, PathBuf)> {
    let mut files = vec![
        (Scope::User, paths.claude_dir.join("settings.json")),
        (Scope::UserLocal, paths.claude_dir.join("settings.local.json")),
    ];
    if let Some(project) = &paths.project {
        files.push((Scope::Project, project.join(".claude/settings.json")));
        files.push((Scope::ProjectLocal, project.join(".claude/settings.local.json")));
    }
    files
}

fn claude_file_for(paths: &AgentPaths, scope: Scope) -> anyhow::Result<PathBuf> {
    claude_files(paths)
        .into_iter()
        .find(|(candidate, _)| *candidate == scope)
        .map(|(_, path)| path)
        .with_context(|| match scope {
            Scope::Project | Scope::ProjectLocal => {
                "the project scope needs a project folder (--project)".to_string()
            }
            other => format!("Claude Code has no {} hooks file", other.as_str()),
        })
}

mod edit;
mod stream;

pub use edit::{add, find, remove, set_enabled};
use edit::{disabled_store_path, read_disabled_store, read_json};
use stream::read_claude_hooks_view;

fn list_claude(paths: &AgentPaths, hooks: &mut Vec<HookEntry>, files: &mut Vec<SourceFile>) {
    let mut enabled_plugins: IndexMap<String, bool> = IndexMap::new();
    let claude_list = claude_files(paths);
    for (scope, path) in &claude_list {
        let mut source = SourceFile {
            agent: Agent::Claude,
            scope: *scope,
            path: path.clone(),
            exists: false,
            hooks: 0,
            error: None,
            disable_all_hooks: false,
        };
        match read_claude_hooks_view(path) {
            Ok(Some(view)) => {
                source.exists = true;
                source.disable_all_hooks = view.disable_all_hooks;
                for (name, on) in view.enabled_plugins {
                    enabled_plugins.insert(name, on);
                }
                if let Some(hooks_val) = view.hooks {
                    let before = hooks.len();
                    collect_hooks_object(&hooks_val, Agent::Claude, *scope, path, None, hooks);
                    source.hooks = hooks.len().saturating_sub(before);
                }
            }
            Ok(None) => {}
            Err(error) => {
                source.exists = path.exists();
                source.error = Some(format!("{error:#}"));
            }
        }
        files.push(source);
    }
    // Disabled handlers parked in the cmux store.
    let store_path = disabled_store_path(paths);
    match read_disabled_store(&store_path) {
        Ok(store) => {
            for (index, record) in store.iter().enumerate() {
                let Some(scope) =
                    record.get("scope").and_then(OJson::as_str).and_then(|s| Scope::parse(s).ok())
                else {
                    continue;
                };
                let Some(file) = record.get("file").and_then(OJson::as_str).map(PathBuf::from)
                else {
                    continue;
                };
                // Only entries whose home file is one this listing covers.
                if !claude_list.iter().any(|(_, path)| *path == file) {
                    continue;
                }
                let Some(event) = record.get("event").and_then(OJson::as_str) else { continue };
                let Some(handler) = record.get("handler") else { continue };
                let matcher = record.get("matcher").and_then(OJson::as_str).map(str::to_owned);
                let mut entry =
                    handler_entry(Agent::Claude, scope, &file, event, matcher, handler, None);
                entry.enabled = false;
                entry.location = Location {
                    group: record.get("group").and_then(OJson::as_u64).unwrap_or(0) as usize,
                    handler: record.get("index").and_then(OJson::as_u64).unwrap_or(0) as usize,
                    disabled_index: Some(index),
                };
                hooks.push(entry);
            }
        }
        Err(error) => files.push(SourceFile {
            agent: Agent::Claude,
            scope: Scope::User,
            path: store_path,
            exists: true,
            hooks: 0,
            error: Some(format!("{error:#}")),
            disable_all_hooks: false,
        }),
    }
    // Enabled plugins' hooks (read-only).
    for (plugin, folder) in claude_plugin_folders(paths, &enabled_plugins) {
        let path = folder.join("hooks/hooks.json");
        let mut source = SourceFile {
            agent: Agent::Claude,
            scope: Scope::Plugin,
            path: path.clone(),
            exists: path.exists(),
            hooks: 0,
            error: None,
            disable_all_hooks: false,
        };
        match read_json(&path) {
            Ok(Some(root)) => {
                let before = hooks.len();
                collect_json_hooks(
                    &root,
                    Agent::Claude,
                    Scope::Plugin,
                    &path,
                    Some(&plugin),
                    hooks,
                );
                source.hooks = hooks.len() - before;
            }
            Ok(None) => {}
            Err(error) => source.error = Some(format!("{error:#}")),
        }
        files.push(source);
    }
}

/// Folders of the enabled Claude Code plugins: `enabledPlugins` names looked
/// up in `plugins/installed_plugins.json`, plus `CLAUDE_CODE_PLUGIN_DIRS`.
fn claude_plugin_folders(
    paths: &AgentPaths,
    enabled: &IndexMap<String, bool>,
) -> Vec<(String, PathBuf)> {
    let mut folders = Vec::new();
    if let Ok(Some(installed)) = read_json(&paths.claude_dir.join("plugins/installed_plugins.json"))
    {
        let plugins = installed.get("plugins").unwrap_or(&installed);
        for (name, on) in enabled {
            if !on {
                continue;
            }
            let installs = plugins.get(name);
            let install = match installs {
                Some(OJson::Array(items)) => items.first(),
                Some(other @ OJson::Object(_)) => Some(other),
                _ => None,
            };
            if let Some(path) =
                install.and_then(|install| install.get("installPath")).and_then(OJson::as_str)
            {
                folders.push((name.clone(), PathBuf::from(path)));
            }
        }
    }
    for folder in &paths.claude_plugin_dirs {
        if acpmux_free_is_cmux_plugin(folder) {
            continue;
        }
        let name =
            folder.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
        folders.push((name, folder.clone()));
    }
    folders
}

/// cmux-tui's own Claude plugin (`…/cmux-tui/builds/<build>/claude-plugin`)
/// carries its journal hooks; the session settings already show those.
fn acpmux_free_is_cmux_plugin(folder: &Path) -> bool {
    let parts: Vec<_> = folder
        .components()
        .rev()
        .take(4)
        .map(|part| part.as_os_str().to_string_lossy().into_owned())
        .collect();
    matches!(
        parts.as_slice(),
        [plugin, _, builds, tui] if plugin == "claude-plugin" && builds == "builds" && tui == "cmux-tui"
    )
}

fn list_codex(
    paths: &AgentPaths,
    hooks: &mut Vec<HookEntry>,
    files: &mut Vec<SourceFile>,
) -> Option<bool> {
    let config_path = paths.codex_home.join("config.toml");
    let config = match fs::read_to_string(&config_path) {
        Ok(text) => match text.parse::<toml_edit::DocumentMut>() {
            Ok(document) => Some(document),
            Err(error) => {
                files.push(SourceFile {
                    agent: Agent::Codex,
                    scope: Scope::UserConfig,
                    path: config_path.clone(),
                    exists: true,
                    hooks: 0,
                    error: Some(error.to_string()),
                    disable_all_hooks: false,
                });
                None
            }
        },
        Err(_) => None,
    };
    let states = config.as_ref().map(codex_states).unwrap_or_default();
    let feature = config.as_ref().and_then(|document| {
        document
            .get("features")
            .and_then(|features| features.get("hooks"))
            .and_then(|value| value.as_bool())
    });
    for (scope, path) in codex_files(paths) {
        let mut source = SourceFile {
            agent: Agent::Codex,
            scope,
            path: path.clone(),
            exists: path.exists(),
            hooks: 0,
            error: None,
            disable_all_hooks: false,
        };
        match read_json(&path) {
            Ok(Some(root)) => {
                let before = hooks.len();
                collect_json_hooks(&root, Agent::Codex, scope, &path, None, hooks);
                let key_path = paths.codex_state_key_path(&path);
                for hook in hooks.iter_mut().skip(before) {
                    apply_codex_state(hook, &key_path, &states);
                }
                source.hooks = hooks.len() - before;
            }
            Ok(None) => {}
            Err(error) => source.error = Some(format!("{error:#}")),
        }
        files.push(source);
    }
    // `[hooks.<Event>]` tables inside config.toml itself.
    if let Some(document) = &config
        && let Some(table) = document.get("hooks").and_then(|item| item.as_table_like())
    {
        let root = toml_hooks_as_json(table);
        let before = hooks.len();
        collect_json_hooks(&root, Agent::Codex, Scope::UserConfig, &config_path, None, hooks);
        let key_path = paths.codex_state_key_path(&config_path);
        for hook in hooks.iter_mut().skip(before) {
            hook.read_only = true;
            apply_codex_state(hook, &key_path, &states);
        }
        if hooks.len() > before {
            files.push(SourceFile {
                agent: Agent::Codex,
                scope: Scope::UserConfig,
                path: config_path,
                exists: true,
                hooks: hooks.len() - before,
                error: None,
                disable_all_hooks: false,
            });
        }
    }
    feature
}

fn codex_files(paths: &AgentPaths) -> Vec<(Scope, PathBuf)> {
    let mut files = vec![(Scope::User, paths.codex_home.join("hooks.json"))];
    if let Some(project) = &paths.project {
        files.push((Scope::Project, project.join(".codex/hooks.json")));
    }
    files
}

fn codex_file_for(paths: &AgentPaths, scope: Scope) -> anyhow::Result<PathBuf> {
    codex_files(paths)
        .into_iter()
        .find(|(candidate, _)| *candidate == scope)
        .map(|(_, path)| path)
        .with_context(|| match scope {
            Scope::Project => "the project scope needs a project folder (--project)".to_string(),
            other => format!("Codex has no {} hooks file (use user or project)", other.as_str()),
        })
}

#[derive(Clone, Debug, Default, PartialEq)]
struct CodexState {
    enabled: Option<bool>,
    trusted_hash: Option<String>,
}

fn codex_states(document: &toml_edit::DocumentMut) -> HashMap<String, CodexState> {
    let mut states = HashMap::new();
    let Some(table) = document
        .get("hooks")
        .and_then(|hooks| hooks.get("state"))
        .and_then(|state| state.as_table_like())
    else {
        return states;
    };
    for (key, item) in table.iter() {
        let Some(entry) = item.as_table_like() else { continue };
        states.insert(
            key.to_owned(),
            CodexState {
                enabled: entry.get("enabled").and_then(|value| value.as_bool()),
                trusted_hash: entry
                    .get("trusted_hash")
                    .and_then(|value| value.as_str())
                    .map(str::to_owned),
            },
        );
    }
    states
}

fn apply_codex_state(hook: &mut HookEntry, key_path: &Path, states: &HashMap<String, CodexState>) {
    let Ok(label) = cmux_tui_hooks::codex_hook_state_label(&hook.event) else {
        hook.trust = Some("unsupported");
        return;
    };
    let key =
        format!("{}:{label}:{}:{}", key_path.display(), hook.location.group, hook.location.handler);
    let state = states.get(&key);
    hook.enabled = state.and_then(|state| state.enabled) != Some(false);
    let current = codex_hash(hook);
    hook.trust = Some(match state.and_then(|state| state.trusted_hash.as_deref()) {
        Some(trusted) if Some(trusted) == current.as_deref() => "trusted",
        Some(_) => "modified",
        None => "untrusted",
    });
    hook.state_key = Some(key);
}

fn codex_hash(hook: &HookEntry) -> Option<String> {
    if hook.kind != "command" {
        return None;
    }
    let label = cmux_tui_hooks::codex_hook_state_label(&hook.event).ok()?;
    Some(cmux_tui_hooks::codex_hook_trust_hash(
        label,
        hook.matcher.as_deref(),
        &hook.command,
        hook.timeout,
        hook.asynchronous,
        hook.status_message.as_deref(),
        hook.additional_context_limit,
    ))
}

fn toml_hooks_as_json(table: &dyn toml_edit::TableLike) -> OJson {
    fn item_json(item: &toml_edit::Item) -> OJson {
        match item {
            toml_edit::Item::Value(value) => value_json(value),
            toml_edit::Item::Table(table) => OJson::Object(
                table.iter().map(|(key, item)| (key.to_owned(), item_json(item))).collect(),
            ),
            toml_edit::Item::ArrayOfTables(tables) => OJson::Array(
                tables
                    .iter()
                    .map(|table| {
                        OJson::Object(
                            table
                                .iter()
                                .map(|(key, item)| (key.to_owned(), item_json(item)))
                                .collect(),
                        )
                    })
                    .collect(),
            ),
            toml_edit::Item::None => OJson::Null,
        }
    }
    fn value_json(value: &toml_edit::Value) -> OJson {
        match value {
            toml_edit::Value::String(text) => OJson::String(text.value().clone()),
            toml_edit::Value::Integer(number) => OJson::Number((*number.value()).into()),
            toml_edit::Value::Float(number) => serde_json::Number::from_f64(*number.value())
                .map(OJson::Number)
                .unwrap_or(OJson::Null),
            toml_edit::Value::Boolean(flag) => OJson::Bool(*flag.value()),
            toml_edit::Value::Datetime(when) => OJson::String(when.value().to_string()),
            toml_edit::Value::Array(items) => OJson::Array(items.iter().map(value_json).collect()),
            toml_edit::Value::InlineTable(table) => OJson::Object(
                table.iter().map(|(key, value)| (key.to_owned(), value_json(value))).collect(),
            ),
        }
    }
    let mut events = IndexMap::new();
    for (key, item) in table.iter() {
        if key == "state" {
            continue;
        }
        events.insert(key.to_owned(), item_json(item));
    }
    let mut root = IndexMap::new();
    root.insert("hooks".to_owned(), OJson::Object(events));
    OJson::Object(root)
}

fn collect_json_hooks(
    root: &OJson,
    agent: Agent,
    scope: Scope,
    path: &Path,
    plugin: Option<&str>,
    hooks: &mut Vec<HookEntry>,
) {
    let Some(hooks_val) = root.get("hooks") else { return };
    collect_hooks_object(hooks_val, agent, scope, path, plugin, hooks);
}

fn collect_hooks_object(
    hooks_val: &OJson,
    agent: Agent,
    scope: Scope,
    path: &Path,
    plugin: Option<&str>,
    hooks: &mut Vec<HookEntry>,
) {
    let Some(events) = hooks_val.as_object() else { return };
    for (event, groups) in events {
        let Some(groups) = groups.as_array() else { continue };
        for (group_index, group) in groups.iter().enumerate() {
            let matcher = group.get("matcher").and_then(OJson::as_str).map(str::to_owned);
            let Some(handlers) = group.get("hooks").and_then(OJson::as_array) else { continue };
            for (handler_index, handler) in handlers.iter().enumerate() {
                let mut entry =
                    handler_entry(agent, scope, path, event, matcher.clone(), handler, plugin);
                entry.location.group = group_index;
                entry.location.handler = handler_index;
                hooks.push(entry);
            }
        }
    }
}

fn handler_entry(
    agent: Agent,
    scope: Scope,
    path: &Path,
    event: &str,
    matcher: Option<String>,
    handler: &OJson,
    plugin: Option<&str>,
) -> HookEntry {
    let kind = handler.get("type").and_then(OJson::as_str).unwrap_or("command").to_owned();
    let command = ["command", "prompt", "url", "tool"]
        .iter()
        .find_map(|key| handler.get(key).and_then(OJson::as_str))
        .unwrap_or_default()
        .to_owned();
    let cmux = is_cmux_command(&command);
    let owner = if plugin.is_some() {
        Owner::Plugin
    } else if cmux {
        Owner::Cmux
    } else {
        Owner::User
    };
    HookEntry {
        id: String::new(),
        agent,
        scope,
        file: path.to_path_buf(),
        event: event.to_owned(),
        matcher: matcher.filter(|matcher| !matcher.is_empty()),
        kind,
        command,
        timeout: handler.get("timeout").and_then(OJson::as_u64),
        enabled: true,
        owner,
        read_only: owner != Owner::User,
        trust: None,
        state_key: None,
        plugin: plugin.map(str::to_owned),
        asynchronous: handler.get("async").and_then(OJson::as_bool).unwrap_or(false),
        status_message: handler.get("statusMessage").and_then(OJson::as_str).map(str::to_owned),
        additional_context_limit: handler.get("additionalContextLimit").and_then(OJson::as_u64),
        location: Location::default(),
    }
}

fn identity_digest(hook: &HookEntry) -> [u8; 5] {
    let mut hasher = sha2::Sha256::new();
    let file_str = hook.file.to_string_lossy();
    for part in [
        hook.agent.as_str(),
        hook.scope.as_str(),
        file_str.as_ref(),
        &hook.event,
        hook.matcher.as_deref().unwrap_or(""),
        &hook.kind,
        &hook.command,
    ] {
        hasher.update(part.as_bytes());
        hasher.update([0]);
    }
    let digest = hasher.finalize();
    let mut prefix = [0u8; 5];
    if let Some(src) = digest.get(..5) {
        prefix.copy_from_slice(src);
    }
    prefix
}

fn assign_ids(hooks: &mut [HookEntry]) {
    use std::fmt::Write as _;
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut seen: HashMap<(&'static str, [u8; 5]), usize> = HashMap::with_capacity(hooks.len());
    for hook in hooks.iter_mut() {
        let digest = identity_digest(hook);
        let agent_str = hook.agent.as_str();
        let count = seen.entry((agent_str, digest)).or_default();
        let mut id = String::with_capacity(agent_str.len().saturating_add(16));
        id.push_str(agent_str);
        id.push('-');
        for byte in digest {
            id.push(HEX.get(usize::from(byte >> 4)).copied().unwrap_or(b'0') as char);
            id.push(HEX.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0') as char);
        }
        if *count > 0 {
            let _ = write!(id, "-{}", *count);
        }
        hook.id = id;
        *count = count.saturating_add(1);
    }
}

#[cfg(test)]
#[path = "../hooks_tests.rs"]
mod tests;
