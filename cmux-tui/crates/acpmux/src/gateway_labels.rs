//! Cost labels on a model gateway (`model_gateway.rs`): when a Claude Code agent's final
//! `ANTHROPIC_BASE_URL` is the deployment's gateway, its requests carry which cmux agent,
//! workspace and acpmux session they belong to, so the gateway can split its spend by agent
//! or workspace. The gateway reads and deletes these headers before anything goes upstream;
//! they are labels, not credentials. A base URL that is not the gateway gets nothing, so the
//! ids never go to a provider directly. With no gateway named, nothing is ever added.

use crate::subrouter_session::HEADERS_ENV;

const AGENT: &str = "X-Cmux-Agent-Id";
const WORKSPACE: &str = "X-Cmux-Workspace-Id";
const SESSION: &str = "X-Cmux-Session";
/// `0` turns the labels off.
pub const OFF_ENV: &str = "ACPMUX_GATEWAY_LABELS";
const MAX_LABEL: usize = 128;

/// A value mapped into the gateway's label charset: anything else becomes
/// `_`, so a value can never start a new header line.
fn label(value: &str) -> String {
    value
        .trim()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || "._:@/+=-".contains(c) { c } else { '_' })
        .take(MAX_LABEL)
        .collect()
}

/// Whether `get` turns the labels off: [`OFF_ENV`], or the deployment's own off switch.
fn off(get: &impl Fn(&str) -> Option<String>) -> bool {
    let gw = crate::model_gateway::get();
    [Some(OFF_ENV), gw.labels_off_env.as_deref()]
        .into_iter()
        .flatten()
        .any(|k| get(k).as_deref().map(str::trim) == Some("0"))
}

/// The `ANTHROPIC_CUSTOM_HEADERS` value for a process whose final env is
/// `get`: the existing lines minus any older `X-Cmux-*` line, plus this
/// session's labels; `None` to leave it unchanged.
pub fn custom_headers(get: impl Fn(&str) -> Option<String>) -> Option<String> {
    if off(&get) {
        return None;
    }
    if !get("ANTHROPIC_BASE_URL").is_some_and(|u| crate::model_gateway::is_gateway_url(&u)) {
        return None;
    }
    let labels = [
        (AGENT, get("ACPMUX_SESSION_NAME")),
        (WORKSPACE, get("CMUX_WORKSPACE_ID")),
        (SESSION, get("ACPMUX_SESSION_ID")),
    ];
    let added: Vec<String> = labels
        .iter()
        .filter_map(|(name, v)| {
            v.as_deref().map(label).filter(|v| !v.is_empty()).map(|v| format!("{name}: {v}"))
        })
        .collect();
    if added.is_empty() {
        return None;
    }
    let mut lines: Vec<String> = get(HEADERS_ENV)
        .unwrap_or_default()
        .lines()
        .filter(|l| {
            let name = l.split(':').next().unwrap_or("").trim().to_ascii_lowercase();
            !l.trim().is_empty() && !name.starts_with("x-cmux-")
        })
        .map(str::to_owned)
        .collect();
    lines.extend(added);
    Some(lines.join("\n"))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "gateway_labels_tests.rs"]
mod tests;
