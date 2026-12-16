//! A model probe that lists a harness's models reads it signed in (`record_probe_sign_in`).

use super::*;
use crate::config::{Config, StoreMode};
use crate::harness_health::channel::Channel;
use crate::harness_health::{Auth, HarnessHealth};
use serde_json::json;
use std::sync::Arc;

fn hub() -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({"harnesses": {
        "kiro": {"argv": ["kiro-cli", "acp"], "family": "kiro"},
        "github-copilot": {"argv": ["opencode", "acp"], "family": "github-copilot"},
    }}))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

fn signed_out(id: &str) -> HarnessHealth {
    HarnessHealth {
        id: id.into(),
        program: id.into(),
        path: Some(format!("/tmp/{id}")),
        channel: Channel::Standalone,
        package: None,
        version: None,
        latest: None,
        latest_checked_at: None,
        outdated: false,
        new_codex_models: None,
        auth: Auth::SignedOut,
        auth_detail: Some("Authentication required".into()),
        login: Some(format!("{id} login")),
        update: None,
        problem: None,
        checked_at: 1,
        auto_update: false,
        last_auto_update: None,
        codex_bundle: None,
    }
}

fn auth_of(hub: &Hub, id: &str) -> Auth {
    hub.health.rows().into_iter().find(|row| row.id == id).expect("row").auth
}

#[test]
fn a_probe_listing_its_models_after_a_login_reads_signed_in() {
    let hub = hub();
    hub.health.set_rows_for_test(vec![signed_out("kiro")]);
    hub.record_probe_sign_in("kiro", "kiro", 8);
    assert_eq!(
        auth_of(&hub, "kiro"),
        Auth::SignedIn,
        "Kiro listed 8 models after `kiro-cli login`"
    );
}

#[test]
fn a_probe_listing_nothing_leaves_the_sign_in_alone() {
    let hub = hub();
    hub.health.set_rows_for_test(vec![signed_out("kiro")]);
    hub.record_probe_sign_in("kiro", "kiro", 0);
    assert_eq!(auth_of(&hub, "kiro"), Auth::SignedOut);
}

#[test]
fn opencodes_free_models_prove_no_routed_providers_sign_in() {
    let hub = hub();
    hub.health.set_rows_for_test(vec![signed_out("github-copilot")]);
    // OpenCode lists its own free models with no Copilot account at all.
    hub.record_probe_sign_in("github-copilot", "github-copilot", 90);
    assert_eq!(auth_of(&hub, "github-copilot"), Auth::SignedOut);
}
