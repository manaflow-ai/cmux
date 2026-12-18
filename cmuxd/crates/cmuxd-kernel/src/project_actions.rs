//! Pure local `.cmux/actions.json` discovery & parser for `project.actions.list`.

use serde_json::{Value, json};
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};

const PROJECT_FILE: &str = ".cmux/actions.json";
const MAX_FILE_BYTES: u64 = 256 * 1024;
const DEFAULT_TARGET: &str = "newTabInCurrentPane";

/// Resolve project actions for `folder` (`cmux.protocol/2` `project.actions.list`).
/// Returns `{"project_root": Option<String>, "actions": [...], "problems": [...]}`.
pub fn resolve_project_actions(folder: &Path) -> Value {
    let home = std::env::var_os("HOME")
        .or_else(|| std::env::var_os("USERPROFILE"))
        .map(PathBuf::from);
    let Some(project_root) = discover_project_root(folder, home.as_deref()) else {
        return json!({ "project_root": Value::Null, "actions": [], "problems": [] });
    };
    let root_str = project_root.display().to_string();
    let cmux_dir = project_root.join(".cmux");
    let file_path = project_root.join(PROJECT_FILE);

    if is_symlink(&cmux_dir) || is_symlink(&file_path) {
        return json!({
            "project_root": root_str,
            "actions": [],
            "problems": [{
                "source": "project",
                "path": file_path.display().to_string(),
                "message": "not read: the file or its .cmux folder is a symbolic link",
            }]
        });
    }

    let Ok(file) = fs::File::open(&file_path) else {
        return json!({ "project_root": root_str, "actions": [], "problems": [] });
    };
    let mut raw = String::new();
    if file
        .take(MAX_FILE_BYTES + 1)
        .read_to_string(&mut raw)
        .is_err()
        || raw.len() as u64 > MAX_FILE_BYTES
    {
        return json!({ "project_root": root_str, "actions": [], "problems": [] });
    }

    let stripped = strip_jsonc(&raw);
    let Ok(parsed) = serde_json::from_str::<Value>(&stripped) else {
        return json!({ "project_root": root_str, "actions": [], "problems": [] });
    };

    let mut actions = Vec::new();
    if let Some(map) = parsed.get("actions").and_then(Value::as_object) {
        let mut entries: Vec<(&String, &Value)> = map.iter().collect();
        entries.sort_by_key(|(k, _)| *k);
        for (name, spec) in entries {
            if let Some(action) = parse_action_entry(name, spec, &root_str, &file_path) {
                actions.push(action);
            }
        }
    }

    json!({
        "project_root": root_str,
        "actions": actions,
        "problems": [],
    })
}

fn discover_project_root(start: &Path, home: Option<&Path>) -> Option<PathBuf> {
    let mut cur = start.to_path_buf();
    if cur.is_file() {
        cur = cur.parent()?.to_path_buf();
    }
    loop {
        if home.is_some_and(|h| h == cur) {
            return None;
        }
        if cur.join(PROJECT_FILE).exists() {
            return Some(cur);
        }
        if cur.join(".git").exists() {
            return None;
        }
        if !cur.pop() {
            return None;
        }
    }
}

fn is_symlink(path: &Path) -> bool {
    fs::symlink_metadata(path)
        .map(|m| m.file_type().is_symlink())
        .unwrap_or(false)
}

fn parse_action_entry(name: &str, spec: &Value, root: &str, file_path: &Path) -> Option<Value> {
    let obj = spec.as_object()?;
    let kind = obj.get("type").and_then(Value::as_str).unwrap_or("command");
    let command = if kind == "agent" {
        let agent = obj.get("agent").and_then(Value::as_str)?.trim();
        if agent.is_empty() {
            return None;
        }
        match obj
            .get("args")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(args) => format!("{agent} {args}"),
            None => agent.to_string(),
        }
    } else {
        let cmd = obj.get("command").and_then(Value::as_str)?.trim();
        if cmd.is_empty() {
            return None;
        }
        cmd.to_string()
    };
    let title = obj
        .get("title")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(name);
    let target = match obj.get("target").and_then(Value::as_str) {
        Some("currentTerminal") => "currentTerminal",
        _ => DEFAULT_TARGET,
    };
    let mut out = json!({
        "name": name,
        "source": "project",
        "title": title,
        "command": command,
        "target": target,
        "cwd": root,
        "file": file_path.display().to_string(),
    });
    if let Some(map) = out.as_object_mut() {
        if let Some(tooltip) = obj
            .get("tooltip")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        {
            map.insert("tooltip".into(), json!(tooltip));
        }
        if let Some(icon) = obj.get("icon").and_then(Value::as_str) {
            map.insert("icon".into(), json!({ "type": "symbol", "name": icon }));
        }
    }
    Some(out)
}

/// Strip `//` and `/* ... */` comments plus trailing commas from JSONC text.
fn strip_jsonc(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;
    let mut in_str = false;
    let mut escaped = false;
    while i < bytes.len() {
        let b = bytes[i];
        if in_str {
            out.push(b as char);
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_str = false;
            }
            i += 1;
            continue;
        }
        if b == b'"' {
            in_str = true;
            out.push('"');
            i += 1;
        } else if b == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'/' {
            i += 2;
            while i < bytes.len() && bytes[i] != b'\n' {
                i += 1;
            }
        } else if b == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'*' {
            i += 2;
            while i + 1 < bytes.len() && !(bytes[i] == b'*' && bytes[i + 1] == b'/') {
                i += 1;
            }
            i = (i + 2).min(bytes.len());
        } else {
            out.push(b as char);
            i += 1;
        }
    }
    out
}
