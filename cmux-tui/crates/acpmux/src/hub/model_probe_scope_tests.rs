//! GitHub Copilot (OpenCode) and OpenRouter run `opencode acp`, which lists every provider it
//! loaded: OpenCode's own free `opencode/*` models and the person's custom providers. The person's
//! Mac, 2026-12-14: OpenCode 1.19.6 signed in to Copilot (`auth.json` holds a `github-copilot`
//! OAuth entry) loaded no `github-copilot` provider (`opencode models github-copilot`: "Provider
//! not found"), and the Copilot tab listed OpenCode's 87 free models and 3 `morph-ultra/*` ones as
//! Copilot's. Each tab keeps only its own provider's models.
use super::*;

fn copilot_hub() -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({"harnesses": {
        "github-copilot": {"argv": ["opencode", "acp"], "family": "github-copilot", "env": {"GITHUB_TOKEN": "test"}},
        "openrouter": {"argv": ["opencode", "acp"], "family": "openrouter", "env": {"OPENROUTER_API_KEY": "test"}},
    }}))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

fn ids(hub: &Hub, harness: &str) -> Vec<String> {
    hub.model_lists.acp(harness).unwrap_or_default().into_iter().map(|(id, _)| id).collect()
}

#[tokio::test]
async fn the_copilot_tab_keeps_only_github_copilots_models() {
    let hub = copilot_hub();
    let options = model_options(&[
        "opencode/big-pickle",
        "github-copilot/gpt-5-mini",
        "morph-ultra/morph-dsv41flash",
        "github-copilot/claude-opus-5.5",
        "github-copilot-enterprise/gpt-5.5",
    ]);
    hub.remember_models_from("github-copilot", Some(&options), None, hub.model_lists.stamp());
    assert_eq!(
        ids(&hub, "github-copilot"),
        [
            "github-copilot/gpt-5-mini",
            "github-copilot/claude-opus-5.5",
            "github-copilot-enterprise/gpt-5.5"
        ]
    );
}

#[tokio::test]
async fn the_openrouter_tab_keeps_only_openrouters_models() {
    let hub = copilot_hub();
    let options =
        model_options(&["opencode/big-pickle", "openrouter/openai/gpt-5.4-mini", "morph-ultra/x"]);
    hub.remember_models_from("openrouter", Some(&options), None, hub.model_lists.stamp());
    assert_eq!(ids(&hub, "openrouter"), ["openrouter/openai/gpt-5.4-mini"]);
}

/// Signed in, but OpenCode loaded no Copilot provider. OpenCode 1.19.6 drops it now and then with
/// a valid sign-in (the person's Mac, 2026-12-15: 3 of 5 runs listed 29 Copilot models, later runs
/// "Provider not found"), so a login cannot fix it: the probe fails as transient, retried within
/// its bound (Checking, then Unavailable with Refresh), never read as Copilot's sign-in and never
/// served OpenCode's free models as Copilot's.
#[tokio::test]
async fn a_signed_in_copilot_whose_opencode_lists_no_copilot_model_is_retried_not_a_sign_in() {
    let script = r#"
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    m, i = msg.get("method"), msg.get("id")
    if i is None:
        continue
    if m == "initialize":
        result = {"protocolVersion": 1, "authMethods": []}
    elif m == "session/new":
        result = {"sessionId": "s1", "configOptions": [{"id": "model", "name": "Model", "category": "model", "type": "select",
            "currentValue": "opencode/big-pickle", "options": [{"value": "opencode/big-pickle", "name": "OpenCode/Big Pickle"},
            {"value": "morph-ultra/x", "name": "Morph/X"}]}]}
    else:
        result = {}
    print(json.dumps({"jsonrpc": "2.0", "id": i, "result": result}), flush=True)
"#;
    let mut cfg: Config = serde_json::from_value(json!({"harnesses": {"github-copilot": {
        "argv": ["python3", "-c", script], "family": "github-copilot", "env": {"GITHUB_TOKEN": "test"},
    }}}))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let profile = hub.config.read().await.harnesses["github-copilot"].clone();
    let refused = hub.probe_one("github-copilot", &profile).await.expect_err("no Copilot model");
    let message = refused.to_string();
    assert!(!crate::recovery::probe_needs_person(&message), "{message}");
    assert!(!crate::recovery::probe_wants_sign_in(&message), "{message}");
    assert!(message.contains("GitHub Copilot"), "{message}");
    assert!(ids(&hub, "github-copilot").is_empty());
}

/// A disk copy kept before scoping (the person's: 87 `opencode/*` and 3 `morph-ultra/*` models
/// under Copilot) is served with only Copilot's models, never the borrowed ones.
#[test]
fn a_kept_copilot_list_serves_only_copilots_models() {
    let mut list = crate::live_models::AcpModelList {
        models: vec![
            ("opencode/big-pickle".into(), "Big Pickle".into()),
            ("morph-ultra/x".into(), "X".into()),
            ("github-copilot/gpt-5-mini".into(), "GPT-5 mini".into()),
        ],
        efforts: [("opencode/big-pickle".to_owned(), vec!["high".to_owned()])].into(),
        ..Default::default()
    };
    super::super::provider_scope::scope_list("github-copilot", &mut list);
    let ids: Vec<_> = list.models.iter().map(|(id, _)| id.as_str()).collect();
    assert_eq!(ids, ["github-copilot/gpt-5-mini"]);
    assert!(list.efforts.is_empty());
}

/// OpenRouter listing none of its own models still owes its connection (unchanged).
#[test]
fn an_openrouter_with_none_of_its_own_models_still_owes_its_connection() {
    let answer = json!({"configOptions": [{"id": "model", "options": [{"value": "opencode/big-pickle"}]}]});
    let refusal = super::super::provider_scope::none_of_its_own("openrouter", &answer).unwrap();
    assert!(crate::recovery::probe_needs_person(&refusal), "{refusal}");
}
