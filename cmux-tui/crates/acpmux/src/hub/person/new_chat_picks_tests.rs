//! `PersonGate::set_new_chat_picks`: the app's last picks a phone's New Agent Chat starts on,
//! with the model last picked on each harness (cmux#74125).
use super::*;
use serde_json::json;

#[test]
fn each_harnesss_last_model_is_kept_beside_the_global_pick() {
    let gate = PersonGate::default();
    gate.set_new_chat_picks(&json!({
        "lastAgent": "agy",
        "global": {"harness": "agy", "model": "gemini-4-pro"},
        "folders": [],
        "harnesses": [
            {"harness": "claude-sr2", "model": "claude-opus-5-5"},
            {"harness": "agy", "model": "gemini-4-pro"},
        ],
    }))
    .unwrap();
    let picks = gate.new_chat_picks().unwrap();
    assert_eq!(picks["harnesses"][0], json!({"harness": "claude-sr2", "model": "claude-opus-5-5"}));
    assert_eq!(picks["harnesses"][1]["harness"], "agy");
}

#[test]
fn a_malformed_or_oversized_harness_list_refuses_the_whole_set() {
    let gate = PersonGate::default();
    assert!(gate.set_new_chat_picks(&json!({"harnesses": [{"harness": "claude"}]})).is_err());
    let many: Vec<_> = (0..=MAX_PICK_HARNESSES)
        .map(|i| json!({"harness": format!("h{i}"), "model": "m"}))
        .collect();
    assert!(gate.set_new_chat_picks(&json!({"harnesses": many})).is_err());
    assert!(gate.new_chat_picks().is_none());
    // An app from before per-harness picks sends none: nothing to show.
    gate.set_new_chat_picks(&json!({"folders": []})).unwrap();
    assert!(gate.new_chat_picks().unwrap().get("harnesses").is_none());
}
