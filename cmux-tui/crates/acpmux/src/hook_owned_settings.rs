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
//! `--setting-sources` already leave out `user`, or when the user settings or its own `--settings`
//! do not read as a JSON object (Claude Code would refuse the merged value the same way).
//!
//! A launcher that is not Claude Code itself (a wrapper script: `claude_cloud_auth::
//! launches_claude_itself`) may pass its own `--settings`, and Claude Code takes only the last
//! `--settings` it is given (measured on 2.1.337), so one put before the wrapper's would be lost.
//! Its argv stays as it was; instead the daemon writes the user settings without the owned
//! entries to a file and names it in the launch's env as [`USER_SETTINGS_ENV`]
//! ([`export_for_wrapper`]). A wrapper that sees it starts Claude Code with `--setting-sources`
//! minus `user` and folds that file under its own `--settings`; one that does not keeps today's
//! behaviour.

use std::path::Path;

use serde_json::{Map, Value};

/// The `--setting-sources` flag.
pub const SOURCES_FLAG: &str = "--setting-sources";
/// The env name of a launch's user settings without the owned hook entries, for a wrapper.
pub const USER_SETTINGS_ENV: &str = "ACPMUX_CLAUDE_USER_SETTINGS";
/// The folder of those files under the daemon's home.
pub const DIR: &str = "hook-owned-settings";
/// How long a written file stays after its last write: a wrapper reads it at its start.
const KEEP: std::time::Duration = std::time::Duration::from_secs(2 * 24 * 3600);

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
    let (mut pi, mut ti) = (0usize, 0usize);
    let mut star: Option<(usize, usize)> = None;
    while let Some(&tc) = t.get(ti) {
        let pc = p.get(pi).copied();
        if pc == Some('?') || (pc != Some('*') && pc == Some(tc)) {
            pi = pi.saturating_add(1);
            ti = ti.saturating_add(1);
        } else if pc == Some('*') {
            star = Some((pi, ti));
            pi = pi.saturating_add(1);
        } else if let Some((sp, st)) = star {
            pi = sp.saturating_add(1);
            ti = st.saturating_add(1);
            star = Some((sp, ti));
        } else {
            return false;
        }
    }
    p.get(pi..).unwrap_or_default().iter().all(|c| *c == '*')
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
    let Some((user, removed)) = user_without_owned(cwd, config_dir, patterns, &kept) else {
        return 0;
    };
    let flag = match crate::claude_cloud_auth::flag_settings(args, cwd) {
        Ok(flag) => flag.unwrap_or_default(),
        Err(error) => {
            tracing::warn!(%error, "hook providers: the launch's --settings does not read; its user settings keep their owned hooks");
            return 0;
        }
    };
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

/// The user settings in `config_dir` without the hook entries `patterns` own, less each value
/// the `kept` sources (project, local) of `cwd` set over them; and how many entries went. None
/// when the file does not read as a JSON object or no entry is owned.
pub fn user_without_owned(
    cwd: &Path,
    config_dir: &Path,
    patterns: &[String],
    kept: &[String],
) -> Option<(Map<String, Value>, usize)> {
    let mut user = read_object(&config_dir.join("settings.json"))?;
    let removed = without_owned(&mut user, patterns);
    if removed == 0 {
        return None;
    }
    for (source, file) in [("project", "settings.json"), ("local", "settings.local.json")] {
        if kept.iter().any(|s| s == source)
            && let Some(high) = read_object(&cwd.join(".claude").join(file))
        {
            drop_shadowed(&mut user, &high);
        }
    }
    Some((user, removed))
}

/// For a wrapper launch: writes the user settings in `config_dir` without the entries `patterns`
/// own (and without what `cwd`'s project and local settings set over them) to a file under
/// `home`, and names it in `env` as [`USER_SETTINGS_ENV`]. How many entries it left out; 0
/// writes nothing and leaves `env` as it was. The file is named by its contents, so every chat
/// with the same settings shares one, and files not written for [`KEEP`] go.
pub fn export_for_wrapper(
    env: &mut std::collections::BTreeMap<String, String>,
    home: &Path,
    cwd: &Path,
    config_dir: &Path,
    patterns: &[String],
) -> usize {
    if patterns.is_empty() {
        return 0;
    }
    let kept = ["project".to_owned(), "local".to_owned()];
    let Some((user, removed)) = user_without_owned(cwd, config_dir, patterns, &kept) else {
        return 0;
    };
    let text = Value::Object(user).to_string();
    let digest = <sha2::Sha256 as sha2::Digest>::digest(text.as_bytes());
    let name: String = digest.iter().take(12).map(|b| format!("{b:02x}")).collect();
    let dir = home.join(DIR);
    let path = dir.join(format!("{name}.json"));
    let written = crate::home_fs::create_dir_all(&dir, 0o777)
        .and_then(|()| crate::agent_login::write_private(&path, text.as_bytes()));
    if let Err(error) = written {
        tracing::warn!(path = %path.display(), %error, "hook providers: the wrapper's user settings could not be written");
        return 0;
    }
    prune(&dir, &path);
    env.insert(USER_SETTINGS_ENV.to_owned(), path.to_string_lossy().into_owned());
    removed
}

/// Removes files in `dir` other than `keep` not written for [`KEEP`].
fn prune(dir: &Path, keep: &Path) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for path in entries.filter_map(Result::ok).map(|e| e.path()) {
        let old = std::fs::metadata(&path)
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| t.elapsed().ok())
            .is_some_and(|age| age > KEEP);
        if old && path != keep && path.extension().is_some_and(|x| x == "json") {
            let _ = crate::home_fs::remove_file(&path);
        }
    }
}

/// The folder Claude Code reads user settings from for a launch with `env` over this
/// process's: `CLAUDE_CONFIG_DIR` (the launch's, else the login shell's when it may reach a
/// Claude launch, else this process's), else `~/.claude` under the launch's `HOME`.
pub fn config_dir(env: &std::collections::BTreeMap<String, String>) -> Option<std::path::PathBuf> {
    let set = |v: Option<String>| v.filter(|v| !v.is_empty());
    set(env.get("CLAUDE_CONFIG_DIR").cloned())
        .or_else(|| {
            set(crate::login_env::var("CLAUDE_CONFIG_DIR"))
                .filter(|v| crate::login_env::allowed("CLAUDE_CONFIG_DIR", v, Some("claude")))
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

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hook_owned_settings_tests.rs"]
mod tests;
