//! Owns model/config option lookup helpers and the dashboard URL formatter.

use super::*;

/// Browser URL for the dashboard, with the listener's token (a `--token`
/// value for this run, else the saved one) in the fragment: a browser never
/// sends a fragment to a server or in a Referer, so the token stays out of
/// request logs. The page moves it out of the address bar.
pub fn web_url(cfg: &crate::config::Config) -> Option<String> {
    let w = cfg.web_listener()?;
    let host = w.listen.replace("0.0.0.0", "127.0.0.1").replace("[::]", "[::1]");
    Some(match cfg.web_token_override.as_ref().or(w.token.as_ref()) {
        Some(t) => format!("http://{host}/#token={t}"),
        None => format!("http://{host}/"),
    })
}

pub use crate::config::web_url_for_session;

/// Current value of a select config option, by id.
pub fn current_option(m: &SessionMeta, id: &str) -> Option<String> {
    let opts = m.config_options.as_deref().and_then(Value::as_array)?;
    opts.iter()
        .find(|o| o.get("id").and_then(Value::as_str) == Some(id))
        .and_then(|o| o.get("currentValue").and_then(Value::as_str).map(str::to_owned))
}

/// The effort a Claude Code session (re)starts with: its Reasoning level, or
/// `ultracode` while that switch is on.
pub fn current_effort(m: &SessionMeta) -> Option<String> {
    if current_option(m, crate::claude_stdio::ULTRACODE_OPTION).as_deref() == Some("on") {
        return Some("ultracode".into());
    }
    current_option(m, "effort")
}

/// The effort a Claude Code process is spawned with (`--effort`): the one it reported, else a
/// new chat's start effort (`SessionMeta::effort_request`). Not the pool's key
/// (`pool::started_on`), whose spares start on the harness's own level.
pub fn spawn_effort(m: &SessionMeta) -> Option<String> {
    current_effort(m).or_else(|| m.effort_request.clone())
}

/// The option ids that carry thinking effort, portable name first. Antigravity (`agy acp`)
/// calls its option `thinking_level`.
pub const EFFORT_OPTION_IDS: [&str; 6] =
    ["effort", "reasoning_effort", "thinking", "reasoning", "thought_level", "thinking_level"];

/// The ACP category a harness puts its thinking-effort option in, whatever its id.
pub const THOUGHT_LEVEL_CATEGORY: &str = "thought_level";

/// The id of the option that carries thinking effort in `options` (a `configOptions`
/// list): one of [`EFFORT_OPTION_IDS`], else the first option in the `thought_level`
/// category. Leo, 2026-11-30: "and then i cant pick any reasoning levels" (Antigravity's
/// `thinking_level` matched neither before).
pub fn effort_option_id(options: &[Value]) -> Option<String> {
    let id_of = |o: &Value| o.get("id").and_then(Value::as_str).map(str::to_owned);
    EFFORT_OPTION_IDS
        .iter()
        .find_map(|cand| options.iter().filter_map(id_of).find(|id| id == cand))
        .or_else(|| {
            options
                .iter()
                .find(|o| o.get("category").and_then(Value::as_str) == Some(THOUGHT_LEVEL_CATEGORY))
                .and_then(id_of)
        })
}

/// The option id a harness uses for thinking effort, given the name a
/// client asked for. `effort` is the portable name; Codex calls it
/// `reasoning_effort`, Antigravity `thinking_level`.
pub fn resolve_config_id(m: &SessionMeta, id: &str) -> String {
    let options: &[Value] =
        m.config_options.as_deref().and_then(Value::as_array).map_or(&[], Vec::as_slice);
    if options.iter().any(|o| o.get("id").and_then(Value::as_str) == Some(id)) {
        return id.to_owned();
    }
    if matches!(id, "effort" | "thinking" | "reasoning" | "reasoning_effort")
        && let Some(found) = effort_option_id(options)
    {
        return found;
    }
    id.to_owned()
}

pub fn current_model(m: &SessionMeta) -> Option<String> {
    if let Some(r) = &m.model_request {
        return Some(r.clone());
    }
    if let Some(opts) = m.config_options.as_deref().and_then(Value::as_array) {
        for o in opts {
            if o.get("id").and_then(Value::as_str) == Some("model")
                && let Some(v) = o.get("currentValue").and_then(Value::as_str)
            {
                return Some(v.to_owned());
            }
        }
    }
    m.models
        .as_ref()
        .and_then(|x| x.get("currentModelId"))
        .and_then(Value::as_str)
        .map(str::to_owned)
}
