//! The autocompact a `claude` started in a cmux terminal gets (moved out of the retired acpmux
//! `terminal_autocompact.rs` and `harness_limits.rs`).
//!
//! - The chat profile's value: the last `--autocompact` in the command line of the person's
//!   default Claude harness profile ([`chat_value`]). It replaces a launcher's own draw
//!   (`sr2 claude` prepends 380k-420k) or goes first.
//! - Else the window the cmux settings name (`agents.claudeAutocompactWindow`,
//!   [`settings_window`]), as `CLAUDE_CODE_AUTO_COMPACT_WINDOW`.
//!
//! Neither applies when the person chose one: an `--autocompact` they typed, their
//! `CLAUDE_CODE_AUTO_COMPACT_WINDOW` or `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE`, or `autoCompactWindow`
//! (or those env keys) in Claude Code's own settings ([`choice_unset`]).
//!
//! The profile is found the way the agent chats found it: `defaultHarness` in the legacy agent
//! home's `config.json` (else `claude`), then the first of the managed harness folder, the
//! person's harness folder, cmux-next.json `agents.harnesses` and `config.json` `harnesses` that
//! names that id.

use std::path::{Path, PathBuf};

use serde_json::Value;

const WINDOW_ENV: &str = "CLAUDE_CODE_AUTO_COMPACT_WINDOW";
const PCT_ENV: &str = "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE";
const SETTING_WINDOW: &str = "agents.claudeAutocompactWindow";

/// What a terminal launch does with its `--autocompact`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Edit {
    /// Its arguments stay as given.
    Keep,
    /// The chat's value goes first.
    Prepend(String),
    /// A launcher's draw at this index becomes the chat's value.
    Replace(usize, String),
}

/// The `--autocompact` edit and the extra environment for a terminal `claude` started with
/// `args` in `cwd`.
pub(crate) fn plan(
    args: &[String],
    cwd: &Path,
    getenv: impl Fn(&str) -> Option<String>,
) -> (Edit, Option<(&'static str, String)>) {
    let edit = edit(args, cwd, &getenv, chat_value(&getenv).as_deref());
    let window = match edit {
        Edit::Keep => settings_window()
            .filter(|_| choice_unset(args, cwd, &getenv))
            .map(|window| (WINDOW_ENV, window)),
        Edit::Prepend(_) | Edit::Replace(..) => None,
    };
    (edit, window)
}

/// How `args` change so the launch compacts where the person's agent chats do.
fn edit(
    args: &[String],
    cwd: &Path,
    getenv: impl Fn(&str) -> Option<String>,
    chat: Option<&str>,
) -> Edit {
    let Some(chat) = chat else { return Edit::Keep };
    let draw = launcher_draw(args, &getenv);
    let own: Vec<String> = match draw {
        Some(i) => args[..i - 1].iter().chain(&args[i + 1..]).cloned().collect(),
        None => args.to_vec(),
    };
    if !choice_unset(&own, cwd, &getenv) {
        return Edit::Keep;
    }
    match draw {
        Some(i) => Edit::Replace(i, chat.to_owned()),
        None => Edit::Prepend(chat.to_owned()),
    }
}

/// Where a launcher, not the person, put an `--autocompact` value: `sr2 claude` starts Claude
/// with `[--session-id ID] --autocompact N --settings DIR/settings.json ARGS`, where `DIR` also
/// holds the hook socket it names in `SR2_CLAUDE2_HOOK_SOCKET`. The index is the value's.
fn launcher_draw(args: &[String], getenv: impl Fn(&str) -> Option<String>) -> Option<usize> {
    let socket = getenv("SR2_CLAUDE2_HOOK_SOCKET")?;
    let dir = Path::new(&socket).parent()?;
    let start = if args.first().is_some_and(|a| a == "--session-id") { 2 } else { 0 };
    let shape = args.get(start).is_some_and(|a| a == "--autocompact")
        && args.get(start + 2).is_some_and(|a| a == "--settings")
        && args.get(start + 3).is_some_and(|p| Path::new(p).parent() == Some(dir));
    shape.then_some(start + 1)
}

/// Whether a `claude` started with `args` in `cwd` leaves its autocompact unchosen.
fn choice_unset(args: &[String], cwd: &Path, getenv: impl Fn(&str) -> Option<String>) -> bool {
    let typed =
        args.iter().any(|arg| arg == "--autocompact" || arg.starts_with("--autocompact="));
    if typed || getenv(WINDOW_ENV).is_some() || getenv(PCT_ENV).is_some() {
        return false;
    }
    let home = match getenv("CLAUDE_CONFIG_DIR").filter(|dir| !dir.is_empty()) {
        Some(dir) => PathBuf::from(dir),
        None => match getenv("HOME").filter(|home| !home.is_empty()) {
            Some(home) => Path::new(&home).join(".claude"),
            None => return false,
        },
    };
    // Its own settings, then a project's in the folder or above it.
    let project = cwd.ancestors().flat_map(|dir| {
        ["settings.json", "settings.local.json"].map(|name| dir.join(".claude").join(name))
    });
    std::iter::once(home.join("settings.json")).chain(project).all(|path| {
        let bytes = match std::fs::read(path) {
            Ok(bytes) => bytes,
            Err(error) => return error.kind() == std::io::ErrorKind::NotFound,
        };
        let Ok(settings) = serde_json::from_slice::<Value>(&bytes) else { return false };
        let env = settings.get("env");
        settings.get("autoCompactWindow").is_none_or(Value::is_null)
            && [WINDOW_ENV, PCT_ENV]
                .iter()
                .all(|key| env.and_then(|env| env.get(key)).is_none_or(Value::is_null))
    })
}

/// The window `agents.claudeAutocompactWindow` names in the cmux settings: a whole number of
/// tokens above 0.
fn settings_window() -> Option<String> {
    let doc = read_jsonc(&cmux_config::location::config_path())?;
    doc.get(SETTING_WINDOW)
        .or_else(|| doc.pointer("/agents/claudeAutocompactWindow"))
        .and_then(Value::as_u64)
        .filter(|n| *n > 0)
        .map(|n| n.to_string())
}

/// The last `--autocompact` in the command line of the person's default Claude chat profile.
fn chat_value(getenv: impl Fn(&str) -> Option<String>) -> Option<String> {
    let config = read_jsonc(&crate::nested_env::legacy_home().join("config.json"));
    let id = config
        .as_ref()
        .and_then(|config| config.get("defaultHarness"))
        .and_then(Value::as_str)
        .unwrap_or("claude")
        .to_owned();
    let argv = profile_argv(&id, &getenv).or_else(|| {
        let entry = config.as_ref()?.get("harnesses")?.get(&id)?;
        (entry.get("kind").and_then(Value::as_str) == Some("claude-stdio")).then_some(())?;
        let argv = entry.get("argv")?.as_array()?;
        Some(argv.iter().filter_map(Value::as_str).map(str::to_owned).collect())
    })?;
    last_autocompact(&argv)
}

/// The command line of profile `id` when it is a Claude Code profile (`protocol =
/// "claude-stdio"`): from `<id>.toml` in the managed or the person's harness folder, else from
/// cmux-next.json `agents.harnesses`. The first source that names `id` decides.
fn profile_argv(id: &str, getenv: impl Fn(&str) -> Option<String>) -> Option<Vec<String>> {
    let managed = if cfg!(target_os = "macos") {
        PathBuf::from("/Library/Application Support/cmux/harnesses")
    } else {
        PathBuf::from("/etc/cmux/harnesses")
    };
    let config_base = getenv("XDG_CONFIG_HOME")
        .filter(|dir| !dir.is_empty())
        .map(PathBuf::from)
        .or_else(|| getenv("HOME").map(|home| Path::new(&home).join(".config")));
    let person = config_base.map(|base| base.join(cmux_config::NEXT_DIR).join("harnesses"));
    for dir in std::iter::once(managed).chain(person) {
        let Ok(text) = std::fs::read_to_string(dir.join(format!("{id}.toml"))) else { continue };
        let Ok(file) = toml::from_str::<toml::Table>(&text) else { continue };
        let file = serde_json::to_value(file).ok()?;
        return claude_argv(&file);
    }
    let doc = read_jsonc(&cmux_config::location::config_path())?;
    claude_argv(doc.pointer("/agents/harnesses")?.get(id)?)
}

/// `command` and `args` of a profile whose `protocol` is `claude-stdio`.
fn claude_argv(profile: &Value) -> Option<Vec<String>> {
    (profile.get("protocol").and_then(Value::as_str) == Some("claude-stdio")).then_some(())?;
    let mut argv = vec![profile.get("command")?.as_str()?.to_owned()];
    if let Some(args) = profile.get("args").and_then(Value::as_array) {
        argv.extend(args.iter().filter_map(Value::as_str).map(str::to_owned));
    }
    Some(argv)
}

/// The last `--autocompact` value in `argv` (Claude Code reads the last one).
fn last_autocompact(argv: &[String]) -> Option<String> {
    let mut found = None;
    for (i, arg) in argv.iter().enumerate() {
        if arg == "--autocompact" {
            found = argv.get(i + 1).cloned();
        } else if let Some(value) = arg.strip_prefix("--autocompact=") {
            found = Some(value.to_owned());
        }
    }
    found
}

fn read_jsonc(path: &Path) -> Option<Value> {
    let text = std::fs::read_to_string(path).ok()?;
    let text = cmux_config::jsonc::strip(&text).ok()?;
    serde_json::from_str(&text).ok()
}
