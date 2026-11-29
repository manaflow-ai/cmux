use super::*;

const TOKEN: &str = "sk-ant-oat01-not-a-real-token";

#[test]
fn a_login_on_stdin_goes_to_the_finish_as_its_env() {
    let stdin = format!(r#"{{"env":{{"CLAUDE_CODE_OAUTH_TOKEN":"{TOKEN}"}}}}"#);
    let login = read(stdin.as_bytes(), false).expect("a login");
    assert_eq!(login.wire(), json!({"env": {"CLAUDE_CODE_OAUTH_TOKEN": TOKEN}}));
}

#[test]
fn a_logins_debug_and_every_refusal_never_hold_the_value() {
    let stdin = format!(r#"{{"env":{{"CLAUDE_CODE_OAUTH_TOKEN":"{TOKEN}"}}}}"#);
    let login = read(stdin.as_bytes(), false).expect("a login");
    let shown = format!("{login:?}");
    assert!(shown.contains("CLAUDE_CODE_OAUTH_TOKEN"), "{shown}");
    assert!(!shown.contains(TOKEN), "{shown}");
    for refusal in
        [Refusal::Unreadable, Refusal::NotOwner, Refusal::Outdated, Refusal::SignInOnMachine]
    {
        assert!(!refusal.message().contains(TOKEN));
        assert!(!refusal.code().contains(TOKEN));
    }
    // A malformed stdin that holds the value: the refusal is the fixed text, not serde's echo.
    let bad = format!(r#"{{"env":{{"CLAUDE_CODE_OAUTH_TOKEN":["{TOKEN}"]}}}}"#);
    let refused = read(bad.as_bytes(), false).expect_err("a value that is no string");
    assert_eq!(refused, Refusal::Unreadable);
    assert!(!format!("{refused:?}").contains(TOKEN));
    // A field a newer app adds is ignored: the login reads the same.
    let newer = format!(r#"{{"env":{{"CLAUDE_CODE_OAUTH_TOKEN":"{TOKEN}"}},"later":1}}"#);
    assert_eq!(read(newer.as_bytes(), false), Ok(login));
}

#[test]
fn stdin_that_is_not_one_env_object_is_unreadable() {
    for stdin in [
        &b""[..],
        b"not json",
        b"{}",
        br#"{"env":{}}"#,
        br#"{"env":{"A":""}}"#,
        br#"{"env":{"":"v"}}"#,
        br#"{"env":{"A":1}}"#,
    ] {
        assert_eq!(read(stdin, false), Err(Refusal::Unreadable), "{}", String::from_utf8_lossy(stdin));
    }
    let huge = vec![b' '; MAX_STDIN_BYTES + 1];
    assert_eq!(read(&huge, false), Err(Refusal::Unreadable));
}

#[test]
fn only_the_owners_machine_with_the_capability_takes_the_login() {
    let new: &[&str] = &["agent-transfer-v1", CAPABILITY];
    let old: &[&str] = &["agent-transfer-v1"];
    assert_eq!(gate(Some("owner"), Some(new)), Ok(()));
    assert_eq!(gate(Some("team"), Some(new)), Err(Refusal::NotOwner));
    assert_eq!(gate(None, Some(new)), Err(Refusal::NotOwner));
    assert_eq!(gate(Some("owner"), Some(old)), Err(Refusal::Outdated));
    assert_eq!(gate(Some("owner"), None), Err(Refusal::Outdated));
    assert_eq!(Refusal::Outdated.side(), Some("target"));
    assert_eq!(Refusal::NotOwner.side(), None);
}

#[test]
fn the_capability_is_the_daemons() {
    assert_eq!(CAPABILITY, "agent-transfer-credentials-v1");
}

/// Kosher checklist row 3 (Leo, 2026-11-29: "user signs in their stuff to one little vm or
/// something to authenticate"): under `CMUX_CLOUD_SIGN_IN_ON_VM` a move carries no subscription
/// login on stdin, whatever the variable is called; API keys still go.
#[test]
fn under_the_sign_in_on_machine_flag_a_move_carries_no_subscription_login() {
    for stdin in [
        format!(r#"{{"env":{{"CLAUDE_CODE_OAUTH_TOKEN":"{TOKEN}"}}}}"#),
        format!(r#"{{"env":{{"ANTHROPIC_AUTH_TOKEN":"{TOKEN}"}}}}"#),
        r#"{"env":{"CMUX_CHATGPT_ACCESS_TOKEN":"eyJ-plan-token"}}"#.to_owned(),
    ] {
        assert_eq!(read_with(stdin.as_bytes(), true), Err(Refusal::SignInOnMachine), "{stdin}");
        assert!(read_with(stdin.as_bytes(), false).is_ok(), "flag off keeps the move as before");
    }
    for key in [
        r#"{"env":{"ANTHROPIC_API_KEY":"sk-ant-api03-k"}}"#,
        r#"{"env":{"OPENAI_API_KEY":"sk-proj-k"}}"#,
        r#"{"env":{"ANTHROPIC_AUTH_TOKEN":"endpoint-key"}}"#,
    ] {
        assert!(read_with(key.as_bytes(), true).is_ok(), "{key}");
    }
    let refusal = Refusal::SignInOnMachine;
    assert!(!refusal.message().contains(TOKEN) && !refusal.code().contains(TOKEN));
}
