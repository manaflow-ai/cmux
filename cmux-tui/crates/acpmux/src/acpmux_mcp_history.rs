//! The `acpmux` MCP server's `chat_history` tool (`server/history.rs`, `hub/compaction_outline.rs`,
//! RFD 0075): this chat's own past, read back from its pack, so a chat that compacted holds a
//! summary plus the names of the turns it summarized and fetches what it needs. One call is a
//! few milliseconds to tens of milliseconds, and each answer is bounded.

use super::{error_result, ok, refusal};
use crate::client::Client;
use crate::rpc::method;
use serde_json::{Value, json};
use std::sync::Arc;

pub(super) const NAME: &str = "chat_history";

const BATCH_KEYS: [&str; 7] =
    ["fromSeq", "toSeq", "aroundSeq", "window", "seqs", "kinds", "contains"];

pub(super) fn tool() -> Value {
    json!({
        "name": NAME,
        "description": "This chat's earlier history. Default: OUTLINE (newest first, up to 200 turns; range <session>@<first>-<last>, ms, first 160 bytes asked). range: DIGEST (32 KiB; results' first 600 bytes, naming seq). seq: ONE RECORD (64 KiB). fromSeq/toSeq, aroundSeq/window, seqs, kinds, or contains: batch RECORDS (64 KiB, 4 KiB/rec). Read-only (packedThroughSeq; fresh packs newest).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "range": {"type": "string", "description": "Outline range <session>@<first>-<last>."},
                "seq": {"type": "integer", "minimum": 1, "description": "One record's seq."},
                "offset": {"type": "integer", "minimum": 0, "description": "With seq: nextOffset."},
                "fromSeq": {"type": "integer", "minimum": 1, "description": "Batch start seq."},
                "toSeq": {"type": "integer", "minimum": 1, "description": "Batch end seq."},
                "aroundSeq": {"type": "integer", "minimum": 1, "description": "Center seq (±window)."},
                "window": {"type": "integer", "minimum": 0, "description": "Half-window (default 10)."},
                "seqs": {"type": "array", "items": {"type": "integer", "minimum": 1}, "description": "Explicit seqs."},
                "kinds": {"type": "array", "items": {"type": "string"}, "description": "Filter by kind."},
                "contains": {"type": "string", "description": "Case-insensitive substring."},
                "limit": {"type": "integer", "minimum": 1, "maximum": 200, "description": "Max turns/records (default 50)."},
                "before": {"type": "integer", "minimum": 0, "description": "Outline: before line."},
                "compacted": {"type": "boolean", "description": "Outline: newest compaction only."},
                "fresh": {"type": "boolean", "description": "Pack newest records first."}
            }
        }
    })
}

/// The `_acpmux/history/read` params of one `chat_history` call.
pub(super) fn request(session: &str, args: &Value) -> Result<Value, String> {
    let object = args.as_object().ok_or("arguments must be an object")?;
    let present = |k: &str| object.get(k).is_some_and(|v| !v.is_null());
    let has_range = present("range");
    let has_seq = present("seq");
    let has_batch = BATCH_KEYS.iter().any(|k| present(k));
    if has_range && has_seq {
        return Err("pass a range or a seq, not both".to_owned());
    }
    if has_batch && (has_range || has_seq) {
        return Err("batch/filter parameters cannot be combined with range or seq".to_owned());
    }
    if present("aroundSeq") && (present("fromSeq") || present("toSeq") || present("seqs")) {
        return Err("aroundSeq cannot be combined with fromSeq, toSeq, or seqs".to_owned());
    }
    if present("seqs") && (present("fromSeq") || present("toSeq")) {
        return Err("seqs cannot be combined with fromSeq or toSeq".to_owned());
    }
    if present("window") && !present("aroundSeq") {
        return Err("window requires aroundSeq".to_owned());
    }
    if let (Some(lo), Some(hi)) =
        (object.get("fromSeq").and_then(Value::as_u64), object.get("toSeq").and_then(Value::as_u64))
        && lo > hi
    {
        return Err("fromSeq must be <= toSeq".to_owned());
    }
    let mut params = json!({"sessionId": session});
    if let Some(p) = params.as_object_mut() {
        for key in [
            "range",
            "seq",
            "offset",
            "fromSeq",
            "toSeq",
            "aroundSeq",
            "window",
            "seqs",
            "kinds",
            "contains",
            "limit",
            "before",
            "compacted",
            "fresh",
        ] {
            if let Some(v) = object.get(key).filter(|v| !v.is_null()) {
                p.insert(key.to_owned(), v.clone());
            }
        }
    }
    Ok(params)
}

/// One `chat_history` call for chat `session`.
pub(super) async fn call(daemon: &Arc<Client>, session: &str, args: &Value) -> Value {
    if session.is_empty() {
        return error_result("this server runs in no acpmux chat".to_owned());
    }
    let params = match request(session, args) {
        Ok(p) => p,
        Err(e) => return error_result(e),
    };
    match daemon.request(method::MUX_HISTORY_READ, params).await {
        Ok(answer) => {
            let text = text(&answer);
            ok(text, answer)
        }
        Err(e) => refusal(e),
    }
}

/// The answer as the agent reads it: the text, then where to go on.
pub(super) fn text(answer: &Value) -> String {
    let mut out = answer.get("text").and_then(Value::as_str).unwrap_or_default().to_owned();
    if let Some(next) = answer.get("nextOffset").and_then(Value::as_u64) {
        let seq = answer.get("seq").and_then(Value::as_u64).unwrap_or(0);
        out.push_str(&format!(
            "\n[record {seq} is {} bytes; this is part of it: call again with seq={seq} offset={next}]",
            answer.get("bytes").and_then(Value::as_u64).unwrap_or(0)
        ));
    }
    if let Some(next_params) = answer.get("nextParams").filter(|v| v.is_object()) {
        out.push_str(&format!("\n[more matching records remain; call again with {next_params}]"));
    } else if let Some(next) = answer.get("nextFromSeq").and_then(Value::as_u64) {
        if let Some(to) = answer.get("toSeq").and_then(Value::as_u64) {
            out.push_str(&format!(
                "\n[more matching records remain; call again with fromSeq={next} toSeq={to}]"
            ));
        } else {
            out.push_str(&format!(
                "\n[more matching records remain; call again with fromSeq={next}]"
            ));
        }
    }
    out
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    #[test]
    fn batch_filter_request_validation_and_pagination_footer() {
        assert_eq!(
            request(
                "s",
                &json!({"fromSeq": 10, "toSeq": 30, "kinds": ["user_message"], "contains": "hi", "limit": 20})
            )
            .unwrap(),
            json!({"sessionId": "s", "fromSeq": 10, "toSeq": 30, "kinds": ["user_message"], "contains": "hi", "limit": 20})
        );
        assert_eq!(
            request("s", &json!({"aroundSeq": 100, "window": 5})).unwrap(),
            json!({"sessionId": "s", "aroundSeq": 100, "window": 5})
        );
        assert_eq!(
            request("s", &json!({"seqs": [10, 12, 15]})).unwrap(),
            json!({"sessionId": "s", "seqs": [10, 12, 15]})
        );
        assert!(request("s", &json!({"range": "s@1-5", "fromSeq": 1})).is_err());
        assert!(request("s", &json!({"seq": 7, "kinds": ["user_message"]})).is_err());
        assert!(request("s", &json!({"aroundSeq": 10, "fromSeq": 1})).is_err());
        assert!(request("s", &json!({"seqs": [1], "toSeq": 5})).is_err());
        assert!(request("s", &json!({"window": 5})).is_err());
        assert!(request("s", &json!({"fromSeq": 20, "toSeq": 10})).is_err());
        let paged = text(&json!({"text": "line1", "nextFromSeq": 42}));
        assert!(paged.contains("fromSeq=42"), "{paged}");
        let bounded = text(&json!({"text": "line1", "nextFromSeq": 42, "toSeq": 80}));
        assert!(bounded.contains("fromSeq=42 toSeq=80"), "{bounded}");
        let exact_next = text(&json!({
            "text": "line1",
            "nextParams": {"seqs": [100, 200], "kinds": ["user_message"], "contains": "hi", "limit": 1}
        }));
        assert!(exact_next.contains(r#""seqs":[100,200]"#), "{exact_next}");
        assert!(exact_next.contains(r#""kinds":["user_message"]"#), "{exact_next}");
        assert!(exact_next.contains(r#""contains":"hi""#), "{exact_next}");
    }
}
