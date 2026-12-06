//! Delivery status/list text formatting shared between `acpmux_mcp_send_status` and
//! `acpmux-cli`'s `send --status`.

use crate::cli::output::{HELD_IN_INBOX, HELD_LINE, due_words, short};
use serde_json::{Value, json};

fn state_label(d: &Value) -> String {
    let state = d.get("status").and_then(Value::as_str).unwrap_or_default();
    match d.get("reason").and_then(Value::as_str) {
        Some(reason) if state == "failed" => format!("failed: {reason}"),
        _ => state.to_owned(),
    }
}

/// One delivery's `send_status` answer as `--status ID` prints it.
pub fn status_line(v: &Value) -> String {
    let field = |k: &str| v.get(k).and_then(Value::as_str).unwrap_or_default();
    let attempts = v.get("attempts").and_then(Value::as_u64).unwrap_or(0);
    let mut line = format!("{}  {}  attempt {attempts}", state_label(v), field("target"));
    if let Some(turn) = v.pointer("/accepted/turnId").and_then(Value::as_str) {
        line.push_str(&format!("  turn {turn}"));
    }
    if v.pointer("/accepted/steer") == Some(&json!(true)) {
        line.push_str("  (steered)");
    }
    if v.pointer(&format!("/accepted/{HELD_IN_INBOX}")) == Some(&json!(true)) {
        line.push_str(&format!("  ({HELD_LINE})"));
    }
    if let Some(due) = v.pointer("/accepted/dueAt").and_then(Value::as_u64) {
        line.push_str(&format!("  {}", due_words(due, crate::store::now_ms())));
    }
    if let Some(error) = v.get("error").and_then(Value::as_str) {
        line.push_str(&format!("  last error: {error}"));
    }
    line
}

/// What `send --status` (no id) prints for a `send_status {list: true}` answer, as of `now` (ms).
pub fn list_lines(v: &Value, now: u64) -> Vec<String> {
    let deliveries = v.get("deliveries").and_then(Value::as_array).cloned().unwrap_or_default();
    if deliveries.is_empty() {
        return vec!["no messages queued or sent in the last day".to_owned()];
    }
    let pending = v.get("pending").and_then(Value::as_u64).unwrap_or(0);
    let mut lines = vec![format!("{pending} waiting, {} in all", deliveries.len())];
    for d in &deliveries {
        let field = |k: &str| d.get(k).and_then(Value::as_str).unwrap_or_default();
        let at = d.get("createdAt").and_then(Value::as_u64).unwrap_or(now);
        let age = now.saturating_sub(at) / 1000;
        let age = if age < 120 {
            format!("{age}s")
        } else if age < 7200 {
            format!("{}m", age / 60)
        } else {
            format!("{}h", age / 3600)
        };
        let attempts = d.get("attempts").and_then(Value::as_u64).unwrap_or(0);
        let mut line = format!(
            "{:<10}  {}  {} ago  attempt {attempts}  {}",
            state_label(d),
            field("target"),
            age,
            field("deliveryId")
        );
        if matches!(field("status"), "queued" | "delivering" | "failed" | "held")
            && let Some(error) = d.get("error").and_then(Value::as_str)
        {
            line.push_str(&format!("  last error: {}", short(error, 120)));
        }
        lines.push(line);
    }
    lines
}
