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

async fn probed(hub: &Hub, dir: &std::path::Path, ids: &[&str]) -> bool {
    let profile = hub.config.read().await.harnesses["acme"].clone();
    let now = hub.model_lists.stamp();
    let changed = hub.remember_models_from("acme", None, Some(&listed(ids)), now);
    hub.keep_probed_models_in(dir.to_path_buf(), "acme", &profile, changed).await;
    changed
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
    assert_eq!(hub.known_efforts.lock().unwrap()["acme"]["gemini-3.8-flash"].len(), 3);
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

#[tokio::test]
async fn background_probes_run_two_at_a_time_and_a_waited_one_takes_no_slot() {
    static GATE: tokio::sync::Semaphore =
        tokio::sync::Semaphore::const_new(super::BACKGROUND_PROBE_SLOTS);
    let a = super::background_probe_slot(&GATE, false).await;
    let b = super::background_probe_slot(&GATE, false).await;
    assert!(a.is_some() && b.is_some());
    // A third waits for one of the two to end.
    let third = tokio::spawn(super::background_probe_slot(&GATE, false));
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    assert!(!third.is_finished());
    // A refresh the person waits on is never queued behind them.
    let waited = tokio::time::timeout(
        std::time::Duration::from_millis(50),
        super::background_probe_slot(&GATE, true),
    )
    .await;
    assert!(matches!(waited, Ok(None)));
    drop(a);
    let third = tokio::time::timeout(std::time::Duration::from_secs(5), third).await;
    assert!(matches!(third, Ok(Ok(Some(_)))));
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
    // No list yet: its probe starts at once.
    assert_eq!(next.model_lists.acp_freshness("acme"), Freshness::Missing);
    assert!(tokio::time::timeout(short, next.wait_kept_list_probe("acme", false)).await.is_ok());

    next.load_acp_cache_from(dir.path().to_path_buf()).await;
    assert_eq!(next.model_lists.acp_freshness("acme"), Freshness::Stale);
    // Served from disk: the background probe waits; a probe someone waits on (Refresh) does not.
    assert!(tokio::time::timeout(short, next.wait_kept_list_probe("acme", false)).await.is_err());
    assert!(tokio::time::timeout(short, next.wait_kept_list_probe("acme", true)).await.is_ok());

    // The picker reads the lists (served from disk at once): the probe may start now.
    let waiting = {
        let hub = next.clone();
        tokio::spawn(async move { hub.wait_kept_list_probe("acme", false).await })
    };
    assert_eq!(model_ids(&next).await, vec!["m-one".to_owned()]);
    assert!(tokio::time::timeout(std::time::Duration::from_secs(5), waiting).await.is_ok());
    assert!(tokio::time::timeout(short, next.wait_kept_list_probe("acme", false)).await.is_ok());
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
    assert!(tokio::time::timeout(early, next.wait_kept_list_probe("acme", false)).await.is_err());
    let rest = std::time::Duration::from_secs(2);
    assert!(tokio::time::timeout(rest, next.wait_kept_list_probe("acme", false)).await.is_ok());
}

/// Outside a daemon start (a test hub, a library caller) nothing waits.
#[tokio::test]
async fn without_a_daemon_start_a_kept_lists_probe_never_waits() {
    let dir = tempfile::tempdir().unwrap();
    assert!(probed(&hub(&["acme-acp"]), dir.path(), &["m-one"]).await);
    let next = hub(&["acme-acp"]);
    next.load_acp_cache_from(dir.path().to_path_buf()).await;
    let short = std::time::Duration::from_millis(50);
    assert!(tokio::time::timeout(short, next.wait_kept_list_probe("acme", false)).await.is_ok());
}
