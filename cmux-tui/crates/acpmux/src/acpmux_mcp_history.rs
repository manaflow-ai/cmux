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
/// What every chat with the tool is told.
pub(super) const STEER: &str = "After a compaction, call chat_history with a range from your summary \
(<session>@<first>-<last>) to read what was asked and run there; with seq for one result whole.";

pub(super) fn tool() -> Value {
    json!({
        "name": NAME,
        "description": "Read this chat's earlier history from its pack, e.g. after a compaction (10 to 50 ms; seconds the first time on a large chat). No range or seq: the OUTLINE, one line a turn (range id <session>@<first>-<last>, start ms, records, the first 160 bytes asked), newest first, at most 200 turns. range: that turn's DIGEST, at most 32 KiB: asks, replies, each tool call's input and the first 600 bytes of its result, a cut result naming its seq. seq: ONE RECORD whole as JSON, 64 KiB a call (pass nextOffset as offset for the rest). Read-only; the newest records may not be packed yet (packedThroughSeq; fresh=true packs them first, slow).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "range": {"type": "string", "description": "A range id from the outline or your summary: <session>@<first>-<last>."},
                "seq": {"type": "integer", "minimum": 1, "description": "A record's seq, as a digest names it."},
                "offset": {"type": "integer", "minimum": 0, "description": "With seq: a previous answer's nextOffset."},
                "limit": {"type": "integer", "minimum": 1, "maximum": 200, "description": "Outline: how many turns (default 50)."},
                "before": {"type": "integer", "minimum": 0, "description": "Outline: the turns before this line (an older-turns note gives it)."},
                "compacted": {"type": "boolean", "description": "Outline: only the turns the newest compaction summarized."},
                "fresh": {"type": "boolean", "description": "Pack the newest records first (slow on a large chat)."}
            }
        }
    })
}

/// The `_acpmux/history/read` params of one `chat_history` call.
pub(super) fn request(session: &str, args: &Value) -> Result<Value, String> {
    let object = args.as_object().ok_or("arguments must be an object")?;
    if object.contains_key("range") && object.contains_key("seq") {
        return Err("pass a range or a seq, not both".to_owned());
    }
    let mut params = json!({"sessionId": session});
    if let Some(p) = params.as_object_mut() {
        for key in ["range", "seq", "offset", "limit", "before", "compacted", "fresh"] {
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
    out
}
