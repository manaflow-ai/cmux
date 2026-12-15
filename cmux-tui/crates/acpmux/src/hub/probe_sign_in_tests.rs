//! A model probe's answer as sign-in evidence: listing a harness's models reads it signed in
//! (`record_probe_sign_in`); oh-my-pi with no model provider reads as its sign-in.

use super::*;
use crate::config::StoreMode;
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

/// oh-my-pi with no model provider signed in (omp 19.6.0 on a Nightly, 2026-12-14): its ACP server
/// answers `session/new` with only its mode and thinking options, no `model` option and no
/// `models`, and the picker read "No models yet" with nothing to press. Its own "use existing local
/// credentials" method makes it look signed in, so the probe is what learns it is not: it stands as
/// a sign-in refusal (`probe_needs_person`), whose Sign In runs `omp login`.
#[tokio::test]
async fn an_omp_with_no_provider_lists_no_model_and_stands_as_a_sign_in() {
    let script = r#"
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    m, i = msg.get("method"), msg.get("id")
    if i is None:
        continue
    if m == "initialize":
        result = {"protocolVersion": 1, "agentInfo": {"name": "omp", "version": "19.6.0"}, "authMethods": [{"id": "agent", "name": "Use existing local credentials"}]}
    elif m == "session/new":
        result = {"sessionId": "s1", "configOptions": [
            {"id": "mode", "name": "Mode", "category": "mode", "type": "select", "currentValue": "default", "options": [{"value": "default", "name": "Default"}, {"value": "plan", "name": "Plan"}]},
            {"id": "thinking", "name": "Thinking", "category": "thought_level", "type": "select", "currentValue": "off", "options": [{"value": "off", "name": "Off"}, {"value": "auto", "name": "Auto"}]},
        ], "modes": {"availableModes": [{"id": "default", "name": "Default"}], "currentModeId": "default"}}
    else:
        result = {}
    print(json.dumps({"jsonrpc": "2.0", "id": i, "result": result}), flush=True)
"#;
    let mut cfg: Config = serde_json::from_value(json!({"harnesses": {"omp": {
        "argv": ["python3", "-c", script], "family": "omp",
    }}}))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let profile = hub.config.read().await.harnesses["omp"].clone();
    let refused = hub.probe_one("omp", &profile).await.expect_err("no model is no working omp");
    let message = refused.to_string();
    assert!(crate::recovery::probe_needs_person(&message), "{message}");
    assert!(message.contains("omp login"), "{message}");
}
