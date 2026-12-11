use super::*;

fn row(id: &str, family: &str, signed_in: bool) -> Value {
    json!({"id": id, "family": family, "signedIn": signed_in})
}

#[test]
fn a_sign_in_names_its_listed_account_or_its_family() {
    let rows = vec![row("claude-2", "claude", false)];
    assert_eq!(
        sign_in_target(&json!({"account": "claude-2"}), &rows),
        Some(("claude-2".into(), "claude".into()))
    );
    assert_eq!(
        sign_in_target(&json!({"account": "github:me"}), &rows),
        Some(("github:me".into(), "github".into()))
    );
    assert_eq!(
        sign_in_target(&json!({"family": "codex"}), &rows),
        Some(("codex".into(), "codex".into()))
    );
    assert_eq!(sign_in_target(&json!({"account": "nobody"}), &rows), None);
    assert_eq!(sign_in_target(&json!({}), &rows), None);
}

#[test]
fn a_start_reply_is_the_sign_in_card() {
    let card = started(&json!({
        "account": "codex-3", "loginId": "L", "url": "https://auth.openai.com/codex/device",
        "userCode": "AB-CD", "needsCode": false, "expiresAtMs": 99, "added": true,
    }))
    .unwrap();
    assert_eq!(card.login_id, "L");
    assert_eq!(card.user_code.as_deref(), Some("AB-CD"));
    assert_eq!(card.expires_at_ms, 99);
    assert!(started(&json!({"signedIn": true})).is_none(), "a reply with no login is no start");
}

#[test]
fn an_error_s_reason_is_its_data_reason() {
    let e = RpcError::new(-32000, "x").with_data(json!({"reason": "cliMissing"}));
    assert_eq!(reason_of(&e), "cliMissing");
    assert_eq!(reason_of(&RpcError::invalid_params("y")), "failed");
}

#[test]
fn the_lifecycle_answers_its_own_methods_and_wraps_the_sign_in_ones() {
    for m in [
        method::MUX_ACCOUNTS_STATE,
        method::MUX_CHAT_SELECT,
        method::MUX_ACCOUNT_SIGN_IN,
        method::MUX_ACCOUNT_READINESS,
    ] {
        assert!(handles(m), "{m}");
    }
    assert!(!handles(method::MUX_ACCOUNTS));
    assert_eq!(family_of(&[row("codex-2", "codex", true)], "codex-2"), "codex");
    assert_eq!(family_of(&[], "github:me"), "github");
}
