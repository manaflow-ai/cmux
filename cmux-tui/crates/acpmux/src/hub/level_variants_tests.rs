use super::*;

fn agy_options(current: &str) -> Value {
    json!([{
        "id": "model", "category": "model", "type": "select", "currentValue": current,
        "options": [
            {"value": "gemini-4-neon", "name": "Gemini 4 Neon"},
            {"value": "gemini-3.8-flash", "name": "Gemini 3.8 Flash"},
            {"value": "gpt-oss-120b-medium", "name": "GPT-OSS 120B (Medium)"},
        ],
    }])
}

fn agy_models(current: &str) -> Value {
    let ids = [
        "gemini-4-neon-low",
        "gemini-4-neon-medium",
        "gemini-4-neon-high",
        "gemini-3.8-flash-low",
        "gemini-3.8-flash-high",
        "gpt-oss-120b-medium",
    ];
    json!({
        "currentModelId": current,
        "availableModels": ids.iter().map(|id| json!({"modelId": id, "name": id})).collect::<Vec<_>>(),
    })
}

fn ours(options: &Value) -> Option<&Value> {
    options.as_array()?.iter().find(|o| o["id"] == LEVEL_ID)
}

/// Leo, 2026-11-30 (ask-7704d8ac60): "and then i cant pick any reasoning levels". An Antigravity
/// chat on Gemini 4 Neon High gets a Reasoning option with that model's levels, at High.
#[test]
fn antigravity_chat_gets_its_models_levels() {
    let models = agy_models("gemini-4-neon-high");
    let options = with_levels(agy_options("gemini-4-neon"), Some(&models));
    let level = ours(&options).expect("a level option");
    assert_eq!(level["category"], "thought_level");
    assert_eq!(level["currentValue"], "high");
    let values: Vec<&str> =
        level["options"].as_array().unwrap().iter().map(|o| o["value"].as_str().unwrap()).collect();
    assert_eq!(values, ["low", "medium", "high"]);
    assert_eq!(model_for(Some(&options), "low").as_deref(), Some("gemini-4-neon-low"));
    assert_eq!(model_for(Some(&options), "xhigh"), None);
}

/// The other model's levels once the chat moves to it; its level stays unknown until the agent
/// names the variant.
#[test]
fn levels_follow_the_running_model() {
    let models = agy_models("gemini-4-neon-high");
    let options = with_levels(agy_options("gemini-3.8-flash"), Some(&models));
    let level = ours(&options).unwrap();
    assert_eq!(level["options"].as_array().unwrap().len(), 2);
    assert!(level.get("currentValue").is_none());
    assert_eq!(model_for(Some(&options), "high").as_deref(), Some("gemini-3.8-flash-high"));
}

/// Applied twice, one option; a model with no variants, none.
#[test]
fn rewrites_are_idempotent_and_skip_plain_models() {
    let models = agy_models("gemini-4-neon-low");
    let once = with_levels(agy_options("gemini-4-neon"), Some(&models));
    let twice = with_levels(once.clone(), Some(&models));
    assert_eq!(once, twice);
    let plain =
        with_levels(agy_options("gpt-oss-120b-medium"), Some(&agy_models("gpt-oss-120b-medium")));
    assert!(ours(&plain).is_none());
}

/// A harness with its own level option (Claude Code, Codex) is left as it is.
#[test]
fn an_agents_own_level_option_wins() {
    let mut options = agy_options("gemini-4-neon");
    options.as_array_mut().unwrap().push(json!({
        "id": "effort", "category": "thought_level", "type": "select", "currentValue": "high",
        "options": [{"value": "high", "name": "High"}],
    }));
    let models = agy_models("gemini-4-neon-high");
    let out = with_levels(options.clone(), Some(&models));
    assert_eq!(out, options);
}

/// The legacy model list alone (no model option) still names the levels.
#[test]
fn legacy_models_alone_name_the_levels() {
    let models = agy_models("gemini-3.8-flash-low");
    let options = with_levels(json!([]), Some(&models));
    let level = ours(&options).unwrap();
    assert_eq!(level["currentValue"], "low");
    assert_eq!(model_for(Some(&options), "high").as_deref(), Some("gemini-3.8-flash-high"));
}
