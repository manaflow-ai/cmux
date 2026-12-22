use super::*;

#[test]
fn a_late_list_must_keep_every_original_id_and_the_starting_selection() {
    let mut answer = json!({"configOptions": [
        {"id":"model", "currentValue":"a", "options":[{"value":"a"},{"value":"b"}]},
        {"id":"effort", "currentValue":"high"}
    ]});
    let before = answer.clone();
    for ids in [vec!["b"], vec!["a", "c", "d"], vec!["a", "b", "c", "c"]] {
        let rows: Vec<_> = ids.iter().map(|id| json!({"value":id})).collect();
        let option = json!({"id":"model","currentValue":"b","options":rows});
        assert!(discovered_models(&mut answer, &[option]).is_empty());
        assert_eq!(answer, before);
    }
    let provider = json!({"id":"model","currentValue":"b","options":[
        {"group":"existing","options":[{"value":"a"},{"value":"b"}]},
        {"group":"new","options":[{"value":"c"}]}
    ]});
    let update = [provider, json!({"id":"effort","currentValue":"low"})];
    assert_eq!(discovered_models(&mut answer, &update), ["c"]);
    assert!(discovered_models(&mut answer, &update).is_empty());
    assert_eq!(answer["configOptions"][0]["currentValue"], "a");
    assert_eq!(answer["configOptions"][1]["currentValue"], "high");
}

#[test]
fn a_probe_only_reads_new_options_from_its_own_session() {
    let reports = EarlyOptions::default();
    let update = |id| {
        json!({"sessionId":id,"update":{
            "sessionUpdate":"config_option_update","configOptions":[{"id":"model"}]
        }})
    };
    reports.note(&update("other"));
    assert!(reports.take_for("s1").is_none());
    reports.note(&update("s1"));
    assert_eq!(reports.take_for("s1"), Some(vec![json!({"id":"model"})]));
    assert!(reports.take_for("s1").is_none());
}

#[test]
fn a_provider_update_queued_with_session_new_reaches_the_first_walk_step() {
    let reports = EarlyOptions::default();
    let update = json!({"sessionId":"s1","update":{
        "sessionUpdate":"config_option_update","configOptions":[{
            "id":"model","currentValue":"b","options":[{"value":"a"},{"value":"b"}]
        }]
    }});
    reports.note(&update);
    let mut initial = reports.into_answer(json!({"sessionId":"s1","configOptions":[{
        "id":"model","currentValue":"a","options":[{"value":"a"}]
    }]}));
    let pending = reports.take_for("s1").expect("the walk can still read the new choices");
    assert_eq!(discovered_models(&mut initial, &pending), ["b"]);
    assert_eq!(initial["configOptions"][0]["currentValue"], "a");
}

#[test]
fn another_sessions_early_options_never_supply_a_missing_model() {
    let reports = EarlyOptions::default();
    reports.note(&json!({"sessionId":"other","update":{
        "sessionUpdate":"config_option_update","configOptions":[{"id":"model"}]
    }}));
    let answer = json!({"sessionId":"s1","configOptions":[]});
    assert_eq!(reports.into_answer(answer.clone()), answer);
}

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

#[tokio::test]
async fn a_slow_effort_reply_cannot_spend_the_time_reserved_to_publish_the_list() {
    let dir = tempfile::tempdir().unwrap();
    let profile: crate::config::HarnessProfile = serde_json::from_value(json!({
        "argv": ["python3", "-c", "import sys\nfor line in sys.stdin: pass"]
    }))
    .unwrap();
    let (inbound, _rx) = tokio::sync::mpsc::channel(16);
    let tap: crate::agent::Tap = std::sync::Arc::new(|_, _, _| true);
    let child = crate::agent::ChildAgent::spawn("pi", &profile, dir.path(), inbound, tap)
        .await
        .expect("start the silent adapter");
    let mut answer = json!({"sessionId":"s1","configOptions":[{
        "id":"model","currentValue":"a","options":[{"value":"a"},{"value":"b"}]
    }]});
    let before = answer.clone();
    // The caller needs its model list even when the 5 s selection is still pending.
    let result = tokio::time::timeout(
        Duration::from_secs(2),
        walk(&child, &mut answer, None, Instant::now() + Duration::from_millis(50)),
    )
    .await;
    child.kill().await;
    assert!(result.expect("the walk observed its deadline").is_empty());
    assert_eq!(answer, before);
}

fn on_path(names: &'static [&'static str]) -> impl Fn(&str) -> Option<String> {
    move |name| names.contains(&name).then(|| format!("/opt/bin/{name}"))
}

/// The 2026-12-13 live sweep: OpenRouter answered levels for 217 of its 352 models once each was
/// selected, but its profile's family is `openrouter` (and Copilot's through OpenCode is
/// `github-copilot`), so a walk gated on the family `opencode` skipped both. What the probe runs
/// decides: OpenCode's own `acp`.
#[test]
fn opencode_backed_provider_harnesses_are_walked() {
    let found = crate::config::discover_harnesses_from(None, &on_path(&["opencode"]));
    for name in ["opencode", "openrouter", "github-copilot"] {
        let profile = found.get(name).unwrap_or_else(|| panic!("{name} discovered"));
        assert!(probe_walks(name, profile), "{name}: runs {:?} and is not walked", profile.argv);
    }
}

/// pi-acp 0.0.36 names the levels of the model it runs alone: Opus 5.5 low..max, Opus 4.x and Haiku
/// 4.5 off and minimal besides. Switching a model on its throwaway session persists nothing (pi's RPC
/// `set_model` calls `setModel` without `persist`), so its probe walks it too.
#[test]
fn pi_is_walked() {
    let found = crate::config::discover_harnesses_from(None, &on_path(&["pi", "pi-acp"]));
    let pi = found.get("pi").expect("pi discovered");
    assert!(probe_walks("pi", pi));
}

/// A harness whose model switch may be the person's saved default is never walked.
#[test]
fn other_harnesses_are_not_walked() {
    let found = crate::config::discover_harnesses_from(
        None,
        &on_path(&["gemini", "claude", "kiro-cli", "grok", "copilot"]),
    );
    for (name, profile) in &found {
        assert!(!probe_walks(name, profile), "{name} ({:?}) is walked", profile.argv);
    }
}

/// A stand-in pi-acp: `session/new` runs Opus 5.5 (low..max); selecting Haiku 4.5 answers its own
/// `thought_level` levels with `off` and `minimal`, as the real adapter does.
const FAKE_PI: &str = r#"
import json, sys
levels = {"anthropic/claude-opus-5-5": ["low", "medium", "high", "xhigh", "max"],
          "anthropic/claude-haiku-4-5": ["off", "minimal", "low", "medium", "high"]}
def options(model):
    return [{"type": "select", "id": "model", "category": "model", "currentValue": model,
             "options": [{"value": m, "name": m} for m in levels]},
            {"type": "select", "id": "thought_level", "category": "thought_level", "currentValue": "low",
             "options": [{"value": v, "name": "Thinking: " + v} for v in levels[model]]}]
for line in sys.stdin:
    msg = json.loads(line)
    if "id" not in msg:
        continue
    params = msg.get("params") or {}
    if msg["method"] == "session/set_config_option":
        result = {"configOptions": options(params["value"])}
    else:
        result = {}
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": result}) + "\n")
    sys.stdout.flush()
"#;

#[tokio::test]
async fn the_walk_reads_pi_levels_per_model() {
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("fake_pi.py");
    std::fs::write(&script, FAKE_PI).unwrap();
    let profile: crate::config::HarnessProfile =
        serde_json::from_value(json!({"argv": ["/usr/bin/env", "python3", script]})).unwrap();
    let (inbound, _rx) = tokio::sync::mpsc::channel(16);
    let tap: crate::agent::Tap = std::sync::Arc::new(|_, _, _| true);
    let child = crate::agent::ChildAgent::spawn("pi", &profile, dir.path(), inbound, tap)
        .await
        .expect("the stand-in agent starts");
    let mut session_new = json!({
        "sessionId": "s1",
        "configOptions": [{
            "type": "select", "id": "model", "category": "model",
            "currentValue": "anthropic/claude-opus-5-5",
            "options": [
                {"value": "anthropic/claude-opus-5-5", "name": "Opus 5.5"},
                {"value": "anthropic/claude-haiku-4-5", "name": "Haiku 4.5"},
            ],
        }],
    });
    let walked = walk(&child, &mut session_new, None, Instant::now() + WALK_BUDGET).await;
    child.kill().await;
    assert_eq!(
        walked.get("anthropic/claude-haiku-4-5").map(Vec::as_slice),
        Some(&["off", "minimal", "low", "medium", "high"].map(str::to_owned)[..]),
    );
}

/// Stand-in `cursor-agent acp` (cursor-agent 2026.12.10, signed in, 2026-12-14): switches to
/// parameterized mode only when `initialize` advertises `clientCapabilities._meta.parameterizedModelPicker`.
/// Without it, Cursor serves flat bracketed default variants with no reasoning or Fast options.
/// Also fails if a probe calls `session/set_config_option` (which would mutate `cli-config.json`).
const FAKE_CURSOR: &str = r#"
import json, sys
parameterized = False
CATALOG = [
    {"value": "default", "name": "Auto", "configOptions": []},
    {"value": "grok-4.6", "name": "Grok 4.6", "configOptions": [
        {"id": "effort", "name": "Effort", "category": "thought_level", "type": "select", "currentValue": "high",
         "options": [{"value": v, "name": v} for v in ["low", "medium", "high", "xhigh"]]},
        {"id": "fast", "name": "Fast", "category": "model_config", "type": "select", "currentValue": "true",
         "options": [{"value": "false", "name": "Off"}, {"value": "true", "name": "Fast"}]},
    ]},
    {"value": "claude-opus-5-5", "name": "Claude Opus 5.5", "configOptions": [
        {"id": "effort", "name": "Effort", "category": "thought_level", "type": "select", "currentValue": "medium",
         "options": [{"value": v, "name": v} for v in ["low", "medium", "high", "xhigh", "max"]]},
        {"id": "fast", "name": "Fast", "category": "model_config", "type": "select", "currentValue": "false",
         "options": [{"value": "false", "name": "Off"}, {"value": "true", "name": "Fast"}]},
    ]},
    {"value": "claude-opus-5", "name": "Claude Opus 5", "configOptions": [
        {"id": "thinking", "name": "Thinking", "category": "thought_level", "type": "select", "currentValue": "true",
         "options": [{"value": "false", "name": "Off"}, {"value": "true", "name": "On"}]},
        {"id": "effort", "name": "Effort", "category": "thought_level", "type": "select", "currentValue": "high",
         "options": [{"value": v, "name": v} for v in ["low", "medium", "high", "xhigh", "max"]]},
        {"id": "fast", "name": "Fast", "category": "model_config", "type": "select", "currentValue": "false",
         "options": [{"value": "false", "name": "Off"}, {"value": "true", "name": "Fast"}]},
    ]},
    {"value": "composer-2.5", "name": "Composer 2.5", "configOptions": [
        {"id": "fast", "name": "Fast", "category": "model_config", "type": "select", "currentValue": "true",
         "options": [{"value": "false", "name": "Off"}, {"value": "true", "name": "Fast"}]},
    ]},
    {"value": "claude-opus-4-5", "name": "Claude Opus 4.5", "configOptions": [
        {"id": "thinking", "name": "Thinking", "category": "thought_level", "type": "select", "currentValue": "true",
         "options": [{"value": "false", "name": "Off"}, {"value": "true", "name": "On"}]},
    ]},
    {"value": "gpt-5.4", "name": "GPT-5.4", "configOptions": [
        {"id": "reasoning", "name": "Reasoning", "category": "thought_level", "type": "select", "currentValue": "medium",
         "options": [{"value": v, "name": v} for v in ["none", "low", "medium", "high", "extra-high"]]},
    ]},
]
for line in sys.stdin:
    msg = json.loads(line)
    if "id" not in msg:
        continue
    method = msg["method"]
    params = msg.get("params") or {}
    if method == "initialize":
        meta = (params.get("clientCapabilities") or {}).get("_meta") or {}
        parameterized = bool(meta.get("parameterizedModelPicker"))
        result = {"protocolVersion": 1, "agentCapabilities": {}}
    elif method == "session/new":
        if parameterized:
            opts = [{"id": "model", "category": "model", "type": "select", "currentValue": "default",
                     "options": [{"value": m["value"], "name": m["name"]} for m in CATALOG]}]
            avail = [{"modelId": m["value"], "name": m["name"]} for m in CATALOG]
            result = {"sessionId": "s1", "configOptions": opts, "models": {"currentModelId": "default", "availableModels": avail}}
        else:
            avail = [{"modelId": "default[]", "name": "Auto"},
                     {"modelId": "grok-4.6[effort=high,fast=true]", "name": "grok-4.6"},
                     {"modelId": "claude-opus-5-5[context=300k,effort=medium,fast=false]", "name": "claude-opus-5-5"}]
            opts = [{"id": "model", "category": "model", "type": "select", "currentValue": "default[]",
                     "options": [{"value": m["modelId"], "name": m["name"]} for m in avail]}]
            result = {"sessionId": "s1", "configOptions": opts, "models": {"currentModelId": "default[]", "availableModels": avail}}
    elif method == "cursor/list_available_models":
        result = {"models": CATALOG}
    elif method == "session/set_config_option":
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "error": {"code": -32000, "message": "probe must not call set_config_option on cursor"}}) + "\n")
        sys.stdout.flush()
        continue
    else:
        result = {}
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": result}) + "\n")
    sys.stdout.flush()
"#;

#[test]
fn cursor_initialize_enables_parameterized_model_picker() {
    let init = crate::hub::pool::initialize_params();
    assert_eq!(
        init.pointer("/clientCapabilities/_meta/parameterizedModelPicker"),
        Some(&json!(true)),
        "live ACP sessions must opt into Cursor's parameterized model picker: {init}"
    );
}

#[tokio::test]
async fn a_cursor_probe_reads_parameterized_efforts_and_fast_without_mutating_selection() {
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("fake_cursor.py");
    std::fs::write(&script, FAKE_CURSOR).unwrap();
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {
            "cursor": {"argv": ["/usr/bin/env", "python3", script]}
        }
    }))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let profile = cfg.harnesses.get("cursor").unwrap().clone();
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = crate::hub::Hub::new(cfg, store);
    hub.probe_one("cursor", &profile).await.expect("cursor probe succeeds");
    let list = hub.model_lists.acp_list("cursor").expect("cursor models recorded");
    assert_eq!(
        list.efforts.get("grok-4.6").map(Vec::as_slice),
        Some(&["low", "medium", "high", "xhigh"].map(str::to_owned)[..]),
    );
    assert_eq!(
        list.efforts.get("claude-opus-5-5").map(Vec::as_slice),
        Some(&["low", "medium", "high", "xhigh", "max"].map(str::to_owned)[..]),
    );
    // When a model advertises both boolean `thinking` and multi-level `effort`, `effort` wins.
    assert_eq!(
        list.efforts.get("claude-opus-5").map(Vec::as_slice),
        Some(&["low", "medium", "high", "xhigh", "max"].map(str::to_owned)[..]),
    );
    assert_eq!(
        list.efforts.get("claude-opus-4-5").map(Vec::as_slice),
        Some(&["false", "true"].map(str::to_owned)[..]),
    );
    assert_eq!(
        list.efforts.get("gpt-5.4").map(Vec::as_slice),
        Some(&["none", "low", "medium", "high", "extra-high"].map(str::to_owned)[..]),
    );
    assert_eq!(list.efforts.get("composer-2.5"), None);
    assert_eq!(list.fast.get("grok-4.6"), Some(&true));
    assert_eq!(list.fast.get("composer-2.5"), Some(&true));
    assert_eq!(list.fast.get("gpt-5.4"), Some(&false));
}

/// DeepSeek CLI (`dsh acp` 0.3.0-rc.2, live 2026-12-14) lists grouped models
/// (`deepseek-v4-flash`, `DeepSeek-V4.1-Flash`, `DeepSeek-V4-Pro`) and reports `reasoning_effort`
/// (`off`, `low`, `high`, `max`) for the currently selected model only; switching models on its
/// throwaway session persists no default, so its probe walks all listed models.
#[test]
fn deepseek_is_walked_and_lists_grouped_models() {
    let found = crate::config::discover_harnesses_from(None, &on_path(&["dsh"]));
    let deepseek = found.get("deepseek").expect("deepseek discovered");
    assert!(probe_walks("deepseek", deepseek), "deepseek ({:?}) must be walked", deepseek.argv);
    let options = [json!({
        "id": "model", "category": "model", "type": "select",
        "currentValue": "[\"deepseek-official\",\"deepseek-v4-flash\"]",
        "options": [
            {"group": "deepseek-official", "name": "DeepSeek API", "options": [
                {"value": "[\"deepseek-official\",\"deepseek-v4-flash\"]", "name": "deepseek-v4-flash"},
            ]},
            {"group": "deepseek-account", "name": "DeepSeek Account", "options": [
                {"value": "[\"deepseek-account\",\"deepseek-flash\"]", "name": "DeepSeek-V4.1-Flash"},
                {"value": "[\"deepseek-account\",\"deepseek-v4-pro\"]", "name": "DeepSeek-V4-Pro"},
            ]},
        ],
    })];
    assert_eq!(
        listed_models(&options),
        ["[\"deepseek-account\",\"deepseek-flash\"]", "[\"deepseek-account\",\"deepseek-v4-pro\"]",]
    );
}

#[test]
fn signed_in_antigravity_empty_answer_is_retryable_but_signed_out_is_not() {
    let empty = json!({"sessionId": "s1", "configOptions": [], "models": {"availableModels": []}});
    let with_model = json!({
        "sessionId": "s1",
        "models": {"availableModels": [{"modelId": "gemini-4-neon", "name": "Gemini 4 Neon"}]}
    });
    assert!(antigravity_empty_retryable("antigravity", &empty, Some(true)).is_some());
    assert!(antigravity_empty_retryable("antigravity", &with_model, Some(true)).is_none());
    assert!(antigravity_empty_retryable("antigravity", &empty, Some(false)).is_none());
    assert!(antigravity_empty_retryable("antigravity", &empty, None).is_none());
    assert!(antigravity_empty_retryable("claude", &empty, Some(true)).is_none());
}
