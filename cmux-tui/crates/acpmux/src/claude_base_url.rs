//! The `ANTHROPIC_BASE_URL` a Claude Code launch will use. Claude Code applies a settings file's
//! `env` over its process env, so a base URL named only in `settings.json` is still the one its
//! requests go to. The launch's routing checks (`agent/command.rs`: whether a request goes through a
//! gateway, and which one) read this, not the launch env alone, so a route named in settings is
//! treated the same as the same route named in the env.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

/// The base URL a settings file names for a Claude Code launched with `env` in `cwd`: the managed
/// settings, the folder's `.claude/settings.local.json` and `.claude/settings.json`, then the
/// Claude home's `settings.json` (`CLAUDE_CONFIG_DIR`, else `~/.claude`), the first that names one.
pub fn from_settings(env: &BTreeMap<String, String>, cwd: &Path) -> Option<String> {
    let managed = if cfg!(target_os = "macos") {
        "/Library/Application Support/ClaudeCode/managed-settings.json"
    } else {
        "/etc/claude-code/managed-settings.json"
    };
    let home = crate::harness_config::config_dir("CLAUDE_CONFIG_DIR", ".claude", &[env]);
    let mut files = vec![PathBuf::from(managed)];
    files.push(cwd.join(".claude").join("settings.local.json"));
    files.push(cwd.join(".claude").join("settings.json"));
    files.extend(home.map(|h| h.join("settings.json")));
    files.iter().find_map(|file| in_settings(&std::fs::read(file).ok()?))
}

/// `env.ANTHROPIC_BASE_URL` in a settings file's bytes, when it is a non-empty string.
fn in_settings(bytes: &[u8]) -> Option<String> {
    let json: serde_json::Value = serde_json::from_slice(bytes).ok()?;
    let url = json.get("env")?.get("ANTHROPIC_BASE_URL")?.as_str()?.trim();
    (!url.is_empty()).then(|| url.to_owned())
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "claude_base_url_tests.rs"]
mod tests;
