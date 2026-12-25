use super::*;
use crate::config::{Config, StoreMode};
use crate::hub::NewRequest;
use serde_json::json;
use std::path::Path;

type SessionSeam = (tokio::sync::oneshot::Sender<()>, tokio::sync::oneshot::Receiver<()>);

static DISPATCH_TRUST_SEAMS: std::sync::LazyLock<
    std::sync::Mutex<std::collections::HashMap<String, SessionSeam>>,
> = std::sync::LazyLock::new(Default::default);

static RESTORE_SEAMS: std::sync::LazyLock<
    std::sync::Mutex<std::collections::HashMap<String, SessionSeam>>,
> = std::sync::LazyLock::new(Default::default);

pub(super) fn take_dispatch_trust_seam(session_id: &str) -> Option<SessionSeam> {
    DISPATCH_TRUST_SEAMS.lock().unwrap_or_else(|e| e.into_inner()).remove(session_id)
}

pub(super) fn take_restore_seam(session_id: &str) -> Option<SessionSeam> {
    RESTORE_SEAMS.lock().unwrap_or_else(|e| e.into_inner()).remove(session_id)
}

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
    agent_meta.modes = Some(json!({"currentModeId": "agent"}).into());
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
        assert_eq!(session.meta().modes.as_deref(), Some(&modes));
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
    session.meta.lock().unwrap().models = Some(
        json!({
            "currentModelId": "gemini-4-neon",
            "availableModels": [
                {"modelId": "gemini-4-neon-high", "name": "Gemini 4 Neon (High)"},
                {"modelId": "gemini-4-hydrogen-medium", "name": "Gemini 4 Hydrogen (Medium)"},
            ],
        })
        .into(),
    );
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

#[tokio::test]
async fn check_dispatch_refuses_when_mode_flips_non_asking_during_trust_gate() {
    let dir = tempfile::tempdir().expect("tempdir");
    let folder = dir.path().join("project");
    std::fs::create_dir_all(&folder).expect("project dir");
    let paths = crate::trust::Paths {
        claude_json: dir.path().join("claude.json"),
        codex_config: dir.path().join("config.toml"),
        record: dir.path().join("trust.json"),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    };
    crate::trust::set(&paths, folder.to_str().expect("utf8 path"), "trusted").expect("trust");

    let hub = test_hub();
    hub.set_trust_gate(Some(paths));
    let session = hub
        .new_session(NewRequest { cwd: Some(folder), ..NewRequest::default() })
        .await
        .expect("session");
    {
        let mut m = session.meta.lock().unwrap();
        m.remote_origin = true;
        m.family = Some("claude".into());
        m.modes = Some(json!({"currentModeId": "default"}).into());
    }

    let (arrived_tx, arrived_rx) = tokio::sync::oneshot::channel();
    let (release_tx, release_rx) = tokio::sync::oneshot::channel::<()>();
    DISPATCH_TRUST_SEAMS.lock().unwrap().insert(session.id.clone(), (arrived_tx, release_rx));

    let dispatch = {
        let hub = hub.clone();
        let session = session.clone();
        tokio::spawn(async move {
            hub.check_dispatch(
                &session,
                Control::Web,
                false,
                true,
                None,
                "p-race",
                "t-race",
                "web",
                None,
            )
            .await
        })
    };

    tokio::time::timeout(std::time::Duration::from_secs(5), arrived_rx)
        .await
        .expect("check_dispatch never reached trust_gate")
        .expect("arrived");

    // Flip the session to a non-asking mode while trust_gate is pending.
    hub.write_mode_state(&session, [ModeWrite::CurrentMode(json!("bypassPermissions"))]);
    release_tx.send(()).expect("release");

    let res = tokio::time::timeout(std::time::Duration::from_secs(5), dispatch)
        .await
        .expect("check_dispatch hung")
        .expect("join");
    let err = res.expect_err("check_dispatch must refuse after mode flipped during trust_gate");
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_left_asking_table")),
        "unexpected refusal error: {err:?}"
    );

    let log = hub.events(&session.id, 0, 100).expect("events");
    let refused = log
        .iter()
        .find(|e| e.kind == "prompt_refused" && e.msg["promptId"] == "p-race")
        .expect("prompt_refused must be logged");
    assert_eq!(refused.msg["data"]["reason"], "remote.mode_left_asking_table");
}

#[tokio::test]
async fn restore_web_control_holds_meta_lock_against_concurrent_mode_leave() {
    let hub = test_hub();
    let session = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .expect("session");
    {
        let mut m = session.meta.lock().unwrap();
        m.remote_origin = true;
        m.family = Some("claude".into());
        m.modes = Some(json!({"currentModeId": "default"}).into());
    }

    let (arrived_tx, arrived_rx) = tokio::sync::oneshot::channel();
    let (release_tx, release_rx) = tokio::sync::oneshot::channel::<()>();
    RESTORE_SEAMS.lock().unwrap().insert(session.id.clone(), (arrived_tx, release_rx));

    let restore_thread = {
        let hub = hub.clone();
        let session = session.clone();
        std::thread::spawn(move || {
            hub.restore_web_control(&session);
        })
    };

    tokio::time::timeout(std::time::Duration::from_secs(5), arrived_rx)
        .await
        .expect("restore_web_control never reached seam")
        .expect("arrived");

    let (wrote_tx, wrote_rx) = std::sync::mpsc::channel();
    let write_thread = {
        let hub = hub.clone();
        let session = session.clone();
        std::thread::spawn(move || {
            hub.write_mode_state(&session, [ModeWrite::CurrentMode(json!("bypassPermissions"))]);
            let _ = wrote_tx.send(());
        })
    };

    let wrote_before_release = wrote_rx.recv_timeout(std::time::Duration::from_millis(150)).is_ok();
    release_tx.send(()).expect("release");

    restore_thread.join().expect("restore join");
    write_thread.join().expect("write join");

    assert!(
        !wrote_before_release,
        "write_mode_state must block on session.meta while restore_web_control checks and clears web_control_ended"
    );
    assert!(
        session.web_control_ended.load(Ordering::SeqCst),
        "web_control_ended must remain set after leaving asking mode"
    );
    let log = hub.events(&session.id, 0, 100).expect("events");
    assert!(
        !log.iter().any(|e| e.kind == "remote_control_restored"),
        "restore_web_control must not log remote_control_restored on a non-asking session"
    );

    // Calling restore_web_control while still non-asking must preserve web_control_ended.
    hub.restore_web_control(&session);
    assert!(session.web_control_ended.load(Ordering::SeqCst));

    // Setting an asking mode again and calling restore_web_control clears the sticky flag.
    hub.write_mode_state(&session, [ModeWrite::CurrentMode(json!("default"))]);
    hub.restore_web_control(&session);
    assert!(!session.web_control_ended.load(Ordering::SeqCst));
    let log = hub.events(&session.id, 0, 100).expect("events");
    assert_eq!(
        log.iter().filter(|e| e.kind == "remote_control_restored").count(),
        1,
        "expected exactly one remote_control_restored event after returning to asking mode"
    );
}
