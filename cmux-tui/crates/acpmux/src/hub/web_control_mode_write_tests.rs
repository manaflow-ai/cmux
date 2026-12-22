use super::*;
use crate::config::{Config, StoreMode};
use crate::hub::NewRequest;
use serde_json::json;
use std::path::Path;

fn test_hub() -> Arc<Hub> {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut config: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .expect("config");
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, Path::new("/nonexistent")).expect("store");
    Hub::new(config, store)
}

/// A harness answers `session/new` with `modes` that is not an object (the answer is stored as
/// sent) and later reports its current mode. The write used `modes["currentModeId"] = v`, which
/// panics on an array, string, number or bool, under the session's meta lock: that poisoned it
/// and every later `Session::meta()` panicked with it.
#[test]
fn cloud_mobile_mode_requires_a_phone_asking_mode() {
    let hub = test_hub();
    let meta = |mode: &str| -> crate::store::SessionMeta {
        serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA,
            "id": "cloud-mobile-test",
            "name": "cloud mobile",
            "harness": "claude",
            "family": "claude",
            "cwd": "/tmp",
            "status": "running",
            "createdAt": 1,
            "updatedAt": 2,
            "modes": {"currentModeId": mode},
        }))
        .expect("session metadata")
    };
    for mode in ["default", "plan"] {
        assert!(hub.cloud_mobile_mode_asks(&meta(mode)), "{mode} should ask on phone");
    }
    for mode in ["ask", "agent", "full-access", "bypassPermissions"] {
        assert!(!hub.cloud_mobile_mode_asks(&meta(mode)), "{mode} must be refused on phone");
    }
    let codex = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "codex-test", "name": "codex",
        "harness": "codex", "family": "codex", "cwd": "/tmp", "status": "running",
        "createdAt": 1, "updatedAt": 2, "modes": {"currentModeId": "ask"},
    }))
    .expect("codex metadata");
    assert!(!hub.cloud_mobile_mode_asks(&codex), "codex is not a Claude phone profile");

    let mut bridge_cfg: Config = serde_json::from_value(json!({
        "harnesses": {"codex": {"argv": ["codex", "app-server"]}},
        "defaultHarness": "codex",
    }))
    .expect("bridge config");
    bridge_cfg.store.mode = StoreMode::Memory;
    let bridge_store =
        crate::store::open(&bridge_cfg.store, Path::new("/nonexistent")).expect("bridge store");
    let bridge_hub = Hub::new(bridge_cfg, bridge_store);
    let bridge_meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "bridge-test", "name": "codex",
        "harness": "codex", "family": "codex", "harnessArgv": ["codex", "app-server"],
        "cwd": "/tmp", "status": "running", "createdAt": 1, "updatedAt": 2,
        "modes": {"currentModeId": "ask"},
    }))
    .expect("bridge metadata");
    assert!(bridge_hub.cloud_mobile_mode_asks(&bridge_meta));
    let mut agent_meta = bridge_meta.clone();
    agent_meta.modes = Some(json!({"currentModeId": "agent"}));
    assert!(!bridge_hub.cloud_mobile_mode_asks(&agent_meta));
}

#[tokio::test]
async fn a_current_mode_written_over_modes_that_are_not_an_object_does_not_panic() {
    let hub = test_hub();
    let session = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .expect("session");
    for modes in [json!(["plan"]), json!("plan"), json!(7), json!(true)] {
        hub.write_mode_state(&session, [ModeWrite::Modes(modes.clone())]);
        hub.write_mode_state(&session, [ModeWrite::CurrentMode(json!("plan"))]);
        // The modes stay as sent, the mode is kept apart as for a harness with no modes, and
        // the meta lock still opens.
        assert_eq!(session.meta().modes, Some(modes));
        let kept = session.floor.undeclared_mode.lock().unwrap().clone();
        assert_eq!(kept.as_deref(), Some("plan"));
        *session.floor.undeclared_mode.lock().unwrap() = None;
    }
    // Modes that are an object still take the mode in place.
    hub.write_mode_state(&session, [ModeWrite::Modes(json!({"availableModes": []}))]);
    hub.write_mode_state(&session, [ModeWrite::CurrentMode(json!("code"))]);
    assert_eq!(session.meta().modes.unwrap()["currentModeId"], json!("code"));
    assert_eq!(*session.floor.undeclared_mode.lock().unwrap(), None);
}

#[tokio::test]
async fn config_option_model_fallback_syncs_models_current_model_id() {
    let hub = test_hub();
    let session = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .expect("session");
    session.meta.lock().unwrap().models = Some(json!({
        "currentModelId": "gemini-4-neon",
        "availableModels": [
            {"modelId": "gemini-4-neon-high", "name": "Gemini 4 Neon (High)"},
            {"modelId": "gemini-4-hydrogen-medium", "name": "Gemini 4 Hydrogen (Medium)"},
        ],
    }));
    hub.write_mode_state(
        &session,
        [ModeWrite::ConfigOptions(json!([
            {
                "id": "model",
                "category": "model",
                "currentValue": "gemini-4-hydrogen",
                "options": [
                    {"value": "gemini-4-hydrogen", "name": "Gemini 4 Hydrogen"},
                    {"value": "claude-opus-5-5", "name": "Claude Opus 5.5"},
                ],
            },
            {
                "id": "thought_level",
                "category": "thought_level",
                "currentValue": "medium",
            },
        ]))],
    );
    let meta = session.meta();
    assert_eq!(
        meta.models.as_ref().and_then(|m| m.get("currentModelId")),
        Some(&json!("gemini-4-hydrogen")),
        "models.currentModelId must follow configOptions when the agent falls back to another model"
    );
}

#[tokio::test]
async fn synthetic_full_access_suppresses_in_flight_and_active_standin_echo() {
    let hub = test_hub();
    let session = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .expect("session");
    {
        let mut m = session.meta.lock().unwrap();
        m.family = Some("antigravity".into());
        m.mode_set_by_cmux = None;
    }
    hub.write_mode_state(
        &session,
        [ModeWrite::Modes(json!({
            "currentModeId": "default",
            "availableModes": [
                {"id": "default", "name": "Ask"},
                {"id": "accept-edits", "name": "Accept edits"},
                {"id": "auto", "name": "Auto"},
                {"id": "plan", "name": "Plan"},
            ],
        }))],
    );

    // While cmux has a synthetic `full-access` `session/set_mode` (wire `accept-edits`) in flight, an
    // inbound `current_mode_update("accept-edits")` from the harness must be suppressed so it cannot race
    // ahead of or overwrite the `full-access` write.
    let guard = session.begin_synthetic_full_access();
    hub.write_mode_state(&session, [ModeWrite::HarnessCurrentMode(json!("accept-edits"))]);
    assert_eq!(session.meta().modes.unwrap()["currentModeId"], json!("default"));

    // Committing `full-access` and its `mode_set_by_cmux` mark atomically keeps `full-access`
    // across subsequent `accept-edits` echoes once the in-flight guard drops.
    hub.write_mode_state(
        &session,
        [
            ModeWrite::CurrentMode(json!("full-access")),
            ModeWrite::MarkSetByCmux("full-access".into()),
        ],
    );
    drop(guard);
    assert_eq!(session.meta().modes.unwrap()["currentModeId"], json!("full-access"));
    assert_eq!(session.meta().mode_set_by_cmux.as_deref(), Some("full-access"));

    hub.write_mode_state(&session, [ModeWrite::HarnessCurrentMode(json!("accept-edits"))]);
    assert_eq!(session.meta().modes.unwrap()["currentModeId"], json!("full-access"));
    assert_eq!(session.meta().mode_set_by_cmux.as_deref(), Some("full-access"));

    // Real harness drift to a non-standin mode (`default`) still applies and clears the mark.
    hub.write_mode_state(&session, [ModeWrite::HarnessCurrentMode(json!("default"))]);
    assert_eq!(session.meta().modes.unwrap()["currentModeId"], json!("default"));
    assert_eq!(session.meta().mode_set_by_cmux, None);
}

/// cmux#75252: a chat in synthetic `full-access` without cmux's mark (a start had dropped it)
/// runs its agent in `auto` all the same: the agent's report of `auto` after the guard is gone
/// leaves the chat in Full access, where it was saved in Auto before.
#[tokio::test]
async fn unmarked_synthetic_full_access_keeps_its_mode_through_a_late_standin_echo() {
    let hub = test_hub();
    let session = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .expect("session");
    session.meta.lock().unwrap().family = Some("antigravity".into());
    hub.write_mode_state(
        &session,
        [ModeWrite::Modes(json!({
            "currentModeId": "full-access",
            "availableModes": [
                {"id": "default", "name": "Ask"},
                {"id": "auto", "name": "Auto"},
            ],
        }))],
    );
    session.meta.lock().unwrap().mode_set_by_cmux = None;

    hub.write_mode_state(&session, [ModeWrite::HarnessCurrentMode(json!("auto"))]);
    assert_eq!(session.meta().modes.unwrap()["currentModeId"], json!("full-access"));

    // A move off the backing mode is still the agent's own.
    hub.write_mode_state(&session, [ModeWrite::HarnessCurrentMode(json!("default"))]);
    assert_eq!(session.meta().modes.unwrap()["currentModeId"], json!("default"));
}
