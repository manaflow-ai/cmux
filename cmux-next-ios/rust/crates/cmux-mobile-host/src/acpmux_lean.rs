//! What this host asks acpmux for on a phone's behalf (2026-12-10).
//!
//! A chat's row carries its time breakdown, up to 512 spans, one per turn: 93 of the 96 KB of a
//! 2,000-turn chat's row (acpmux `server/requests/time_breakdown_gate.rs`). acpmux sends an
//! attached chat's whole row on every record of a running turn, and the phone never detaches a
//! chat it opened, so one long chat left open cost the link tens of KB per record, all day. The
//! iPhone app draws no breakdown (no code of it reads `timeBreakdown`). acpmux leaves the field
//! out of every attach and row of a connection whose `initialize` says
//! `_meta.acpmux.omitTimeBreakdown: true`; the app said so from 2026-11-24 until its reset to
//! 2026-11-22 (#73277) took that line away again.
//!
//! So the host says it for every phone: an app from the store and an app from before the fix get
//! lean rows from a Mac with this host. A phone that will draw the breakdown one day sends
//! `omitTimeBreakdown: false` itself, which is kept. A machine peer's requests are not touched.

use serde_json::{Map, Value, json};

/// `text` with `_meta.acpmux.omitTimeBreakdown: true` in its `initialize`, or None when it holds
/// no `initialize` or already says either way.
pub fn initialize(text: &str) -> Option<String> {
    // Every other request passes without a parse.
    if !text.contains(r#""initialize""#) {
        return None;
    }
    let mut value = serde_json::from_str::<Value>(text).ok()?;
    let changed = match &mut value {
        Value::Array(items) => {
            let mut changed = false;
            for item in items {
                changed |= ask(item);
            }
            changed
        }
        other => ask(other),
    };
    changed.then(|| value.to_string())
}

fn ask(request: &mut Value) -> bool {
    if request.get("method").and_then(Value::as_str) != Some("initialize") {
        return false;
    }
    let Some(request) = request.as_object_mut() else { return false };
    let params = request.entry("params").or_insert_with(|| json!({}));
    let Some(params) = params.as_object_mut() else { return false };
    let meta = params.entry("_meta").or_insert_with(|| Value::Object(Map::new()));
    let Some(meta) = meta.as_object_mut() else { return false };
    let acpmux = meta.entry("acpmux").or_insert_with(|| Value::Object(Map::new()));
    let Some(acpmux) = acpmux.as_object_mut() else { return false };
    if acpmux.contains_key("omitTimeBreakdown") {
        return false;
    }
    acpmux.insert("omitTimeBreakdown".to_owned(), Value::Bool(true));
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    fn asked(text: &str) -> Value {
        let out = initialize(text).expect("changed");
        serde_json::from_str::<Value>(&out).unwrap()
    }

    #[test]
    fn the_app_s_initialize_asks_for_no_breakdown() {
        // What the iPhone app sends (`AcpmuxHub.bind`).
        let app = r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientInfo":{"name":"cmux-ios","version":"1"},"clientCapabilities":{}}}"#;
        let out = asked(app);
        assert_eq!(out["params"]["_meta"]["acpmux"]["omitTimeBreakdown"], true);
        assert_eq!(out["params"]["clientInfo"]["name"], "cmux-ios");
        assert_eq!(out["id"], 1);
    }

    #[test]
    fn what_the_phone_already_asks_is_kept() {
        let with_meta = r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"_meta":{"acpmux":{"chunkDeltas":true}}}}"#;
        let out = asked(with_meta);
        assert_eq!(out["params"]["_meta"]["acpmux"], json!({"chunkDeltas": true, "omitTimeBreakdown": true}));
        for said in ["true", "false"] {
            let text = format!(
                r#"{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{"_meta":{{"acpmux":{{"omitTimeBreakdown":{said}}}}}}}}}"#
            );
            assert_eq!(initialize(&text), None, "the phone's own word stands");
        }
    }

    #[test]
    fn every_other_request_passes_as_it_is() {
        for text in [
            r#"{"jsonrpc":"2.0","id":2,"method":"_acpmux/watch","params":{"enabled":true,"limit":100}}"#,
            r#"{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"s","prompt":[{"type":"text","text":"how do I \"initialize\" it?"}]}}"#,
            r#"{"jsonrpc":"2.0","id":4,"result":{}}"#,
            "not json \"initialize\"",
            r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"_meta":"odd"}}"#,
        ] {
            assert_eq!(initialize(text), None, "{text}");
        }
    }

    #[test]
    fn an_initialize_in_a_batch_is_found() {
        let batch = r#"[{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}},{"jsonrpc":"2.0","id":2,"method":"_acpmux/watch","params":{"enabled":true}}]"#;
        let out = asked(batch);
        assert_eq!(out[0]["params"]["_meta"]["acpmux"]["omitTimeBreakdown"], true);
        assert_eq!(out[1]["params"], json!({"enabled": true}));
    }
}
