//! A harness's autocompact window as its argv, env and settings name it, for `usage_stats.rs`
//! (`usageStats.autocompact`, `autocompactCap`) and for acpmux's own Claude window
//! ([`claude_autocompact_unset`]).

use super::*;

/// The executable the harness runs, by file name (`claude`, `claude-sr2`, `codex-acp`).
pub fn launcher(argv: &[String]) -> Option<String> {
    let program = argv.first()?;
    let name = Path::new(program).file_name()?.to_string_lossy().into_owned();
    (!name.is_empty()).then_some(name)
}

/// Whether nothing the person set decides a Claude Code session's autocompact window: no
/// `--autocompact` in its argv, no `CLAUDE_CODE_AUTO_COMPACT_WINDOW` in its env, and no settings
/// file (its own settings.json, a project's `.claude/settings.json` or `settings.local.json` in
/// its folder or above) that names `autoCompactWindow` or that key in its `env`. acpmux then
/// starts it with its own window when the settings name one
/// (`harness_limits::claude_autocompact_window`). False when its argv is not this daemon's, or
/// settings.json cannot be read.
///
/// `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` names no window ([`autocompact`]), so it leaves the window
/// unset.
pub fn claude_autocompact_unset(source: &Source) -> bool {
    const KEYS: [&str; 1] = ["CLAUDE_CODE_AUTO_COMPACT_WINDOW"];
    let Some(argv) = source.argv.as_deref() else { return false };
    let env = |k: &str| source.env.get(k).cloned().or_else(|| std::env::var(k).ok());
    if flag(argv, "--autocompact").is_some() || KEYS.iter().any(|k| env(k).is_some()) {
        return false;
    }
    let Some(home) = source.home() else { return false };
    // Its own settings, then a project's in the chat's folder or above it.
    let project = source.cwd.ancestors().flat_map(|d| {
        ["settings.json", "settings.local.json"].map(|name| d.join(".claude").join(name))
    });
    std::iter::once(home.join("settings.json")).chain(project).all(|path| {
        let settings = match std::fs::read(path) {
            Ok(bytes) => bytes,
            Err(e) => return e.kind() == std::io::ErrorKind::NotFound,
        };
        let Ok(settings) = serde_json::from_slice::<Value>(&settings) else { return false };
        field(&settings, "autoCompactWindow").is_null()
            && KEYS.iter().all(|k| field(field(&settings, "env"), k).is_null())
    })
}

/// Whether the harness's autocompact is capped, and at how many tokens when that is known.
/// Claude Code: `--autocompact N`, else `CLAUDE_CODE_AUTO_COMPACT_WINDOW`, else
/// `autoCompactWindow` in its settings.json. Codex: `-c model_auto_compact_token_limit=N`, else
/// that key in its config.toml. Unknown when its argv is not this daemon's, or a value or file that would
/// decide it cannot be read; `auto` and an absent setting are no cap.
///
/// `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` is no cap. Claude Code 2.1.353 on `opus[1m]`, asked
/// `get_context_usage` (its `/context`) with it at 10, 40, 50 and 90, answered `maxTokens`
/// 1000000, `autoCompactThreshold` 967000 and `autocompactSource` `model-default` each time, as
/// with nothing set; `--autocompact`, `CLAUDE_CODE_AUTO_COMPACT_WINDOW` and `autoCompactWindow` at
/// 400000 each answered 400000. acpmux read 40 as a 400K cap, and a chat's ring read "/ 400K" of
/// a 1M model until its first `/context` answer (cmux feedback: "the chat view still caps the
/// context window at 400K").
pub fn autocompact(source: &Source) -> (Autocompact, Option<u64>) {
    let capped =
        |n: Option<u64>| n.map_or((Autocompact::Unknown, None), |n| (Autocompact::Capped, Some(n)));
    let value = |text: &str| match text.trim().trim_matches('"') {
        t if t.eq_ignore_ascii_case("auto") => (Autocompact::Uncapped, None),
        t => capped(tokens(t)),
    };
    let Some(argv) = source.argv.as_deref() else { return (Autocompact::Unknown, None) };
    let env = |k: &str| source.env.get(k).cloned().or_else(|| std::env::var(k).ok());
    // A file the harness reads at start: absent is no setting; unreadable is unknown.
    let read = |name: &str| match source.home().map(|h| std::fs::read(h.join(name))) {
        Some(Ok(bytes)) => Ok(Some(bytes)),
        Some(Err(e)) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        _ => Err(()),
    };
    match source.family.as_str() {
        "claude" => {
            if let Some(v) = flag(argv, "--autocompact") {
                return value(&v);
            }
            if let Some(v) = env("CLAUDE_CODE_AUTO_COMPACT_WINDOW") {
                return value(&v);
            }
            let Ok(settings) = read("settings.json") else { return (Autocompact::Unknown, None) };
            let Some(settings) = settings else { return (Autocompact::Uncapped, None) };
            let Ok(settings) = serde_json::from_slice::<Value>(&settings) else {
                return (Autocompact::Unknown, None);
            };
            match field(&settings, "autoCompactWindow") {
                Value::Null => (Autocompact::Uncapped, None),
                Value::Number(n) => capped(n.as_u64()),
                Value::String(s) => value(s),
                _ => (Autocompact::Unknown, None),
            }
        }
        "codex" => {
            const KEY: &str = "model_auto_compact_token_limit";
            let from_argv = argv.windows(2).rev().find_map(|w| {
                let [flag, value] = w else { return None };
                let value = (flag == "-c" || flag == "--config").then_some(value)?;
                let (key, value) = value.split_once('=')?;
                (key.trim() == KEY).then(|| value.trim().to_owned())
            });
            if let Some(v) = from_argv {
                return capped(tokens(&v));
            }
            let Ok(config) = read("config.toml") else { return (Autocompact::Unknown, None) };
            let Some(config) = config else { return (Autocompact::Uncapped, None) };
            let Ok(config) = String::from_utf8(config) else { return (Autocompact::Unknown, None) };
            // Top-level keys only: the first `[table]` ends them.
            let set =
                config.lines().take_while(|l| !l.trim_start().starts_with('[')).find_map(|l| {
                    let (key, value) = l.split_once('=')?;
                    (key.trim() == KEY).then(|| value.split('#').next().unwrap_or("").to_owned())
                });
            set.map_or((Autocompact::Uncapped, None), |v| capped(tokens(&v)))
        }
        _ => (Autocompact::Unknown, None),
    }
}

/// The value of `--name V` or `--name=V`, the last one given.
pub(super) fn flag(argv: &[String], name: &str) -> Option<String> {
    let mut found = None;
    for (i, arg) in argv.iter().enumerate() {
        if arg == name {
            found = argv.get(i.saturating_add(1)).cloned();
        } else if let Some(v) = arg.strip_prefix(name).and_then(|r| r.strip_prefix('=')) {
            found = Some(v.to_owned());
        }
    }
    found
}

/// A token count as the harnesses take one: `200000`, `200k`, `1M`, `1_000_000`; `auto` and
/// anything else is None.
pub(super) fn tokens(text: &str) -> Option<u64> {
    let t = text.trim().trim_matches('"').replace('_', "").to_ascii_lowercase();
    let (digits, scale) = match t.strip_suffix('k') {
        Some(d) => (d, 1_000.0),
        None => t.strip_suffix('m').map_or((t.as_str(), 1.0), |d| (d, 1_000_000.0)),
    };
    let n = digits.trim().parse::<f64>().ok().filter(|n| n.is_finite() && *n > 0.0)?;
    Some(whole_tokens(n * scale))
}

/// A token count from a computed one: its whole part, saturating at the ends.
#[allow(
    clippy::cast_possible_truncation,
    reason = "f64 to u64 `as` drops the fraction and saturates; a token count wants just that"
)]
fn whole_tokens(n: f64) -> u64 {
    n as u64
}
