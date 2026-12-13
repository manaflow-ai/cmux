use super::*;

fn credential_file_home() -> (tempfile::TempDir, BTreeMap<String, String>, PathBuf) {
    let home = tempfile::tempdir().unwrap();
    let env = BTreeMap::from([("HOME".into(), home.path().display().to_string())]);
    let claude_home = home.path().join(".claude");
    std::fs::create_dir(&claude_home).unwrap();
    (home, env, claude_home.join(".credentials.json"))
}

#[test]
fn credential_file_with_only_mcp_tokens_is_absent_from_the_sign_in_error() {
    let (home, env, file) = credential_file_home();
    std::fs::write(&file, r#"{"mcpOAuth":{"server":{"accessToken":"fixture"}}}"#).unwrap();
    let agent = find_in(&env, home.path());
    let terminal = find(&env);
    let original = "Not logged in · Please run /login";
    assert!(explains(original));
    let text = compose(&agent, &terminal, Some("/bin/zsh"), original, false);
    let terminal_sign_in = if cfg!(target_os = "macos") {
        "Your terminal's Claude sign-in may be in the macOS Keychain, which acpmux does not read."
    } else {
        "Your terminal has no Claude sign-in either."
    };
    assert_eq!(
        text,
        format!(
            "Claude is not signed in here. This agent found no sign-in (Claude home {}). \
             {terminal_sign_in} Click Sign in (or run `claude auth login` in a terminal), \
             or set ANTHROPIC_API_KEY (or ANTHROPIC_BASE_URL with ANTHROPIC_AUTH_TOKEN) \
             in ~/.zshrc and open a new terminal, then send the message again. \
             (Claude said: {original})",
            tilde(&home.path().join(".claude"))
        )
    );
    assert!(agent.sources.is_empty());
    assert!(terminal.sources.is_empty());
    assert!(agent.credential_sources_complete);
}

#[test]
fn credential_file_without_a_nonempty_oauth_object_proves_no_file_login() {
    let (home, env, file) = credential_file_home();
    for contents in
        ["{}", r#"{"claudeAiOauth":{}}"#, r#"{"claudeAiOauth":null}"#, r#"{"claudeAiOauth":"x"}"#]
    {
        std::fs::write(&file, contents).unwrap();
        let found = find_in(&env, home.path());
        assert!(found.sources.is_empty(), "{contents}: {found:?}");
        assert!(found.credential_sources_complete, "{contents}");
        let text = compose(&found, &found, None, "Not logged in · Please run /login", false);
        assert!(!text.contains(".credentials.json"), "{contents}: {text}");
    }
}

#[test]
fn credential_file_with_a_claude_access_token_is_a_sign_in_source() {
    let (home, env, file) = credential_file_home();
    std::fs::write(&file, r#"{"claudeAiOauth":{"accessToken":"fixture"}}"#).unwrap();
    let found = find_in(&env, home.path());
    assert_eq!(found.sources, [format!("the sign-in saved in {}", tilde(&file))]);
    assert!(found.credential_sources_complete);
    assert!(!found.expired_file_login);
    assert!(crate::agent_login::signed_in_at(crate::agent_login::Agent::Claude, &found.home));
}

/// A file caught half written (Claude rewrites it on a token refresh) keeps counting by its
/// presence, as before: a read in between must not drop a real sign-in.
#[test]
fn credential_file_with_invalid_json_still_counts_and_leaves_sources_incomplete() {
    let (home, env, file) = credential_file_home();
    assert!(find_in(&env, home.path()).credential_sources_complete);
    std::fs::write(&file, r#"{"claudeAiOauth":{"accessTo"#).unwrap();
    let found = find_in(&env, home.path());
    assert_eq!(found.sources, [format!("the sign-in saved in {}", tilde(&file))]);
    assert!(!found.credential_sources_complete);
    assert!(!found.expired_file_login, "nothing proves it expired");
}

/// A sign-in whose access token is gone but can refresh is still a sign-in.
#[test]
fn credential_file_with_only_a_refresh_token_is_a_sign_in_source() {
    let (home, env, file) = credential_file_home();
    std::fs::write(&file, r#"{"claudeAiOauth":{"refreshToken":"fixture"}}"#).unwrap();
    let found = find_in(&env, home.path());
    assert_eq!(found.sources, [format!("the sign-in saved in {}", tilde(&file))]);
    assert!(!found.expired_file_login);
}

#[test]
fn credential_file_that_cannot_be_read_leaves_sources_incomplete() {
    let (home, env, file) = credential_file_home();
    // A directory at this path cannot be read as a file, even as root.
    std::fs::create_dir(file).unwrap();
    let found = find_in(&env, home.path());
    assert!(found.sources.is_empty());
    assert!(!found.credential_sources_complete);
}

#[test]
fn credential_file_with_an_expired_login_still_reports_expiry_outside_macos() {
    let (home, mut env, file) = credential_file_home();
    std::fs::write(&file, r#"{"claudeAiOauth":{"accessToken":"fixture","expiresAt":1}}"#).unwrap();
    let found = find_in(&env, home.path());
    assert_eq!(found.sources, [format!("the sign-in saved in {}", tilde(&file))]);
    assert_eq!(found.expired_file_login, !cfg!(target_os = "macos"));

    env.insert("ANTHROPIC_API_KEY".into(), "fixture-key".into());
    assert!(!find_in(&env, home.path()).expired_file_login);
}

/// A sign-in failure is explained; one that says the provider was unreachable is not.
#[test]
fn an_outage_that_names_a_token_is_not_explained_as_a_sign_in() {
    assert!(super::explains("Not logged in · Please run /login"));
    assert!(super::explains("API Error: 401 OAuth token has expired"));
    assert!(!super::explains("HTTP 503: OAuth token has expired"));
    assert!(!super::explains("connection error: Not logged in"));
    assert!(!super::explains("Claude is not signed in here. Not logged in"));
}

/// A Cloud machine's sign-in failure points at its model route (an account or a gateway), never
/// at a terminal, a shell file or a login copied from the Mac.
#[test]
fn a_cloud_machine_points_at_its_model_route() {
    let none = super::Found {
        home: dirs::home_dir().unwrap_or_default().join(".claude"),
        ..super::Found::default()
    };
    let text = super::compose_cloud(&none, "Not logged in · Please run /login", false);
    assert!(text.starts_with("Claude is not signed in here."), "{text}");
    // The gateway is named only where the machine's team has it.
    assert!(!text.contains(super::GATEWAY_OFFER), "{text}");
    assert!(text.contains("has no model route (Claude home ~/.claude)"), "{text}");
    // A fresh account's machine runs the current image and still has no route on staging and
    // production (`cloud_model_plane::machine_plane`): a new machine changes nothing, so the
    // text never sends the person to make one; it names the card's sign-in.
    assert!(!text.contains("new machine"), "{text}");
    assert!(text.contains("Sign in to Claude"), "{text}");
    assert!(text.ends_with("(Claude said: Not logged in · Please run /login)"), "{text}");
    let routed = super::Found { endpoint: Some("coderouter.cmux.internal".into()), ..none };
    let text = super::compose_cloud(&routed, "API Error: 403 No Claude upstream account", false);
    assert!(text.contains("through the Cloud service"), "{text}");
    assert!(text.contains("cmux inference setup"), "{text}");
    for text in [
        super::compose_cloud(&routed, "x", false),
        super::compose_cloud(&super::Found::default(), "x", false),
    ] {
        for word in [
            "terminal",
            "zshrc",
            "ANTHROPIC_API_KEY",
            "credentials",
            "from your Mac",
            "setup-token",
            "/login",
        ] {
            assert!(!text.contains(word), "{word}: {text}");
        }
        // Not explained twice.
        assert!(!super::explains(&text));
    }
}

/// A Cloud machine whose team cmux's gateway serves names that choice beside the sign-in,
/// and the gateway fallback's own failure is never explained again.
#[test]
fn a_cloud_machine_with_the_gateway_offers_it() {
    let none = super::Found::default();
    let text = super::compose_cloud(&none, "Not logged in · Please run /login", true);
    assert!(text.contains("Or click Use cmux's gateway"), "{text}");
    // No login is copied from the Mac to a Cloud machine: the text never offers that.
    assert!(!text.contains("Set up Claude Code credentials"), "{text}");
    assert!(text.ends_with("(Claude said: Not logged in · Please run /login)"), "{text}");
    assert!(!super::explains(&text));
    let fell_back = super::gateway_fallback_text("Not logged in · Please run /login");
    assert!(super::is_gateway_fallback(&fell_back), "{fell_back}");
    assert!(!super::explains(&fell_back));
    assert!(!super::is_gateway_fallback(&text));
    assert!(!super::is_gateway_fallback("Not logged in · Please run /login"));
}

/// A route that was only late (production cloud-chat-replies 2026-11-26): its text is not the
/// sign-in explanation, is not the gateway's, and is the one the first send goes again on.
#[test]
fn a_late_route_is_not_a_sign_in_ask() {
    let text = super::route_arrived_text("Not logged in · Please run /login ");
    assert!(super::is_route_arrived(&text), "{text}");
    assert!(!super::is_gateway_fallback(&text));
    assert!(!super::explains(&text));
    assert!(text.ends_with("(Claude said: Not logged in · Please run /login)"), "{text}");
    assert!(!super::is_route_arrived(&super::gateway_fallback_text("Not logged in")));
    assert!(!super::is_route_arrived("Not logged in · Please run /login"));
}

/// Dogfood 2026-10-26: Claude Code's 401 ("Failed to authenticate") reached the person as
/// raw API text instead of the sign-in explanation.
#[test]
fn a_rejected_credential_is_a_sign_in_failure() {
    let said = r#"Failed to authenticate. API Error: 401 {"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#;
    assert!(is_sign_in_failure(said));
    assert!(is_sign_in_failure("Not logged in · Please run /login"));
    assert!(!is_sign_in_failure("API Error: 529 overloaded_error"));
}

/// Claude Code's expired OAuth refresh failure ("Failed to authenticate: OAuth session expired
/// and could not be refreshed") must be recognized as both an expired credential and a sign-in
/// failure so acpmux types it `auth.expired` and explains it instead of showing raw error text.
#[test]
fn an_expired_oauth_session_is_a_sign_in_and_expired_credential_failure() {
    let expired = "Failed to authenticate: OAuth session expired and could not be refreshed";
    assert!(is_sign_in_failure(expired));
    assert!(is_expired_credential(expired));
    assert!(super::explains(expired));
    assert!(is_expired_credential("OAuth session has expired"));
    assert!(is_expired_credential("Expired OAuth session"));
    assert!(!is_expired_credential("session expired"), "bare session expired stays false");
    assert!(!super::explains(
        "HTTP 503: Failed to authenticate: OAuth session expired and could not be refreshed"
    ));
    // Revoked tokens have their own one-time first-send retry (`first_send.rs`) and must not be
    // rewritten into a sign-in explanation by `failed to authenticate:`.
    let revoked = "Failed to authenticate: OAuth token revoked";
    assert!(!is_sign_in_failure(revoked));
    assert!(!super::explains(revoked));
}

/// A rejected ANTHROPIC_API_KEY wins over `claude auth login`, so the fix names the key, not a
/// login that would not help.
#[test]
fn a_rejected_env_api_key_says_to_remove_it() {
    let agent = Found {
        home: PathBuf::from("/h/.claude"),
        sources: vec!["an API key (ANTHROPIC_API_KEY)".to_owned()],
        env_keys: vec!["ANTHROPIC_API_KEY".to_owned()],
        ..Found::default()
    };
    let text =
        compose(&agent, &agent, Some("/bin/zsh"), "Failed to authenticate. API Error: 401", false);
    assert!(text.contains("remove ANTHROPIC_API_KEY from ~/.zshrc"), "{text}");
    assert!(!text.contains("Click Sign in"), "{text}");

    // Review of #25950: a route's key (with its endpoint) is not the person's to remove.
    let routed = Found { endpoint: Some("router.example:443".to_owned()), ..agent };
    let text = compose(
        &routed,
        &routed,
        Some("/bin/zsh"),
        "Failed to authenticate. API Error: 401",
        false,
    );
    assert!(!text.contains("remove ANTHROPIC_API_KEY"), "{text}");
}

#[test]
fn a_subscription_route_without_a_key_keeps_login_advice() {
    let agent = Found::default();
    let text = compose(&agent, &agent, None, "Not logged in", true);
    assert!(text.contains("Click Sign in (or run `claude auth login` in a terminal)"), "{text}");
    assert!(!text.contains("selected model route"), "{text}");
}

#[test]
fn a_routed_api_key_without_an_endpoint_says_to_change_the_route() {
    let home = tempfile::tempdir().unwrap();
    let mut profile: crate::config::HarnessProfile = serde_json::from_value(serde_json::json!({
        "kind": "claude-stdio",
        "argv": ["claude"],
        "env": {
            "HOME": home.path(),
            "CLAUDE_CONFIG_DIR": home.path(),
            (crate::agent::REMOTE_ENV_POLICY_KEY): "1"
        }
    }))
    .unwrap();
    crate::routes::apply(
        &mut profile.env,
        &crate::routes::RouteEnv {
            set: BTreeMap::from([("ANTHROPIC_API_KEY".into(), "rejected-test-key".into())]),
            unset: crate::routes::SCRUBBED.iter().map(|key| (*key).to_owned()).collect(),
        },
    );
    let id = "claude-auth-routed-key-without-endpoint";
    let _command = crate::agent::harness_command(
        "claude",
        &profile,
        home.path(),
        None,
        Some((id, "route auth test")),
    )
    .unwrap();
    let text = explain(id, "Failed to authenticate. API Error: 401", false, false).unwrap();
    forget(id);
    assert!(text.contains("route"), "{text}");
    assert!(!text.contains("remove ANTHROPIC_API_KEY"), "{text}");
    assert!(!text.contains("rejected-test-key"), "{text}");
}

/// Only a revoked token is one: not an expired or missing sign-in, nor an outage.
#[test]
fn a_revoked_token_is_told_from_other_sign_in_failures() {
    use super::is_revoked_token as revoked;
    assert!(revoked("Failed to authenticate: OAuth token revoked"));
    assert!(revoked("Failed to authenticate: oauth TOKEN REVOKED"));
    assert!(revoked(
        r#"API Error: 401 {"type":"error","error":{"type":"authentication_error","message":"OAuth token has been revoked. Please obtain a new token or refresh your existing token."}}"#
    ));
    assert!(!revoked("API Error: 401 OAuth token has expired"));
    assert!(!revoked("Not logged in · Please run /login"));
    assert!(!revoked("Invalid API key · Fix external API key"));
    assert!(!revoked("HTTP 503 service unavailable: OAuth token revoked"));
    assert!(!revoked("stream disconnected: OAuth token has been revoked"));
    assert!(!revoked("the revoked token list was refreshed"));
}

/// cmux#57418: a Cloud chat whose sign-in from the Mac the machine lost to an acpmux restart
/// says that, not that the person has no account for Cloud; and it is never explained again.
#[test]
fn a_lost_cloud_sign_in_says_it_was_lost() {
    let text = super::lost_credential_text(" Not logged in · Please run /login ");
    assert!(text.starts_with("Claude is not signed in here"), "{text}");
    assert!(text.contains("lost the Claude sign-in your Mac sent"), "{text}");
    assert!(!text.contains("has no model route"), "{text}");
    assert!(text.ends_with("(Claude said: Not logged in · Please run /login)"), "{text}");
    assert!(!super::explains(&text));
}
