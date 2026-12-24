use super::*;

#[test]
fn the_pooled_kimi_host_spec_carries_expiry_outside_the_harness_environment() {
    let profile: HarnessProfile = serde_json::from_value(json!({
        "argv": ["opencode", "acp"],
        "env": {"ACPMUX_LOCAL_KIMI_EXPIRY": "123456"},
    }))
    .unwrap();
    let draft = crate::hub::resolve::draft_meta(crate::hub::resolve::Draft {
        id: "kimi-fixture".into(),
        agent: "opencode",
        profile: &profile,
        family: "opencode",
        preset: None,
        model_request: None,
        cwd: PathBuf::from("/work"),
        agent_session_id: None,
        policy: None,
        remote: false,
    });
    let command = std::process::Command::new("opencode");
    let spec = pooled_host_spec(&draft.id, &draft, &profile, &command, Vec::new(), None, false);
    assert_eq!(spec.local_kimi_expiry, Some(123456));
    assert!(spec.env.is_empty());
}

/// A warm answer is Claude Code's API error when its side question says so, in either wording;
/// a model's reply that merely mentions one is not.
#[test]
fn a_warm_answer_that_is_an_api_error_is_told_from_a_reply() {
    let err = json!({"response": "(API error: Your account can't receive replies from Claude right now.)"});
    assert!(super::warm_api_error(&err).unwrap().starts_with("(API error"));
    assert!(super::warm_api_error(&json!({"response": "API Error: 529 overloaded"})).is_some());
    assert_eq!(super::warm_api_error(&json!({"response": "ok"})), None);
    assert_eq!(super::warm_api_error(&json!({"response": "ok, no API error here"})), None);
    assert_eq!(super::warm_api_error(&json!({})), None);
}
