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
    assert_eq!(providers("pi").unwrap(), vec![Agent::Pi]);
    assert!(providers("all").unwrap().contains(&Agent::Pi));
    assert!(providers("grok").is_none());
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

/// Pi: no CLI logout (its `/logout` is in its TUI), its `auth.json` is taken off, the readback is
/// clean, and the rest of its folder (settings, sessions) stays.
#[tokio::test]
async fn pi_removes_its_auth_json_and_reads_back_signed_out() {
    let root = dir("pi");
    let store = root.join("agent");
    std::fs::create_dir_all(store.join("sessions")).unwrap();
    std::fs::write(store.join("auth.json"), r#"{"anthropic":{"type":"oauth","refresh":"r"}}"#)
        .unwrap();
    std::fs::write(store.join("settings.json"), "{}").unwrap();
    assert!(signed_in_at(Agent::Pi, &store));
    let cli = cli("pi", "PI_CODING_AGENT_DIR", &store);
    let out = sign_out(&cli, Agent::Pi).await.expect("signed out");
    assert_eq!(out.provider, "pi");
    assert!(!out.signed_in);
    assert_eq!(out.cli_logout, CliLogout::None);
    assert_eq!(out.removed, vec![store.join("auth.json").display().to_string()]);
    assert!(!signed_in_at(Agent::Pi, &store));
    assert!(remaining(Agent::Pi, &store).is_empty());
    assert!(store.join("settings.json").is_file() && store.join("sessions").is_dir());
    // Again: nothing left to take off is still a clean sign-out.
    assert!(sign_out(&cli, Agent::Pi).await.expect("twice").removed.is_empty());
    let _ = std::fs::remove_dir_all(&root);
}
