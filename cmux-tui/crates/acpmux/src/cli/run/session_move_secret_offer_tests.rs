use super::*;

fn s(v: &[&str]) -> Vec<String> {
    v.iter().map(|s| (*s).to_owned()).collect()
}

fn env(name: &str) -> Option<String> {
    match name {
        "LINEAR_TOKEN" => Some("lin-secret-value".into()),
        "ANTHROPIC_API_KEY" => Some("sk-ant-secret".into()),
        "LD_PRELOAD" => Some("/x.so".into()),
        _ => None,
    }
}

#[test]
fn only_a_lacking_allowed_set_name_is_offered() {
    let lacking = s(&["LINEAR_TOKEN", "ANTHROPIC_API_KEY", "LD_PRELOAD", "UNSET_TOKEN"]);
    let send = s(&[
        "LINEAR_TOKEN",
        "LINEAR_TOKEN",
        "ANTHROPIC_API_KEY",
        "LD_PRELOAD",
        "UNSET_TOKEN",
        "OTHER_TOKEN",
    ]);
    let (offered, refused) = offered(&send, Some(&lacking), env);
    assert_eq!(offered.names().collect::<Vec<_>>(), ["LINEAR_TOKEN"]);
    assert_eq!(offered.0[0].1.as_str(), "lin-secret-value");
    assert_eq!(refused.len(), 4, "{refused:?}");
    assert!(refused[0].starts_with("ANTHROPIC_API_KEY: not sent, a login"));
    assert!(refused[1].starts_with("LD_PRELOAD: not sent, a login"));
    assert!(refused[2].ends_with("not set in this shell"));
    assert!(refused.iter().all(|r| !r.contains("secret-value") && !r.contains("sk-ant")));
}

#[test]
fn a_name_the_target_did_not_report_is_refused() {
    let (offered, refused) = offered(&s(&["LINEAR_TOKEN"]), Some(&[]), env);
    assert!(offered.0.is_empty());
    assert_eq!(refused, ["LINEAR_TOKEN: not sent, the target did not report lacking it"]);
    assert_eq!(offered.to_finish(), None, "nothing offered: no field in the finish");
}

#[test]
fn an_agent_cannot_send_env() {
    let agent = |k: &str| (k == crate::person_tokens::CALLER_TOKEN_ENV).then(|| "t".to_owned());
    let session = |k: &str| (k == "ACPMUX_SESSION_ID").then(|| "s1".to_owned());
    let send = s(&["LINEAR_TOKEN"]);
    assert!(refusal(&send, false, agent).is_some_and(|m| m.contains("person's")));
    assert!(refusal(&send, false, session).is_some());
    assert_eq!(refusal(&send, false, |_| None), None, "the person's own shell");
    assert!(refusal(&send, true, |_| None).is_some_and(|m| m.contains("another machine")));
    assert_eq!(refusal(&[], true, agent), None, "without --send-env, nothing changes");
}

#[test]
fn a_value_shows_only_in_the_finish_field() {
    let (offered, _) = offered(&s(&["LINEAR_TOKEN"]), Some(&s(&["LINEAR_TOKEN"])), env);
    assert_eq!(format!("{offered:?}"), r#"["LINEAR_TOKEN"]"#);
    let field = offered.to_finish().unwrap();
    assert_eq!(field.pointer("/LINEAR_TOKEN").and_then(|v| v.as_str()), Some("lin-secret-value"));
    let finish = serde_json::json!({ crate::chat_secrets::MOVE_FIELD: field });
    assert_eq!(Offered::from_finish(true, &finish).unwrap(), offered);
    assert_eq!(Offered::from_finish(false, &finish).unwrap(), Offered::default(), "off");
    let login = serde_json::json!({ crate::chat_secrets::MOVE_FIELD: {"OPENAI_API_KEY": "sk"} });
    assert!(Offered::from_finish(true, &login).is_err(), "a target refuses a login's name");
}

#[test]
fn a_hub_move_offers_every_allowed_set_name_and_says_which_the_target_did_not_take() {
    let send = s(&["LINEAR_TOKEN", "ANTHROPIC_API_KEY", "UNSET_TOKEN"]);
    let (offer, refused) = offered(&send, None, env);
    assert_eq!(offer.names().collect::<Vec<_>>(), ["LINEAR_TOKEN"]);
    assert_eq!(refused.len(), 2, "{refused:?}");
    let names: Vec<String> = offer.names().map(str::to_owned).collect();
    let took = serde_json::json!({"envSent": ["LINEAR_TOKEN"]});
    assert!(not_taken(&names, &took).is_empty());
    let older = serde_json::json!({"sessionId": "s"});
    assert_eq!(
        not_taken(&names, &older),
        ["LINEAR_TOKEN: not sent, the target did not report lacking it"]
    );
    // The hub move's own shell is the person's: allowed; a chat another machine holds is not.
    assert_eq!(refusal(&send, false, |_| None), None);
    assert!(refusal(&send, true, |_| None).is_some());
}

#[test]
fn provider_auth_env_vars_in_unset_are_never_offerable() {
    for secret in [
        "ANTHROPIC_AUTH_TOKEN",
        "CLAUDE_CODE_OAUTH_TOKEN",
        "CODEX_API_KEY",
        "OPENAI_API_KEY",
        "OPENCODE_AUTH_CONTENT",
        "COPILOT_GITHUB_TOKEN",
        "GROK_AUTH_PATH",
        "CMUX_CHATGPT_ACCESS_TOKEN",
        "CMUX_CODEX_AUTH",
    ] {
        assert!(!crate::chat_secrets::offerable(secret), "{secret} must never be offerable");
        let finish =
            serde_json::json!({ crate::chat_secrets::MOVE_FIELD: { secret: "raw-token" } });
        assert!(
            Offered::from_finish(true, &finish).is_err(),
            "target must refuse {secret} in chatSecrets"
        );
    }
}
