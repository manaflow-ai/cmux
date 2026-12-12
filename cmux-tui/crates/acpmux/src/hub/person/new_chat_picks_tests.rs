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

/// `picked_harness` and `picked_model` read the picks as the New Tab reads its own copy
/// (webviews `lastPick.ts`): the folder's pick, else the pick anywhere; a model while that pick
/// is on the harness, else the harness's own last model; the harness's own default names none.
#[test]
fn the_picks_read_as_the_new_tab_reads_them() {
    let gate = PersonGate::default();
    assert_eq!(gate.picked_harness(Some("/w")), None);
    gate.set_new_chat_picks(&json!({
        "global": {"harness": "claude", "model": "claude-opus-5-5"},
        "folders": [{"folder": "/w", "harness": "antigravity", "model": "gemini-4-neon"}],
        "harnesses": [
            {"harness": "gemini", "model": "gemini-4-carbon"},
            {"harness": "codex", "model": "default"},
            {"harness": "gemini", "model": "auto"},
        ],
    }))
    .unwrap();
    assert_eq!(gate.picked_harness(Some("/w")).as_deref(), Some("antigravity"));
    assert_eq!(gate.picked_harness(Some("/elsewhere")).as_deref(), Some("claude"));
    assert_eq!(gate.picked_harness(None).as_deref(), Some("claude"));
    assert_eq!(gate.picked_model("antigravity", Some("/w")).as_deref(), Some("gemini-4-neon"));
    assert_eq!(gate.picked_model("claude", Some("/w")).as_deref(), Some("claude-opus-5-5"));
    assert_eq!(gate.picked_model("gemini", None).as_deref(), Some("auto"));
    assert_eq!(gate.picked_model("codex", None), None);
    assert_eq!(gate.picked_model("pi", None), None);
}
