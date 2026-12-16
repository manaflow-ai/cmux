//! The list acpmux ships for Antigravity (`bundled_models.rs`), served at a cold start until
//! `agy acp` answers once.

// `model_probe`'s scope: the probe's own methods (`remember_models_from`) are its module's.
use super::super::*;
use crate::config::StoreMode;

const BUNDLED: [&str; 8] = [
    "gemini-4-neon",
    "gemini-4-carbon",
    "gemini-4-hydrogen",
    "gemini-pro-orchestrator-neon",
    "gemini-pro-orchestrator",
    "gemini-pro-orchestrator-argon",
    "claude-opus-5-5",
    "claude-sonnet-5-5",
];

fn hub_of(name: &str, argv: &[&str]) -> Arc<Hub> {
    let mut cfg: Config =
        serde_json::from_value(json!({"harnesses": {name: {"argv": argv}}})).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

fn agy_hub() -> Arc<Hub> {
    hub_of("antigravity", &["/opt/agy/bin/agy", "acp"])
}

async fn row(hub: &Hub, name: &str) -> Value {
    let catalog = hub.models_catalog().await;
    catalog["harnesses"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|h| h["harness"] == name)
        .cloned()
        .unwrap_or_default()
}

async fn ids(hub: &Hub, name: &str) -> Vec<String> {
    row(hub, name).await["models"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|m| m["id"].as_str().map(str::to_owned))
        .collect()
}

async fn efforts(hub: &Hub, name: &str, model: &str) -> Value {
    let row = row(hub, name).await;
    row["models"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|m| m["id"] == model)
        .map(|m| m["efforts"].clone())
        .unwrap_or_default()
}

/// What `agy acp` answers: its model option (and, here, no level option), as a probe reads it.
async fn agy_answers(hub: &Arc<Hub>, dir: &std::path::Path, models: &[(&str, &str)]) -> bool {
    let options = json!([{
        "id": "model", "category": "model", "type": "select", "currentValue": models[0].0,
        "options": models.iter().map(|(id, name)| json!({"value": id, "name": name})).collect::<Vec<_>>(),
    }]);
    let profile = hub.config.read().await.harnesses["antigravity"].clone();
    let now = hub.model_lists.stamp();
    let changed = hub.remember_models_from("antigravity", Some(&options), None, now);
    hub.keep_probed_models_in(dir.to_path_buf(), "antigravity", &profile, changed).await;
    changed
}

/// 2026-12-16: at a cold start the picker's Antigravity tab read "No models yet" for minutes while
/// `agy acp` waited its turn to be probed. With no list of this machine's on disk, acpmux serves
/// the one it ships at once, `agy`'s own ids with their levels, stale so the probe still runs.
#[tokio::test]
async fn a_cold_start_serves_agys_bundled_list_until_its_probe_answers() {
    let dir = tempfile::tempdir().unwrap();
    let hub = agy_hub();
    hub.load_acp_cache_from(dir.path().to_path_buf()).await;
    assert_eq!(ids(&hub, "antigravity").await, BUNDLED);
    assert_eq!(
        efforts(&hub, "antigravity", "gemini-4-neon").await,
        json!(["low", "medium", "high", "xhigh"])
    );
    assert!(row(&hub, "antigravity").await["topModels"].is_array());
    assert_eq!(hub.model_lists.acp_freshness("antigravity"), Freshness::Stale);
    // Read under no binary or sign-in: the harness still counts as unlisted for those checks.
    assert_eq!(hub.model_lists.acp_fingerprint("antigravity"), None);
    // A chat may start on a shipped id before the probe answers.
    assert!(hub.catalog_ids("antigravity").await.contains(&"gemini-4-neon".to_owned()));
}

/// The agent's first answer replaces the shipped list whole: a model `agy` no longer offers is
/// gone (never pickable), a new one shows, and no shipped level stays on a model it reported.
#[tokio::test]
async fn agys_answer_replaces_the_bundled_list_whole() {
    let dir = tempfile::tempdir().unwrap();
    let hub = agy_hub();
    hub.load_acp_cache_from(dir.path().to_path_buf()).await;
    let mut changes = hub.subscribe_harness_changes();
    let reported = [("gemini-4-neon", "Gemini 4 Neon"), ("gemini-5-flash", "Gemini 5 Flash")];
    assert!(agy_answers(&hub, dir.path(), &reported).await);
    assert!(changes.try_recv().is_ok(), "the picker hears the replacement");
    assert_eq!(ids(&hub, "antigravity").await, ["gemini-4-neon", "gemini-5-flash"]);
    assert!(!hub.catalog_ids("antigravity").await.contains(&"claude-sonnet-5-5".to_owned()));
    assert_eq!(efforts(&hub, "antigravity", "gemini-4-neon").await, Value::Null);
    assert_eq!(hub.model_lists.acp_freshness("antigravity"), Freshness::Fresh);

    // Its answer, not the shipped list, is what the next start serves from disk.
    let next = agy_hub();
    next.load_acp_cache_from(dir.path().to_path_buf()).await;
    assert_eq!(ids(&next, "antigravity").await, ["gemini-4-neon", "gemini-5-flash"]);
}

/// An answer that names the shipped list exactly still replaces it, so it is kept on disk as
/// this machine's own; the shipped list itself is never written.
#[tokio::test]
async fn the_bundled_list_is_never_kept_on_disk() {
    let dir = tempfile::tempdir().unwrap();
    let hub = agy_hub();
    hub.load_acp_cache_from(dir.path().to_path_buf()).await;
    let profile = hub.config.read().await.harnesses["antigravity"].clone();
    hub.keep_probed_models_in(dir.path().to_path_buf(), "antigravity", &profile, false).await;
    assert!(!dir.path().join("antigravity.json").exists());

    let same: Vec<(&str, &str)> = BUNDLED.iter().map(|id| (*id, *id)).collect();
    assert!(agy_answers(&hub, dir.path(), &same).await);
    assert!(dir.path().join("antigravity.json").exists());
}

/// The list this machine's `agy` answered last wins over the shipped one.
#[tokio::test]
async fn a_kept_agy_list_wins_over_the_bundled_one() {
    let dir = tempfile::tempdir().unwrap();
    let first = agy_hub();
    assert!(agy_answers(&first, dir.path(), &[("gemini-4-carbon", "Gemini 4 Carbon")]).await);
    let next = agy_hub();
    next.load_acp_cache_from(dir.path().to_path_buf()).await;
    assert_eq!(ids(&next, "antigravity").await, ["gemini-4-carbon"]);
}

/// Any profile running `agy` gets it (an account's own profile); another agent never does, and
/// a profile appearing at a catalog reload (found on the login PATH) gets it then.
#[tokio::test]
async fn only_profiles_running_agy_get_the_bundled_list() {
    let dir = tempfile::tempdir().unwrap();
    let work = hub_of("agy-work", &["/Users/me/.local/bin/agy", "acp"]);
    work.load_acp_cache_from(dir.path().to_path_buf()).await;
    assert_eq!(ids(&work, "agy-work").await, BUNDLED);

    let other = hub_of("acme", &["acme-acp"]);
    other.load_acp_cache_from(dir.path().to_path_buf()).await;
    assert_eq!(ids(&other, "acme").await, ["default"]);
    assert_eq!(other.model_lists.acp_freshness("acme"), Freshness::Missing);

    let mut harnesses = other.config.read().await.harnesses.clone();
    harnesses.insert(
        "antigravity".into(),
        agy_hub().config.read().await.harnesses["antigravity"].clone(),
    );
    other.serve_acp_cache(&harnesses);
    assert_eq!(other.model_lists.acp("antigravity").map(|list| list.len()), Some(BUNDLED.len()));
}
