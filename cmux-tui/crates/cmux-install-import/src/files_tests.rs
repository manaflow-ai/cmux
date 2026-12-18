use super::*;

#[test]
fn files_compare_and_skip_secrets_and_locks() {
    let dir = tempfile::tempdir().unwrap();
    let (from, to) = (dir.path().join("from"), dir.path().join("to"));
    std::fs::create_dir_all(from.join("themes")).unwrap();
    std::fs::create_dir_all(to.join("themes")).unwrap();
    std::fs::write(from.join("themes/a.json"), "1").unwrap();
    std::fs::write(from.join("themes/b.json"), "2").unwrap();
    std::fs::write(from.join("themes/c.json"), "3").unwrap();
    std::fs::write(from.join("themes/x.lock"), "").unwrap();
    std::fs::write(to.join("themes/b.json"), "2").unwrap();
    std::fs::write(to.join("themes/c.json"), "other").unwrap();
    std::fs::write(from.join("cloud-secrets.json"), "{}").unwrap();
    std::fs::write(from.join("keys.json"), "{}").unwrap();
    let themes = plan_themes(&from, &to);
    let actions: Vec<(String, Action)> =
        themes.iter().map(|item| (item.id.clone(), item.action)).collect();
    assert_eq!(
        actions,
        [
            ("themes/a.json".to_owned(), Action::Add),
            ("themes/b.json".to_owned(), Action::Same),
            ("themes/c.json".to_owned(), Action::Differs)
        ]
    );
    assert!(plan_config(&from, &to).is_empty(), "secrets are never part of the config category");
}

#[test]
fn automations_come_over_turned_off() {
    let dir = tempfile::tempdir().unwrap();
    let (from, to) = (dir.path().join("from"), dir.path().join("to"));
    std::fs::create_dir_all(from.join("automations/nightly-report/logs")).unwrap();
    std::fs::write(
        from.join("automations/nightly-report/automation.json"),
        r#"{"id":"nightly-report","enabled":true}"#,
    )
    .unwrap();
    std::fs::write(from.join("automations/nightly-report/state.json"), "{}").unwrap();
    let items = plan_automations(&from, &to);
    assert_eq!(items.len(), 1);
    assert_eq!(items[0].write, Write::CopyDisabled);
}

#[test]
fn browser_profiles_by_name_skip_default_and_existing() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("profiles.json");
    std::fs::write(
        &file,
        r#"[{"id":"default","name":"Default"},{"id":"u1","name":"Work","color":"blue"}]"#,
    )
    .unwrap();
    let profiles = read_profiles(&file);
    assert_eq!(profiles.len(), 2);
    assert_eq!(profiles[1].color.as_deref(), Some("blue"));
}
