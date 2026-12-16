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

/// The session's current thinking effort: Claude Code's `ultracode` when on, else its
/// `effort` option, else whichever effort option the harness reports (`reasoning_effort` in
/// Codex, `thinking_level` in Antigravity, `thought_level` in Pi).
pub fn current_effort(m: &SessionMeta) -> Option<String> {
    if current_option(m, crate::claude_stdio::ULTRACODE_OPTION).as_deref() == Some("on") {
        return Some("ultracode".into());
    }
    current_option(m, "effort")
        .or_else(|| {
            let options = m.config_options.as_deref().and_then(Value::as_array)?;
            let id = effort_option_id(options)?;
            current_option(m, &id)
        })
        .or_else(|| super::meta_effort::current(m))
}

/// The effort a Claude Code process is spawned with (`--effort`): the one it reported, else a
/// new chat's start effort (`SessionMeta::effort_request`). Not the pool's key
/// (`pool::started_on`), whose spares start on the harness's own level.
pub fn spawn_effort(m: &SessionMeta) -> Option<String> {
    current_effort(m).or_else(|| m.effort_request.clone())
}

pub use crate::model_catalog::{EFFORT_OPTION_IDS, effort_option_id};

/// The option id a harness uses for thinking effort, given the name a
/// client asked for. `effort` is the portable name; Codex calls it
/// `reasoning_effort`, Antigravity `thinking_level`.
pub fn resolve_config_id(m: &SessionMeta, id: &str) -> String {
    let options: &[Value] =
        m.config_options.as_deref().and_then(Value::as_array).map_or(&[], Vec::as_slice);
    if options.iter().any(|o| o.get("id").and_then(Value::as_str) == Some(id)) {
        return id.to_owned();
    }
    if EFFORT_OPTION_IDS.contains(&id)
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

/// Returns the `"model"` config option from a session's `config_options` array, if present.
pub(in crate::hub) fn model_config_option(config_options: Option<&Value>) -> Option<&Value> {
    config_options
        .and_then(Value::as_array)
        .and_then(|opts| opts.iter().find(|o| o.get("id").and_then(Value::as_str) == Some("model")))
}
