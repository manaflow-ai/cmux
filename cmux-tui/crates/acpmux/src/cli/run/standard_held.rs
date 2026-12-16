use super::*;
use cmux_json::JsonSet as _;

/// The messages each listed session's Claude Code holds (`heldMessages` of its row), as
/// `pending` lists them: each with its session's name and id, and what the person can do.
pub(super) fn held_messages(sessions: &[Value]) -> Vec<Value> {
    let mut out = Vec::new();
    for s in sessions {
        let name = s.get("name").cloned().unwrap_or(Value::Null);
        let id = s.get("sessionId").cloned().unwrap_or(Value::Null);
        for h in s.get("heldMessages").and_then(Value::as_array).into_iter().flatten() {
            let mut row = h.clone();
            row.set("session", name.clone());
            row.set("sessionId", id.clone());
            row.set("answer", json!(format!(
                "Claude Code holds it for approval (it expires); acpmux cannot release it. Have the sender send it again with {} send",
                crate::program_name::program()
            )));
            out.push(row);
        }
    }
    out
}

/// One `pending` line for a held message.
pub(super) fn held_message_line(h: &Value) -> String {
    let g = |k: &str| h.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
    let from = Some(g("fromName")).filter(|n| !n.is_empty()).unwrap_or_else(|| g("from"));
    let from = if from.is_empty() { "another session".to_owned() } else { from };
    let cause = g("cause");
    let cause = if cause.is_empty() { String::new() } else { format!(" ({cause})") };
    format!(
        "{:<24} message from {from} held by Claude Code{cause}  answer: {}",
        g("session"),
        g("answer")
    )
}
