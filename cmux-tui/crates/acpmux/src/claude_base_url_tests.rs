use super::*;

fn home_env(home: &Path) -> BTreeMap<String, String> {
    [("CLAUDE_CONFIG_DIR".to_owned(), home.display().to_string())].into()
}

#[test]
fn a_base_url_named_only_in_the_claude_home_settings_is_the_route() {
    let home = tempfile::tempdir().unwrap();
    let folder = tempfile::tempdir().unwrap();
    std::fs::write(
        home.path().join("settings.json"),
        r#"{"env":{"ANTHROPIC_BASE_URL":"http://gateway.example:8080","ANTHROPIC_AUTH_TOKEN":"x"}}"#,
    )
    .unwrap();
    let env = home_env(home.path());
    assert_eq!(from_settings(&env, folder.path()).as_deref(), Some("http://gateway.example:8080"));
    // The folder's own settings win over the home's.
    std::fs::create_dir(folder.path().join(".claude")).unwrap();
    std::fs::write(
        folder.path().join(".claude/settings.local.json"),
        r#"{"env":{"ANTHROPIC_BASE_URL":"https://api.anthropic.com"}}"#,
    )
    .unwrap();
    assert_eq!(from_settings(&env, folder.path()).as_deref(), Some("https://api.anthropic.com"));
}

#[test]
fn settings_without_a_base_url_name_no_route() {
    let home = tempfile::tempdir().unwrap();
    let folder = tempfile::tempdir().unwrap();
    let env = home_env(home.path());
    assert_eq!(from_settings(&env, folder.path()), None);
    for body in [
        r#"{"env":{"ANTHROPIC_BASE_URL":""}}"#,
        r#"{"env":{}}"#,
        "not json",
        r#"{"env":{"ANTHROPIC_BASE_URL":4}}"#,
    ] {
        std::fs::write(home.path().join("settings.json"), body).unwrap();
        assert_eq!(from_settings(&env, folder.path()), None, "{body}");
    }
}
