use serde_json::json;

use super::*;

fn argv(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_string()).collect()
}

#[test]
fn agy_settings_labels_become_model_ids() {
    let id = |label: &str| agy_model(&json!({"model": label}));
    assert_eq!(id("Gemini 4 Neon (High)").as_deref(), Some("gemini-4-neon-high"));
    assert_eq!(id("Claude Opus 5.5 (Medium)").as_deref(), Some("claude-opus-5-5-medium"));
    assert_eq!(id("Gemini 4 Hydrogen (XHigh)").as_deref(), Some("gemini-4-hydrogen-xhigh"));
    assert_eq!(id("gemini-4-neon-high"), None, "a label with no level is not guessed");
    assert_eq!(agy_model(&json!({})), None);
}

#[test]
fn the_payload_wins_over_the_flags_and_the_settings() {
    let session = SessionModel::read(
        "antigravity",
        &json!({"model": {"id": "gemini-4-carbon-low"}, "reasoning_effort": "LOW"}),
        &argv(&["agy", "--model", "gemini-4-neon-high", "--effort", "high"]),
        Some(&json!({"model": "Claude Opus 5.5 (Medium)"})),
    );
    assert_eq!(session.model.as_deref(), Some("gemini-4-carbon-low"));
    assert_eq!(session.effort.as_deref(), Some("low"));
}

#[test]
fn agy_with_no_model_anywhere_takes_its_settings_model() {
    let session = SessionModel::read(
        "antigravity",
        &json!({}),
        &argv(&["agy", "--dangerously-skip-permissions"]),
        Some(&json!({"model": "Gemini 4 Neon (High)"})),
    );
    assert_eq!(session.model.as_deref(), Some("gemini-4-neon-high"));
    assert_eq!(
        session.resume_flags("antigravity"),
        ["--model", "gemini-4-neon-high", "--dangerously-skip-permissions"]
    );
    // Only agy has a settings fallback.
    let other = SessionModel::read(
        "claude",
        &json!({}),
        &argv(&["claude"]),
        Some(&json!({"model": "Gemini 4 Neon (High)"})),
    );
    assert_eq!(other.model, None);
}

#[test]
fn flags_take_inline_values_and_stop_at_a_double_dash() {
    let session = SessionModel::read(
        "pi",
        &json!({}),
        &argv(&["pi", "--model=openai/gpt-5.5", "--thinking", "xhigh", "--", "--model", "x"]),
        None,
    );
    assert_eq!(session.model.as_deref(), Some("openai/gpt-5.5"));
    assert_eq!(session.resume_flags("pi"), ["--model", "openai/gpt-5.5", "--thinking", "xhigh"]);
}

#[test]
fn unsafe_values_and_unknown_flags_are_never_kept() {
    let session = SessionModel::read(
        "claude",
        &json!({"model": "--dangerously-skip-permissions", "effort": "high; rm"}),
        &argv(&["claude", "--settings", "{\"x\":1}", "--append-system-prompt", "secret"]),
        None,
    );
    assert_eq!(session, SessionModel::default());
    assert!(session.resume_flags("claude").is_empty());
    assert!(!usable_model("a b"));
    assert!(usable_model("claude-opus-4-8[context=1m,effort=high,fast=false]"));
}

#[test]
fn a_ledger_line_is_checked_again_on_the_way_back() {
    let line = json!({
        "model": "gemini-4-neon-high",
        "effort": "high",
        "permission": ["--dangerously-skip-permissions", "--settings"],
    });
    let session = SessionModel::from_ledger_line("antigravity", &line);
    assert_eq!(session.permission, ["--dangerously-skip-permissions"]);
    let bad = SessionModel::from_ledger_line("antigravity", &json!({"model": "-x", "effort": "X"}));
    assert_eq!(bad, SessionModel::default());
}

#[test]
fn opencode_preserves_model_and_auto_on_resume() {
    let short = SessionModel::read(
        "opencode",
        &json!({}),
        &argv(&["opencode", "-m", "morph/deepseek", "--auto"]),
        None,
    );
    assert_eq!(short.model.as_deref(), Some("morph/deepseek"));
    assert_eq!(short.resume_flags("opencode"), ["--model", "morph/deepseek", "--auto"]);

    let long = SessionModel::read(
        "opencode",
        &json!({}),
        &argv(&["opencode", "--model=morph/kimi"]),
        None,
    );
    assert_eq!(long.model.as_deref(), Some("morph/kimi"));
    assert_eq!(long.resume_flags("opencode"), ["--model", "morph/kimi"]);
}
