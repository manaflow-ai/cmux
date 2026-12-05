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
    assert!(line.chars().filter(|c| *c == 'x').count() <= MAX_REASON, "{line}");
    assert!(line.contains('…'), "{line}");
}

fn line_of(cmd: &str, code: Option<&str>, reason: &str) -> String {
    line(cmd, 1, code, reason).expect("a creation is logged")
}
