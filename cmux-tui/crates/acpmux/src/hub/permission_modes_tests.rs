use super::{of_session, permission_modes};
use crate::store::{META_SCHEMA, SessionMeta};
use serde_json::{Value, json};

fn modes(ids: &[&str]) -> Value {
    let rows: Vec<Value> = ids.iter().map(|id| json!({"id": id})).collect();
    json!({"currentModeId": ids[0], "availableModes": rows})
}

fn option(id: &str, category: &str, values: &[&str]) -> Value {
    json!({"id": id, "category": category, "type": "select",
           "options": values.iter().map(|v| json!({"value": v})).collect::<Vec<_>>()})
}

#[test]
fn modes_that_copy_a_thinking_option_are_none() {
    let levels = ["off", "minimal", "low", "medium", "high", "xhigh"];
    let options = json!([
        option("model", "model", &["a", "b"]),
        option("thought_level", "thought_level", &levels)
    ]);
    assert_eq!(permission_modes(Some(&modes(&levels)), Some(&options)), None);
    // Grouped choices count as their values.
    let grouped = json!([{"id": "thought_level", "options": [{"group": "g", "name": "G",
        "options": levels.iter().map(|v| json!({"value": v})).collect::<Vec<_>>()}]}]);
    assert_eq!(permission_modes(Some(&modes(&levels)), Some(&grouped)), None);
}

#[test]
fn real_permission_modes_stay() {
    let claude = modes(&["default", "acceptEdits", "plan", "bypassPermissions"]);
    let mode_option =
        json!([option("mode", "mode", &["default", "acceptEdits", "plan", "bypassPermissions"])]);
    assert_eq!(permission_modes(Some(&claude), Some(&mode_option)), Some(claude.clone()));
    // OpenCode and Gemini: modes and no options.
    let opencode = modes(&["build", "plan"]);
    assert_eq!(permission_modes(Some(&opencode), None), Some(opencode.clone()));
    // Codex: a collaboration option that is not what its approval modes copy.
    let codex = modes(&["ask", "agent", "agent-full-access"]);
    let collaboration =
        json!([option("collaboration_mode", "collaboration_mode", &["default", "plan"])]);
    assert_eq!(permission_modes(Some(&codex), Some(&collaboration)), Some(codex.clone()));
    // Empty or absent modes stay what they are.
    let empty = json!({"currentModeId": "x", "availableModes": []});
    assert_eq!(permission_modes(Some(&empty), Some(&collaboration)), Some(empty.clone()));
    assert_eq!(permission_modes(None, Some(&collaboration)), None);
}

#[test]
fn of_session_augments_persisted_antigravity_modes_once() {
    let mut meta: SessionMeta = serde_json::from_value(json!({
        "schema": META_SCHEMA,
        "id": "s-agy-old",
        "name": "agy",
        "harness": "antigravity",
        "family": "antigravity",
        "cwd": "/tmp",
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1,
        "modes": modes(&["default", "acceptEdits", "auto"]),
    }))
    .unwrap();
    let got = of_session(&meta).expect("antigravity modes");
    let ids: Vec<&str> =
        got["availableModes"].as_array().unwrap().iter().filter_map(|m| m["id"].as_str()).collect();
    assert_eq!(ids, vec!["default", "acceptEdits", "auto", "full-access"]);

    // Idempotent when already augmented.
    meta.modes = Some(got);
    let again = of_session(&meta).expect("antigravity modes again");
    let ids_again: Vec<&str> = again["availableModes"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|m| m["id"].as_str())
        .collect();
    assert_eq!(ids_again, vec!["default", "acceptEdits", "auto", "full-access"]);

    // Non-standin family with `auto` is untouched.
    meta.harness = "claude".into();
    meta.family = Some("claude".into());
    meta.modes = Some(modes(&["default", "auto"]));
    let claude = of_session(&meta).expect("claude modes");
    let claude_ids: Vec<&str> = claude["availableModes"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|m| m["id"].as_str())
        .collect();
    assert_eq!(claude_ids, vec!["default", "auto"]);
}

#[test]
fn config_only_mode_uses_the_reported_value_and_never_guesses_a_default() {
    let mut options = json!([option("mode", "mode", &["build", "plan"])]);
    assert_eq!(permission_modes(None, Some(&options)), None);
    options[0]["currentValue"] = json!("plan");
    let view = permission_modes(None, Some(&options)).unwrap();
    assert_eq!(view["currentModeId"], "plan");
    assert_eq!(view["availableModes"][0]["id"], "build");
    options[0]["currentValue"] = json!("other");
    assert_eq!(permission_modes(None, Some(&options)), None);
}

#[test]
fn of_probed_orders_codex_and_claude_modes_strict_to_permissive() {
    let codex = modes(&["ask", "read-only", "agent", "agent-full-access"]);
    let got_codex = super::of_probed("codex", Some(&codex), None).expect("codex modes");
    let codex_ids: Vec<&str> = got_codex["availableModes"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|m| m["id"].as_str())
        .collect();
    assert_eq!(codex_ids, vec!["read-only", "ask", "agent", "agent-full-access"]);

    let codex_with_review =
        modes(&["ask", "read-only", "agent", "auto-review", "agent-full-access"]);
    let got_review =
        super::of_probed("codex", Some(&codex_with_review), None).expect("codex review modes");
    let review_ids: Vec<&str> = got_review["availableModes"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|m| m["id"].as_str())
        .collect();
    assert_eq!(review_ids, vec!["read-only", "ask", "agent", "auto-review", "agent-full-access"]);

    let claude = modes(&["auto", "default", "acceptEdits", "plan", "bypassPermissions"]);
    let got_claude = super::of_probed("claude", Some(&claude), None).expect("claude modes");
    let claude_ids: Vec<&str> = got_claude["availableModes"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|m| m["id"].as_str())
        .collect();
    assert_eq!(claude_ids, vec!["plan", "default", "acceptEdits", "auto", "bypassPermissions"]);
}
