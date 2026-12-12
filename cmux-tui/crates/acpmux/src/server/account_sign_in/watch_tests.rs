use super::*;

fn seen(rows: &[(&str, &str, bool)]) -> Seen {
    rows.iter().map(|(id, f, s)| ((*id).to_owned(), ((*f).to_owned(), *s))).collect()
}

#[test]
fn a_terminal_sign_in_or_sign_out_is_a_change() {
    let before = seen(&[("claude-login", "claude", false), ("codex-login", "codex", true)]);
    let now = seen(&[("claude-login", "claude", true), ("codex-login", "codex", false)]);
    let changes = external_changes(&before, &now, &|_| None, &|_| false);
    assert_eq!(
        changes,
        [
            ("claude-login".into(), "claude".into(), true),
            ("codex-login".into(), "codex".into(), false)
        ]
    );
}

#[test]
fn this_daemons_own_change_a_running_sign_in_and_new_accounts_are_not() {
    let before = seen(&[("claude-login", "claude", false), ("codex-2", "codex", false)]);
    let now = seen(&[
        ("claude-login", "claude", true),
        ("codex-2", "codex", true),
        ("claude-3", "claude", true),
    ]);
    // claude-login's sign-in was recorded here; codex-2's sign-in still runs; claude-3 is new.
    let known = |id: &str| (id == "claude-login").then_some(true);
    let running = |id: &str| id == "codex-2";
    assert!(external_changes(&before, &now, &known, &running).is_empty());
    // Unchanged files say nothing.
    assert!(external_changes(&before, &before, &|_| None, &|_| false).is_empty());
}

#[test]
fn each_family_watches_its_own_sign_in_files() {
    let home = Path::new("/home/me");
    assert_eq!(credential_files("codex", &home.join(".codex")), [home.join(".codex/auth.json")]);
    assert_eq!(
        credential_files("claude", &home.join(".claude")),
        [
            home.join(".claude/.credentials.json"),
            home.join(".claude/.claude.json"),
            home.join(".claude.json")
        ]
    );
    // An account home keeps `.claude.json` inside it.
    let account = home.join(".cmux/accounts/claude-2");
    assert_eq!(
        credential_files("claude", &account),
        [account.join(".credentials.json"), account.join(".claude.json")]
    );
    assert_eq!(
        credential_files("github", &home.join(".config/gh")),
        [home.join(".config/gh/hosts.yml")]
    );
    assert!(credential_files("openrouter", home).is_empty());
}

#[test]
fn only_gh_s_own_file_asks_gh_again() {
    assert!(asks_github(&[]));
    assert!(asks_github(&[PathBuf::from("/home/me/.config/gh/hosts.yml")]));
    assert!(!asks_github(&[PathBuf::from("/home/me/.codex/auth.json")]));
}
