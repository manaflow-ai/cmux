//! Inbox reply text formatter shared between `acpmux_mcp` and `acpmux-cli`'s `session inbox`.

use serde_json::Value;

/// Describe an `_acpmux/inbox_threads` or `_acpmux/inbox_thread` reply as plain text.
pub fn describe(reply: &Value) -> String {
    let s = |v: &Value| v.as_str().unwrap_or_default().to_owned();
    if let Some(threads) = reply.get("threads").and_then(Value::as_array) {
        if threads.is_empty() {
            return "The inbox is empty.".to_owned();
        }
        let from = |t: &Value| {
            let names = t["from"].as_array().cloned().unwrap_or_default();
            names.iter().map(&s).collect::<Vec<_>>().join(", ")
        };
        let lines: Vec<String> = threads
            .iter()
            .map(|t| {
                format!(
                    "{} ({}): {} unread of {}, from {}; newest: {} [thread {}]",
                    s(&t["label"]),
                    s(&t["class"]),
                    t["unread"],
                    t["count"],
                    from(t),
                    s(&t["newestPreview"]),
                    s(&t["threadId"]),
                )
            })
            .collect();
        return lines.join("\n");
    }
    if let Some(messages) = reply.get("messages").and_then(Value::as_array) {
        let mut text =
            format!("Thread {} ({}), newest first:", s(&reply["label"]), s(&reply["threadId"]));
        if messages.is_empty() {
            text.push_str(" no messages.");
        }
        for m in messages {
            text.push_str(&format!(
                "\n\n[{}] from {}, promptId {}:\n{}",
                s(&m["kind"]),
                s(&m["from"]),
                s(&m["promptId"]),
                s(&m["text"])
            ));
        }
        return text;
    }
    format!("Sent into thread {} (promptId {}).", s(&reply["threadId"]), s(&reply["promptId"]))
}
