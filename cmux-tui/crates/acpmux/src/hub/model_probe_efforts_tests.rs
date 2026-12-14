use super::*;

#[test]
fn the_walk_asks_for_every_listed_model_but_the_running_one() {
    let options = [json!({
        "id": "model", "category": "model", "type": "select", "currentValue": "opencode/big-pickle",
        "options": [
            {"value": "opencode/big-pickle", "name": "Big Pickle"},
            {"value": "openrouter/openai/gpt-5.5", "name": "GPT-5.5"},
        ],
    })];
    assert_eq!(listed_models(&options), ["openrouter/openai/gpt-5.5"]);
    assert!(walks_models("opencode"));
    assert!(!walks_models("claude"));
}
