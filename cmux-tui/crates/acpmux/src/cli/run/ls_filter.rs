//! Multi-status and `--cwd` folder filters for `acpmux ls` (CLI parity with MCP `ls`).

use serde_json::Value;

/// Parse a comma-separated `--status` value (e.g. `"running,waiting"`) into normalized lowercase tokens.
pub(super) fn parse_status_filters(raw: Option<&str>) -> Vec<String> {
    let Some(s) = raw else { return Vec::new() };
    s.split(',')
        .map(|part| part.trim().to_ascii_lowercase())
        .filter(|part| !part.is_empty())
        .collect()
}

/// A single non-synthetic status token that can be pushed down to the daemon RPC `status` filter.
pub(super) fn daemon_status_filter(statuses: &[String]) -> Option<&str> {
    if statuses.len() == 1 {
        let one = statuses[0].as_str();
        if !matches!(one, "stuck" | "waiting") {
            return Some(one);
        }
    }
    None
}

/// True when the daemon should exclude closed rows (multi-status list that omits `"closed"`).
pub(super) fn exclude_closed_for_statuses(statuses: &[String]) -> bool {
    !statuses.is_empty() && !statuses.iter().any(|s| s == "closed")
}

/// True when row `s` satisfies any requested status in `statuses` (empty list matches all).
pub(super) fn status_matches(row: &Value, statuses: &[String]) -> bool {
    if statuses.is_empty() {
        return true;
    }
    let pend = row.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0) > 0;
    let st = row.get("status").and_then(Value::as_str).unwrap_or("");
    let state = row.get("state").and_then(Value::as_str).unwrap_or("");
    statuses.iter().any(|want| match want.as_str() {
        "stuck" => state == "stuck",
        "waiting" => pend,
        other => st.eq_ignore_ascii_case(other),
    })
}

/// Case-insensitive substring match against a session row's `cwd` field.
pub(super) fn cwd_matches(row: &Value, needle: Option<&str>) -> bool {
    let Some(raw) = needle.map(str::trim).filter(|s| !s.is_empty()) else {
        return true;
    };
    let lower = raw.to_ascii_lowercase();
    row.get("cwd")
        .and_then(Value::as_str)
        .is_some_and(|cwd| cwd.to_ascii_lowercase().contains(&lower))
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "ls_filter_tests.rs"]
mod tests;
