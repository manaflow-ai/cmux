//! Kiro CLI V3 global hooks (`~/.kiro/hooks/cmux.json` or `$KIRO_HOME/hooks/cmux.json`).
//!
//! Kiro CLI V3 loads global hooks for every agent from `~/.kiro/hooks/*.json`
//! using the `{"version": "v1", "hooks": [...]}` schema with PascalCase triggers
//! (`SessionStart`, `UserPromptSubmit`, `Stop`, `SessionEnd`). Unlike Claude or
//! Codex, Kiro CLI V3 adds a successful `SessionStart`/`UserPromptSubmit` hook's
//! stdout to model context and parses a `Stop` hook's stdout as a continuation
//! decision, so lifecycle hooks redirect all output to `/dev/null` and exit 0.

use std::fs;
use std::io;
use std::path::Path;

use anyhow::Context as _;
use serde_json::{Map, Value, json};

use super::message_hooks::silent_hook_command;
use super::{atomic_write, is_owned_command, read_json_object};

const CLASSIC_GLOBAL_MARKER: &str = "cmux-kiro-global-hook";
const CLASSIC_GLOBAL_MARKER_NEEDLE: &str = ": cmux-kiro-global-hook;";
const OWNERSHIP_ENTRY_NAME: &str = "cmux-ownership";

const KIRO_GLOBAL_HOOKS: &[(&str, &str)] = &[
    ("cmux-session-start", "SessionStart"),
    ("cmux-prompt-submit", "UserPromptSubmit"),
    ("cmux-stop", "Stop"),
    ("cmux-session-end", "SessionEnd"),
];

fn ownership_entry(timeout: u64) -> Value {
    json!({
        "name": OWNERSHIP_ENTRY_NAME,
        "trigger": "SessionEnd",
        "action": {
            "type": "command",
            "command": format!(": {CLASSIC_GLOBAL_MARKER}; exit 0"),
        },
        "timeout": timeout,
        "enabled": false,
    })
}

fn cmux_entries(timeout: u64) -> Vec<Value> {
    KIRO_GLOBAL_HOOKS
        .iter()
        .map(|(name, trigger)| {
            json!({
                "name": name,
                "trigger": trigger,
                "action": {
                    "type": "command",
                    "command": silent_hook_command("kiro", trigger),
                },
                "timeout": timeout,
                "enabled": true,
            })
        })
        .collect()
}

pub(super) fn is_owned_entry(entry: &Value) -> bool {
    let Some(object) = entry.as_object() else {
        return false;
    };
    let Some(action) = object.get("action").and_then(Value::as_object) else {
        return false;
    };
    if action.get("type").and_then(Value::as_str) != Some("command") {
        return false;
    }
    let Some(command) = action.get("command").and_then(Value::as_str) else {
        return false;
    };
    if is_owned_command(command) {
        return true;
    }
    if command.contains(CLASSIC_GLOBAL_MARKER_NEEDLE) {
        let name = object.get("name").and_then(Value::as_str);
        let trigger = object.get("trigger").and_then(Value::as_str);
        if name == Some(OWNERSHIP_ENTRY_NAME) {
            return trigger == Some("SessionEnd")
                && object.get("enabled").and_then(Value::as_bool) == Some(false);
        }
        return matches!(
            (name, trigger),
            (Some("cmux-session-start"), Some("SessionStart"))
                | (Some("cmux-prompt-submit"), Some("UserPromptSubmit"))
                | (Some("cmux-stop"), Some("Stop"))
                | (Some("cmux-session-end"), Some("SessionEnd"))
                | (Some("cmux-inbox-drain"), Some("UserPromptSubmit"))
                | (Some("cmux-inbox-stop"), Some("Stop"))
        );
    }
    false
}

/// True when `path` exists as a regular file and does not contain any cmux-owned
/// Kiro global hook entry (a user-created file that happened to share the name).
pub(super) fn is_unowned_existing_file(path: &Path) -> Result<bool, io::Error> {
    let bytes = match fs::read(path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(error) => return Err(error),
    };
    let Ok(value) = serde_json::from_slice::<Value>(&bytes) else {
        return Ok(false);
    };
    let Some(entries) = value.get("hooks").and_then(Value::as_array) else {
        return Ok(true);
    };
    Ok(!entries.iter().any(is_owned_entry))
}

pub(super) fn install(path: &Path, timeout: u64) -> anyhow::Result<(&'static str, bool)> {
    let existed = path.exists();
    let mut root = read_json_object(path)?;
    let before = serde_json::to_vec(&root)?;
    let foreign: Vec<Value> = if existed {
        let entries = root
            .get("hooks")
            .and_then(Value::as_array)
            .with_context(|| format!("{} exists and is not owned by cmux-tui", path.display()))?;
        anyhow::ensure!(
            entries.iter().any(is_owned_entry),
            "{} exists and is not owned by cmux-tui",
            path.display()
        );
        entries.iter().filter(|entry| !is_owned_entry(entry)).cloned().collect()
    } else {
        Vec::new()
    };

    let mut hooks = cmux_entries(timeout);
    hooks.extend(foreign);
    root.insert("version".into(), Value::String("v1".into()));
    root.insert("hooks".into(), Value::Array(hooks));

    let after = serde_json::to_vec(&root)?;
    let changed = !(existed && before == after);
    if changed {
        let mut encoded = serde_json::to_vec_pretty(&Value::Object(root))?;
        encoded.push(b'\n');
        atomic_write(path, &encoded, Some(0o600))?;
    }
    Ok(("installed", changed))
}

pub(super) fn uninstall(path: &Path, timeout: u64) -> anyhow::Result<(&'static str, bool)> {
    if !path.exists() {
        return Ok(("absent", false));
    }
    let mut root = read_json_object(path)?;
    let Some(entries) = root.get("hooks").and_then(Value::as_array) else {
        return Ok(("absent", false));
    };
    if !entries.iter().any(is_owned_entry) {
        return Ok(("absent", false));
    }
    let remaining: Vec<Value> =
        entries.iter().filter(|entry| !is_owned_entry(entry)).cloned().collect();
    let has_other_keys = root.keys().any(|key| key != "version" && key != "hooks");
    if remaining.is_empty() && !has_other_keys {
        fs::remove_file(path).with_context(|| format!("remove {}", path.display()))?;
        return Ok(("absent", true));
    }
    let mut kept = remaining;
    kept.push(ownership_entry(timeout));
    let before = serde_json::to_vec(&root)?;
    root.insert("hooks".into(), Value::Array(kept));
    let after = serde_json::to_vec(&root)?;
    let changed = before != after;
    if changed {
        let mut encoded = serde_json::to_vec_pretty(&Value::Object(root))?;
        encoded.push(b'\n');
        atomic_write(path, &encoded, Some(0o600))?;
    }
    Ok(("absent", changed))
}

pub(super) fn status(path: &Path) -> anyhow::Result<(&'static str, bool)> {
    if !path.exists() {
        return Ok(("absent", false));
    }
    let root = read_json_object(path)?;
    Ok((state_from_root(&root), false))
}

fn state_from_root(root: &Map<String, Value>) -> &'static str {
    let Some(entries) = root.get("hooks").and_then(Value::as_array) else {
        return "absent";
    };
    let expected: [(&str, &str, String); 4] = [
        ("cmux-session-start", "SessionStart", silent_hook_command("kiro", "SessionStart")),
        ("cmux-prompt-submit", "UserPromptSubmit", silent_hook_command("kiro", "UserPromptSubmit")),
        ("cmux-stop", "Stop", silent_hook_command("kiro", "Stop")),
        ("cmux-session-end", "SessionEnd", silent_hook_command("kiro", "SessionEnd")),
    ];
    let mut matched_mask = 0u8;
    let mut has_active_owned = false;
    for entry in entries {
        if entry.get("enabled").and_then(Value::as_bool) == Some(false) {
            continue;
        }
        if !has_active_owned && is_owned_entry(entry) {
            has_active_owned = true;
        }
        let Some(action) = entry.get("action").and_then(Value::as_object) else {
            continue;
        };
        if action.get("type").and_then(Value::as_str) != Some("command") {
            continue;
        }
        let Some(command) = action.get("command").and_then(Value::as_str) else {
            continue;
        };
        let Some(name) = entry.get("name").and_then(Value::as_str) else {
            continue;
        };
        let Some(trigger) = entry.get("trigger").and_then(Value::as_str) else {
            continue;
        };
        for (bit, (exp_name, exp_trigger, exp_cmd)) in expected.iter().enumerate() {
            if name == *exp_name && trigger == *exp_trigger && command == exp_cmd.as_str() {
                matched_mask |= 1u8 << bit;
            }
        }
    }
    if matched_mask == 0b1111 {
        "installed"
    } else if matched_mask != 0 || has_active_owned {
        "partial"
    } else {
        "absent"
    }
}

#[cfg(test)]
#[path = "kiro_global_tests.rs"]
mod tests;
