//! A person's Refresh models (`_acpmux/models {"refresh": true}`, `daemon models --refresh`)
//! lists every ACP harness's models, the ones a client's start-time probe list
//! (`ACPMUX_PROBE_HARNESSES`) left out included. The Chief's daemon starts with that list set to
//! the Claude routes alone, so its picker's Antigravity tab read "Refreshing models", then
//! "No models yet", while `agy acp` answered `session/new` with 20 models (2026-12-16): the
//! refresh skipped every harness outside the list.
//!
//! One test per process: ACPMUX_HOME is process-wide.

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process runs stand-in agents (the fake agents under tests/).
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

use acpmux::config::{Config, HarnessProfile, StoreMode};
use acpmux::hub::Hub;
use std::collections::{BTreeMap, BTreeSet};

#[tokio::test]
async fn refresh_lists_models_of_an_acp_harness_outside_the_start_probe_list() {
    let root = std::env::temp_dir().join(format!("acpmux-probe-unlisted-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    let acpmux_home = root.join("acpmux");
    std::fs::create_dir_all(&acpmux_home).unwrap();
    // SAFETY: set before any thread of this test process reads the environment.
    unsafe { std::env::set_var("ACPMUX_HOME", &acpmux_home) };

    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    // An ACP harness shaped as `agy acp` answers: its models in `session/new`'s `model` select
    // (the fake agent's `m1`, `m2`).
    let profile = HarnessProfile {
        kind: Default::default(),
        argv: vec!["python3".into(), fake.into()],
        env: BTreeMap::new(),
        description: None,
        fallback: None,
        family: None,
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    };
    let mut cfg = Config {
        harnesses: BTreeMap::from([("agy-like".to_owned(), profile)]),
        default_harness: Some("agy-like".into()),
        ..Default::default()
    };
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    // As the Chief's daemon starts: its probes may start only the Claude routes.
    hub.set_probe_only(Some(BTreeSet::from(["claude".to_owned(), "claude-sr2".to_owned()])));

    hub.refresh_models().await;

    let ids = hub.catalog_ids("agy-like").await;
    assert!(
        ids.iter().any(|id| id == "m1") && ids.iter().any(|id| id == "m2"),
        "a refresh left the harness outside the start-time probe list unlisted: {ids:?}"
    );
    let _ = std::fs::remove_dir_all(&root);
}
