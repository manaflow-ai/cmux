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

#[test]
fn signed_out_error_formats_antigravity_nicely() {
    let e = signed_out_error(
        "antigravity",
        "antigravity",
        "leo-home",
        Some("agy acp --login"),
        "no token",
    );
    assert!(
        e.message.starts_with("transfer.signed_out: Antigravity is not signed in on leo-home"),
        "{}",
        e.message
    );
    assert!(e.message.contains("`agy acp --login` there"), "{}", e.message);
    let data = e.data.expect("structured error data");
    assert_eq!(data["reason"], "transfer.signed_out");
    assert_eq!(data["harness"], "antigravity");
    assert_eq!(data["machine"], "leo-home");
}

#[test]
fn cloud_vm_own_login_skip_distinguishes_team_and_owner_v3_vms() {
    // Non-cloud machines always check own login.
    assert!(!skip_own_login_on_cloud(false, false, false, "claude", false));
    assert!(!skip_own_login_on_cloud(false, false, false, "antigravity", true));

    // Managed/team Cloud VMs and tests modeling one skip own login.
    assert!(skip_own_login_on_cloud(true, false, false, "claude", false));
    assert!(skip_own_login_on_cloud(false, true, false, "claude", false));
    assert!(skip_own_login_on_cloud(false, true, false, "antigravity", false));

    // Owner Cloud V3 VMs: Antigravity never uses the Cloud model plane, so always check.
    assert!(!skip_own_login_on_cloud(false, true, true, "antigravity", true));
    assert!(!skip_own_login_on_cloud(false, true, true, "antigravity", false));

    // Owner Cloud V3 VMs: Claude/Codex check own login when no model plane is configured,
    // and skip when backed by a Cloud model plane.
    assert!(!skip_own_login_on_cloud(false, true, true, "claude", false));
    assert!(!skip_own_login_on_cloud(false, true, true, "codex", false));
    assert!(skip_own_login_on_cloud(false, true, true, "claude", true));
    assert!(skip_own_login_on_cloud(false, true, true, "codex", true));
}

#[test]
fn signed_in_route_for_family_recognizes_isolated_multi_account_routes() {
    let root = tempfile::tempdir().unwrap();
    let routes_dir = root.path().join("routes");
    let state_dir = root.path().join("state");
    std::fs::create_dir_all(&routes_dir).unwrap();
    std::fs::create_dir_all(&state_dir).unwrap();

    // No routes yet -> None.
    assert!(signed_in_route_for_family(Some(&routes_dir), &state_dir, "claude", 1_000).is_none());

    // Signed-out Claude direct-subscription route is ignored.
    let claude_empty = root.path().join("claude-empty");
    std::fs::create_dir_all(&claude_empty).unwrap();
    std::fs::write(
        routes_dir.join("claude-empty.toml"),
        format!(
            "kind = \"direct-subscription\"\nname = \"Claude Empty\"\nfamilies = [\"claude\"]\naccount_home = {:?}\n",
            claude_empty.to_string_lossy()
        ),
    )
    .unwrap();
    assert!(signed_in_route_for_family(Some(&routes_dir), &state_dir, "claude", 1_000).is_none());

    // Signed-in isolated Claude route is recognized.
    let claude_work = root.path().join("claude-work");
    std::fs::create_dir_all(&claude_work).unwrap();
    std::fs::write(
        claude_work.join(".claude.json"),
        r#"{"oauthAccount":{"emailAddress":"work@example.com"}}"#,
    )
    .unwrap();
    std::fs::write(
        routes_dir.join("claude-work.toml"),
        format!(
            "kind = \"direct-subscription\"\nname = \"Claude Work\"\nfamilies = [\"claude\"]\naccount_home = {:?}\n",
            claude_work.to_string_lossy()
        ),
    )
    .unwrap();
    let found = signed_in_route_for_family(Some(&routes_dir), &state_dir, "claude", 1_000).unwrap();
    assert_eq!(found.id, "claude-work");
    assert_eq!(found.name, "Claude Work");
    assert!(!found.is_default);

    // A second signed-in route bound as the family default wins with `is_default = true`.
    let claude_two = root.path().join("claude-2");
    std::fs::create_dir_all(&claude_two).unwrap();
    std::fs::write(
        claude_two.join(".claude.json"),
        r#"{"oauthAccount":{"emailAddress":"two@example.com"}}"#,
    )
    .unwrap();
    std::fs::write(
        routes_dir.join("claude-2.toml"),
        format!(
            "kind = \"direct-subscription\"\nname = \"Claude 2\"\nfamilies = [\"claude\"]\naccount_home = {:?}\n",
            claude_two.to_string_lossy()
        ),
    )
    .unwrap();
    std::fs::create_dir_all(state_dir.join("routes")).unwrap();
    std::fs::write(state_dir.join("routes/bindings.json"), r#"{"families":{"claude":"claude-2"}}"#)
        .unwrap();
    let bound = signed_in_route_for_family(Some(&routes_dir), &state_dir, "claude", 1_000).unwrap();
    assert_eq!(bound.id, "claude-2");
    assert!(bound.is_default);

    // Disabled bound route is skipped and falls back to the remaining signed-in route.
    std::fs::write(
        routes_dir.join("claude-2.toml"),
        format!(
            "kind = \"direct-subscription\"\nname = \"Claude 2\"\ndisabled = true\nfamilies = [\"claude\"]\naccount_home = {:?}\n",
            claude_two.to_string_lossy()
        ),
    )
    .unwrap();
    let fallback =
        signed_in_route_for_family(Some(&routes_dir), &state_dir, "claude", 1_000).unwrap();
    assert_eq!(fallback.id, "claude-work");
    assert!(!fallback.is_default);

    // Antigravity isolated route with oauth token file is recognized.
    let agy_home = root.path().join("antigravity-2");
    std::fs::create_dir_all(agy_home.join("antigravity-cli")).unwrap();
    std::fs::write(agy_home.join("antigravity-cli/antigravity-oauth-token"), "ya29.test-token")
        .unwrap();
    std::fs::write(
        routes_dir.join("antigravity-2.toml"),
        format!(
            "kind = \"direct-subscription\"\nname = \"Antigravity 2\"\nfamilies = [\"antigravity\"]\naccount_home = {:?}\n",
            agy_home.to_string_lossy()
        ),
    )
    .unwrap();
    let agy =
        signed_in_route_for_family(Some(&routes_dir), &state_dir, "antigravity", 1_000).unwrap();
    assert_eq!(agy.id, "antigravity-2");
    assert_eq!(agy.name, "Antigravity 2");

    // Expired claude-token is ignored; unexpired is accepted.
    std::fs::remove_file(routes_dir.join("claude-work.toml")).unwrap();
    std::fs::write(
        routes_dir.join("claude-tok.toml"),
        "kind = \"claude-token\"\nname = \"Claude Token\"\nfamilies = [\"claude\"]\nsecret = \"env:TOK\"\nclaude_token_expires_at = 500\n",
    )
    .unwrap();
    assert!(signed_in_route_for_family(Some(&routes_dir), &state_dir, "claude", 1_000).is_none());
    let tok = signed_in_route_for_family(Some(&routes_dir), &state_dir, "claude", 100).unwrap();
    assert_eq!(tok.id, "claude-tok");
}
