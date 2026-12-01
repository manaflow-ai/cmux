//! The Claude Code plugin that gives every Claude in a cmux-tui pane the
//! session's hooks, however it was started.
//!
//! The `claude` shim only covers a Claude found on PATH. Launchers that run
//! Claude by its full path with their own config directory and `--settings`
//! (`sr2 claude`, version managers, a login shell that puts `~/.local/bin`
//! back in front, a typed full path) skip it. Claude Code 2.1 loads every
//! plugin folder named in `CLAUDE_CODE_PLUGIN_DIRS` for any config directory
//! and beside any `--settings`, and launchers keep the environment. So each
//! build writes a plugin (`.claude-plugin/plugin.json`, `hooks/hooks.json`)
//! into its own folder and the daemon adds that folder to the pane's
//! `CLAUDE_CODE_PLUGIN_DIRS`, after any folders the daemon inherited.
//!
//! The plugin's hooks are the installed ones marked as the plugin copy, which
//! stands down when the installed copy also runs (cmux-tui-hook
//! plugin_copy.rs), plus the `SessionStart` session context. The shim's
//! wrapper drops the plugin from the folders it passes on, because its own
//! `--settings` carries the same hooks.
//!
//! An organization policy with `disableSideloadFlags` makes Claude Code
//! refuse to start while `CLAUDE_CODE_PLUGIN_DIRS` names a folder, so the
//! daemon adds none when this machine's managed settings set it.

use std::ffi::{OsStr, OsString};
use std::fs;
use std::io::Read as _;
use std::path::{Path, PathBuf};

use anyhow::Context as _;
use serde_json::{Value, json};

use crate::agent_hook_install;

const CLAUDE_PLUGIN_DIRS_ENV: &str = "CLAUDE_CODE_PLUGIN_DIRS";
const PLUGIN_NAME: &str = "cmux-tui";
const MANIFEST: &str = ".claude-plugin/plugin.json";

/// The variable Claude Code reads plugin folders from (`:`-separated,
/// absolute paths only).
pub(crate) const PLUGIN_DIRS_ENV: &str = CLAUDE_PLUGIN_DIRS_ENV;
/// The folder a build writes its plugin into, inside its build folder.
pub(crate) const PLUGIN_FOLDER: &str = "claude-plugin";

fn without_cmux_tui_plugins(value: &OsStr) -> Option<OsString> {
    let kept: Vec<_> = std::env::split_paths(value)
        .filter(|folder| !folder.as_os_str().is_empty() && !is_cmux_tui_plugin(folder))
        .collect();
    if kept.is_empty() {
        return None;
    }
    std::env::join_paths(kept).ok()
}

fn is_cmux_tui_plugin(folder: &Path) -> bool {
    let builds = folder.parent().and_then(Path::parent);
    let named = |path: Option<&Path>, name: &str| {
        path.and_then(Path::file_name).is_some_and(|file| file == name)
    };
    if named(Some(folder), PLUGIN_FOLDER)
        && named(builds, "builds")
        && named(builds.and_then(Path::parent), "cmux-tui")
    {
        return true;
    }
    let mut data = Vec::new();
    let read = fs::File::open(folder.join(MANIFEST))
        .and_then(|file| file.take(MAX_FILE_BYTES).read_to_end(&mut data));
    read.is_ok()
        && serde_json::from_slice::<Value>(&data).is_ok_and(|manifest| {
            manifest.get("name").and_then(Value::as_str) == Some(PLUGIN_NAME)
        })
}
const HOOKS: &str = "hooks/hooks.json";
/// The policy key that makes Claude Code refuse plugin folders from the
/// environment.
const SIDELOAD_POLICY_KEY: &str = "disableSideloadFlags";
/// Manifests and policy files are small; anything larger is not read.
const MAX_FILE_BYTES: u64 = 4 * 1024 * 1024;

/// Writes this build's plugin into `dir` (files rewritten only when their
/// content changed): hooks that run `helper` and the session context that
/// runs `executable`.
pub(crate) fn install(dir: &Path, executable: &Path, helper: &Path) -> anyhow::Result<()> {
    let manifest = json!({
        "name": PLUGIN_NAME,
        "version": env!("CARGO_PKG_VERSION"),
        "description": "cmux-tui session hooks for Claude Code in a cmux-tui terminal",
    });
    let mut hooks = agent_hook_install::claude_plugin_hook_settings(helper)?;
    let context = json!({"hooks": [{
        "type": "command",
        "command": crate::agent_session_context::hook_command(executable)?,
        "timeout": 10,
    }]});
    hooks
        .get_mut("hooks")
        .and_then(Value::as_object_mut)
        .context("plugin hooks missing")?
        .entry("SessionStart")
        .or_insert_with(|| Value::Array(Vec::new()))
        .as_array_mut()
        .context("SessionStart hooks are not a list")?
        .push(context);
    write_if_changed(&dir.join(MANIFEST), &serde_json::to_vec_pretty(&manifest)?)?;
    write_if_changed(&dir.join(HOOKS), &serde_json::to_vec_pretty(&Value::Object(hooks))?)?;
    Ok(())
}

fn write_if_changed(path: &Path, data: &[u8]) -> anyhow::Result<()> {
    if fs::read(path).is_ok_and(|existing| existing == data) {
        return Ok(());
    }
    agent_hook_install::replace_rewritable_file(path, data, Some(0o644))
}

/// The pane's `CLAUDE_CODE_PLUGIN_DIRS`: the `inherited` folders except other
/// cmux-tui plugins (a daemon started inside another build's pane), then
/// `dir`. `None` when a folder cannot be joined (it holds a `:`).
pub(crate) fn pane_plugin_dirs(inherited: Option<&OsStr>, dir: &Path) -> Option<OsString> {
    let kept: Vec<PathBuf> = inherited
        .map(|value| {
            std::env::split_paths(value)
                .filter(|folder| {
                    !folder.as_os_str().is_empty() && folder != dir && !is_cmux_tui_plugin(folder)
                })
                .collect()
        })
        .unwrap_or_default();
    std::env::join_paths(kept.into_iter().chain(std::iter::once(dir.to_path_buf()))).ok()
}

/// `value` without cmux-tui plugin folders, for a launch whose hooks travel
/// another way; `None` when nothing is left.
pub(crate) fn without_cmux_plugins(value: &OsStr) -> Option<OsString> {
    without_cmux_tui_plugins(value)
}

fn read_small(path: &Path) -> Option<Vec<u8>> {
    let mut data = Vec::new();
    fs::File::open(path).ok()?.take(MAX_FILE_BYTES).read_to_end(&mut data).ok()?;
    Some(data)
}

/// The places Claude Code reads policy from on this machine, for
/// [`sideloading_disabled`]: managed settings (and their `.d` drop-ins),
/// macOS managed preferences, and the cached remote settings of the
/// daemon's config directory.
pub(crate) fn policy_files(home: Option<&Path>, config_dir: Option<&Path>) -> Vec<PathBuf> {
    let managed = if cfg!(target_os = "macos") {
        PathBuf::from("/Library/Application Support/ClaudeCode")
    } else {
        PathBuf::from("/etc/claude-code")
    };
    let mut files = vec![managed.join("managed-settings.json")];
    if let Ok(entries) = fs::read_dir(managed.join("managed-settings.d")) {
        let mut dropins: Vec<PathBuf> = entries.flatten().map(|entry| entry.path()).collect();
        dropins.sort();
        files.extend(dropins);
    }
    if cfg!(target_os = "macos") {
        let preferences = Path::new("/Library/Managed Preferences");
        files.push(preferences.join("com.anthropic.claudecode.plist"));
        if let Some(user) = std::env::var_os("USER").filter(|user| !user.is_empty()) {
            files.push(preferences.join(user).join("com.anthropic.claudecode.plist"));
        }
    }
    let config =
        config_dir.map(Path::to_path_buf).or_else(|| home.map(|home| home.join(".claude")));
    if let Some(config) = config {
        files.push(config.join("remote-settings.json"));
    }
    files
}

/// Whether any of `files` turns on `disableSideloadFlags`. A JSON file
/// counts when the key is `true` anywhere in it; any other file (a property
/// list) counts when it names the key at all, so a policy is never missed.
pub(crate) fn sideloading_disabled(files: &[PathBuf]) -> bool {
    files.iter().filter_map(|file| read_small(file)).any(|data| {
        match serde_json::from_slice::<Value>(&data) {
            Ok(value) => names_policy(&value),
            Err(_) => data
                .windows(SIDELOAD_POLICY_KEY.len())
                .any(|window| window == SIDELOAD_POLICY_KEY.as_bytes()),
        }
    })
}

fn names_policy(value: &Value) -> bool {
    match value {
        Value::Object(map) => map.iter().any(|(key, value)| {
            (key == SIDELOAD_POLICY_KEY && value == &Value::Bool(true)) || names_policy(value)
        }),
        Value::Array(items) => items.iter().any(names_policy),
        _ => false,
    }
}

#[cfg(test)]
#[path = "claude_plugin_tests.rs"]
mod tests;
