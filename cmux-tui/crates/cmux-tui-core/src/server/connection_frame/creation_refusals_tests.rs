use super::*;

#[test]
fn a_refused_create_names_the_command_the_code_and_the_reason() {
    let line = line("create-workspace", 7, None, "database is locked").expect("a create is logged");
    assert_eq!(
        line,
        r#"cmux-tui: create-workspace refused for client 7: code=error reason="database is locked""#
    );
    let coded = line_of("new-conversation-tab", Some("forbidden"), "agent session has no folder");
    assert!(coded.contains("new-conversation-tab refused"), "{coded}");
    assert!(coded.contains("code=forbidden"), "{coded}");
}

#[test]
fn every_creation_is_logged_and_a_read_is_not() {
    for cmd in ["create-workspace", "new-workspace", "new-conversation-tab", "create-terminal"] {
        assert!(line(cmd, 1, None, "no").is_some(), "{cmd}");
    }
    for cmd in ["list-workspaces", "select-tab", "close-workspace", "ping"] {
        assert!(line(cmd, 1, None, "no").is_none(), "{cmd}");
    }
}

#[test]
fn a_reason_is_one_bounded_line() {
    let long = "x".repeat(1000) + "\nsecond line";
    let line = line_of("create-terminal", None, &long);
    assert_eq!(line.lines().count(), 1, "{line}");
    // The reason's first MAX_REASON characters, then the cut mark ("cmux-tui" has an x too).
    assert!(line.contains(&format!("{}…", "x".repeat(MAX_REASON))), "{line}");
    assert!(!line.contains(&"x".repeat(MAX_REASON + 1)), "{line}");
}

#[test]
fn a_create_the_registry_lock_refused_is_coded_busy() {
    let locked = rusqlite::Error::SqliteFailure(
        rusqlite::ffi::Error { code: rusqlite::ErrorCode::DatabaseBusy, extended_code: 5 },
        Some("database is locked".to_owned()),
    );
    // As the registry write returns it: under the create's own context.
    let error = anyhow::Error::from(locked).context("create workspace");
    assert_eq!(code("create-workspace", &error), Some(REGISTRY_BUSY));
    assert_eq!(code("new-conversation-tab", &error), Some(REGISTRY_BUSY));
    // A read the lock refused keeps its answer as it was; so does any other refusal.
    assert_eq!(code("list-workspaces", &error), None);
    let other = anyhow::anyhow!("workspace key must be a lowercase UUID");
    assert_eq!(code("create-workspace", &other), None);
}

fn line_of(cmd: &str, code: Option<&str>, reason: &str) -> String {
    line(cmd, 1, code, reason).expect("a creation is logged")
}
