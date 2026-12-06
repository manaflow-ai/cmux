//! Tag target filtering shared between `acpmux_mcp_send` and `acpmux-cli`'s `send --tag`.

use crate::cli::select;
use serde_json::Value;

/// The sessions a `send --tag` goes to: every one carrying `tag` that is not closed, except the
/// sender's own session, newest first as the daemon lists them.
pub fn tag_targets(sessions: &[Value], tag: &str, own: Option<&str>) -> Vec<(String, String)> {
    sessions
        .iter()
        .filter(|s| select::tag_matches(s, tag))
        .filter(|s| s.get("status").and_then(Value::as_str) != Some("closed"))
        .filter_map(|s| {
            let id = s.get("sessionId").and_then(Value::as_str)?;
            let target = if s.get("peer").and_then(Value::as_str).is_some() {
                s.get("qualifiedSessionId").and_then(Value::as_str)?
            } else if Some(id) == own {
                return None;
            } else {
                id
            };
            let name = s.get("name").and_then(Value::as_str).unwrap_or(id);
            Some((target.to_owned(), name.to_owned()))
        })
        .collect()
}
