use super::*;

fn seen(fresh: Result<(Auth, String), String>) -> Seen {
    Seen { fresh, claude_cli: true, claude_account: false, health_signed_in: false }
}

/// Positive evidence of no sign-in refuses; a check that could not tell refuses only for Claude
/// Code itself with no account named and no signed-in health.
#[test]
fn only_positive_evidence_of_no_login_refuses_a_move_here() {
    let out = seen(Ok((Auth::SignedOut, "`codex login status`: not logged in".into())));
    assert_eq!(signed_out_why(&out).as_deref(), Some("`codex login status`: not logged in"));
    let expired = seen(Ok((Auth::Expired, "Claude file login expired; sign in again".into())));
    assert!(signed_out_why(&expired).is_some());
    assert!(signed_out_why(&seen(Ok((Auth::SignedIn, "file".into())))).is_none());
    assert!(signed_out_why(&seen(Ok((Auth::Unknown, "route".into())))).is_none());

    let keychain = || seen(Err("no check ran: keychain".into()));
    assert_eq!(
        signed_out_why(&keychain()).as_deref(),
        Some("no Claude Code login on this machine"),
        "Claude Code with no account in its config and no signed-in health has no login here"
    );
    assert!(signed_out_why(&Seen { claude_account: true, ..keychain() }).is_none());
    assert!(signed_out_why(&Seen { health_signed_in: true, ..keychain() }).is_none());
    assert!(
        signed_out_why(&Seen { claude_cli: false, ..keychain() }).is_none(),
        "another harness, a route or a test agent that could not be read is never refused"
    );
}

/// The refusal names the machine to sign in on and its login command, says no login is copied,
/// and is retryable.
#[test]
fn the_refusal_says_sign_in_on_that_machine_first() {
    let e = signed_out_error("claude", "claude", "studio", Some("claude auth login"), "why");
    assert!(e.message.starts_with("transfer.signed_out: Claude Code is not signed in on studio"));
    assert!(e.message.contains("sign in on studio first (`claude auth login` there)"));
    assert!(e.message.contains("no login is copied from here"));
    let data = e.data.expect("data");
    assert_eq!(data["reason"], "transfer.signed_out");
    assert_eq!(data["machine"], "studio");
    assert_eq!(data["retryable"], true);
}

/// The account file is read for `oauthAccount`'s presence only, under `CLAUDE_CONFIG_DIR` when it
/// is set, else `HOME`.
#[test]
fn a_claude_account_is_named_by_its_config_file() {
    let dir = tempfile::tempdir().unwrap();
    let env = |k: &str| BTreeMap::from([(k.to_owned(), dir.path().display().to_string())]);
    assert!(!claude_account_named(&env("CLAUDE_CONFIG_DIR")));
    std::fs::write(dir.path().join(".claude.json"), r#"{"oauthAccount":null}"#).unwrap();
    assert!(!claude_account_named(&env("CLAUDE_CONFIG_DIR")), "a signed-out config");
    std::fs::write(
        dir.path().join(".claude.json"),
        r#"{"oauthAccount":{"emailAddress":"person@example.com"}}"#,
    )
    .unwrap();
    assert!(claude_account_named(&env("CLAUDE_CONFIG_DIR")));
    assert!(claude_account_named(&env("HOME")));
}

/// Never a login between the person's computers: a finish carrying one is refused everywhere but
/// a cmux Cloud VM, and the refusal names the variables, never their values.
#[test]
fn a_finish_carrying_a_login_is_refused_off_a_cloud_vm() {
    const TOKEN: &str = "sk-ant-oat01-never-leaves-its-mac";
    let finish = json!({"credentials": {"env": {"CLAUDE_CODE_OAUTH_TOKEN": TOKEN}}});
    let credential = crate::agent_credentials::requested(Some(&finish)).unwrap();
    assert!(credential.is_some(), "the finish carries a login");
    let refused = refuse_carried_login(credential.as_ref(), false).unwrap_err();
    assert!(refused.message.starts_with("transfer.carried_login"), "{}", refused.message);
    assert!(refused.message.contains("CLAUDE_CODE_OAUTH_TOKEN"));
    assert!(!refused.message.contains(TOKEN));
    assert!(!refused.data.unwrap().to_string().contains(TOKEN));
    assert!(refuse_carried_login(credential.as_ref(), true).is_ok());
    assert!(refuse_carried_login(None, false).is_ok());
}
