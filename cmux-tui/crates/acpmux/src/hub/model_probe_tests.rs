use super::*;
use crate::config::StoreMode;

fn hub(argv: &[&str]) -> Arc<Hub> {
    let mut cfg: Config =
        serde_json::from_value(json!({"harnesses": {"acme": {"argv": argv}}})).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}
fn listed(ids: &[&str]) -> Value {
    json!({"availableModels": ids.iter().map(|id| json!({"modelId": id, "name": id.to_uppercase()})).collect::<Vec<_>>()})
}

async fn model_ids(hub: &Hub) -> Vec<String> {
    let catalog = hub.models_catalog().await;
    let row = catalog["harnesses"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|h| h["harness"] == "acme")
        .cloned()
        .unwrap_or_default();
    row["models"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|m| m["id"].as_str().map(str::to_owned))
        .collect()
}

async fn probed(hub: &Arc<Hub>, dir: &std::path::Path, ids: &[&str]) -> bool {
    remember_and_keep(hub, dir, "acme", None, Some(&listed(ids))).await
}

async fn remember_and_keep(
    hub: &Arc<Hub>,
    dir: &std::path::Path,
    agent: &str,
    options: Option<&Value>,
    available: Option<&Value>,
) -> bool {
    let profile = hub.config.read().await.harnesses[agent].clone();
    let now = hub.model_lists.stamp();
    let changed = hub.remember_models_from(agent, options, available, now);
    hub.keep_probed_models_in(dir.to_path_buf(), agent, &profile, changed).await;
    changed
}

fn model_options(ids: &[&str]) -> Value {
    json!([{
        "id": "model", "category": "model", "type": "select", "currentValue": ids.first(),
        "options": ids.iter().map(|id| json!({"value": id, "name": id.to_uppercase()})).collect::<Vec<_>>(),
    }])
}

fn effort_option(id: &str, levels: &[&str]) -> Value {
    json!({
        "id": id, "category": "thought_level", "type": "select", "currentValue": "high",
        "options": levels.iter().map(|level| json!({"value": level, "name": level})).collect::<Vec<_>>(),
    })
}

fn session_meta(harness: &str, options: Option<Value>, models: Option<Value>) -> SessionMeta {
    serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": "model-report",
        "name": "Model report",
        "harness": harness,
        "cwd": std::env::temp_dir(),
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1,
        "configOptions": options,
        "models": models,
    }))
    .unwrap()
}

#[tokio::test]
async fn antigravity_keeps_its_configured_models_after_a_degraded_answer() {
    const AGENT: &str = "antigravity";
    let dir = tempfile::tempdir().unwrap();
    let new_hub = || hub_with_harnesses(json!({AGENT: {"argv": ["agy", "acp"]}}));
    let gemini = ["gemini-4-neon", "gemini-4-hydrogen", "gemini-3.8-flash", "gemini-3.1-pro"];
    let levels = ["low", "medium", "high", "xhigh"];
    let mut ids = gemini.to_vec();
    ids.extend([
        "claude-sonnet-4-6",
        "claude-opus-4-6-thinking",
        "gpt-oss-120b-medium",
        "gemini-pro-agent",
    ]);
    let mut options = model_options(&ids);
    options.as_array_mut().unwrap().push(effort_option("thought_level", &levels));
    let variants: Vec<String> = gemini
        .iter()
        .flat_map(|id| levels.map(|level| format!("{id}-{level}")))
        .chain(ids.iter().skip(gemini.len()).map(|id| (*id).to_owned()))
        .collect();
    let available = listed(&variants.iter().map(String::as_str).collect::<Vec<_>>());
    assert_eq!(variants.len(), 20);

    let first = new_hub();
    assert!(remember_and_keep(&first, dir.path(), AGENT, Some(&options), Some(&available)).await);
    let original = first.model_lists.acp_list(AGENT).unwrap();
    assert_eq!(original.models.len(), 8);
    for base in gemini {
        assert_eq!(original.efforts[base], levels, "{base}");
    }
    let cache_path = dir.path().join("antigravity.json");
    let saved = std::fs::read(&cache_path).unwrap();
    let next = new_hub();
    next.load_acp_cache_from(dir.path().to_path_buf()).await;
    for hub in [&first, &next] {
        assert!(!remember_and_keep(hub, dir.path(), AGENT, None, Some(&available)).await);
        assert_eq!(hub.model_lists.acp_list(AGENT).as_ref(), Some(&original));
        assert_eq!(std::fs::read(&cache_path).unwrap(), saved);
    }
}

#[tokio::test]
async fn a_new_binary_replaces_the_model_option_after_restart() {
    check_restarted_fallback(|binary, _| std::fs::write(binary, b"agy updated").unwrap(), true)
        .await;
}

#[tokio::test]
async fn a_new_sign_in_replaces_the_model_option_after_restart() {
    check_restarted_fallback(|_, token| std::fs::write(token, b"switched account").unwrap(), true)
        .await;
}

#[tokio::test]
async fn an_unchanged_fingerprint_refuses_the_fallback_after_restart() {
    check_restarted_fallback(|_, _| {}, false).await;
}

async fn check_restarted_fallback(
    change: impl FnOnce(&std::path::Path, &std::path::Path),
    replaces: bool,
) {
    const AGENT: &str = "antigravity";
    let home = tempfile::tempdir().unwrap();
    let cache = home.path().join("acp-models");
    let binary = home.path().join("agy");
    let auth_dir = home.path().join(".gemini/antigravity-cli");
    let token = auth_dir.join("antigravity-oauth-token");
    std::fs::create_dir_all(auth_dir).unwrap();
    std::fs::write(&binary, b"agy").unwrap();
    std::fs::write(&token, b"signed in").unwrap();
    let new_hub = || {
        hub_with_harnesses(json!({
            AGENT: {"argv": [binary, "acp"], "env": {"HOME": home.path()}},
        }))
    };
    let first = new_hub();
    let profile = first.config.read().await.harnesses[AGENT].clone();
    let fingerprint = || {
        (
            crate::live_models::CacheKey::of(&binary),
            crate::harness_health::agent_files::auth_fingerprint(AGENT, &profile.env),
        )
    };
    let original = fingerprint();
    assert!(original.0.is_some() && original.1.is_some());
    let report = first.remember_models_from_with(
        AGENT,
        Some(&model_options(&["old-model"])),
        None,
        Some(original.clone()),
        first.model_lists.stamp(),
    );
    assert!(report.changed());
    first.keep_probed_models_in(cache.clone(), AGENT, &profile, true).await;

    change(&binary, &token);
    let next = new_hub();
    next.load_acp_cache_from(cache.clone()).await;
    assert_eq!(next.model_lists.acp_fingerprint(AGENT), Some(original.clone()));
    let available = listed(&["new-model"]);
    next.remember_models(AGENT, &session_meta(AGENT, None, Some(available.clone())));
    assert_eq!(next.reported_model_ids(AGENT), ["old-model"], "chat inherits the kept fingerprint");
    let current = fingerprint();
    let report = next.remember_models_from_with(
        AGENT,
        None,
        Some(&available),
        Some(current.clone()),
        next.model_lists.stamp(),
    );
    assert_eq!(report.update.is_some(), replaces);
    assert_eq!(report.changed(), replaces);
    next.keep_probed_models_in(cache.clone(), AGENT, &profile, report.changed()).await;

    let restarted = new_hub();
    restarted.load_acp_cache_from(cache).await;
    let expected_model = if replaces { "new-model" } else { "old-model" };
    assert_eq!(restarted.reported_model_ids(AGENT), [expected_model]);
    assert_eq!(restarted.model_lists.acp_fingerprint(AGENT), Some(current));
    assert_eq!(restarted.model_lists.acp_list(AGENT).unwrap().from_model_option, !replaces);
}

#[tokio::test]
async fn a_model_option_replaces_an_earlier_model_option() {
    let dir = tempfile::tempdir().unwrap();
    let first = hub(&["acme-acp"]);
    assert!(
        remember_and_keep(&first, dir.path(), "acme", Some(&model_options(&["m-one"])), None).await
    );
    assert!(
        remember_and_keep(&first, dir.path(), "acme", Some(&model_options(&["m-two"])), None).await
    );
    assert_eq!(model_ids(&first).await, ["m-two"]);

    let next = hub(&["acme-acp"]);
    next.load_acp_cache_from(dir.path().to_path_buf()).await;
    assert_eq!(model_ids(&next).await, ["m-two"]);
}

#[tokio::test]
async fn a_model_option_replaces_a_legacy_fallback_from_disk() {
    let dir = tempfile::tempdir().unwrap();
    let first = hub(&["acme-acp"]);
    let profile = first.config.read().await.harnesses["acme"].clone();
    let legacy = json!({
        "profile": AcpCache::profile_key(&profile),
        "models": [
            {"id": "gemini-4-neon-high", "name": "Gemini 4 Neon (High)"},
            {"id": "gemini-4-neon-xhigh", "name": "Gemini 4 Neon (XHigh)"},
        ],
    });
    std::fs::write(dir.path().join("acme.json"), legacy.to_string()).unwrap();
    first.load_acp_cache_from(dir.path().to_path_buf()).await;
    assert_eq!(model_ids(&first).await, ["gemini-4-neon-high", "gemini-4-neon-xhigh"]);
    assert!(
        remember_and_keep(
            &first,
            dir.path(),
            "acme",
            Some(&model_options(&["gemini-4-neon"])),
            None,
        )
        .await
    );
    assert_eq!(model_ids(&first).await, ["gemini-4-neon"]);

    let next = hub(&["acme-acp"]);
    next.load_acp_cache_from(dir.path().to_path_buf()).await;
    assert_eq!(model_ids(&next).await, ["gemini-4-neon"]);
    assert!(!probed(&next, dir.path(), &["m-other"]).await);
}

#[test]
fn a_chat_model_option_upgrades_an_identical_fallback_on_disk() {
    crate::lost_home_race_tests::isolated(
        module_path!(),
        "a_chat_model_option_upgrades_an_identical_fallback_on_disk",
        |home| {
            let runtime =
                tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
            runtime.block_on(async {
                let dir = home.join("acp-models");
                let first = hub(&["acme-acp"]);
                assert!(probed(&first, &dir, &["m-one"]).await);
                let mut changes = first.subscribe_harness_changes();
                let meta = session_meta("acme", Some(model_options(&["m-one"])), None);
                first.remember_models("acme", &meta);

                let cache = AcpCache::new(dir.clone());
                tokio::time::timeout(std::time::Duration::from_secs(5), async {
                    while !cache.load_all()["acme"].list.from_model_option {
                        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
                    }
                })
                .await
                .expect("chat model option source should be written to disk");

                let next = hub(&["acme-acp"]);
                next.load_acp_cache_from(dir).await;
                assert!(!next.remember_models_from(
                    "acme",
                    None,
                    Some(&listed(&["m-two"])),
                    next.model_lists.stamp(),
                ));
                assert_eq!(model_ids(&next).await, ["m-one"]);
                assert!(changes.try_recv().is_err(), "the picker rows stayed the same");
            });
        },
        |_, _| {},
    );
}

#[tokio::test]
async fn a_fallback_keeps_each_id_selectable_with_or_without_an_effort_option() {
    let mode = json!({"id": "mode", "category": "mode", "currentValue": "default"});
    for options in [json!([mode]), json!([mode, effort_option("effort", &["low", "high"])])] {
        let first = hub(&["codex-acp"]);
        let profile = first.config.read().await.harnesses["acme"].clone();
        let curated =
            super::super::models_view::curated_for(&first.catalog, "acme", &profile).unwrap();
        let default = curated.default_model.unwrap();
        let ids = [default.as_str(), "foo-low", "foo-high"];
        assert!(first.remember_models_from(
            "acme",
            Some(&options),
            Some(&listed(&ids)),
            first.model_lists.stamp(),
        ));
        // The agent lists no `foo`, so the ids are never folded into one: each is sent as listed.
        assert_eq!(first.reported_model_ids("acme"), ids, "{options}");
        let picker_ids = model_ids(&first).await;
        for id in ["foo-low", "foo-high"] {
            assert!(picker_ids.iter().any(|listed| listed == id), "{id}: {options}");
            assert!(first.harness_offers("acme", &profile, id), "{id}: {options}");
        }
        assert!(!first.harness_offers("acme", &profile, "foo"), "{options}");
        let efforts = first.model_lists.acp_list("acme").unwrap().efforts;
        assert!(!efforts.contains_key("foo"), "{options}");
    }
}

#[tokio::test]
async fn new_codex_model_keeps_a_saved_effort_only_when_advertised() {
    let hub = hub_with_harnesses(json!({"codex": {"argv": ["codex-acp"]}}));
    let profile = hub.config.read().await.harnesses["codex"].clone();
    let id = "gpt-new-before-catalog";
    let model = serde_json::from_value(json!({
        "id": id, "name": "New model", "efforts": ["low", "xhigh"]
    }))
    .unwrap();
    hub.model_lists.put_live("codex", vec![model], None, hub.model_lists.stamp());
    let start = |level: &str| {
        let saved =
            crate::config::SessionDefaults { effort: Some(level.to_owned()), ..Default::default() };
        hub.start_defaults_with_settings("codex", &profile, &saved, Some(id), Default::default())
    };
    let (_, effort, unfit) = start("xhigh");
    assert_eq!(effort.unwrap().value, "xhigh");
    assert!(unfit.is_none());
    assert_eq!(start("unsupported").2.unwrap().effort, "unsupported");
}

#[test]
fn a_refused_codex_report_still_rechecks_the_live_list() {
    let hub = hub_with_harnesses(json!({"codex": {"argv": ["codex-acp"]}}));
    let model = serde_json::from_value(json!({"id": "old-model", "name": "Old model"})).unwrap();
    let now = hub.model_lists.stamp();
    hub.model_lists.put_live("codex", vec![model], None, now);
    assert!(hub.remember_models_from("codex", Some(&model_options(&["old-model"])), None, now));
    assert!(!hub.remember_models_from("codex", None, Some(&listed(&["new-model"])), now));

    assert_eq!(hub.reported_model_ids("codex"), ["old-model"]);
    assert!(hub.live_rechecks.lock().unwrap()["codex"].contains("new-model"));
}

/// Leo (2026-11-08): "why is there no models … we know what the models are." An ACP
/// agent's list came only from a live probe, so a restarted daemon showed "default" until
/// it answered. The last probed list is now served from disk at once.
#[tokio::test]
async fn a_restarted_daemon_serves_the_last_probed_acp_list_at_once() {
    let dir = tempfile::tempdir().unwrap();
    let first = hub(&["acme-acp"]);
    assert!(probed(&first, dir.path(), &["m-one", "m-two"]).await);

    let next = hub(&["acme-acp"]);
    assert_eq!(model_ids(&next).await, vec!["default".to_owned()]);
    next.load_acp_cache_from(dir.path().to_path_buf()).await;
    assert_eq!(model_ids(&next).await, vec!["m-one".to_owned(), "m-two".to_owned()]);
    // Served from disk, so the probe still runs for it, and its answer replaces the copy.
    assert_eq!(next.model_lists.acp_freshness("acme"), Freshness::Stale);
    assert!(probed(&next, dir.path(), &["m-three"]).await);
    assert_eq!(next.model_lists.acp_freshness("acme"), Freshness::Fresh);
    assert_eq!(model_ids(&next).await, vec!["m-three".to_owned()]);

    let third = hub(&["acme-acp"]);
    third.load_acp_cache_from(dir.path().to_path_buf()).await;
    assert_eq!(model_ids(&third).await, vec!["m-three".to_owned()]);
}

/// A list probed under another profile (another argv here) is never served.
#[tokio::test]
async fn a_changed_profile_gets_no_cached_list() {
    let dir = tempfile::tempdir().unwrap();
    assert!(probed(&hub(&["acme-acp"]), dir.path(), &["m-one"]).await);
    let other = hub(&["acme-acp", "--other"]);
    other.load_acp_cache_from(dir.path().to_path_buf()).await;
    assert_eq!(model_ids(&other).await, vec!["default".to_owned()]);
    assert_eq!(other.model_lists.acp_freshness("acme"), Freshness::Missing);
}

/// A probe that changed the served list tells the watchers (`_acpmux/harnesses_changed`);
/// one that confirms it (the disk copy, or the same probe again) tells nobody.
#[tokio::test]
async fn only_a_probe_that_changed_the_list_announces_it() {
    let dir = tempfile::tempdir().unwrap();
    let first = hub(&["acme-acp"]);
    let mut changes = first.subscribe_harness_changes();
    assert!(probed(&first, dir.path(), &["m-one"]).await);
    let note = changes.try_recv().unwrap();
    assert_eq!(note["harnesses"], json!(["acme"]), "{note}");
    assert!(!probed(&first, dir.path(), &["m-one"]).await);
    assert!(changes.try_recv().is_err());

    let next = hub(&["acme-acp"]);
    let mut changes = next.subscribe_harness_changes();
    next.load_acp_cache_from(dir.path().to_path_buf()).await;
    assert!(!probed(&next, dir.path(), &["m-one"]).await);
    assert!(changes.try_recv().is_err());
    assert!(probed(&next, dir.path(), &["m-two"]).await);
    assert!(changes.try_recv().is_ok());
}

/// The picker's Refresh models (`_acpmux/models {refresh: true}`) asks every harness again.
/// It forgot every ACP list first, so while its probes ran (up to 60 s each) every other
/// picker open, a start default or a model hint read no list at all: "default" only. The
/// lists now stay served, stale, until each probe answers (stale-while-revalidate).
#[tokio::test]
async fn a_refresh_keeps_serving_the_lists_while_its_probes_run() {
    let dir = tempfile::tempdir().unwrap();
    let hub = hub(&["acme-acp"]);
    assert!(probed(&hub, dir.path(), &["m-one", "m-two"]).await);
    // The probe never answers: it waits for a login environment that never comes.
    hub.startup_ready.send_replace(false);
    let refreshing = hub.clone();
    let refresh = tokio::spawn(async move { refreshing.refresh_models().await });
    for _ in 0..8 {
        tokio::task::yield_now().await;
    }
    assert!(!refresh.is_finished(), "the refresh waits for its probe");
    // A picker open meanwhile: its read answers at once, with the list.
    let started = std::time::Instant::now();
    let ids = model_ids(&hub).await;
    let waited = started.elapsed();
    assert_eq!(ids, vec!["m-one".to_owned(), "m-two".to_owned()]);
    assert!(waited < std::time::Duration::from_secs(1), "the read waited {waited:?}");
    assert_eq!(hub.reported_model_ids("acme"), vec!["m-one".to_owned(), "m-two".to_owned()]);
    refresh.abort();
}

/// Bench-style: 1000 picker reads (`models_catalog`, what `_acpmux/models` answers) while a
/// refresh's probe never answers. Prints how many drew the harness's list and how long the
/// reads took; none may wait on the probe.
#[tokio::test]
async fn bench_picker_reads_during_a_refresh_never_wait_and_keep_the_list() {
    const READS: usize = 1000;
    let dir = tempfile::tempdir().unwrap();
    let hub = hub(&["acme-acp"]);
    assert!(probed(&hub, dir.path(), &["m-one", "m-two"]).await);
    hub.startup_ready.send_replace(false);
    let refreshing = hub.clone();
    let refresh = tokio::spawn(async move { refreshing.refresh_models().await });
    for _ in 0..8 {
        tokio::task::yield_now().await;
    }
    let started = std::time::Instant::now();
    let mut with_list = 0;
    for _ in 0..READS {
        if model_ids(&hub).await.len() == 2 {
            with_list += 1;
        }
    }
    let elapsed = started.elapsed();
    eprintln!(
        "picker reads during a refresh: {with_list}/{READS} drew the list, {:?} total, {:?} per read; refresh still probing: {}",
        elapsed,
        elapsed / READS as u32,
        !refresh.is_finished()
    );
    assert!(!refresh.is_finished());
    assert_eq!(with_list, READS);
    assert!(elapsed < std::time::Duration::from_secs(5), "{elapsed:?}");
    refresh.abort();
}

/// The first `_acpmux/models` of a starting daemon waits for the disk lists: answered
/// before them, it named only "default", and the cached list arriving after it announced
/// nothing, so a pane with no list of its own stayed empty (#39080 review).
#[tokio::test]
async fn a_models_read_during_startup_waits_for_the_disk_lists() {
    let dir = tempfile::tempdir().unwrap();
    assert!(probed(&hub(&["acme-acp"]), dir.path(), &["m-one"]).await);
    let next = hub(&["acme-acp"]);
    next.begin_startup(false);
    let reader = next.clone();
    let read = tokio::spawn(async move {
        reader.wait_model_caches().await;
        model_ids(&reader).await
    });
    tokio::task::yield_now().await;
    assert!(!read.is_finished());
    next.load_model_caches_from(dir.path().to_path_buf()).await;
    assert_eq!(read.await.unwrap(), vec!["m-one".to_owned()]);
}

/// Antigravity (agy 1.5.16) names one model per option value and one `availableModels` id per
/// reasoning level (`gemini-3.8-flash-low` … `-high`). Its rows in `_acpmux/models` carry those
/// levels, so the picker's Reasoning column lists them before a chat runs the model. A model with
/// no level ids (`gpt-oss-120b-medium`) keeps none.
#[tokio::test]
async fn level_variants_in_the_model_list_become_each_models_efforts() {
    let hub = hub(&["agy", "acp"]);
    let options = json!([{
        "id": "model", "category": "model", "type": "select", "currentValue": "gemini-4-neon",
        "options": [
            {"value": "gemini-4-neon", "name": "Gemini 4 Neon"},
            {"value": "gemini-3.8-flash", "name": "Gemini 3.8 Flash"},
            {"value": "gpt-oss-120b-medium", "name": "GPT-OSS 120B (Medium)"},
        ],
    }]);
    let available = listed(&[
        "gemini-4-neon-high",
        "gemini-4-neon-xhigh",
        "gemini-4-neon-medium",
        "gemini-4-neon-low",
        "gemini-3.8-flash-high",
        "gemini-3.8-flash-medium",
        "gemini-3.8-flash-low",
        "gpt-oss-120b-medium",
    ]);
    let now = hub.model_lists.stamp();
    assert!(hub.remember_models_from("acme", Some(&options), Some(&available), now));
    let catalog = hub.models_catalog().await;
    let row = catalog["harnesses"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|h| h["harness"] == "acme")
        .cloned()
        .unwrap();
    let efforts = |id: &str| {
        row["models"].as_array().unwrap().iter().find(|m| m["id"] == id).unwrap()["efforts"].clone()
    };
    assert_eq!(efforts("gemini-4-neon"), json!(["low", "medium", "high", "xhigh"]));
    assert_eq!(efforts("gemini-3.8-flash"), json!(["low", "medium", "high"]));
    assert_eq!(efforts("gpt-oss-120b-medium"), Value::Null);
    // The same report again changes nothing.
    assert!(!hub.remember_models_from("acme", Some(&options), Some(&available), now));
    // A resumed chat's answer with no `availableModels` keeps the levels.
    hub.remember_models_from("acme", Some(&options), None, now);
    assert_eq!(hub.model_lists.acp_list("acme").unwrap().efforts["gemini-3.8-flash"].len(), 3);
    // Also when its effort option lists other levels for the current model: only a report that
    // lists `availableModels` says what the levels are, so the rows do not flip back and forth.
    let mut resumed = options.as_array().unwrap().clone();
    resumed[0]["currentValue"] = json!("gemini-3.8-flash");
    resumed.push(effort_option("thought_level", &["low", "medium", "high", "xhigh"]));
    assert!(!hub.remember_models_from("acme", Some(&Value::Array(resumed)), None, now));
    assert_eq!(hub.model_lists.acp_list("acme").unwrap().efforts["gemini-3.8-flash"].len(), 3);
}

/// A model the list names as it is gets no levels from a sibling model whose id ends in a level
/// word: OpenCode lists both `gpt-5.1-codex` and `gpt-5.1-codex-max`, two models.
#[test]
fn a_listed_model_takes_no_levels_from_a_sibling_model() {
    let models = vec![
        ("gpt-5.1-codex".to_owned(), "GPT-5.1 Codex".to_owned()),
        ("gpt-5.1-codex-max".to_owned(), "GPT-5.1 Codex Max".to_owned()),
    ];
    let efforts = crate::model_catalog::variant_efforts(
        &models,
        Some(&listed(&["gpt-5.1-codex", "gpt-5.1-codex-max"])),
    );
    assert!(efforts.is_empty(), "{efforts:?}");
}

/// Image roll 45732114266: cursor-agent probes ran on minutes after their 60 s bound. A probe
/// dropped before it ended its agent (the bound's timeout, a stopping daemon) left the agent
/// running, since the agent's exit watcher holds it and `kill_on_drop` never fired.
#[cfg(unix)]
#[tokio::test]
async fn a_dropped_probe_ends_its_agent() {
    let dir = tempfile::tempdir().unwrap();
    let pid_file = dir.path().join("pid");
    // An ACP agent that never answers `initialize`, as a harness waiting on its sign-in does.
    let script = format!("echo $$ > '{}'; exec sleep 30", pid_file.display());
    let hub = hub(&["sh", "-c", &script]);
    let profile = hub.config.read().await.harnesses["acme"].clone();
    let probe = hub.probe_one("acme", &profile);
    let pid = tokio::time::timeout(std::time::Duration::from_secs(10), async {
        tokio::pin!(probe);
        loop {
            tokio::select! {
                _ = &mut probe => panic!("the probe ended before it was dropped"),
                () = tokio::time::sleep(std::time::Duration::from_millis(20)) => {}
            }
            if let Some(pid) =
                std::fs::read_to_string(&pid_file).ok().and_then(|s| s.trim().parse::<i32>().ok())
            {
                return pid;
            }
        }
    })
    .await
    .expect("the probe's agent never started");
    // The probe was dropped with the timeout above, its agent still waiting.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    // SAFETY: signal 0 only checks that the process exists.
    while unsafe { libc::kill(pid, 0) } == 0 && std::time::Instant::now() < deadline {
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
    assert_ne!(unsafe { libc::kill(pid, 0) }, 0, "the dropped probe's agent still runs");
}

/// A probe nobody waits on takes one of the daemon's background CLI slots (`background_cli`,
/// whose own tests hold the budget and the order); a refresh someone waits on takes none.
#[test]
fn a_background_probe_takes_a_background_cli_slot_and_a_waited_one_none() {
    use crate::background_cli::Asker;
    assert_eq!(super::asker(false), Asker::Background);
    assert_eq!(super::asker(true), Asker::Person);
}

/// A fresh Cloud VM's daemon re-probed every list it served from disk in its first 25 s: two
/// `opencode acp` at 75 to 88% of a core while the machine's first commands ran. A kept list's
/// background probe now waits for the first read of the lists, or `KEPT_LIST_PROBE_DEFER`.
#[tokio::test]
async fn a_kept_lists_background_probe_waits_for_the_first_read() {
    let short = std::time::Duration::from_millis(50);
    let dir = tempfile::tempdir().unwrap();
    assert!(probed(&hub(&["acme-acp"]), dir.path(), &["m-one"]).await);

    let next = hub(&["acme-acp"]);
    next.begin_startup(false);
    // No list yet: its background probe waits too (a new VM's first seconds).
    assert_eq!(next.model_lists.acp_freshness("acme"), Freshness::Missing);
    assert!(tokio::time::timeout(short, next.wait_kept_list_probe(false)).await.is_err());

    next.load_acp_cache_from(dir.path().to_path_buf()).await;
    assert_eq!(next.model_lists.acp_freshness("acme"), Freshness::Stale);
    // Served from disk: the background probe waits; a probe someone waits on (Refresh) does not.
    assert!(tokio::time::timeout(short, next.wait_kept_list_probe(false)).await.is_err());
    assert!(tokio::time::timeout(short, next.wait_kept_list_probe(true)).await.is_ok());

    // The picker reads the lists (served from disk at once): the probe may start now.
    let waiting = {
        let hub = next.clone();
        tokio::spawn(async move { hub.wait_kept_list_probe(false).await })
    };
    assert_eq!(model_ids(&next).await, vec!["m-one".to_owned()]);
    assert!(tokio::time::timeout(std::time::Duration::from_secs(5), waiting).await.is_ok());
    assert!(tokio::time::timeout(short, next.wait_kept_list_probe(false)).await.is_ok());
}

/// Nobody reads the lists: the kept list's probe starts `KEPT_LIST_PROBE_DEFER` after startup.
#[tokio::test(start_paused = true)]
async fn a_kept_lists_probe_starts_after_the_startup_bound_unread() {
    let dir = tempfile::tempdir().unwrap();
    assert!(probed(&hub(&["acme-acp"]), dir.path(), &["m-one"]).await);
    let next = hub(&["acme-acp"]);
    next.begin_startup(false);
    next.load_acp_cache_from(dir.path().to_path_buf()).await;
    next.open_kept_list_probes_after(KEPT_LIST_PROBE_DEFER);
    let early = KEPT_LIST_PROBE_DEFER - std::time::Duration::from_secs(1);
    assert!(tokio::time::timeout(early, next.wait_kept_list_probe(false)).await.is_err());
    let rest = std::time::Duration::from_secs(2);
    assert!(tokio::time::timeout(rest, next.wait_kept_list_probe(false)).await.is_ok());
}

/// A new 2-CPU Cloud VM has no kept list: its `gemini` model probe started at once and held a
/// whole core 19 s into the machine's life. With an empty cache and nobody reading the lists, no
/// background probe starts before the startup bound; at the bound it does.
#[tokio::test(start_paused = true)]
async fn an_empty_caches_probe_waits_for_the_startup_bound_unread() {
    let next = hub(&["acme-acp"]);
    next.begin_startup(false);
    assert_eq!(next.model_lists.acp_freshness("acme"), Freshness::Missing);
    let waiting = {
        let hub = next.clone();
        tokio::spawn(async move { hub.wait_kept_list_probe(false).await })
    };
    tokio::task::yield_now().await;
    next.open_kept_list_probes_after(KEPT_LIST_PROBE_DEFER);
    tokio::time::sleep(KEPT_LIST_PROBE_DEFER - std::time::Duration::from_secs(1)).await;
    assert!(!waiting.is_finished(), "an empty cache's probe started before the bound, unread");
    assert!(tokio::time::timeout(std::time::Duration::from_secs(2), waiting).await.is_ok());
}

/// Empty cache, and a read of the lists arrives (a picker, a chat's start): the probe starts at
/// once, and the read itself is answered at once ("default" until the probe answers).
#[tokio::test]
async fn an_empty_caches_probe_starts_at_once_on_the_first_read() {
    let short = std::time::Duration::from_millis(50);
    for read_by_chat_start in [false, true] {
        let next = hub(&["acme-acp"]);
        next.begin_startup(false);
        next.open_kept_list_probes_after(KEPT_LIST_PROBE_DEFER);
        assert_eq!(next.model_lists.acp_freshness("acme"), Freshness::Missing);
        let waiting = {
            let hub = next.clone();
            tokio::spawn(async move { hub.wait_kept_list_probe(false).await })
        };
        tokio::task::yield_now().await;
        assert!(!waiting.is_finished());
        if read_by_chat_start {
            assert!(tokio::time::timeout(short, next.catalog_ids("acme")).await.is_ok());
        } else {
            assert!(tokio::time::timeout(short, next.models_catalog()).await.is_ok());
        }
        assert!(tokio::time::timeout(std::time::Duration::from_secs(5), waiting).await.is_ok());
        assert!(tokio::time::timeout(short, next.wait_kept_list_probe(false)).await.is_ok());
    }
}

/// Outside a daemon start (a test hub, a library caller) nothing waits.
#[tokio::test]
async fn without_a_daemon_start_a_kept_lists_probe_never_waits() {
    let dir = tempfile::tempdir().unwrap();
    assert!(probed(&hub(&["acme-acp"]), dir.path(), &["m-one"]).await);
    let next = hub(&["acme-acp"]);
    next.load_acp_cache_from(dir.path().to_path_buf()).await;
    let short = std::time::Duration::from_millis(50);
    assert!(tokio::time::timeout(short, next.wait_kept_list_probe(false)).await.is_ok());
}

fn hub_with_harnesses(harnesses: Value) -> Arc<Hub> {
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": harnesses,
    }))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

/// Upgrading an ACP harness binary (e.g. `agy` 1.5.16 -> 1.5.20) under a running daemon marks its
/// cached model list stale (still served while revalidating) and claims it for one re-probe.
#[tokio::test]
async fn an_upgraded_acp_binary_turns_its_model_list_stale_once() {
    let dir = tempfile::tempdir().unwrap();
    let bin = dir.path().join("agy");
    std::fs::write(&bin, b"agy-1.5.16").unwrap();
    let hub = hub_with_harnesses(json!({
        "antigravity": {"argv": [bin, "acp"]},
    }));
    let read_from = crate::live_models::CacheKey::of(&bin).unwrap();
    let stamp = hub.model_lists.stamp();
    hub.model_lists.put_acp_with(
        "antigravity",
        AcpModelList {
            models: vec![("gemini-4-hydrogen".into(), "Gemini 4 Hydrogen".into())],
            ..Default::default()
        },
        Some((Some(read_from), None)),
        1,
        true,
        stamp,
    );
    assert!(hub.changed_acp_fingerprints().await.is_empty(), "unchanged binary");

    std::fs::write(&bin, b"agy-1.5.20-with-new-models").unwrap();
    let changed = hub.changed_acp_fingerprints().await;
    assert_eq!(changed, std::collections::BTreeSet::from(["antigravity".to_owned()]));
    assert_eq!(hub.model_lists.acp_freshness("antigravity"), Freshness::Stale);
    assert_eq!(
        hub.model_lists.acp("antigravity"),
        Some(vec![("gemini-4-hydrogen".into(), "Gemini 4 Hydrogen".into())]),
        "stale list stays served while revalidating"
    );
    assert!(hub.changed_acp_fingerprints().await.is_empty(), "one probe per upgrade");
}

/// An `agy` older than 1.5.0 has no `agy acp`: its probe fails and records no list, so the check
/// above had no fingerprint to compare and an update waited for the 15 min age bound (#74400).
/// The binary that probe ran now stands in: updating it is probed again at once, once.
#[tokio::test]
async fn an_updated_agy_whose_probe_failed_is_probed_again_once() {
    let dir = tempfile::tempdir().unwrap();
    let bin = dir.path().join("agy");
    std::fs::write(&bin, b"agy-1.4.12").unwrap();
    let hub = hub_with_harnesses(json!({
        "antigravity": {"argv": [bin, "acp"]},
    }));
    assert!(hub.changed_acp_fingerprints().await.is_empty(), "never probed");
    hub.probe_stamps
        .binaries
        .lock()
        .unwrap()
        .insert("antigravity".into(), crate::live_models::CacheKey::of(&bin).unwrap());
    assert_eq!(hub.model_lists.acp("antigravity"), None, "the failed probe listed nothing");
    assert!(hub.changed_acp_fingerprints().await.is_empty(), "unchanged binary");

    std::fs::write(&bin, b"agy-1.5.24-with-agy-acp").unwrap();
    let changed = hub.changed_acp_fingerprints().await;
    assert_eq!(changed, std::collections::BTreeSet::from(["antigravity".to_owned()]));
    assert!(hub.changed_acp_fingerprints().await.is_empty(), "one probe per update");
}

/// The picker's reason for an Antigravity CLI too old for `agy acp` names its version and
/// `agy update`, not the error its missing subcommand gave; a newer or unknown one keeps it.
#[test]
fn an_agy_older_than_its_acp_server_says_to_update() {
    let hint = super::agy_too_old("antigravity", Some("1.4.12")).unwrap();
    assert!(hint.contains("1.4.12") && hint.contains("agy update"), "{hint}");
    assert_eq!(super::agy_too_old("antigravity", Some("1.5.0")), None);
    assert_eq!(super::agy_too_old("antigravity", Some("1.5.24")), None);
    assert_eq!(super::agy_too_old("antigravity", None), None);
    assert_eq!(super::agy_too_old("gemini", Some("0.9.0")), None);
}

/// Signing into an ACP harness or switching accounts on disk (creating or modifying its auth file)
/// turns its cached model list stale immediately and claims it for one re-probe.
#[tokio::test]
async fn a_new_acp_sign_in_file_turns_its_model_list_stale_once() {
    let home = tempfile::tempdir().unwrap();
    let bin = home.path().join("agy");
    std::fs::write(&bin, b"agy-1.5.20").unwrap();
    let hub = hub_with_harnesses(json!({
        "antigravity": {
            "argv": [bin, "acp"],
            "env": {"HOME": home.path()},
        },
    }));
    let env = hub.config.read().await.harnesses["antigravity"].env.clone();
    let read_auth = crate::harness_health::agent_files::auth_fingerprint("antigravity", &env);
    assert!(read_auth.is_some());
    let read_binary = crate::live_models::CacheKey::of(&bin);
    let stamp = hub.model_lists.stamp();
    hub.model_lists.put_acp_with(
        "antigravity",
        AcpModelList {
            models: vec![("gemini-4-hydrogen".into(), "Gemini 4 Hydrogen".into())],
            ..Default::default()
        },
        Some((read_binary, read_auth)),
        1,
        true,
        stamp,
    );
    assert!(hub.changed_acp_fingerprints().await.is_empty(), "no sign-in change yet");

    // User signs in: auth token file appears.
    let cli_dir = home.path().join(".gemini/antigravity-cli");
    std::fs::create_dir_all(&cli_dir).unwrap();
    let token = cli_dir.join("antigravity-oauth-token");
    std::fs::write(&token, b"account-one-token").unwrap();
    let changed = hub.changed_acp_fingerprints().await;
    assert_eq!(changed, std::collections::BTreeSet::from(["antigravity".to_owned()]));
    assert_eq!(hub.model_lists.acp_freshness("antigravity"), Freshness::Stale);
    assert!(hub.changed_acp_fingerprints().await.is_empty(), "one probe per sign-in state");

    // User switches accounts: auth token file changes.
    std::fs::write(&token, b"account-two-ultra-token-longer").unwrap();
    let changed = hub.changed_acp_fingerprints().await;
    assert_eq!(changed, std::collections::BTreeSet::from(["antigravity".to_owned()]));
}

/// Routine OAuth access-token refreshes in `antigravity-oauth-token` (new token/writer_id/mtime,
/// same `auth_method` and `id_token_email`) must not mark the model list stale or re-probe, while
/// switching accounts, null `id_token` + `/token/id_token` JWT switches, identity-less JSON
/// swaps, and signing out still trigger an immediate re-probe.
#[tokio::test]
async fn antigravity_oauth_token_refresh_does_not_reprobe_but_account_switch_and_logout_do() {
    use base64::Engine as _;

    let home = tempfile::tempdir().unwrap();
    let bin = home.path().join("agy");
    std::fs::write(&bin, b"agy-1.5.20").unwrap();
    let hub = hub_with_harnesses(json!({
        "antigravity": {
            "argv": [bin, "acp"],
            "env": {"HOME": home.path()},
        },
    }));
    let env = hub.config.read().await.harnesses["antigravity"].env.clone();
    let cli_dir = home.path().join(".gemini/antigravity-cli");
    std::fs::create_dir_all(&cli_dir).unwrap();
    let token = cli_dir.join("antigravity-oauth-token");
    std::fs::write(
        &token,
        r#"{"auth_method":"oauth","id_token_email":"alice@example.com","token":{"access_token":"tok-1"},"writer_id":"w1"}"#,
    )
    .unwrap();
    let read_auth = crate::harness_health::agent_files::auth_fingerprint("antigravity", &env);
    let read_binary = crate::live_models::CacheKey::of(&bin);
    let stamp = hub.model_lists.stamp();
    hub.model_lists.put_acp_with(
        "antigravity",
        AcpModelList {
            models: vec![("gemini-4-neon".into(), "Gemini 4 Neon".into())],
            ..Default::default()
        },
        Some((read_binary, read_auth)),
        1,
        true,
        stamp,
    );

    // Access-token refresh with different payload length and writer_id for the same account.
    std::fs::write(
        &token,
        r#"{"auth_method":"oauth","id_token_email":"alice@example.com","token":{"access_token":"tok-2-much-longer-refreshed-access-token"},"writer_id":"w2"}"#,
    )
    .unwrap();
    assert!(
        hub.changed_acp_fingerprints().await.is_empty(),
        "OAuth token refresh for the same account must not trigger a model re-probe"
    );

    // Switching to another Google account must still trigger a re-probe immediately.
    std::fs::write(
        &token,
        r#"{"auth_method":"oauth","id_token_email":"bob@example.com","token":{"access_token":"tok-3"},"writer_id":"w3"}"#,
    )
    .unwrap();
    assert_eq!(
        hub.changed_acp_fingerprints().await,
        std::collections::BTreeSet::from(["antigravity".to_owned()])
    );

    // Null top-level `id_token` must still fall through to `/token/id_token` JWT `sub` claim.
    let jwt_for = |claims: &str| {
        let p = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(claims.as_bytes());
        format!("hdr.{p}.sig")
    };
    std::fs::write(
        &token,
        format!(
            r#"{{"auth_method":"oauth","id_token":null,"token":{{"access_token":"a","id_token":"{}"}}}}"#,
            jwt_for(r#"{"sub":"user-123"}"#)
        ),
    )
    .unwrap();
    let fp_sub1 = crate::harness_health::agent_files::auth_fingerprint("antigravity", &env);
    std::fs::write(
        &token,
        format!(
            r#"{{"auth_method":"oauth","id_token":null,"token":{{"access_token":"refreshed-longer-token","id_token":"{}"}}}}"#,
            jwt_for(r#"{"sub":"user-123"}"#)
        ),
    )
    .unwrap();
    assert_eq!(
        crate::harness_health::agent_files::auth_fingerprint("antigravity", &env),
        fp_sub1,
        "JWT sub identity must stay stable across access-token refreshes even when top-level id_token is null"
    );

    // JSON without email/sub falls back to file metadata so in-place credential swaps are detected.
    std::fs::write(&token, r#"{"auth_method":"api_key","token":"key-1"}"#).unwrap();
    let fp_no_id_1 = crate::harness_health::agent_files::auth_fingerprint("antigravity", &env);
    std::fs::write(&token, r#"{"auth_method":"api_key","token":"key-2-longer"}"#).unwrap();
    let fp_no_id_2 = crate::harness_health::agent_files::auth_fingerprint("antigravity", &env);
    assert_ne!(fp_no_id_1, fp_no_id_2, "identity-less JSON must fall back to metadata");

    // Signing out (removing the token file) must trigger a re-probe immediately.
    std::fs::remove_file(&token).unwrap();
    assert_eq!(
        hub.changed_acp_fingerprints().await,
        std::collections::BTreeSet::from(["antigravity".to_owned()])
    );
}

/// An ACP model list older than `LIVE_MAX_AGE` is due for a background re-probe (catching
/// keychain-only sign-ins and server-side rollouts), while Codex ACP harnesses are left to
/// `revalidate_live_models`.
#[tokio::test]
async fn an_old_acp_list_is_due_after_max_age_and_skips_live_cli_harnesses() {
    let hub = hub_with_harnesses(json!({
        "antigravity": {"argv": ["agy", "acp"]},
        "codex": {"argv": ["codex-acp"]},
    }));
    let t0 = std::time::Instant::now();
    assert!(hub.stale_acp_probes(t0).await.is_empty());
    hub.acp_ages.lock().unwrap().started("antigravity", t0);
    hub.acp_ages.lock().unwrap().started("codex", t0);
    assert!(hub.stale_acp_probes(t0 + std::time::Duration::from_secs(60)).await.is_empty());
    let later = t0 + super::super::live_ages::LIVE_MAX_AGE;
    assert_eq!(
        hub.stale_acp_probes(later).await,
        std::collections::BTreeSet::from(["antigravity".to_owned()])
    );
    assert!(hub.stale_acp_probes(later).await.is_empty(), "one probe per old list");
}

/// `AcpCache` persists reasoning efforts and binary identity across daemon restarts, so the picker
/// keeps reasoning levels before the deferred background probe finishes and detects offline upgrades.
#[tokio::test]
async fn acp_disk_cache_restores_efforts_and_binary_identity() {
    let dir = tempfile::tempdir().unwrap();
    let bin = dir.path().join("agy");
    std::fs::write(&bin, b"agy-1.5.20").unwrap();
    let binary_key = crate::live_models::CacheKey::of(&bin).unwrap();
    let first = hub_with_harnesses(json!({
        "antigravity": {"argv": [bin, "acp"]},
    }));
    let options = json!([{
        "id": "model", "category": "model", "type": "select", "currentValue": "gemini-4-neon",
        "options": [{"value": "gemini-4-neon", "name": "Gemini 4 Neon"}],
    }]);
    let available = listed(&[
        "gemini-4-neon-low",
        "gemini-4-neon-medium",
        "gemini-4-neon-high",
        "gemini-4-neon-xhigh",
    ]);
    let now = first.model_lists.stamp();
    assert!(
        first
            .remember_models_from_with(
                "antigravity",
                Some(&options),
                Some(&available),
                Some((Some(binary_key.clone()), None)),
                now,
            )
            .changed()
    );
    let profile = first.config.read().await.harnesses["antigravity"].clone();
    first.keep_probed_models_in(dir.path().to_path_buf(), "antigravity", &profile, true).await;

    // Fresh hub (daemon restart) loads the disk cache.
    let next = hub_with_harnesses(json!({
        "antigravity": {"argv": [bin, "acp"]},
    }));
    next.load_acp_cache_from(dir.path().to_path_buf()).await;
    assert_eq!(next.model_lists.acp_fingerprint("antigravity"), Some((Some(binary_key), None)));
    let catalog = next.models_catalog().await;
    let row = catalog["harnesses"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|h| h["harness"] == "antigravity")
        .unwrap();
    let neon =
        row["models"].as_array().unwrap().iter().find(|m| m["id"] == "gemini-4-neon").unwrap();
    assert_eq!(neon["efforts"], json!(["low", "medium", "high", "xhigh"]));
}

/// Issue 57125: Antigravity's picker lists exactly what `agy acp` reports, nothing cmux
/// hardcodes. The reply below is agy 1.5.16's own `session/new` (trimmed to the model fields):
/// two Gemini releases (its High/XHigh/Medium/Low variants are the `thought_level` option, the
/// effort picker) plus the Claude and GPT-OSS models agy runs itself. Every one answered a prompt
/// through `agy acp` on 2026-11-25, so none is hidden. The harness draws Antigravity's own mark
/// (#81247); its Gemini models keep the Gemini mark.
#[tokio::test]
async fn antigravity_lists_agys_own_models_under_its_own_mark() {
    let profile: toml::Value =
        toml::from_str(include_str!("../../harnesses/antigravity.toml")).unwrap();
    assert_eq!(profile["icon"].as_str(), Some("antigravity"));
    assert!(profile.get("models").is_none(), "Antigravity's models come from agy, not the profile");

    let reported = json!({
        "configOptions": [{"id": "model", "category": "model", "type": "select",
            "currentValue": "gemini-4-hydrogen", "options": [
            {"value": "gemini-4-hydrogen", "name": "Gemini 4 Hydrogen"},
            {"value": "gemini-3.8-flash", "name": "Gemini 3.8 Flash"},
            {"value": "claude-sonnet-4-6", "name": "Claude Sonnet 4.6 (Thinking)"},
            {"value": "claude-opus-4-6-thinking", "name": "Claude Opus 4.6 (Thinking)"},
            {"value": "gpt-oss-120b-medium", "name": "GPT-OSS 120B (Medium)"}]},
            {"id": "thought_level", "category": "thought_level", "type": "select",
            "currentValue": "high", "options": [
            {"value": "low", "name": "Low"}, {"value": "medium", "name": "Medium"},
            {"value": "high", "name": "High"}, {"value": "xhigh", "name": "Extra"}]}],
        "models": {"availableModels": [
            {"modelId": "gemini-4-hydrogen-high", "name": "Gemini 4 Hydrogen (High)"},
            {"modelId": "gemini-3.8-flash-high", "name": "Gemini 3.8 Flash (High)"}]}
    });
    let mut cfg: Config =
        serde_json::from_value(json!({"harnesses": {"antigravity": {"argv": ["agy", "acp"]}}}))
            .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let now = hub.model_lists.stamp();
    assert!(hub.remember_models_from(
        "antigravity",
        reported.get("configOptions"),
        reported.get("models"),
        now,
    ));
    let catalog = hub.models_catalog().await;
    let row = catalog["harnesses"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|h| h["harness"] == "antigravity")
        .cloned()
        .unwrap();
    let ids: Vec<&str> =
        row["models"].as_array().unwrap().iter().filter_map(|m| m["id"].as_str()).collect();
    assert_eq!(
        ids,
        [
            "gemini-4-hydrogen",
            "gemini-3.8-flash",
            "claude-sonnet-4-6",
            "claude-opus-4-6-thinking",
            "gpt-oss-120b-medium"
        ]
    );
}

/// The startup bound slept in a task of its own whether or not a probe waited (daemon_idle on the
/// fleet, 2026-11-29: `kept-list-probes-open` ran at 60 s in a daemon with no kept list). The bound
/// is a deadline the waiting probes sleep to; with none waiting nothing runs.
#[tokio::test(start_paused = true)]
async fn idle_wake_the_startup_bound_runs_nothing_while_no_probe_waits() {
    let next = hub(&["acme-acp"]);
    next.begin_startup(false);
    let before = next.scope.len();
    next.open_kept_list_probes_after(KEPT_LIST_PROBE_DEFER);
    assert_eq!(next.scope.len(), before, "a task sleeps the bound out with no probe waiting");
}

/// A probe that waits from before startup set the bound starts at the bound too.
#[tokio::test(start_paused = true)]
async fn idle_wake_a_probe_waiting_before_the_bound_is_set_starts_at_the_bound() {
    let dir = tempfile::tempdir().unwrap();
    assert!(probed(&hub(&["acme-acp"]), dir.path(), &["m-one"]).await);
    let next = hub(&["acme-acp"]);
    next.begin_startup(false);
    next.load_acp_cache_from(dir.path().to_path_buf()).await;
    let waiting = {
        let hub = next.clone();
        tokio::spawn(async move { hub.wait_kept_list_probe(false).await })
    };
    tokio::task::yield_now().await;
    next.open_kept_list_probes_after(KEPT_LIST_PROBE_DEFER);
    let bound = KEPT_LIST_PROBE_DEFER + std::time::Duration::from_secs(1);
    assert!(tokio::time::timeout(bound, waiting).await.is_ok());
}

/// Recording or clearing a probe/sign-in error updates `models_catalog` and announces
/// `_acpmux/harnesses_changed` only when the recorded error actually changes.
#[tokio::test]
async fn record_and_clear_probe_error_announces_harness_changes() {
    let h = hub(&["acme-acp"]);
    let mut changes = h.subscribe_harness_changes();

    // A launcher can have been marked unavailable before its CLI becomes visible on PATH. A
    // successful model probe starts that launcher, so it must clear the stale refusal as well.
    h.config.write().await.unavailable.insert("acme".into(), "stale PATH check".into());

    h.record_probe_error("acme", "Gemini API key is missing or not configured.".into()).await;
    assert!(changes.try_recv().is_ok(), "new probe error should announce");
    let catalog = h.models_catalog().await;
    let row = catalog["harnesses"]
        .as_array()
        .unwrap()
        .iter()
        .find(|entry| entry["harness"] == "acme")
        .unwrap();
    assert_eq!(row["probeError"], json!("Gemini API key is missing or not configured."));

    // Repeating the same error does not re-announce.
    h.record_probe_error("acme", "Gemini API key is missing or not configured.".into()).await;
    assert!(changes.try_recv().is_err(), "unchanged probe error should not re-announce");

    // A different error announces again; repeating that one does not.
    h.record_probe_error("acme", "Antigravity sign-in expired.".into()).await;
    assert!(changes.try_recv().is_ok(), "changed probe error should announce");
    h.record_probe_error("acme", "Antigravity sign-in expired.".into()).await;
    assert!(changes.try_recv().is_err(), "unchanged updated probe error should not re-announce");

    // Clearing the error announces once and removes `probeError` from `models_catalog`.
    h.clear_probe_error("acme").await;
    assert!(changes.try_recv().is_ok(), "clearing probe error should announce");
    assert!(!h.config.read().await.unavailable.contains_key("acme"));
    let catalog = h.models_catalog().await;
    let row = catalog["harnesses"]
        .as_array()
        .unwrap()
        .iter()
        .find(|entry| entry["harness"] == "acme")
        .unwrap();
    assert!(row.get("probeError").is_none());

    // Clearing when none is set is a no-op.
    h.clear_probe_error("acme").await;
    assert!(changes.try_recv().is_err());
}

/// Leo Int 2026-12-08: agy's probe was refused ("Authentication required") and recorded no list,
/// so a sign-in after it had no fingerprint to compare and the refusal outlived the sign-in. The
/// auth files the failed probe started under now stand in: a sign-in or account change after a
/// failed probe is probed again at once, once per new sign-in state.
#[tokio::test]
async fn a_sign_in_after_a_failed_probe_is_probed_again_once() {
    let home = tempfile::tempdir().unwrap();
    let bin = home.path().join("agy");
    std::fs::write(&bin, b"agy-1.5.26").unwrap();
    let hub = hub_with_harnesses(json!({
        "antigravity": {
            "argv": [bin, "acp"],
            "env": {"HOME": home.path()},
        },
    }));
    let env = hub.config.read().await.harnesses["antigravity"].env.clone();
    // The refused probe started signed out: no list, its binary and auth files recorded.
    hub.probed_binaries
        .lock()
        .unwrap()
        .insert("antigravity".into(), crate::live_models::CacheKey::of(&bin).unwrap());
    hub.model_lists.probed_auths.lock().unwrap().insert(
        "antigravity".into(),
        crate::harness_health::agent_files::auth_fingerprint("antigravity", &env).unwrap(),
    );
    hub.record_probe_error("antigravity", "Authentication required (code -32000)".into()).await;
    assert_eq!(hub.model_lists.acp("antigravity"), None);
    assert!(hub.changed_acp_fingerprints().await.is_empty(), "nothing changed yet");

    // The person signs in: agy writes its token.
    let cli_dir = home.path().join(".gemini/antigravity-cli");
    std::fs::create_dir_all(&cli_dir).unwrap();
    std::fs::write(cli_dir.join("antigravity-oauth-token"), b"signed-in").unwrap();
    assert_eq!(
        hub.changed_acp_fingerprints().await,
        std::collections::BTreeSet::from(["antigravity".to_owned()])
    );
    assert!(hub.changed_acp_fingerprints().await.is_empty(), "one probe per sign-in");
}

/// A failed probe's answer is due again after `FAILED_MAX_AGE` (minutes), not `LIVE_MAX_AGE`: a
/// picker read past it probes the harness again.
#[tokio::test]
async fn a_failed_probe_is_due_again_after_minutes() {
    let hub = hub_with_harnesses(json!({
        "antigravity": {"argv": ["agy", "acp"]},
        "opencode": {"argv": ["opencode", "acp"]},
    }));
    let t0 = std::time::Instant::now();
    hub.acp_ages.lock().unwrap().started("antigravity", t0);
    hub.acp_ages.lock().unwrap().started("opencode", t0);
    hub.record_probe_error("antigravity", "Authentication required (code -32000)".into()).await;
    let soon = t0 + super::super::live_ages::FAILED_MAX_AGE;
    assert_eq!(
        hub.stale_acp_probes(soon).await,
        std::collections::BTreeSet::from(["antigravity".to_owned()])
    );
    assert!(hub.stale_acp_probes(soon).await.is_empty(), "one probe per claim");
}

/// A healthy harness whose kept list names no model (empty, or only "default", as agy answered
/// before its sign-in reached it) is probed again like a failed probe: due after minutes, and at
/// once when this daemon never probed it (the list came from disk). A real list keeps its clock.
#[tokio::test]
async fn a_list_of_only_default_is_probed_again_like_a_failure() {
    let hub = hub_with_harnesses(json!({
        "antigravity": {"argv": ["agy", "acp"]},
        "opencode": {"argv": ["opencode", "acp"]},
        "codex": {"argv": ["codex-acp"]},
    }));
    let stamp = hub.model_lists.stamp();
    hub.model_lists.put_acp("antigravity", vec![("default".into(), "Default".into())], stamp);
    hub.model_lists.put_acp("opencode", vec![], stamp);
    hub.model_lists.put_acp("codex", vec![("gpt-5.5".into(), "GPT-5.5".into())], stamp);
    assert!(hub.lists_no_models("antigravity"));
    assert!(hub.lists_no_models("opencode"));
    assert!(!hub.lists_no_models("codex"));
    let t0 = std::time::Instant::now();
    hub.acp_ages.lock().unwrap().started("antigravity", t0);
    hub.acp_ages.lock().unwrap().started("codex", t0);
    // opencode was never probed by this daemon: due at once.
    assert_eq!(
        hub.stale_acp_probes(t0).await,
        std::collections::BTreeSet::from(["opencode".to_owned()])
    );
    let soon = t0 + super::super::live_ages::FAILED_MAX_AGE;
    assert_eq!(
        hub.stale_acp_probes(soon).await,
        std::collections::BTreeSet::from(["antigravity".to_owned(), "opencode".to_owned()]),
        "a list naming no model is due on the failed clock; a real list waits its full age"
    );
    assert!(hub.stale_acp_probes(soon).await.is_empty(), "one probe per claim");
}

/// A probe refused for a sign-in shows the harness signed out in the health rows when its own check
/// could not tell (agy: auth unknown), so the picker offers Log In instead of a bare "Unavailable".
#[tokio::test]
async fn a_probe_refused_for_sign_in_shows_signed_out_health() {
    let hub = hub_with_harnesses(json!({
        "antigravity": {"argv": ["agy", "acp"]},
        "opencode": {"argv": ["opencode", "acp"]},
    }));
    let row = |id: &str| -> crate::harness_health::HarnessHealth {
        serde_json::from_value(json!({
            "id": id, "program": "agy", "path": null, "channel": "standalone", "package": null,
            "version": "1.5.26", "latest": null, "latestCheckedAt": null, "outdated": false,
            "auth": "unknown", "authDetail": null, "login": "agy acp --login", "update": null,
            "problem": null, "checkedAt": 1, "autoUpdate": true, "lastAutoUpdate": null,
        }))
        .unwrap()
    };
    hub.record_probe_error("antigravity", "Authentication required (code -32000)".into()).await;
    hub.record_probe_error("opencode", "the model probe timed out after 60 s".into()).await;
    let rows = hub.with_probe_sign_in(vec![row("antigravity"), row("opencode")]);
    assert_eq!(rows[0].auth, crate::harness_health::Auth::SignedOut);
    assert_eq!(rows[0].auth_detail.as_deref(), Some("Authentication required (code -32000)"));
    assert_eq!(rows[1].auth, crate::harness_health::Auth::Unknown, "a timeout is no sign-in");
    hub.clear_probe_error("antigravity").await;
    let rows = hub.with_probe_sign_in(vec![row("antigravity")]);
    assert_eq!(rows[0].auth, crate::harness_health::Auth::Unknown);
}

/// Leo, 2026-12-10: "it seemed to cache a previous version of the agy harness and didnt show
/// reasoning levels". An Antigravity updated under a running daemon: the first chat on the new
/// binary reports its levels through its effort option (no `availableModels`), and the picker
/// shows them at once, with no restart and no probe; the disk copy keeps them for the next start.
#[tokio::test]
async fn an_updated_harness_shows_its_new_reasoning_levels_without_a_restart() {
    const AGENT: &str = "antigravity";
    let home = tempfile::tempdir().unwrap();
    let cache = home.path().join("acp-models");
    let binary = home.path().join("agy");
    std::fs::write(&binary, b"agy 1.5.20").unwrap();
    let hub =
        hub_with_harnesses(json!({AGENT: {"argv": [binary, "acp"], "env": {"HOME": home.path()}}}));
    let profile = hub.config.read().await.harnesses[AGENT].clone();
    let old = crate::live_models::CacheKey::of(&binary);
    let report = hub.remember_models_from_with(
        AGENT,
        Some(&model_options(&["gemini-4-neon"])),
        None,
        Some((old.clone(), None)),
        hub.model_lists.stamp(),
    );
    assert!(report.changed());
    hub.keep_probed_models_in(cache.clone(), AGENT, &profile, true).await;
    let levels =
        |hub: &Hub| hub.model_lists.acp_list(AGENT).unwrap().efforts.get("gemini-4-neon").cloned();
    assert_eq!(levels(&hub), None, "the old agy named no levels");

    // The update: a new binary in place, the daemon still running.
    std::fs::write(&binary, b"agy 1.5.27, with reasoning levels").unwrap();
    let mut options = model_options(&["gemini-4-neon"]).as_array().unwrap().clone();
    options.push(effort_option("thinking_level", &["low", "medium", "high", "xhigh"]));
    let mut meta = session_meta(AGENT, Some(Value::Array(options)), None);
    meta.harness_argv = vec![binary.display().to_string(), "acp".into()];
    hub.remember_models(AGENT, &meta);
    assert_eq!(levels(&hub).unwrap(), ["low", "medium", "high", "xhigh"]);
    let current = crate::live_models::CacheKey::of(&binary);
    assert_ne!(current, old);
    assert_eq!(
        hub.model_lists.acp_fingerprint(AGENT).unwrap().0,
        current,
        "kept as the new binary's"
    );

    // The picker's row names them.
    let catalog = hub.models_catalog().await;
    let row = catalog["harnesses"]
        .as_array()
        .unwrap()
        .iter()
        .find(|h| h["harness"] == AGENT)
        .unwrap()
        .clone();
    let neon = row["models"]
        .as_array()
        .unwrap()
        .iter()
        .find(|m| m["id"] == "gemini-4-neon")
        .unwrap()
        .clone();
    assert_eq!(neon["efforts"], json!(["low", "medium", "high", "xhigh"]));

    // A chat still on the old binary's report (no harness_argv to read) changes nothing.
    hub.remember_models(AGENT, &session_meta(AGENT, Some(model_options(&["gemini-4-neon"])), None));
    assert_eq!(levels(&hub).unwrap(), ["low", "medium", "high", "xhigh"]);
}

#[tokio::test]
async fn muse_acp_picker_matches_the_models_and_passes_the_picked_level_at_launch() {
    let hub = hub(&["/usr/bin/muse", "acp"]);
    let mut options = model_options(&["muse-wonder-full-1.0", "muse-spark-1.2"]);
    assert!(hub.remember_models_from("acme", Some(&options), None, hub.model_lists.stamp()));
    let catalog = hub.models_catalog().await;
    let models = &catalog["harnesses"][0]["models"];
    assert_eq!(models[0]["efforts"], json!(["minimal", "low", "medium", "high", "xhigh", "max"]));
    assert_eq!(models[0]["defaultEffort"], "high");
    assert_eq!(models[1]["efforts"], json!(["minimal", "low", "medium", "high", "xhigh"]));

    let mut meta = session_meta("acme", None, None);
    meta.harness_argv = vec!["muse".into(), "acp".into()];
    meta.config_options = Some(options.clone().into());
    let session = hub.insert_test_session(meta.clone());
    assert_eq!(hub.session_detail(&session)["configOptions"][1]["currentValue"], "high");
    assert!(hub.set_muse_effort(&session, &json!("ultra")).await.is_err());
    let reply = hub.set_muse_effort(&session, &json!("xhigh")).await.unwrap().unwrap();
    assert_eq!(reply["configOptions"][1]["currentValue"], "xhigh");
    assert_eq!(current_effort(&session.meta()).as_deref(), Some("xhigh"));
    let mut argv = meta.harness_argv.clone();
    crate::hub::muse_effort::at_spawn(&mut argv, &session.meta());
    assert_eq!(argv, ["muse", "acp", "--config", "reasoning_effort=\"xhigh\""]);

    meta.effort_request = Some("max".into());
    let mut spark = model_options(&["muse-spark-1.2"]);
    meta.config_options = Some(spark.clone().into());
    crate::hub::muse_effort::options(&meta, &mut spark);
    assert_eq!(spark[1]["currentValue"], "high");
    let mut argv = meta.harness_argv.clone();
    crate::hub::muse_effort::at_spawn(&mut argv, &meta);
    assert_eq!(argv, ["muse", "acp"]);

    options.as_array_mut().unwrap().push(effort_option("reasoning_effort", &["low", "high"]));
    let original = options.clone();
    crate::hub::muse_effort::options(&meta, &mut options);
    assert_eq!(options, original);
}

#[tokio::test]
async fn grok_reasoning_follows_the_current_acp_model_without_a_model_option() {
    let hub = hub(&["grok", "agent", "stdio"]);
    let options = json!([effort_option("reasoning", &["low", "high"])]);
    let mut available = listed(&["grok-build-0.1", "grok-4.7"]);
    available["currentModelId"] = json!("grok-4.7");
    let now = hub.model_lists.stamp();
    assert!(hub.remember_models_from("acme", Some(&options), Some(&available), now));
    let efforts = hub.model_lists.acp_list("acme").unwrap().efforts;
    assert_eq!(efforts["grok-4.7"], ["low", "high"]);
    assert!(!efforts.contains_key("grok-build-0.1"));
}

/// OpenCode 1.19 lists every model in one `model` option and names a model's reasoning levels
/// (option `effort`, category `thought_level`) only once that model is selected: its default
/// (`opencode/big-pickle`) has none, so a probe that read only `session/new` left every OpenCode
/// model with no levels in the picker. The probe selects each listed model on its own session
/// and keeps the levels the agent answers with (shape captured from `opencode acp` 1.19.6).
#[cfg(unix)]
#[tokio::test]
async fn an_opencode_probe_learns_each_models_levels_by_selecting_it() {
    let script = r#"
import json, sys
models = {"opencode/big-pickle": None, "openrouter/anthropic/claude-opus-5.5": ["low", "medium", "high", "xhigh", "max", "default"], "openrouter/openai/gpt-5.5": ["none", "low", "medium", "high", "xhigh", "default"]}
current = "opencode/big-pickle"
def options():
    out = [{"id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": current, "options": [{"value": m, "name": m} for m in models]}]
    if models[current]:
        out.append({"id": "effort", "name": "Effort", "category": "thought_level", "type": "select", "currentValue": models[current][0], "options": [{"value": l, "name": l} for l in models[current]]})
    out.append({"id": "mode", "name": "Mode", "category": "mode", "type": "select", "currentValue": "build", "options": [{"value": "build", "name": "build"}, {"value": "plan", "name": "plan"}]})
    return out
for line in sys.stdin:
    msg = json.loads(line)
    m, i = msg.get("method"), msg.get("id")
    if m == "initialize":
        result = {"protocolVersion": 1, "agentCapabilities": {}, "authMethods": [], "agentInfo": {"name": "OpenCode", "version": "1.19.6"}}
    elif m == "session/new":
        result = {"sessionId": "ses_1", "configOptions": options()}
    elif m == "session/set_config_option" and msg["params"]["configId"] == "model":
        current = msg["params"]["value"]
        result = {"configOptions": options()}
    else:
        result = {}
    print(json.dumps({"jsonrpc": "2.0", "id": i, "result": result}), flush=True)
"#;
    let mut cfg: Config = serde_json::from_value(json!({"harnesses": {"acme": {
        "argv": ["python3", "-c", script], "family": "opencode",
    }}}))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let profile = hub.config.read().await.harnesses["acme"].clone();
    hub.probe_one("acme", &profile).await.unwrap();
    let efforts = hub.model_lists.acp_list("acme").unwrap().efforts;
    assert_eq!(
        efforts.get("openrouter/anthropic/claude-opus-5.5").map(Vec::as_slice),
        Some(&["low", "medium", "high", "xhigh", "max", "default"].map(str::to_owned)[..])
    );
    assert_eq!(
        efforts.get("openrouter/openai/gpt-5.5").map(Vec::as_slice),
        Some(&["none", "low", "medium", "high", "xhigh", "default"].map(str::to_owned)[..])
    );
    assert!(efforts.get("opencode/big-pickle").is_none_or(Vec::is_empty), "{efforts:?}");
}

/// A signed-out Grok's probe fails and records no list. Before, only its binary stood in, so a
/// `grok login` (its `auth.json` written) was seen only after Refresh models or the next minute's
/// read ("for grok i have to press refresh model for the models to load", 2026-12-13). The auth
/// files that probe saw stand in too: the next read after the sign-in probes it again, once.
#[tokio::test]
async fn a_signed_out_grok_whose_probe_failed_is_probed_again_after_its_login() {
    let dir = tempfile::tempdir().unwrap();
    let bin = dir.path().join("grok");
    std::fs::write(&bin, b"grok-2.0.15").unwrap();
    let home = dir.path().join("grok-home");
    std::fs::create_dir_all(&home).unwrap();
    let hub = hub_with_harnesses(json!({
        "grok": {"argv": [bin, "agent", "stdio"], "env": {"GROK_HOME": home}},
    }));
    let env =
        std::collections::BTreeMap::from([("GROK_HOME".to_owned(), home.display().to_string())]);
    let signed_out = crate::harness_health::agent_files::auth_fingerprint("grok", &env).unwrap();
    hub.probe_stamps
        .binaries
        .lock()
        .unwrap()
        .insert("grok".into(), crate::live_models::CacheKey::of(&bin).unwrap());
    hub.probe_stamps.auths.lock().unwrap().insert("grok".into(), signed_out);
    assert_eq!(hub.model_lists.acp("grok"), None, "the signed-out probe listed nothing");
    assert!(hub.changed_acp_fingerprints().await.is_empty(), "nothing changed");

    std::fs::write(home.join("auth.json"), br#"{"token":"fixture"}"#).unwrap();
    let changed = hub.changed_acp_fingerprints().await;
    assert_eq!(changed, std::collections::BTreeSet::from(["grok".to_owned()]), "its login");
    assert!(hub.changed_acp_fingerprints().await.is_empty(), "one probe per login");
}

#[cfg(unix)]
#[tokio::test]
async fn gemini_background_probe_with_stale_oauth_never_launches_browser_or_retries() {
    use std::os::unix::fs::PermissionsExt;

    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("home");
    std::fs::create_dir_all(home.join(".gemini")).unwrap();
    // Stale cached OAuth file so `setup_owed_refusal` lets the background probe spawn `gemini`.
    std::fs::write(home.join(".gemini/oauth_creds.json"), r#"{"refresh_token":"stale"}"#).unwrap();

    let browser_opened = dir.path().join("browser-opened");
    let spawns = dir.path().join("spawns");
    let fake_gemini = dir.path().join("gemini");
    let script = format!(
        r#"#!/bin/sh
echo "spawned" >> "{spawns}"
if [ "${{NO_BROWSER:-}}" != "true" ] || [ "${{NO_OPEN_BROWSER:-}}" != "1" ]; then
    echo "unsolicited-oauth" > "{browser_opened}"
    exit 1
fi
while IFS= read -r line; do
    case "$line" in
        *'"initialize"'*)
            id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
            printf '{{"jsonrpc":"2.0","id":%s,"result":{{"protocolVersion":1}}}}\n' "$id"
            ;;
        *'"session/new"'*)
            id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
            printf '{{"jsonrpc":"2.0","id":%s,"error":{{"code":-32000,"message":"Manual authorization is required but the current session is non-interactive. Please run the Gemini CLI in an interactive terminal to log in, provide a GEMINI_API_KEY, or ensure Application Default Credentials are configured."}}}}\n' "$id"
            exit 0
            ;;
    esac
done
"#,
        spawns = spawns.display(),
        browser_opened = browser_opened.display(),
    );
    std::fs::write(&fake_gemini, script).unwrap();
    std::fs::set_permissions(&fake_gemini, std::fs::Permissions::from_mode(0o755)).unwrap();

    let hub = hub_with_harnesses(json!({
        "gemini": {
            "argv": [fake_gemini, "--experimental-acp"],
            "family": "gemini",
            "env": {"HOME": home, "GEMINI_CLI_HOME": home}
        }
    }));
    let only = std::collections::BTreeSet::from(["gemini".to_owned()]);
    hub.probe_models_with(true, true, Some(only)).await;

    assert!(
        !browser_opened.exists(),
        "background gemini model probe must set NO_BROWSER=true and never launch a browser"
    );
    let spawn_count = std::fs::read_to_string(&spawns).unwrap_or_default().lines().count();
    assert_eq!(spawn_count, 1, "stale-auth gemini probe should run once without retrying");

    let catalog = hub.models_catalog().await;
    let row = catalog["harnesses"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|h| h["harness"] == "gemini")
        .cloned()
        .expect("gemini row in models catalog");
    let err = row["probeError"].as_str().unwrap_or("");
    assert!(err.contains("Gemini CLI is not signed in"), "{row}");
    assert_eq!(row["probeSignIn"].as_bool(), Some(true), "{row}");
    assert_ne!(row["probeStatus"].as_str(), Some("checking"), "{row}");
}

#[path = "model_probe_grok_tests.rs"]
mod grok;
#[path = "probe_omp_kiro_tests.rs"]
mod omp_kiro;
#[path = "probe_sign_in_tests.rs"]
mod sign_in;
#[path = "probe_signed_out_tests.rs"]
mod signed_out;
