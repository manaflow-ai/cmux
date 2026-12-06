use super::*;
use crate::config::StoreMode;
use crate::harness_health::channel::Channel;
use crate::harness_health::{Auth, HarnessHealth, Settings};

fn hub() -> Arc<Hub> {
    let mut cfg: Config =
        serde_json::from_value(json!({"harnesses": {"acme": {"argv": ["acme-acp"]}}})).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

fn row(version: &str, checked_at: u64) -> HarnessHealth {
    HarnessHealth {
        id: "acme".into(),
        program: "acme-acp".into(),
        path: Some("/usr/local/bin/acme-acp".into()),
        channel: Channel::Standalone,
        package: None,
        version: Some(version.into()),
        latest: Some(version.into()),
        latest_checked_at: Some(checked_at),
        outdated: false,
        new_codex_models: None,
        auth: Auth::SignedIn,
        auth_detail: None,
        login: None,
        update: None,
        problem: None,
        checked_at,
        auto_update: false,
        last_auto_update: None,
        codex_bundle: None,
    }
}

/// The daemon checks every harness's CLI every 6 hours (`run_health`) and told every watching
/// page `_acpmux/harnesses_changed` after each check, changed or not: a wake and a model-list
/// read of each page, for nothing, and one more at each start (the idle app pane test saw it
/// 0.3 s after connecting). A round that found what the last one found tells nobody.
#[tokio::test]
async fn a_health_round_that_changed_nothing_tells_nobody() {
    let hub = hub();
    hub.health.attach(Settings { fixture: Some(vec![row("1.0.0", 1)]), ..Default::default() });
    let mut changes = hub.subscribe_harness_changes();
    hub.health_round().await;
    hub.health_round().await;
    assert!(changes.try_recv().is_err(), "an unchanged health check announced");
}
