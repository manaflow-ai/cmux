use super::*;

#[test]
fn the_switch_comes_at_the_configured_attempt_and_after() {
    assert!(!fails_over_at(1, 3));
    assert!(!fails_over_at(2, 3));
    assert!(fails_over_at(3, 3));
    assert!(fails_over_at(7, 3));
    assert!(fails_over_at(1, 1));
    // 0 never switches.
    assert!(!fails_over_at(1, 0));
    assert!(!fails_over_at(50, 0));
}

#[test]
fn the_notices_name_both_models() {
    assert_eq!(
        failover_text("claude-opus-5-5", "claude-sonnet-5-5"),
        "acpmux: Anthropic overloaded: continuing on claude-sonnet-5-5 (was claude-opus-5-5); back when it recovers"
    );
    let back = restored_text("claude-opus-5-5", "claude-sonnet-5-5");
    assert!(back.contains("continuing on claude-opus-5-5"), "{back}");
    assert!(back.contains("claude-sonnet-5-5"), "{back}");
}

#[tokio::test]
async fn automatic_restart_capacity_switch_and_restore_preserve_background_work() {
    use crate::hub::NewRequest;
    use std::sync::atomic::Ordering;

    const OPUS: &str = "claude-opus-5-5";
    const SONNET: &str = "claude-sonnet-5-5";
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut config: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake], "env": {"MODEL": "${model}"}}},
        "defaultHarness": "fake",
        "capacityFallbackAfter": 1,
    }))
    .unwrap();
    config.store.mode = crate::config::StoreMode::Memory;
    config.profile_sources = crate::config::ProfileSources::none();
    config.capacity_fallback_after = Some(1);
    let store = crate::store::open(&config.store, std::path::Path::new("/unused")).unwrap();
    let hub = Hub::new(config, store);
    let session = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .unwrap();
    hub.set_model(&session, OPUS).await.unwrap();
    hub.prompt(&session, vec![json!({"type": "text", "text": "hello"})], "test", false)
        .await
        .unwrap();
    let child = session.child.lock().await.clone().unwrap();
    *session.work_below_since.lock().unwrap() = 1;

    hub.fail_over_on_capacity(&session, "cut", 1, "529 Overloaded").await;
    assert_eq!(session.meta().model_request.as_deref(), Some(SONNET));
    assert!(session.respawn_when_quiet.load(Ordering::SeqCst));
    assert!(Arc::ptr_eq(&child, session.child.lock().await.as_ref().unwrap()));
    assert!(!hub.end_marked_restart_before_retry(&session, 0).await);

    let fallback = session.meta.lock().unwrap().capacity_fallback.take().unwrap();
    hub.put_back(&session, fallback).await.unwrap();
    assert_eq!(session.meta().model_request.as_deref(), Some(OPUS));
    assert!(Arc::ptr_eq(&child, session.child.lock().await.as_ref().unwrap()));
    assert!(!hub.end_marked_restart_before_retry(&session, 0).await);
    *session.work_below_since.lock().unwrap() = 0;
    assert!(hub.end_marked_restart_before_retry(&session, 0).await);
    assert!(session.child.lock().await.is_none());
    assert_ne!(session.meta().hibernated_ms, 0);
    hub.shutdown_all().await;
}

/// A fake-agent hub whose config.json is `extra`, for the switching tests below.
async fn codex_hub(extra: serde_json::Value) -> (Arc<Hub>, Arc<Session>) {
    use crate::hub::NewRequest;
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut doc = json!({
        "harnesses": {"fake": {"argv": ["python3", fake], "env": {"MODEL": "${model}"}}},
        "defaultHarness": "fake",
    });
    for (k, v) in extra.as_object().unwrap() {
        doc[k] = v.clone();
    }
    let mut config: crate::config::Config = serde_json::from_value(doc).unwrap();
    config.store.mode = crate::config::StoreMode::Memory;
    config.profile_sources = crate::config::ProfileSources::none();
    let store = crate::store::open(&config.store, std::path::Path::new("/unused")).unwrap();
    let hub = Hub::new(config, store);
    let session = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .unwrap();
    (hub, session)
}

/// Leo, 2026-12-10: "uh. should we even do that tho? it feels a bit opinionated." An error that
/// asks for another model no longer switches by itself: with no fallback set up, the chat stays
/// on its own model, and its next turn runs there.
#[tokio::test]
async fn a_provider_asking_for_another_model_switches_nothing_by_default() {
    const SELECTED: &str = "gpt-6.2-sol";
    let (hub, session) = codex_hub(json!({"capacityFallbackAfter": 0})).await;
    hub.set_model(&session, SELECTED).await.unwrap();
    hub.fail_over_on_capacity(
        &session,
        "cut",
        1,
        "Selected model is at capacity. Please try a different model.",
    )
    .await;
    assert_eq!(session.meta().model_request.as_deref(), Some(SELECTED));
    assert!(session.meta().capacity_fallback.is_none());
    let response = hub
        .prompt(&session, vec![json!({"type": "text", "text": "env: MODEL"})], "test", false)
        .await
        .unwrap();
    assert_eq!(response["stopReason"], "end_turn", "{response}");
    assert_eq!(hub.session_summary(&session)["preview"], format!("MODEL={SELECTED}"));
    hub.shutdown_all().await;
}

/// The person's own fallback list switches, to its first model that is not the chat's own, and
/// the chat's own model comes back on its next prompt.
#[tokio::test]
async fn the_persons_fallback_list_is_the_only_switch() {
    const SELECTED: &str = "gpt-6.2-sol";
    const FALLBACK: &str = "gpt-6.2-astra";
    let (hub, session) = codex_hub(json!({"capacityFallbackModels": [SELECTED, FALLBACK]})).await;
    hub.set_model(&session, SELECTED).await.unwrap();
    hub.fail_over_on_capacity(
        &session,
        "cut",
        1,
        "Selected model is at capacity. Please try a different model.",
    )
    .await;
    assert_eq!(session.meta().model_request.as_deref(), Some(FALLBACK));
    assert!(session.meta().capacity_fallback.unwrap().asked);
    let response = hub
        .prompt(&session, vec![json!({"type": "text", "text": "env: MODEL"})], "test", false)
        .await
        .unwrap();
    assert_eq!(response["stopReason"], "end_turn", "{response}");
    assert_eq!(hub.session_summary(&session)["preview"], format!("MODEL={SELECTED}"));
    assert!(session.meta().capacity_fallback.is_none());
    hub.shutdown_all().await;
}

/// The switch attempt follows the setting alone; a fallback list with no attempt set switches
/// from the first. An error that asks for another model changes nothing.
#[test]
fn only_the_persons_settings_turn_switching_on() {
    assert_eq!(switch_after(0, false), 0);
    assert_eq!(switch_after(3, false), 3);
    assert_eq!(switch_after(0, true), 1);
    assert_eq!(switch_after(3, true), 3);
    assert!(!fails_over_at(1, switch_after(0, false)));
}

#[test]
fn the_retry_notice_names_the_model_it_retries() {
    assert_eq!(retry_text("gpt-6.2-sol", 5_000), "gpt-6.2-sol at capacity, retrying in 5s");
    assert_eq!(retry_text("gpt-6.2-sol", 14_200), "gpt-6.2-sol at capacity, retrying in 15s");
}
