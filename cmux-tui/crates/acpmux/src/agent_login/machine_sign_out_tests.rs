use super::*;
use std::path::PathBuf;

fn dir(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!(
        "machine-sign-out-{tag}-{}-{}",
        std::process::id(),
        uuid::Uuid::now_v7()
    ));
    std::fs::create_dir_all(&d).unwrap();
    d
}

#[cfg(unix)]
fn stub(root: &Path, name: &str, body: &str) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let program = root.join(name);
    std::fs::write(&program, format!("#!/bin/sh\n{body}")).unwrap();
    std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700)).unwrap();
    program
}

fn cli(program: &str, var: &str, store: &Path) -> Cli {
    let mut cli = Cli { program: program.to_owned(), ..Cli::default() };
    cli.env.insert(var.into(), store.display().to_string());
    cli
}

#[test]
fn provider_words() {
    assert_eq!(providers("all").unwrap(), PROVIDERS.to_vec());
    assert_eq!(providers("codex").unwrap(), vec![Agent::Codex]);
    assert_eq!(providers("gemini").unwrap(), vec![Agent::Gemini]);
    assert_eq!(providers("antigravity").unwrap(), vec![Agent::Antigravity]);
    assert_eq!(providers("opencode").unwrap(), vec![Agent::OpenCode]);
    assert!(providers("grok").is_none());
    assert!(providers("github").is_none());
    assert!(providers("").is_none());
}

/// Codex: its own logout runs, a login it leaves behind is removed anyway, and the readback is clean.
#[cfg(unix)]
#[tokio::test]
async fn codex_signs_out_even_when_its_logout_leaves_the_file() {
    let root = dir("codex");
    let store = root.join(".codex");
    std::fs::create_dir_all(&store).unwrap();
    std::fs::write(store.join("auth.json"), r#"{"tokens":{"access_token":"x"}}"#).unwrap();
    std::fs::write(store.join("config.toml"), "model = \"m\"\n").unwrap();
    let marker = root.join("ran");
    let program = stub(
        &root,
        "codex",
        &format!("[ \"$1\" = logout ] || exit 9\ntouch {}\n", marker.display()),
    );
    let cli = cli(&program.display().to_string(), "CODEX_HOME", &store);
    let out = sign_out(&cli, Agent::Codex).await.expect("signed out");
    assert!(marker.exists(), "codex logout ran");
    assert_eq!(out.cli_logout, CliLogout::Ok);
    assert!(!out.signed_in);
    assert_eq!(out.removed, vec![store.join("auth.json").display().to_string()]);
    assert!(!store.join("auth.json").exists());
    assert!(store.join("config.toml").is_file(), "other files stay");
    assert!(remaining(Agent::Codex, &store).is_empty());
    let _ = std::fs::remove_dir_all(&root);
}

/// Claude with its CLI missing: the break glass still takes the login and the saved key off,
/// keeps every other setting, and says the CLI was missing.
#[cfg(target_os = "linux")]
#[tokio::test]
async fn claude_without_its_cli_still_signs_out() {
    let root = dir("claude");
    let store = root.join(".claude");
    std::fs::create_dir_all(&store).unwrap();
    std::fs::write(store.join(".credentials.json"), r#"{"claudeAiOauth":{"accessToken":"x"}}"#)
        .unwrap();
    std::fs::write(
        store.join("settings.json"),
        r#"{"theme":"dark","env":{"ANTHROPIC_API_KEY":"sk-x","OTHER":"1"}}"#,
    )
    .unwrap();
    let cli = cli(&root.join("no-claude").display().to_string(), "CLAUDE_CONFIG_DIR", &store);
    let out = sign_out(&cli, Agent::Claude).await.expect("signed out");
    assert_eq!(out.cli_logout, CliLogout::Missing);
    assert_eq!(out.removed.len(), 2, "{:?}", out.removed);
    let settings: Value =
        serde_json::from_slice(&std::fs::read(store.join("settings.json")).unwrap()).unwrap();
    assert_eq!(settings["theme"], "dark");
    assert_eq!(settings["env"]["OTHER"], "1");
    assert!(settings["env"].get("ANTHROPIC_API_KEY").is_none());
    assert!(!signed_in_at(Agent::Claude, &store));
    let _ = std::fs::remove_dir_all(&root);
}

/// Gemini has no CLI logout: its OAuth files and `.env` key line go, other `.env` lines stay.
#[cfg(unix)]
#[tokio::test]
async fn gemini_removes_its_files_and_key_line_only() {
    let root = dir("gemini");
    let home = root.join("home");
    let store = home.join(".gemini");
    std::fs::create_dir_all(&store).unwrap();
    std::fs::write(store.join("oauth_creds.json"), "{}").unwrap();
    std::fs::write(store.join("google_accounts.json"), "{}").unwrap();
    std::fs::write(store.join(".env"), "FOO=1\nexport GEMINI_API_KEY=abc\nBAR=2\n").unwrap();
    let cli = cli("gemini", "GEMINI_CLI_HOME", &home);
    let out = sign_out(&cli, Agent::Gemini).await.expect("signed out");
    assert_eq!(out.cli_logout, CliLogout::None);
    assert_eq!(out.removed.len(), 3, "{:?}", out.removed);
    assert_eq!(std::fs::read_to_string(store.join(".env")).unwrap(), "FOO=1\nBAR=2\n");
    assert!(!signed_in_at(Agent::Gemini, &store));
    let _ = std::fs::remove_dir_all(&root);
}

/// Nothing to remove is a clean sign-out (running it twice is fine), and an unknown provider is
/// refused.
#[cfg(unix)]
#[tokio::test]
async fn signing_out_twice_and_unknown_providers() {
    let root = dir("twice");
    let store = root.join(".codex");
    let program = stub(&root, "codex", "exit 0\n");
    let cli = cli(&program.display().to_string(), "CODEX_HOME", &store);
    let out = sign_out(&cli, Agent::Codex).await.expect("nothing to remove");
    assert!(out.removed.is_empty());
    assert_eq!(
        sign_out(&cli, Agent::Grok).await.unwrap_err().reason,
        super::super::reason::UNSUPPORTED_AGENT
    );
    let _ = std::fs::remove_dir_all(&root);
}

/// A login the step cannot take off is reported, never silently left: a directory where
/// `auth.json` should be.
#[cfg(unix)]
#[tokio::test]
async fn a_login_that_stays_is_an_error() {
    let root = dir("stays");
    let store = root.join(".codex");
    std::fs::create_dir_all(store.join("auth.json")).unwrap();
    let program = stub(&root, "codex", "exit 0\n");
    let cli = cli(&program.display().to_string(), "CODEX_HOME", &store);
    let err = sign_out(&cli, Agent::Codex).await.unwrap_err();
    assert!(matches!(err.reason, super::super::reason::FAILED | STILL_SIGNED_IN), "{err:?}");
    let _ = std::fs::remove_dir_all(&root);
}

/// Antigravity: both token files and the saved API key come off, so the readback says signed out
/// (before the lifecycle audit, the key stayed and the agent kept running signed in). `agy`'s own
/// token under `~/.gemini` goes too when `GEMINI_HOME` moves the ACP server's store.
#[cfg(unix)]
#[tokio::test]
async fn antigravity_takes_tokens_and_saved_key_off() {
    let root = dir("agy");
    let home = root.join("home");
    let store = root.join("acp-home");
    std::fs::create_dir_all(store.join("antigravity-acp")).unwrap();
    std::fs::create_dir_all(home.join(".gemini/antigravity-cli")).unwrap();
    std::fs::write(store.join("antigravity-acp/acp_token.json"), "{}").unwrap();
    std::fs::write(home.join(".gemini/antigravity-cli/antigravity-oauth-token"), "t").unwrap();
    std::fs::write(store.join(".env"), "FOO=1\nGEMINI_API_KEY=AIzaX\n").unwrap();
    let mut cli = cli("agy", "GEMINI_HOME", &store);
    cli.env.insert("HOME".into(), home.display().to_string());
    assert!(signed_in_at(Agent::Antigravity, &store));
    let out = sign_out(&cli, Agent::Antigravity).await.expect("signed out");
    assert_eq!(out.cli_logout, CliLogout::None);
    assert_eq!(out.removed.len(), 3, "{:?}", out.removed);
    assert!(!signed_in_at(Agent::Antigravity, &store));
    assert!(!home.join(".gemini/antigravity-cli/antigravity-oauth-token").exists());
    assert_eq!(std::fs::read_to_string(store.join(".env")).unwrap(), "FOO=1\n");
    let _ = std::fs::remove_dir_all(&root);
}

/// OpenCode: the Zen and Go entries a sign-in card's key wrote come off; another provider's login
/// in the same `auth.json` stays and does not count as left.
#[cfg(unix)]
#[tokio::test]
async fn opencode_takes_its_key_entries_off_and_keeps_other_providers() {
    let root = dir("opencode");
    let store = root.join("opencode");
    super::super::merge_opencode_api_key(&store, "sk-oc-0123456789").unwrap();
    let path = store.join("auth.json");
    let mut doc: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    doc["anthropic"] = serde_json::json!({"type": "oauth", "refresh": "r"});
    std::fs::write(&path, serde_json::to_vec(&doc).unwrap()).unwrap();
    let cli = cli("opencode", "XDG_DATA_HOME", &root);
    assert_eq!(cli.store(Agent::OpenCode), store);
    let out = sign_out(&cli, Agent::OpenCode).await.expect("signed out");
    assert_eq!(out.cli_logout, CliLogout::None);
    assert_eq!(out.removed.len(), 2, "{:?}", out.removed);
    let doc: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert!(doc.get("opencode").is_none() && doc.get("opencode-go").is_none());
    assert!(doc.get("anthropic").is_some(), "other providers stay");
    assert!(remaining(Agent::OpenCode, &store).is_empty());
    let again = sign_out(&cli, Agent::OpenCode).await.expect("twice is fine");
    assert!(again.removed.is_empty());
    let _ = std::fs::remove_dir_all(&root);
}

/// Settings > Models names a Google sign-in by its account: Antigravity's token names it
/// (`id_token_email`), Gemini CLI's `google_accounts.json` too. No email, no name.
#[test]
fn google_sign_ins_name_their_account() {
    let root = dir("google-email");
    let home = root.join("home");
    let store = root.join("acp-home");
    std::fs::create_dir_all(home.join(".gemini/antigravity-cli")).unwrap();
    std::fs::create_dir_all(&store).unwrap();
    let mut agy = cli("agy", "GEMINI_HOME", &store);
    agy.env.insert("HOME".into(), home.display().to_string());
    assert_eq!(agy.stored_sign_in_email(Agent::Antigravity), None);
    std::fs::write(
        home.join(".gemini/antigravity-cli/antigravity-oauth-token"),
        r#"{"token":{"access_token":"x"},"auth_method":"oauth","id_token_email":" ada@example.com "}"#,
    )
    .unwrap();
    assert_eq!(agy.stored_sign_in_email(Agent::Antigravity), None);
    assert_eq!(super::super::google_account::auth_source(&agy, Agent::Antigravity), None);
    agy.env.insert("GEMINI_HOME".into(), String::new());
    assert_eq!(agy.stored_sign_in_email(Agent::Antigravity).as_deref(), Some("ada@example.com"));

    let gemini_home = root.join("gemini-home");
    std::fs::create_dir_all(gemini_home.join(".gemini")).unwrap();
    let gemini = cli("gemini", "GEMINI_CLI_HOME", &gemini_home);
    std::fs::write(
        gemini_home.join(".gemini/google_accounts.json"),
        r#"{"active":"not-an-email","old":[]}"#,
    )
    .unwrap();
    assert_eq!(gemini.stored_sign_in_email(Agent::Gemini), None);
    std::fs::write(
        gemini_home.join(".gemini/google_accounts.json"),
        r#"{"active":"bo@example.com","old":[]}"#,
    )
    .unwrap();
    assert_eq!(gemini.stored_sign_in_email(Agent::Gemini).as_deref(), Some("bo@example.com"));
    assert_eq!(gemini.stored_sign_in_email(Agent::Codex), None);
}
