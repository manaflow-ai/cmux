use super::*;

fn home(name: &str) -> PathBuf {
    let dir =
        std::env::temp_dir().join(format!("acpmux-agent-files-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn env(home: &Path, extra: &[(&str, &str)]) -> BTreeMap<String, String> {
    let mut env = BTreeMap::from([("HOME".to_owned(), home.display().to_string())]);
    env.extend(extra.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())));
    env
}

fn write(path: &Path, body: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, body).unwrap();
}

fn auth(family: &str, program: &str, env: &BTreeMap<String, String>) -> Option<Auth> {
    file_auth(family, program, env).map(|(auth, _)| auth)
}

#[test]
fn nothing_found_is_unknown_not_signed_out() {
    let dir = home("none");
    let env = env(&dir, &[]);
    for (family, program) in [
        ("gemini", "gemini"),
        ("opencode", "opencode"),
        ("cursor", "cursor-agent"),
        ("antigravity", "agy_acp_server.par"),
        ("antigravity", "agy"),
        ("prime", "prime-agent"),
    ] {
        assert_eq!(auth(family, program, &env), None, "{family}");
    }
    for (family, program) in [
        ("muse", "muse-acp"),
        ("muse", "muse"),
        ("muse-code", "muse"),
        ("omp", "omp"),
        ("kiro", "kiro-cli"),
        ("pi", "pi-acp"),
        ("grok", "grok"),
        ("deepseek", "dsh"),
        ("hermes", "hermes"),
    ] {
        assert_eq!(auth(family, program, &env), Some(Auth::SignedOut), "{family}");
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_key_in_the_environment_is_a_sign_in_and_its_value_is_never_answered() {
    let dir = home("env");
    for (family, program, key) in [
        ("gemini", "gemini", "GEMINI_API_KEY"),
        ("cursor", "cursor-agent", "CURSOR_API_KEY"),
        ("copilot", "copilot", "COPILOT_GITHUB_TOKEN"),
        ("grok", "grok", "GROK_API_KEY"),
        ("grok", "grok", "XAI_API_KEY"),
        ("muse", "muse-acp", "META_API_KEY"),
        ("antigravity", "agy_acp_server.par", "GEMINI_API_KEY"),
        ("opencode", "opencode", "OPENCODE_AUTH_CONTENT"),
        ("deepseek", "dsh", "DEEPSEEK_API_KEY"),
        ("prime", "prime-agent", "PRIME_API_KEY"),
        ("hermes", "hermes", "OPENROUTER_API_KEY"),
        ("hermes", "hermes", "ANTHROPIC_TOKEN"),
    ] {
        let found = file_auth(family, program, &env(&dir, &[(key, "sk-secret-value")]));
        let (auth, detail) = found.unwrap_or_else(|| panic!("{family}"));
        assert_eq!(auth, Auth::SignedIn, "{family}");
        assert!(!detail.unwrap_or_default().contains("sk-secret"), "{family}");
    }
    assert_eq!(
        auth("muse", "muse-acp", &env(&dir, &[("META_API_KEY", "  ")])),
        Some(Auth::SignedOut)
    );
    assert_eq!(
        auth("muse-code", "muse", &env(&dir, &[("META_API_KEY", "sk-secret-value")])),
        Some(Auth::SignedIn)
    );
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn login_files_prove_a_sign_in() {
    let dir = home("files");
    let env = env(&dir, &[]);
    write(&dir.join(".gemini/oauth_creds.json"), r#"{"refresh_token":"x"}"#);
    assert_eq!(auth("gemini", "gemini", &env), Some(Auth::SignedIn));
    write(&dir.join(".local/share/opencode/auth.json"), r#"{"anthropic":{"type":"oauth"}}"#);
    assert_eq!(auth("opencode", "opencode", &env), Some(Auth::SignedIn));
    write(&dir.join(".pi/agent/auth.json"), "{}");
    assert_eq!(auth("pi", "pi-acp", &env), Some(Auth::SignedOut), "no provider is signed out");
    write(
        &dir.join(".pi/agent/auth.json"),
        r#"{"anthropic":{"type":"api_key"},"openai":{"type":"oauth"}}"#,
    );
    let (_, detail) = file_auth("pi", "pi-acp", &env).unwrap();
    assert!(detail.unwrap().ends_with("signs in 2 providers"));
    write(&dir.join(".config/cursor/auth.json"), r#"{"accessToken":"x"}"#);
    assert_eq!(auth("cursor", "cursor-agent", &env), Some(Auth::SignedIn));
    write(&dir.join(".copilot/config.json"), "// comment\n{\"loggedInUsers\": []}");
    assert_eq!(auth("copilot", "copilot", &env), Some(Auth::SignedOut));
    write(
        &dir.join(".copilot/config.json"),
        "// comment\n{\"lastLoggedInUser\": {\"host\": \"https://github.com\", \"login\": \"a\"}}",
    );
    assert_eq!(auth("copilot", "copilot", &env), Some(Auth::SignedIn));
    write(&dir.join(".grok/user-settings.json"), r#"{"apiKey":""}"#);
    assert_eq!(auth("grok", "grok", &env), Some(Auth::SignedOut));
    write(&dir.join(".grok/user-settings.json"), r#"{"apiKey":"xai-1"}"#);
    assert_eq!(auth("grok", "grok", &env), Some(Auth::SignedIn));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_grok_login_session_is_a_sign_in() {
    let dir = home("grok-login");
    let env = env(&dir, &[]);
    write(&dir.join(".grok/auth.json"), "{}");
    assert_eq!(auth("grok", "grok", &env), Some(Auth::SignedOut), "an empty file is signed out");
    write(&dir.join(".grok/auth.json"), r#"{"access_token":"x","refresh_token":"y"}"#);
    let (auth, detail) = file_auth("grok", "grok", &env).unwrap();
    assert_eq!(auth, Auth::SignedIn);
    assert!(detail.unwrap().ends_with(".grok/auth.json holds a sign-in"));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn antigravity_token_files_prove_a_sign_in() {
    let dir = home("antigravity");
    let acp = env(&dir, &[]);
    write(&dir.join(".gemini/antigravity-acp/acp_token.json"), r#"{"refresh_token":"x"}"#);
    assert_eq!(auth("antigravity", "agy_acp_server.par", &acp), Some(Auth::SignedIn));
    let _ = std::fs::remove_dir_all(&dir);
    let dir = home("agy-cli");
    let cli = env(&dir, &[]);
    write(&dir.join(".gemini/antigravity-cli/antigravity-oauth-token"), "ya29.token");
    assert_eq!(auth("antigravity", "agy", &cli), Some(Auth::SignedIn));
    assert_eq!(auth("antigravity", "agy-wrapper", &cli), None);
    let work = dir.join("work");
    let scoped = env(&dir, &[("GEMINI_HOME", work.to_str().unwrap())]);
    assert_ne!(auth("antigravity", "agy", &scoped), Some(Auth::SignedIn));
    let token = work.join("antigravity-cli/antigravity-oauth-token");
    write(&token, "work-token");
    assert_eq!(auth("antigravity", "agy", &scoped), Some(Auth::SignedIn));
    let paths = super::auth_file_paths("antigravity", &scoped);
    assert!(paths.contains(&token));
    assert!(paths.iter().all(|path| path.starts_with(&work)));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn folder_variables_move_the_login_files() {
    let dir = home("vars");
    let elsewhere = dir.join("elsewhere");
    write(&elsewhere.join(".gemini/oauth_creds.json"), r#"{"refresh_token":"x"}"#);
    write(&elsewhere.join("auth.json"), r#"{"anthropic":{"type":"oauth"}}"#);
    write(&elsewhere.join("antigravity-acp/acp_token.json"), r#"{"refresh_token":"x"}"#);
    write(&elsewhere.join(".env"), "DEEPSEEK_API_KEY=k\nANTHROPIC_API_KEY=k\n");
    let moved = elsewhere.display().to_string();
    assert_eq!(auth("deepseek", "dsh", &env(&dir, &[])), Some(Auth::SignedOut));
    assert_eq!(auth("deepseek", "dsh", &env(&dir, &[("DSH_HOME", &moved)])), Some(Auth::SignedIn));
    assert_eq!(
        auth("prime", "prime-agent", &env(&dir, &[("PRIME_AGENT_CODING_AGENT_DIR", &moved)])),
        Some(Auth::SignedIn)
    );
    assert_eq!(auth("hermes", "hermes", &env(&dir, &[])), Some(Auth::SignedOut));
    assert_eq!(
        auth("hermes", "hermes", &env(&dir, &[("HERMES_HOME", &moved)])),
        Some(Auth::SignedIn)
    );
    assert_eq!(
        auth("hermes", "hermes", &env(&dir, &[("HERMES_HOME", "relative/home")])),
        None,
        "a relative home resolves from Hermes's own folder"
    );
    assert_eq!(auth("gemini", "gemini", &env(&dir, &[])), None);
    assert_eq!(
        auth("gemini", "gemini", &env(&dir, &[("GEMINI_CLI_HOME", &moved)])),
        Some(Auth::SignedIn)
    );
    assert_eq!(
        auth("pi", "pi-acp", &env(&dir, &[("PI_CODING_AGENT_DIR", &moved)])),
        Some(Auth::SignedIn)
    );
    assert_eq!(auth("grok", "grok", &env(&dir, &[("GROK_HOME", &moved)])), Some(Auth::SignedIn));
    assert_eq!(
        auth("antigravity", "agy_acp_server.par", &env(&dir, &[("GEMINI_HOME", &moved)])),
        Some(Auth::SignedIn)
    );
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_home_env_file_key_is_a_sign_in() {
    let dir = home("dotenv");
    let env = env(&dir, &[]);
    write(&dir.join(".dsh/.env"), "# DEEPSEEK_API_KEY=sk-commented\nDEEPSEEK_API_KEY=\"\"\n");
    assert_eq!(
        auth("deepseek", "dsh", &env),
        Some(Auth::SignedOut),
        "a comment or an empty value is no key"
    );
    write(&dir.join(".dsh/.env"), "OTHER=1\nexport DEEPSEEK_API_KEY='sk-secret-value'\n");
    let (auth_found, detail) = file_auth("deepseek", "dsh", &env).unwrap();
    assert_eq!(auth_found, Auth::SignedIn);
    let detail = detail.unwrap();
    assert!(detail.ends_with(".dsh/.env sets DEEPSEEK_API_KEY"), "{detail}");
    assert!(!detail.contains("sk-secret"));
    write(&dir.join(".hermes/.env"), "OPENAI_BASE_URL=http://localhost:8000/v1\n");
    assert_eq!(auth("hermes", "hermes", &env), Some(Auth::SignedIn));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn prime_counts_only_model_providers() {
    let dir = home("prime");
    let env = env(&dir, &[]);
    let file = dir.join(".prime/agent/auth.json");
    write(&file, r#"{"serper":{"type":"api_key"},"mcp:linear":{"type":"oauth"}}"#);
    assert_eq!(auth("prime", "prime-agent", &env), None, "web search and MCP are no sign-in");
    write(&file, r#"{"serper":{"type":"api_key"},"prime-inference":{"type":"api_key"}}"#);
    let (_, detail) = file_auth("prime", "prime-agent", &env).unwrap();
    assert!(detail.unwrap().ends_with("signs in 1 provider"));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn hermes_signs_in_by_its_active_provider() {
    let dir = home("hermes");
    let env = env(&dir, &[]);
    let file = dir.join(".hermes/auth.json");
    write(&file, r#"{"version":1,"providers":{},"active_provider":"nous"}"#);
    assert_eq!(
        auth("hermes", "hermes", &env),
        Some(Auth::SignedOut),
        "an active provider with no entry"
    );
    write(
        &file,
        r#"{"version":1,"providers":{"nous":{"access_token":"x"}},"active_provider":null}"#,
    );
    assert_eq!(auth("hermes", "hermes", &env), Some(Auth::SignedOut), "an entry nothing selects");
    write(
        &file,
        r#"{"version":1,"providers":{"nous":{"access_token":"x"}},"active_provider":"nous"}"#,
    );
    assert_eq!(auth("hermes", "hermes", &env), Some(Auth::SignedIn));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_wrapper_or_another_family_gets_no_answer() {
    let dir = home("wrapper");
    let gemini = env(&dir, &[("GEMINI_API_KEY", "k")]);
    assert_eq!(auth("gemini", "ssh", &gemini), None);
    assert_eq!(auth("gemini", "my-gemini-wrapper", &gemini), None);
    let cursor = env(&dir, &[("CURSOR_API_KEY", "k")]);
    assert_eq!(auth("cursor", "agent-wrapper", &cursor), None);
    assert_eq!(auth("cursor", "agent", &cursor), Some(Auth::SignedIn));
    assert_eq!(auth("cursor", "cursor-agent.exe", &cursor), Some(Auth::SignedIn));
    assert_eq!(auth("gemini", "gemini.cmd", &gemini), Some(Auth::SignedIn));
    assert_eq!(auth("gemini", "gemini-wrapper.exe", &gemini), None);
    assert_eq!(auth("aider", "aider", &gemini), None);
    let _ = std::fs::remove_dir_all(&dir);
}

// Cursor signed out on the person's Mac (2026-12-14): `cursor-agent status` said "Not logged in"
// while health read `auth: unknown`, and after `cursor-agent login` nothing re-probed its models,
// since the login itself goes to the macOS keychain. The login also writes `authInfo` (the
// account's email and user id, no token) to `<config dir>/cli-config.json`, and logout clears it
// (cursor-agent 2026.12.10 `auth.logout`: `authInfo: void 0`).
#[test]
fn a_cursor_account_in_its_cli_config_is_a_sign_in() {
    let dir = home("cursor-cli-config");
    let env = env(&dir, &[]);
    let config = dir.join(".cursor/cli-config.json");
    write(&config, r#"{"version":1,"permissions":{"allow":[]}}"#);
    assert_eq!(auth("cursor", "cursor-agent", &env), None, "no account is no sign-in proven");
    write(&config, r#"{"version":1,"authInfo":{"email":"a@example.com","userId":7}}"#);
    assert_eq!(auth("cursor", "cursor-agent", &env), Some(Auth::SignedIn));
    // Cursor's own folder rule: CURSOR_CONFIG_DIR, else XDG_CONFIG_HOME/cursor, else ~/.cursor.
    let moved = dir.join("elsewhere");
    let moved_name = moved.display().to_string();
    let env = self::env(&dir, &[("CURSOR_CONFIG_DIR", moved_name.as_str())]);
    assert_eq!(auth("cursor", "cursor-agent", &env), None);
    write(&moved.join("cli-config.json"), r#"{"authInfo":{"email":"a@example.com"}}"#);
    assert_eq!(auth("cursor", "cursor-agent", &env), Some(Auth::SignedIn));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_cursor_login_or_logout_changes_its_fingerprint_and_a_settings_edit_does_not() {
    let dir = home("cursor-fingerprint");
    let env = env(&dir, &[]);
    let config = dir.join(".cursor/cli-config.json");
    write(&config, r#"{"version":1,"hints":true}"#);
    let signed_out = auth_fingerprint("cursor", &env).unwrap();
    assert!(signed_out.iter().any(|(path, _)| path == &config), "cli-config.json is watched");
    std::thread::sleep(std::time::Duration::from_millis(20));
    write(&config, r#"{"version":1,"hints":false,"permissions":{"allow":["Shell(ls)"]}}"#);
    assert_eq!(auth_fingerprint("cursor", &env).unwrap(), signed_out, "a settings edit");
    write(&config, r#"{"version":1,"hints":false,"authInfo":{"email":"a@example.com"}}"#);
    let signed_in = auth_fingerprint("cursor", &env).unwrap();
    assert_ne!(signed_in, signed_out, "a login re-probes");
    write(&config, r#"{"version":1,"hints":true,"authInfo":{"email":"a@example.com"}}"#);
    assert_eq!(auth_fingerprint("cursor", &env).unwrap(), signed_in, "same account");
    write(&config, r#"{"version":1,"hints":true,"authInfo":{"email":"b@example.com"}}"#);
    assert_ne!(auth_fingerprint("cursor", &env).unwrap(), signed_in, "another account");
    write(&config, r#"{"version":1,"hints":true}"#);
    assert_eq!(auth_fingerprint("cursor", &env).unwrap(), signed_out, "a logout");
    let _ = std::fs::remove_dir_all(&dir);
}

/// Muse's launcher keeps its sign-in in `$MUSE_AUTH_PATH`, else
/// `<XDG_CONFIG_HOME or ~/.config>/muse/auth.json`, one entry per provider under `providers` (the
/// `muse` launcher script, Muse 1.4.28): a `muse login` there is a sign-in, and that file is what
/// a login changes, so the probe that read Muse signed out runs again once it is written.
#[test]
fn a_muse_login_file_is_a_sign_in_and_watched_for_the_next_probe() {
    let dir = home("muse-login");
    let plain = env(&dir, &[]);
    let file = dir.join(".config/muse/auth.json");
    for family in ["muse", "muse-code"] {
        let watched = auth_file_paths(family, &plain);
        assert!(watched.contains(&file), "{family}: {watched:?}");
    }
    write(&file, r#"{"schema_version": 1, "providers": {}}"#);
    assert_eq!(auth("muse", "muse", &plain), Some(Auth::SignedOut), "no provider is signed out");
    assert_eq!(auth("muse-code", "muse", &plain), Some(Auth::SignedOut), "muse-code signed out");
    write(&file, r#"{"schema_version": 1, "providers": {"meta": {"kind": "oauth"}}}"#);
    assert_eq!(auth("muse", "muse", &plain), Some(Auth::SignedIn));
    assert_eq!(auth("muse-code", "muse", &plain), Some(Auth::SignedIn));
    let named = dir.join("elsewhere/muse.json");
    let moved = env(&dir, &[("MUSE_AUTH_PATH", named.to_str().unwrap())]);
    assert_eq!(auth_file_paths("muse", &moved), vec![named.clone()]);
    // The CLI itself still reads the default file, which signs in: not signed out.
    assert_eq!(auth("muse", "muse", &moved), None);
    write(&named, r#"{"providers": {"meta": {}}}"#);
    assert_eq!(auth("muse", "muse", &moved), Some(Auth::SignedIn));
    let _ = std::fs::remove_dir_all(&dir);
}

/// `openclaw onboard` writes the `openclaw.json` OpenClaw's ACP bridge needs: that file is the
/// one its setup changes, so the probe that read it not set up runs again once it is written.
#[test]
fn openclaws_setup_file_is_watched_for_the_next_probe() {
    let dir = home("openclaw-setup");
    let plain = env(&dir, &[]);
    assert_eq!(auth_file_paths("openclaw", &plain), vec![dir.join(".openclaw/openclaw.json")]);
    let state = dir.join("state");
    let moved = env(&dir, &[("OPENCLAW_STATE_DIR", state.to_str().unwrap())]);
    assert_eq!(auth_file_paths("openclaw", &moved), vec![state.join("openclaw.json")]);
    let _ = std::fs::remove_dir_all(&dir);
}

/// `dsh web` (DeepSeek Harness 0.3.0-rc.2) writes its browser account sign-in to
/// `<DSH_HOME or ~/.dsh>/.credentials.yaml` under `deepseek-account-platform/default` with a
/// `token:`. A device-only file written before sign-in is not signed in; once the account token is
/// written, health reads signed in and the watched path changes so acpmux re-probes `dsh acp` for
/// the account models (`DeepSeek-V4.1-Flash`, `DeepSeek-V4-Pro`).
#[test]
fn a_deepseek_web_credentials_file_is_a_sign_in_and_watched_for_the_next_probe() {
    let dir = home("deepseek-web-login");
    let plain = env(&dir, &[]);
    let creds = dir.join(".dsh/.credentials.yaml");
    let watched = auth_file_paths("deepseek", &plain);
    assert!(watched.contains(&creds), "{watched:?}");
    write(
        &creds,
        "version: 1\nrecords:\n  deepseek-account-platform/device:\n    kind: json\n    payload:\n      id: dev-1\n",
    );
    assert_eq!(
        auth("deepseek", "dsh", &plain),
        Some(Auth::SignedOut),
        "device id alone is no sign-in"
    );
    write(
        &creds,
        "version: 1\nrecords:\n  deepseek-account-platform/device:\n    kind: json\n    payload:\n      id: dev-1\n  deepseek-account-platform/default:\n    kind: json\n    payload:\n      version: 1\n      token: \"ds-secret-token\"\n      issuer: https://platform.deepseek.com\n",
    );
    let (auth_found, detail) = file_auth("deepseek", "dsh", &plain).unwrap();
    assert_eq!(auth_found, Auth::SignedIn);
    let detail = detail.unwrap();
    assert!(detail.contains(".credentials.yaml"), "{detail}");
    assert!(!detail.contains("ds-secret-token"), "never log the token: {detail}");
    let moved_dir = dir.join("custom-dsh");
    let moved_creds = moved_dir.join(".credentials.yaml");
    let moved = env(&dir, &[("DSH_HOME", moved_dir.to_str().unwrap())]);
    assert!(auth_file_paths("deepseek", &moved).contains(&moved_creds));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn github_copilot_opencode_sign_in_and_fingerprint_watch_auth_json_and_tokens() {
    let dir = home("github-copilot-opencode");
    let plain = env(&dir, &[]);
    let auth_json = dir.join(".local/share/opencode/auth.json");
    assert_eq!(auth_file_paths("github-copilot", &plain), vec![auth_json.clone()]);
    assert_eq!(auth("github-copilot", "opencode", &plain), Some(Auth::SignedOut));
    assert_eq!(auth("github-copilot", "opencode-wrapper", &plain), None);

    // Other OpenCode providers do not count as a GitHub Copilot sign-in.
    write(&auth_json, r#"{"anthropic":{"type":"oauth"}}"#);
    assert_eq!(auth("github-copilot", "opencode", &plain), Some(Auth::SignedOut));
    let before = auth_fingerprint("github-copilot", &plain).unwrap();

    // Signing in to github-copilot in auth.json flips auth to SignedIn and changes fingerprint.
    std::thread::sleep(std::time::Duration::from_millis(20));
    write(
        &auth_json,
        r#"{"anthropic":{"type":"oauth"},"github-copilot":{"type":"oauth","refresh":"r"}}"#,
    );
    assert_eq!(auth("github-copilot", "opencode", &plain), Some(Auth::SignedIn));
    let after = auth_fingerprint("github-copilot", &plain).unwrap();
    assert_ne!(after, before, "adding github-copilot to auth.json must change fingerprint");

    // Enterprise key and XDG_DATA_HOME override.
    let xdg = dir.join("xdg-data");
    let moved = env(&dir, &[("XDG_DATA_HOME", xdg.to_str().unwrap())]);
    assert_eq!(auth("github-copilot", "opencode", &moved), Some(Auth::SignedOut));
    write(&xdg.join("opencode/auth.json"), r#"{"github-copilot-enterprise":{"type":"oauth"}}"#);
    assert_eq!(auth("github-copilot", "opencode", &moved), Some(Auth::SignedIn));

    // Empty inline OPENCODE_AUTH_CONTENT is still signed out; a github-copilot entry signs in.
    let empty_inline = env(
        &dir,
        &[("XDG_DATA_HOME", dir.join("empty").to_str().unwrap()), ("OPENCODE_AUTH_CONTENT", "{}")],
    );
    assert_eq!(auth("github-copilot", "opencode", &empty_inline), Some(Auth::SignedOut));
    let inline = env(
        &dir,
        &[
            ("XDG_DATA_HOME", dir.join("empty").to_str().unwrap()),
            ("OPENCODE_AUTH_CONTENT", r#"{"github-copilot":{"type":"oauth"}}"#),
        ],
    );
    assert_eq!(auth("github-copilot", "opencode", &inline), Some(Auth::SignedIn));
    assert_ne!(
        auth_fingerprint("github-copilot", &empty_inline).unwrap(),
        auth_fingerprint("github-copilot", &inline).unwrap()
    );

    // Env tokens sign in and change the fingerprint without leaking the secret.
    for key in ["COPILOT_GITHUB_TOKEN", "GITHUB_TOKEN"] {
        let absent = env(&dir, &[("XDG_DATA_HOME", dir.join("empty").to_str().unwrap())]);
        let present = env(
            &dir,
            &[("XDG_DATA_HOME", dir.join("empty").to_str().unwrap()), (key, "ghu_secret")],
        );
        let (state, detail) = file_auth("github-copilot", "opencode", &present).unwrap();
        assert_eq!(state, Auth::SignedIn, "{key}");
        assert!(!detail.unwrap_or_default().contains("ghu_secret"), "{key}");
        assert_ne!(
            auth_fingerprint("github-copilot", &absent).unwrap(),
            auth_fingerprint("github-copilot", &present).unwrap(),
            "{key}"
        );
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn openrouter_sign_in_and_fingerprint_watch_auth_json_and_api_key() {
    let dir = home("openrouter-auth");
    let plain = env(&dir, &[]);
    let auth_json = dir.join(".local/share/opencode/auth.json");
    assert_eq!(auth_file_paths("openrouter", &plain), vec![auth_json.clone()]);
    assert_eq!(auth("openrouter", "opencode", &plain), Some(Auth::SignedOut));

    write(&auth_json, r#"{"github-copilot":{"type":"oauth"}}"#);
    assert_eq!(auth("openrouter", "opencode", &plain), Some(Auth::SignedOut));
    let before = auth_fingerprint("openrouter", &plain).unwrap();

    std::thread::sleep(std::time::Duration::from_millis(20));
    write(&auth_json, r#"{"openrouter":{"type":"api","key":"sk-or-secret"}}"#);
    let (state, detail) = file_auth("openrouter", "opencode", &plain).unwrap();
    assert_eq!(state, Auth::SignedIn);
    assert!(!detail.unwrap_or_default().contains("sk-or-secret"));
    assert_ne!(auth_fingerprint("openrouter", &plain).unwrap(), before);

    // OPENROUTER_API_KEY signs in and changes the fingerprint even without auth.json.
    let no_file = env(&dir, &[("XDG_DATA_HOME", dir.join("empty").to_str().unwrap())]);
    let with_key = env(
        &dir,
        &[
            ("XDG_DATA_HOME", dir.join("empty").to_str().unwrap()),
            ("OPENROUTER_API_KEY", "sk-or-v1-secret"),
        ],
    );
    assert_eq!(auth("openrouter", "opencode", &no_file), Some(Auth::SignedOut));
    let (state, detail) = file_auth("openrouter", "opencode", &with_key).unwrap();
    assert_eq!(state, Auth::SignedIn);
    assert!(!detail.unwrap_or_default().contains("sk-or-v1-secret"));
    assert_ne!(
        auth_fingerprint("openrouter", &no_file).unwrap(),
        auth_fingerprint("openrouter", &with_key).unwrap()
    );
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn native_copilot_cli_reports_signed_out_and_watches_config_hosts_apps_and_tokens() {
    let dir = home("copilot-native");
    let plain = env(&dir, &[]);
    let paths = auth_file_paths("github-copilot-cli", &plain);
    assert_eq!(paths[0], dir.join(".copilot/config.json"), "config.json must stay first");
    assert!(paths.contains(&dir.join(".config/github-copilot/hosts.json")));
    assert!(paths.contains(&dir.join(".config/github-copilot/apps.json")));

    for family in ["copilot", "github-copilot-cli"] {
        assert_eq!(auth(family, "copilot", &plain), Some(Auth::SignedOut), "{family}");
    }
    let signed_out_fp = auth_fingerprint("github-copilot-cli", &plain).unwrap();

    // hosts.json signs in and changes the fingerprint.
    write(&dir.join(".config/github-copilot/hosts.json"), r#"{"github.com":{"user":"octo"}}"#);
    assert_eq!(auth("github-copilot-cli", "copilot", &plain), Some(Auth::SignedIn));
    let hosts_fp = auth_fingerprint("github-copilot-cli", &plain).unwrap();
    assert_ne!(hosts_fp, signed_out_fp);

    // apps.json also counts when XDG_CONFIG_HOME is set.
    let xdg = dir.join("xdg-cfg");
    let moved = env(&dir, &[("XDG_CONFIG_HOME", xdg.to_str().unwrap())]);
    assert_eq!(auth("copilot", "copilot", &moved), Some(Auth::SignedOut));
    write(&xdg.join("github-copilot/apps.json"), r#"{"github.com:Iv1.abc":{"user":"octo"}}"#);
    assert_eq!(auth("copilot", "copilot", &moved), Some(Auth::SignedIn));

    // Env token toggles change the fingerprint.
    let no_tok = env(&dir, &[("XDG_CONFIG_HOME", dir.join("empty").to_str().unwrap())]);
    let with_tok = env(
        &dir,
        &[("XDG_CONFIG_HOME", dir.join("empty").to_str().unwrap()), ("GH_TOKEN", "gho_secret")],
    );
    assert_eq!(auth("github-copilot-cli", "copilot", &no_tok), Some(Auth::SignedOut));
    assert_eq!(auth("github-copilot-cli", "copilot", &with_tok), Some(Auth::SignedIn));
    assert_ne!(
        auth_fingerprint("github-copilot-cli", &no_tok).unwrap(),
        auth_fingerprint("github-copilot-cli", &with_tok).unwrap()
    );
    let _ = std::fs::remove_dir_all(&dir);
}

/// cmux#84290: Muse Code and DeepSeek keep every sign-in where acpmux reads it, so with none of
/// them they are signed out, not unknown: the picker offers their login (`muse login`, `dsh web`)
/// instead of "No models yet" (Muse refuses every session signed out) or a model no prompt can
/// use (DeepSeek's ACP server still lists `deepseek-v4-flash`; both scratch HOME, 2026-12-14).
#[test]
fn muse_and_deepseek_with_no_sign_in_are_signed_out() {
    let dir = home("signed-out-84290");
    let plain = env(&dir, &[]);
    for (family, program) in [("muse", "muse"), ("muse", "muse-acp"), ("deepseek", "dsh")] {
        let (found, detail) =
            file_auth(family, program, &plain).unwrap_or_else(|| panic!("{family}"));
        assert_eq!(found, Auth::SignedOut, "{family}");
        assert!(detail.is_some(), "{family} says where it looked");
    }
    // Muse's CLI reads its default file whatever the launcher's `MUSE_AUTH_PATH` names: a login
    // there is not signed out, and a login file it cannot read says nothing either way.
    let named = dir.join("elsewhere/muse.json");
    let moved = env(&dir, &[("MUSE_AUTH_PATH", named.to_str().unwrap())]);
    assert_eq!(auth("muse", "muse", &moved), Some(Auth::SignedOut));
    write(&dir.join(".config/muse/auth.json"), r#"{"providers": {"meta": {}}}"#);
    assert_eq!(auth("muse", "muse", &moved), None);
    write(&dir.join(".config/muse/auth.json"), "not json");
    assert_eq!(auth("muse", "muse", &plain), None);
    // A wrapper may sign it in elsewhere: no answer.
    assert_eq!(auth("deepseek", "my-dsh-wrapper", &plain), None);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn remaining_file_backed_harnesses_report_signed_out_without_cli_login() {
    let dir = home("file-backed-signed-out");
    let clean = env(
        &dir,
        &[
            ("XDG_CONFIG_HOME", dir.join(".config").to_str().unwrap()),
            ("XDG_DATA_HOME", dir.join(".local/share").to_str().unwrap()),
        ],
    );
    for (family, program) in
        [("omp", "omp"), ("kiro", "kiro-cli"), ("pi", "pi"), ("pi", "pi-acp"), ("grok", "grok")]
    {
        let got = file_auth(family, program, &clean);
        assert!(
            matches!(got, Some((Auth::SignedOut, Some(_)))),
            "expected SignedOut for {family}/{program}, got {got:?}"
        );
    }
    // Keychain-backed or keyless-free-model harnesses still stay Unknown when absent.
    for (family, program) in [
        ("gemini", "gemini"),
        ("cursor", "cursor-agent"),
        ("antigravity", "agy"),
        ("antigravity", "agy_acp_server.par"),
        ("opencode", "opencode"),
        ("opencode-v2", "opencode2"),
    ] {
        assert_eq!(auth(family, program, &clean), None, "must stay unknown for {family}");
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn omp_agent_db_and_env_distinguish_signed_out_from_signed_in() {
    let dir = home("omp-auth");
    let clean = env(&dir, &[]);
    let db_path = dir.join(".omp/agent/agent.db");
    assert_eq!(auth("omp", "omp", &clean), Some(Auth::SignedOut));

    std::fs::create_dir_all(db_path.parent().unwrap()).unwrap();
    let conn = rusqlite::Connection::open(&db_path).unwrap();
    conn.execute_batch(
        "CREATE TABLE auth_credentials (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            provider TEXT NOT NULL,
            credential_type TEXT NOT NULL,
            data TEXT NOT NULL,
            disabled_cause TEXT DEFAULT NULL
        );",
    )
    .unwrap();
    assert_eq!(auth("omp", "omp", &clean), Some(Auth::SignedOut), "empty table is signed out");

    conn.execute(
        "INSERT INTO auth_credentials (provider, credential_type, data, disabled_cause) \
         VALUES ('anthropic', 'oauth', '{}', 'revoked')",
        [],
    )
    .unwrap();
    assert_eq!(
        auth("omp", "omp", &clean),
        Some(Auth::SignedOut),
        "disabled credential is signed out"
    );

    conn.execute(
        "INSERT INTO auth_credentials (provider, credential_type, data, disabled_cause) \
         VALUES ('anthropic', 'oauth', '{}', NULL)",
        [],
    )
    .unwrap();
    drop(conn);
    assert_eq!(auth("omp", "omp", &clean), Some(Auth::SignedIn));

    // A non-SQLite corrupt file fails safe to Unknown rather than falsely reporting SignedOut.
    write(&db_path, "not a sqlite file");
    assert_eq!(auth("omp", "omp", &clean), None);

    // Custom models.json provider or provider API key env var counts as SignedIn.
    let _ = std::fs::remove_file(&db_path);
    write(&dir.join(".omp/agent/models.json"), r#"{"providers":{"ollama":{"models":[]}}}"#);
    assert_eq!(auth("omp", "omp", &clean), Some(Auth::SignedIn));
    let _ = std::fs::remove_file(dir.join(".omp/agent/models.json"));

    let (state, detail) =
        file_auth("omp", "omp", &env(&dir, &[("ANTHROPIC_API_KEY", "sk-omp-secret")])).unwrap();
    assert_eq!(state, Auth::SignedIn);
    assert!(!detail.unwrap_or_default().contains("sk-omp-secret"));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn kiro_sqlite_and_api_key_distinguish_signed_out_from_signed_in_and_watch_fingerprint() {
    let dir = home("kiro-auth");
    let xdg = dir.join(".local/share");
    let clean = env(&dir, &[("XDG_DATA_HOME", xdg.to_str().unwrap())]);
    assert_eq!(auth("kiro", "kiro-cli", &clean), Some(Auth::SignedOut));
    let before = auth_fingerprint("kiro", &clean).expect("kiro fingerprint");

    let db_path = if cfg!(target_os = "macos") {
        dir.join("Library/Application Support/kiro-cli/data.sqlite3")
    } else {
        xdg.join("kiro-cli/data.sqlite3")
    };
    std::fs::create_dir_all(db_path.parent().unwrap()).unwrap();
    let conn = rusqlite::Connection::open(&db_path).unwrap();
    conn.execute_batch("CREATE TABLE auth_kv (key TEXT PRIMARY KEY, value TEXT);").unwrap();
    assert_eq!(auth("kiro", "kiro-cli", &clean), Some(Auth::SignedOut));

    conn.execute(
        "INSERT INTO auth_kv (key, value) VALUES ('kirocli:social:token', '{\"access\":\"tok\"}')",
        [],
    )
    .unwrap();
    drop(conn);
    let (state, detail) = file_auth("kiro", "kiro-cli", &clean).unwrap();
    assert_eq!(state, Auth::SignedIn);
    assert!(!detail.unwrap_or_default().contains("tok"));
    assert_ne!(auth_fingerprint("kiro", &clean).unwrap(), before);

    // KIRO_API_KEY signs in even without data.sqlite3 and changes fingerprint.
    let _ = std::fs::remove_file(&db_path);
    let no_key_fp = auth_fingerprint("kiro", &clean).unwrap();
    let with_key =
        env(&dir, &[("XDG_DATA_HOME", xdg.to_str().unwrap()), ("KIRO_API_KEY", "kiro-secret")]);
    let (state, detail) = file_auth("kiro", "kiro-cli", &with_key).unwrap();
    assert_eq!(state, Auth::SignedIn);
    assert!(!detail.unwrap_or_default().contains("kiro-secret"));
    assert_ne!(auth_fingerprint("kiro", &with_key).unwrap(), no_key_fp);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn gemini_google_accounts_reports_signed_in_when_active_and_signed_out_when_cleared() {
    let dir = home("gemini-accounts");
    let clean = env(&dir, &[]);
    let accounts = dir.join(".gemini/google_accounts.json");
    assert_eq!(auth("gemini", "gemini", &clean), None, "absent file stays unknown");
    write(&accounts, r#"{"active": "user@example.com", "old": []}"#);
    assert_eq!(auth("gemini", "gemini", &clean), Some(Auth::SignedIn));
    write(&accounts, r#"{"active": null, "old": ["user@example.com"]}"#);
    assert_eq!(auth("gemini", "gemini", &clean), Some(Auth::SignedOut));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn opencode_v2_grok_build_and_pi_multi_provider_detect_cli_auth() {
    let dir = home("opencode2-grok-pi");
    let clean = env(&dir, &[]);
    assert_eq!(auth("opencode-v2", "opencode2", &clean), None);
    write(&dir.join(".local/share/opencode/auth.json"), r#"{"anthropic":{"type":"oauth"}}"#);
    assert_eq!(auth("opencode-v2", "opencode2", &clean), Some(Auth::SignedIn));

    let no_grok_fp = auth_fingerprint("grok", &clean).unwrap();
    let with_grok = env(&dir, &[("GROK_BUILD_API_KEY", "xai-build-secret")]);
    let (state, detail) = file_auth("grok", "grok", &with_grok).unwrap();
    assert_eq!(state, Auth::SignedIn);
    assert!(!detail.unwrap_or_default().contains("xai-build-secret"));
    assert_ne!(auth_fingerprint("grok", &with_grok).unwrap(), no_grok_fp);

    let with_provider = env(&dir, &[("ANTHROPIC_API_KEY", "sk-provider-secret")]);
    let (state, detail) = file_auth("pi", "pi-acp", &with_provider).unwrap();
    assert_eq!(state, Auth::SignedIn);
    assert!(!detail.unwrap_or_default().contains("sk-provider-secret"));
    write(&dir.join(".pi/agent/models.json"), r#"{"providers":{"ollama":{"models":[]}}}"#);
    assert_eq!(auth("pi", "pi-acp", &clean), Some(Auth::SignedIn));
    let _ = std::fs::remove_dir_all(&dir);
}
