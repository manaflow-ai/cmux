//! Parity for src/agent_pane_tunables.rs: tests/cases/agent_pane_tunables.json holds the Swift
//! `AgentPaneTunables` declarations, choice titles and `attributes`/`documentScript` outputs at
//! 4aedb396 (every top strip, thought header, fold threshold, Needs you style, pill and icon
//! family), and the Rust rule answers each the same through the FFI dispatcher.

use cmux_agent_pane_policy::ffi::call;
use serde_json::{Value, json};

fn cases() -> Value {
    let text = include_str!("cases/agent_pane_tunables.json");
    serde_json::from_str(text).expect("the case file is JSON")
}

#[test]
fn the_declarations_match_swift() {
    let cases = cases();
    let table = call("agent_pane_tunables", &json!({})).expect("the table op answers");
    assert_eq!(table.get("tunables"), cases.get("tunables"));
    assert_eq!(table.get("choices"), cases.get("choices"));
}

#[test]
fn every_document_case_matches_swift() {
    let cases = cases();
    let document = cases.get("document").and_then(Value::as_array).expect("document cases");
    assert_eq!(document.len(), 432);
    for case in document {
        let input = case.get("input").expect("input");
        let reply = call("agent_pane_document", input).expect("the document op answers");
        assert_eq!(reply.get("attributes"), case.get("attributes"), "{input}");
        assert_eq!(reply.get("script"), case.get("script"), "{input}");
    }
}

#[test]
fn a_mistyped_request_is_invalid() {
    let good = json!({"top_strip": "default", "thought_header": "duration", "thought_fold": "every",
        "needs_you": "pinned", "needs_you_pill": true, "icon_family": null});
    assert!(call("agent_pane_document", &good).is_ok());
    for key in ["top_strip", "needs_you_pill"] {
        let mut bad = good.clone();
        if let Some(map) = bad.as_object_mut() {
            map.remove(key);
        }
        assert!(call("agent_pane_document", &bad).is_err(), "{key}");
    }
    let mut bad = good;
    if let Some(map) = bad.as_object_mut() {
        map.insert("icon_family".into(), json!(3));
    }
    assert!(call("agent_pane_document", &bad).is_err());
}
