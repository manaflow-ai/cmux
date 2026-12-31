use super::*;

#[test]
fn every_event_is_one_complete_row() {
    let mut seen = std::collections::HashSet::new();
    for e in EVENTS {
        assert!(seen.insert(e.name), "{} twice", e.name);
        assert!(e.name.bytes().all(|b| b.is_ascii_lowercase() || b == b'-'), "{}", e.name);
        assert!(e.label.starts_with("When "), "{}", e.label);
        assert!(!e.summary.is_empty() && !e.source.is_empty());
        assert!((1..=crate::MAX_DEBOUNCE_SECONDS).contains(&e.debounce_seconds));
        let sample: serde_json::Value = serde_json::from_str(e.sample).unwrap();
        assert_eq!(sample["event"], e.name, "a sample names its event");
        assert_eq!(sample["class"], e.class, "a sample names its class");
        assert!(EventClass::parse(e.class).is_ok(), "{}", e.class);
        assert_eq!(find(e.name), Some(e));
    }
    assert_eq!(find("agent-busy"), None);
    assert_eq!(names(), "agent-idle, agent-needs-input, pr-opened");
}

#[test]
fn event_classes_match_exact_and_glob_patterns() {
    let class = EventClass::parse("agent.needs_input").unwrap();
    assert!(EventPattern::parse("agent.needs_input").unwrap().matches(&class));
    assert!(EventPattern::parse("agent.*").unwrap().matches(&class));
    assert!(EventPattern::parse("agent.**").unwrap().matches(&class));
    assert!(EventPattern::parse("**").unwrap().matches(&class));
    assert!(!EventPattern::parse("pull_request.**").unwrap().matches(&class));
}

#[test]
fn malformed_event_classes_and_patterns_are_rejected() {
    for text in ["", ".agent", "agent.", "agent..idle", "agent*idle"] {
        assert!(EventClass::parse(text).is_err(), "{text:?}");
    }
    for text in ["", ".agent", "agent.", "agent..*", "agent*idle"] {
        assert!(EventPattern::parse(text).is_err(), "{text:?}");
    }
    assert!(EventClass::parse("agent.*").is_err());
}

#[test]
fn the_watch_command_quotes_the_program() {
    assert_eq!(
        watch_command("/usr/local/bin/cmux", "pr-opened"),
        "/usr/local/bin/cmux automation events pr-opened"
    );
    assert_eq!(
        watch_command("/Applications/cmux NEXT.app/x/cmux", "agent-idle"),
        "'/Applications/cmux NEXT.app/x/cmux' automation events agent-idle"
    );
    assert_eq!(watch_command("/tmp/it's/cmux", "a"), r"'/tmp/it'\''s/cmux' automation events a");
    assert_eq!(watch_command("", "agent-idle"), "'' automation events agent-idle");
}

#[test]
fn handoff_and_automation_id_formatters_match_reference() {
    let hex_bytes = [
        0x00, 0x0f, 0x10, 0x2a, 0x3b, 0x4c, 0x5d, 0x6e, 0x7f, 0x80, 0x91, 0xa2, 0xb3, 0xc4, 0xd5,
        0xff,
    ];
    let expected_handoff =
        format!("tp_{}", hex_bytes.iter().map(|b| format!("{b:02x}")).collect::<String>());
    let actual_handoff = crate::automation::format_handoff_id(&hex_bytes);
    assert_eq!(actual_handoff, expected_handoff);
    assert!(crate::automation::is_handoff_id(&actual_handoff));

    let b32_bytes = [0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0, 0x11, 0x22, 0x33, 0x44, 0x55];
    let auto_id = crate::automation::format_automation_id(&b32_bytes);
    assert_eq!(auto_id, format!("auto_{}", crate::automation::base32(&b32_bytes, 20)));
    assert_eq!(auto_id.len(), 25);
}
