//! Grok's per-model reasoning levels and Speed switch, read from each model's `_meta`.
use super::*;

/// Grok 2.0.15 (`grok agent stdio`, signed in) names no effort option: each model's levels are
/// in its own `models.availableModels[]._meta.reasoningEfforts` (shape trimmed from its real
/// `session/new` answer, 2026-12-13). The picker showed Reasoning: None for Claude Opus 5.5 under
/// Grok, which offers Low to Max; Composer 2.5 lists none (only a Speed option) and keeps none.
fn grok_available() -> Value {
    let level = |id: &str, label: &str, default: bool| json!({"id": id, "value": id, "label": label, "description": null, "default": default});
    json!({
        "currentModelId": "grok-4.7",
        "availableModels": [
            {"modelId": "grok-4.7", "name": "Grok 4.7", "_meta": {"supportsReasoningEffort": true,
                "reasoningEfforts": [level("low", "Low", false), level("medium", "Medium", false), level("high", "High", true)],
                "reasoningEffort": "high"}},
            {"modelId": "composer-2.5", "name": "Composer 2.5", "_meta": {"totalContextTokens": 200000,
                "modelOptions": [{"id": "fast", "name": "Speed", "kind": "boolean",
                    "values": [{"value": "false", "name": "Standard"}, {"value": "true", "name": "Fast"}], "currentValue": "false"}]}},
            {"modelId": "claude-opus-5-5", "name": "Claude Opus 5.5", "_meta": {"supportsReasoningEffort": true,
                "reasoningEfforts": [level("low", "Low", false), level("medium", "Medium", true), level("high", "High", false),
                    level("xhigh", "Extra High", false), level("max", "Max", false)],
                "reasoningEffort": "medium"}},
        ],
    })
}

#[tokio::test]
async fn grok_lists_each_models_own_reasoning_levels_from_its_model_meta() {
    let hub = hub(&["grok", "agent", "stdio"]);
    let options = model_options(&["grok-4.7", "composer-2.5", "claude-opus-5-5"]);
    assert!(hub.remember_models_from(
        "acme",
        Some(&options),
        Some(&grok_available()),
        hub.model_lists.stamp()
    ));
    let efforts = hub.model_lists.acp_list("acme").unwrap().efforts;
    assert_eq!(efforts["claude-opus-5-5"], ["low", "medium", "high", "xhigh", "max"]);
    assert_eq!(efforts["grok-4.7"], ["low", "medium", "high"]);
    assert!(!efforts.contains_key("composer-2.5"));
}

/// A Grok chat on Opus 5.5 shows its levels, and a pick goes to Grok as `session/set_model` with
/// `_meta.reasoningEffort` (Grok answers `unknown config option` to every effort option id and
/// reports `model_changed … reasoning_effort` for this form, checked live 2026-12-13).
#[cfg(unix)]
#[tokio::test]
async fn a_grok_chat_offers_its_models_levels_and_sets_them_through_set_model_meta() {
    let dir = tempfile::tempdir().unwrap();
    let log = dir.path().join("calls.jsonl");
    let mut available = grok_available();
    available["currentModelId"] = json!("claude-opus-5-5");
    let script = format!(
        r#"
import json, sys
log = open({log:?}, "a")
for line in sys.stdin:
    msg = json.loads(line)
    m, i = msg.get("method"), msg.get("id")
    if i is None:
        continue
    log.write(json.dumps({{"method": m, "params": msg.get("params")}}) + "\n"); log.flush()
    if m == "initialize":
        print(json.dumps({{"jsonrpc": "2.0", "id": i, "result": {{"protocolVersion": 1, "agentCapabilities": {{"loadSession": True}}, "authMethods": []}}}}), flush=True)
    elif m in ("session/new", "session/load"):
        print(json.dumps({{"jsonrpc": "2.0", "id": i, "result": {{"sessionId": "grok-1", "configOptions": json.loads({options:?}), "models": json.loads({models:?})}}}}), flush=True)
    elif m == "session/set_config_option":
        print(json.dumps({{"jsonrpc": "2.0", "id": i, "error": {{"code": -32602, "message": "Invalid params", "data": "unknown config option: " + msg["params"]["configId"]}}}}), flush=True)
    else:
        print(json.dumps({{"jsonrpc": "2.0", "id": i, "result": {{}}}}), flush=True)
"#,
        options = model_options(&["claude-opus-5-5", "composer-2.5"]).to_string(),
        models = available.to_string(),
    );
    let hub = hub(&["python3", "-c", &script]);
    let mut meta = session_meta(
        "acme",
        Some(model_options(&["claude-opus-5-5", "composer-2.5"])),
        Some(available.clone()),
    );
    meta.harness_argv = vec!["python3".into(), "-c".into(), script.clone()];
    let session = hub.insert_test_session(meta);

    let shown = hub.session_detail(&session)["configOptions"].clone();
    let effort =
        shown.as_array().unwrap().iter().find(|o| o["category"] == "thought_level").cloned();
    let effort = effort.expect("Opus 5.5 under Grok offers its levels");
    let levels: Vec<_> =
        effort["options"].as_array().unwrap().iter().map(|o| o["value"].clone()).collect();
    assert_eq!(levels, ["low", "medium", "high", "xhigh", "max"]);
    assert_eq!(effort["currentValue"], "medium");

    hub.set_config(&session, "effort", json!("max")).await.unwrap();
    let calls = std::fs::read_to_string(&log).unwrap_or_default();
    let set: Vec<Value> = calls.lines().map(|l| serde_json::from_str(l).unwrap()).collect();
    let last = set
        .iter()
        .rev()
        .find(|c| c["method"] == "session/set_model")
        .expect("effort sent as set_model");
    assert_eq!(last["params"]["modelId"], "claude-opus-5-5");
    assert_eq!(last["params"]["_meta"]["reasoningEffort"], "max");
    assert!(!set.iter().any(|c| c["method"] == "session/set_config_option"));
    let shown = hub.session_detail(&session)["configOptions"].clone();
    let effort = shown
        .as_array()
        .unwrap()
        .iter()
        .find(|o| o["category"] == "thought_level")
        .unwrap()
        .clone();
    assert_eq!(effort["currentValue"], "max");
    assert_eq!(current_effort(&session.meta()).as_deref(), Some("max"));
    assert!(hub.set_config(&session, "effort", json!("ultra")).await.is_err());

    // Composer 2.5 lists no levels: no effort option is made up for it.
    let mut composer = grok_available();
    composer["currentModelId"] = json!("composer-2.5");
    let mut meta = session_meta("acme", Some(model_options(&["composer-2.5"])), Some(composer));
    meta.id = "composer-chat".into();
    let session = hub.insert_test_session(meta);
    let shown = hub.session_detail(&session)["configOptions"].clone();
    assert!(!shown.as_array().unwrap().iter().any(|o| o["category"] == "thought_level"));
}

/// Grok's signed-in `session/new` (2.0.15, live 2026-12-13): 23 of its 56 models carry a Speed
/// switch in `models.availableModels[]._meta.modelOptions` (`fast`, Standard/Fast as
/// "false"/"true"); the others (Claude Haiku 4.5 here) list none. The running model's switch is
/// also the session's `fast` config option. The picker drew no Fast row before a Grok chat
/// opened, since the catalog named no model fast (the person, 2026-12-13: "some of the models in
/// the different harnesses may have fast mode").
fn grok_with_speed() -> (Value, Value) {
    let speed = json!([{"id": "fast", "name": "Speed", "kind": "boolean",
        "values": [{"value": "false", "name": "Standard"}, {"value": "true", "name": "Fast"}], "currentValue": "false"}]);
    let mut available = grok_available();
    for model in available["availableModels"].as_array_mut().unwrap() {
        if model["modelId"] != "composer-2.5" {
            model["_meta"]["modelOptions"] = speed.clone();
        }
    }
    available["availableModels"].as_array_mut().unwrap().push(
        json!({"modelId": "claude-haiku-4-5", "name": "Claude Haiku 4.5", "_meta": {"totalContextTokens": 200000}}),
    );
    let mut options =
        model_options(&["grok-4.7", "composer-2.5", "claude-opus-5-5", "claude-haiku-4-5"]);
    options
        .as_array_mut()
        .unwrap()
        .push(json!({"id": "fast", "name": "Speed", "type": "select", "currentValue": "false",
        "options": [{"value": "false", "name": "Standard"}, {"value": "true", "name": "Fast"}]}));
    (options, available)
}

#[tokio::test]
async fn grok_marks_the_models_that_list_a_speed_switch_fast_and_the_rest_not() {
    let hub = hub(&["grok", "agent", "stdio"]);
    let (options, available) = grok_with_speed();
    assert!(hub.remember_models_from(
        "acme",
        Some(&options),
        Some(&available),
        hub.model_lists.stamp()
    ));
    let fast = hub.model_lists.acp_list("acme").unwrap().fast;
    for id in ["grok-4.7", "composer-2.5", "claude-opus-5-5"] {
        assert_eq!(fast.get(id), Some(&true), "{id}: {fast:?}");
    }
    assert_eq!(fast.get("claude-haiku-4-5"), Some(&false), "{fast:?}");

    let catalog = hub.models_catalog().await;
    let row = catalog["harnesses"]
        .as_array()
        .unwrap()
        .iter()
        .find(|h| h["harness"] == "acme")
        .unwrap()
        .clone();
    let model = |id: &str| {
        row["models"].as_array().unwrap().iter().find(|m| m["id"] == id).unwrap().clone()
    };
    assert_eq!(model("composer-2.5")["fast"], json!(true));
    assert_eq!(model("claude-opus-5-5")["fast"], json!(true));
    assert_eq!(model("claude-haiku-4-5")["fast"], json!(false));
}

/// An agent that names no Speed anywhere (OpenCode, Pi, Muse, DeepSeek: none did, live
/// 2026-12-13) leaves fast unsaid, so a curated catalog's Fast still stands.
#[tokio::test]
async fn an_agent_with_no_speed_switch_says_nothing_about_fast() {
    let hub = hub(&["opencode", "acp"]);
    assert!(hub.remember_models_from(
        "acme",
        Some(&model_options(&["a", "b"])),
        None,
        hub.model_lists.stamp()
    ));
    assert!(hub.model_lists.acp_list("acme").unwrap().fast.is_empty());
}

/// The Speed marks outlive a restart: the probe's disk cache keeps them with the levels.
#[tokio::test]
async fn grok_speed_marks_survive_the_acp_model_cache() {
    let dir = tempfile::tempdir().unwrap();
    let hub = hub(&["grok", "agent", "stdio"]);
    let (options, available) = grok_with_speed();
    assert!(remember_and_keep(&hub, dir.path(), "acme", Some(&options), Some(&available)).await);
    let read = crate::live_models::AcpCache::new(dir.path().to_path_buf()).load_all();
    let fast = &read["acme"].list.fast;
    assert_eq!(fast.get("composer-2.5"), Some(&true), "{fast:?}");
    assert_eq!(fast.get("claude-haiku-4-5"), Some(&false), "{fast:?}");
}
