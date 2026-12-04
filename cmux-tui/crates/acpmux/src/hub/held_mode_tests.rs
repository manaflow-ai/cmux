use super::*;
use crate::config::{Config, StoreMode};
use crate::hub::NewRequest;
use serde_json::json;

/// An Antigravity-shaped harness (agy's modes, no full-access mode: cmux's synthetic
/// `full-access` runs it in `auto`).
fn agy_hub() -> Arc<Hub> {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"agy": {"argv": ["python3", fake], "family": "antigravity",
            "env": {"FAKE_AGY_MODES": "1"}}},
        "defaultHarness": "agy",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

fn modes(ids: &[&str]) -> Value {
    json!({"currentModeId": "default",
        "availableModes": ids.iter().map(|id| json!({"id": id, "name": id})).collect::<Vec<_>>()})
}

async fn set_env(hub: &Hub, pairs: &[(&str, Option<&str>)]) {
    let mut cfg = hub.config.write().await;
    let env = &mut cfg.harnesses.get_mut("agy").unwrap().env;
    for (k, v) in pairs {
        match v {
            Some(v) => env.insert((*k).into(), (*v).into()),
            None => env.remove(*k),
        };
    }
}

fn mode(s: &Session) -> Option<String> {
    s.read_meta(crate::web_modes::mode_of)
}

/// cmux#74355: an Antigravity chat in Full access whose `agy` came back before its account had
/// loaded (Default, Accept edits and Plan only: no Auto, so no synthetic Full access) refused the
/// replayed mode, and the chat stayed in Default on that start and every one after it. Now the
/// chat holds Full access, and the next start that can take it puts it back, cmux's mark included.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_mode_the_agent_refused_at_its_start_comes_back_at_the_next() {
    let hub = agy_hub();
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    hub.set_mode(&s, "full-access").await.unwrap();
    assert_eq!(mode(&s).as_deref(), Some("full-access"));
    assert_eq!(s.read_meta(|m| m.mode_set_by_cmux.clone()).as_deref(), Some("full-access"));

    // The agent comes back without its account: its own start mode, no Auto.
    hub.kill(&s, false).await.unwrap();
    let unready = json!({"modes": modes(&["default", "accept-edits", "plan"])}).to_string();
    set_env(
        &hub,
        &[("FAKE_LOAD_ANSWER", Some(&unready)), ("FAKE_REFUSE_MODES", Some("full-access"))],
    )
    .await;
    hub.child_for(&s).await.unwrap();
    // The chat says what the agent runs, and approves nothing on a mode it does not run...
    assert_eq!(mode(&s).as_deref(), Some("default"));
    assert_eq!(s.read_meta(|m| m.mode_set_by_cmux.clone()), None);
    // ...but keeps the mode it was in for the next start.
    assert_eq!(
        s.read_meta(|m| m.mode_held.clone()),
        Some(crate::store::HeldMode { mode: "full-access".into(), set_by_cmux: true })
    );

    // A start after that: its agent offers Auto again, and the chat is in Full access again.
    hub.kill(&s, false).await.unwrap();
    let ready = json!({"modes": modes(&["default", "accept-edits", "auto", "plan"])}).to_string();
    set_env(&hub, &[("FAKE_LOAD_ANSWER", Some(&ready)), ("FAKE_REFUSE_MODES", None)]).await;
    hub.child_for(&s).await.unwrap();
    assert_eq!(mode(&s).as_deref(), Some("full-access"));
    assert_eq!(s.read_meta(|m| m.mode_set_by_cmux.clone()).as_deref(), Some("full-access"));
    assert_eq!(s.read_meta(|m| m.mode_held.clone()), None);
}

/// The person's pick while a mode is held wins: the hold ends.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_mode_set_on_the_chat_ends_its_hold() {
    let hub = agy_hub();
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    hub.set_mode(&s, "full-access").await.unwrap();
    hub.kill(&s, false).await.unwrap();
    let unready = json!({"modes": modes(&["default", "accept-edits", "plan"])}).to_string();
    set_env(
        &hub,
        &[("FAKE_LOAD_ANSWER", Some(&unready)), ("FAKE_REFUSE_MODES", Some("full-access"))],
    )
    .await;
    hub.child_for(&s).await.unwrap();
    assert!(s.read_meta(|m| m.mode_held.is_some()));
    hub.set_mode(&s, "plan").await.unwrap();
    assert_eq!(mode(&s).as_deref(), Some("plan"));
    assert_eq!(s.read_meta(|m| m.mode_held.clone()), None);
}

fn meta(v: Value) -> SessionMeta {
    let mut base = json!({"schema": crate::store::META_SCHEMA, "id": "s", "name": "s",
        "harness": "agy", "family": "antigravity", "cwd": "/tmp", "status": "idle",
        "createdAt": 1, "updatedAt": 1});
    base.as_object_mut().unwrap().extend(v.as_object().unwrap().clone());
    serde_json::from_value(base).unwrap()
}

#[test]
fn a_start_replays_the_held_mode_before_the_agents_report() {
    let saved = meta(json!({"modes": {"currentModeId": "default"}}));
    assert_eq!(mode_to_replay(&saved, None), Some(("default".into(), false)));
    assert_eq!(mode_to_replay(&saved, Some("default")), Some(("default".into(), true)));
    let held = meta(json!({"modes": {"currentModeId": "default"},
        "modeHeld": {"mode": "full-access", "setByCmux": true}}));
    assert_eq!(mode_to_replay(&held, None), Some(("full-access".into(), true)));
    // A mode that is only an option is replayed with the options, not here.
    let option_only = meta(json!({"configOptions": [{"id": "mode", "currentValue": "auto"}]}));
    assert_eq!(mode_to_replay(&option_only, None), None);
}

#[test]
fn an_agent_that_lists_no_models_after_refusing_the_chats_is_not_ready() {
    let model = json!({"id": "model", "category": "model", "currentValue": "gemini-4-neon"});
    let mode = json!({"id": "mode", "category": "mode", "currentValue": "default"});
    let saved = meta(json!({"configOptions": [model.clone(), mode.clone()]}));
    let unready = meta(json!({"configOptions": [mode.clone()]}));
    let ready = meta(json!({"configOptions": [model, mode]}));
    assert!(started_without_models(&saved, &unready, true));
    assert!(!started_without_models(&saved, &unready, false), "the model was taken");
    assert!(!started_without_models(&saved, &ready, true), "a model it does not offer");
    let never = meta(json!({}));
    assert!(!started_without_models(&never, &never, true), "a harness that lists no models");
    // Retried as a late start is.
    assert!(super::super::start_retry::is_start_deadline(&agent_unready("antigravity")));
}
