use super::*;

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
    let (_, effort, unfit, _) = start("xhigh");
    assert_eq!(effort.unwrap().value, "xhigh");
    assert!(unfit.is_none());
    assert_eq!(start("unsupported").2.unwrap().effort, "unsupported");
}

#[tokio::test]
async fn listed_codex_model_uses_the_same_levels_and_default_as_the_picker() {
    let hub = hub_with_harnesses(json!({"codex": {"argv": ["codex-acp"]}}));
    let mut profile = hub.config.read().await.harnesses["codex"].clone();
    profile.env.insert("CODEX_HOME".into(), "/nonexistent".into());
    let id = "gpt-6.2-sol";
    let model = serde_json::from_value(json!({
        "id": id, "name": "Sol", "efforts": ["low","ultra"], "defaultEffort": "low", "isDefault": true
    })).unwrap();
    hub.model_lists.put_live("codex", vec![model], None, hub.model_lists.stamp());
    let start = |level: &str| {
        let saved =
            crate::config::SessionDefaults { effort: Some(level.to_owned()), ..Default::default() };
        hub.start_defaults_with_settings("codex", &profile, &saved, Some(id), Default::default())
    };
    let (_, effort, unfit, _) = start("ultra");
    assert_eq!(effort.unwrap().value, "ultra");
    assert!(unfit.is_none());
    let (_, effort, unfit, _) = start("high");
    assert_eq!(effort.unwrap().value, "low");
    assert_eq!(unfit.unwrap().effort, "high");
}

#[tokio::test]
async fn cold_codex_start_rechecks_settings_before_a_previous_pick_unless_pinned() {
    let hub = hub_with_harnesses(json!({"codex": {"argv": ["codex-acp"]}}));
    let mut profile = hub.config.read().await.harnesses["codex"].clone();
    profile.env.insert("CODEX_HOME".into(), "/nonexistent".into());
    let saved = crate::config::SessionDefaults { effort: Some("low".into()), ..Default::default() };
    let settings =
        crate::model_settings::ChatDefaults { effort: Some("xhigh".into()), ..Default::default() };
    let start = |request| {
        hub.resolve_session_start(
            "codex",
            &profile,
            &saved,
            Some(settings.clone()),
            Some("gpt-new-before-catalog".into()),
            request,
        )
    };
    let cold = start(None);
    assert_eq!(cold.retry_effort.as_deref(), Some("xhigh"));
    assert!(cold.effort.is_none());
    let pinned = start(Some("medium".into()));
    assert_eq!(pinned.effort.as_deref(), Some("medium"));
    assert!(pinned.retry_effort.is_none());
}
