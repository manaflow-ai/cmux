//! Settings drift: a hook provider's `owns` patterns name the hook entries of Claude Code's user
//! settings it replaces, and the Claude Code chats this daemon starts load the user settings
//! without them (Leo, 2026-12-06: "why not put it into the product? share the servers").
//!
//! A provider serves its hooks on each chat's own control stream (`hook_providers.rs`). The
//! person's user settings (`$CLAUDE_CONFIG_DIR/settings.json`, else `~/.claude/settings.json`)
//! may still list the same guards, as one command per guard or as `"type": "http"` entries, and a
//! sync or an installer can write them back at any time. Each such entry would run beside the
//! provider on every tool call of every chat. So a launch whose user settings hold an owned entry
//! starts with `--setting-sources` minus `user` (`project,local` when it named none) and one
//! `--settings` holding the user settings without the owned entries, merged under the launch's own
//! `--settings` ([`apply`]). Nothing else about the user settings changes: Claude Code applies
//! every other key (env, permissions, model, statusLine, the hooks no provider owns) from the
//! flag as it did from the file (measured on Claude Code 2.1.337).
//!
//! Precedence stays as it was. Claude Code ranks flag settings over project and local settings,
//! and user settings under them, so a user value the project or local settings also set (a leaf
//! that is not a list) is left out ([`drop_shadowed`]); lists are joined across sources, as
//! Claude Code joins them.
//!
//! A pattern that starts with `http://` or `https://` owns the `"type": "http"` entries whose
//! `url` starts with it; any other pattern is a glob (`*` any run of characters, `?` one) over a
//! `"type": "command"` entry's whole `command`.
//!
//! A launch is left alone when no provider owns an entry of its user settings, when its
//! `--setting-sources` already leave out `user`, when the user settings or its own `--settings`
//! do not read as a JSON object (Claude Code would refuse the merged value the same way), and
//! for a launcher that is not Claude Code itself (a wrapper may pass its own `--settings`, which
//! Claude Code would take over this one: `claude_cloud_auth::launches_claude_itself`).

use std::path::Path;

use serde_json::{Map, Value};

/// The `--setting-sources` flag.
pub const SOURCES_FLAG: &str = "--setting-sources";

/// Whether `patterns` own the hook `entry` (one item of a matcher group's `hooks` list).
pub fn owns_entry(patterns: &[String], entry: &Value) -> bool {
    let kind = entry.get("type").and_then(Value::as_str).unwrap_or("command");
    patterns.iter().any(|pattern| {
        if pattern.starts_with("http://") || pattern.starts_with("https://") {
            kind == "http"
                && entry.get("url").and_then(Value::as_str).is_some_and(|u| u.starts_with(pattern))
        } else {
            kind == "command"
                && entry.get("command").and_then(Value::as_str).is_some_and(|c| glob(pattern, c))
        }
    })
}

/// Whether `text` matches the whole of `pattern` (`*` any run of characters, `?` one).
pub fn glob(pattern: &str, text: &str) -> bool {
    let p: Vec<char> = pattern.chars().collect();
    let t: Vec<char> = text.chars().collect();
    let (mut pi, mut ti) = (0, 0);
    let mut star: Option<(usize, usize)> = None;
    while ti < t.len() {
        if pi < p.len() && (p[pi] == '?' || (p[pi] != '*' && p[pi] == t[ti])) {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star = Some((pi, ti));
            pi += 1;
        } else if let Some((sp, st)) = star {
            pi = sp + 1;
            ti = st + 1;
            star = Some((sp, st + 1));
        } else {
            return false;
        }
    }
    p[pi..].iter().all(|c| *c == '*')
}

/// Removes the hook entries `patterns` own from `settings` (Claude Code settings): a matcher
/// group left with no hooks goes, and an event left with no groups. How many entries went.
pub fn without_owned(settings: &mut Map<String, Value>, patterns: &[String]) -> usize {
    let Some(Value::Object(events)) = settings.get_mut("hooks") else { return 0 };
    let mut removed = 0;
    for groups in events.values_mut() {
        let Value::Array(groups) = groups else { continue };
        for group in groups.iter_mut() {
            let Some(Value::Array(hooks)) = group.get_mut("hooks") else { continue };
            let before = hooks.len();
            hooks.retain(|entry| !owns_entry(patterns, entry));
            removed += before - hooks.len();
        }
        groups.retain(|group| {
            group.get("hooks").and_then(Value::as_array).is_none_or(|hooks| !hooks.is_empty())
        });
    }
    if removed > 0 {
        events.retain(|_, groups| groups.as_array().is_none_or(|g| !g.is_empty()));
    }
    removed
}

/// Leaves out of `low` (user settings) each value `high` (project or local settings, which
/// Claude Code ranks over the user's) also sets, unless both are lists (joined across sources)
/// or both objects (compared key by key).
pub fn drop_shadowed(low: &mut Map<String, Value>, high: &Map<String, Value>) {
    low.retain(|key, value| match (value, high.get(key)) {
        (_, None) => true,
        (Value::Array(_), Some(Value::Array(_))) => true,
        (Value::Object(low), Some(Value::Object(high))) => {
            drop_shadowed(low, high);
            true
        }
        _ => false,
    });
}

/// `low` with `high` over it, as Claude Code merges settings sources: objects key by key, lists
/// joined without repeats, any other value `high`'s.
pub fn merge_under(mut low: Map<String, Value>, high: &Map<String, Value>) -> Map<String, Value> {
    for (key, value) in high {
        let merged = match (low.remove(key), value) {
            (Some(Value::Object(l)), Value::Object(h)) => Value::Object(merge_under(l, h)),
            (Some(Value::Array(mut l)), Value::Array(h)) => {
                for item in h {
                    if !l.contains(item) {
                        l.push(item.clone());
                    }
                }
                Value::Array(l)
            }
            (_, value) => value.clone(),
        };
        low.insert(key.clone(), merged);
    }
    low
}

/// The sources `args` (a Claude Code launch, after its program) name with their last
/// `--setting-sources` before a `--`, or None when they name none (Claude Code's default: user,
/// project and local).
pub fn sources(args: &[String]) -> Option<Vec<String>> {
    let mut last = None;
    let mut words = args.iter();
    while let Some(word) = words.next() {
        if word == "--" {
            break;
        }
        if word == SOURCES_FLAG {
            last = words.next().cloned().or(last);
        } else if let Some(value) = word.strip_prefix("--setting-sources=") {
            last = Some(value.to_owned());
        }
    }
    last.map(|v| v.split(',').map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned).collect())
}

/// `args` without any `--setting-sources` (before a `--`).
fn without_sources(args: Vec<String>) -> Vec<String> {
    let mut out = Vec::with_capacity(args.len());
    let mut words = args.into_iter();
    while let Some(word) = words.next() {
        if word == "--" {
            out.push(word);
            out.extend(words);
            break;
        }
        if word == SOURCES_FLAG {
            words.next();
        } else if !word.starts_with("--setting-sources=") {
            out.push(word);
        }
    }
    out
}

/// A JSON object file, or None when it is missing or does not read as one.
fn read_object(path: &Path) -> Option<Map<String, Value>> {
    match serde_json::from_slice(&std::fs::read(path).ok()?) {
        Ok(Value::Object(map)) => Some(map),
        _ => None,
    }
}

/// Starts the Claude Code launch `argv` (program first, in `cwd`, whose user settings are in
/// `config_dir`) without the user-settings hook entries `patterns` own: `--setting-sources`
/// minus `user` and one `--settings` with the rest of the user settings under the launch's own.
/// How many entries it left out; 0 leaves `argv` as it was (see the module doc for when).
pub fn apply(argv: &mut Vec<String>, cwd: &Path, config_dir: &Path, patterns: &[String]) -> usize {
    if patterns.is_empty() {
        return 0;
    }
    let Some((program, args)) = argv.split_first() else { return 0 };
    let kept: Vec<String> = match sources(args) {
        None => vec!["project".into(), "local".into()],
        Some(list) if list.iter().any(|s| s == "user") => {
            list.into_iter().filter(|s| s != "user").collect()
        }
        Some(_) => return 0,
    };
    let Some(mut user) = read_object(&config_dir.join("settings.json")) else { return 0 };
    let removed = without_owned(&mut user, patterns);
    if removed == 0 {
        return 0;
    }
    let flag = match crate::claude_cloud_auth::flag_settings(args, cwd) {
        Ok(flag) => flag.unwrap_or_default(),
        Err(error) => {
            tracing::warn!(%error, "hook providers: the launch's --settings does not read; its user settings keep their owned hooks");
            return 0;
        }
    };
    for (source, file) in [("project", "settings.json"), ("local", "settings.local.json")] {
        if kept.iter().any(|s| s == source)
            && let Some(high) = read_object(&cwd.join(".claude").join(file))
        {
            drop_shadowed(&mut user, &high);
        }
    }
    let settings = merge_under(user, &flag);
    let mut out = without_sources(crate::claude_cloud_auth::without_settings(args));
    let at = out.iter().position(|w| w == "--").unwrap_or(out.len());
    out.splice(
        at..at,
        [
            SOURCES_FLAG.to_owned(),
            kept.join(","),
            "--settings".to_owned(),
            Value::Object(settings).to_string(),
        ],
    );
    out.insert(0, program.clone());
    *argv = out;
    removed
}

/// The folder Claude Code reads user settings from for a launch with `env` over this
/// process's: `CLAUDE_CONFIG_DIR` (the launch's, else the login shell's when it may reach a
/// Claude launch, else this process's), else `~/.claude` under the launch's `HOME`.
pub fn config_dir(env: &std::collections::BTreeMap<String, String>) -> Option<std::path::PathBuf> {
    let set = |v: Option<String>| v.filter(|v| !v.is_empty());
    set(env.get("CLAUDE_CONFIG_DIR").cloned())
        .or_else(|| {
            set(crate::login_env::var("CLAUDE_CONFIG_DIR")).filter(|v| {
                crate::login_env::allowed("CLAUDE_CONFIG_DIR", v, Some("claude"))
            })
        })
        .or_else(|| set(std::env::var("CLAUDE_CONFIG_DIR").ok()))
        .map(std::path::PathBuf::from)
        .or_else(|| {
            set(env.get("HOME").cloned())
                .map(std::path::PathBuf::from)
                .or_else(dirs::home_dir)
                .map(|h| h.join(".claude"))
        })
}

#[cfg(test)]
#[path = "hook_owned_settings_tests.rs"]
mod tests;
