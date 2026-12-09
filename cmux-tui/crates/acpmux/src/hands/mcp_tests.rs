use super::*;

use std::collections::BTreeMap;

#[test]
fn every_tool_has_an_action_and_bash_takes_its_timeout() {
    for tool in tools().as_array().unwrap() {
        let name = tool["name"].as_str().unwrap();
        assert!(action(name, &json!({})).is_some(), "{name}");
    }
    assert!(action("rm_rf", &json!({})).is_none());
    let (a, bound) = action("bash", &json!({"timeout_ms": 30_000})).unwrap();
    assert_eq!(a, "hands.bash");
    assert_eq!(bound, Duration::from_secs(35));
    let (_, capped) = action("bash", &json!({"timeout_ms": 99_000_000})).unwrap();
    assert_eq!(capped, MAX_BOUND + Duration::from_secs(5));
    let (_, read) = action("read", &json!({"timeout_ms": 1})).unwrap();
    assert_eq!(read, DEFAULT_BOUND + Duration::from_secs(5), "only bash takes a timeout");
}

#[test]
fn machine_comes_from_the_chats_env() {
    let mut env = BTreeMap::new();
    assert_eq!(machine(&env), None);
    env.insert(HANDS_ENV.to_owned(), "  ".to_owned());
    assert_eq!(machine(&env), None);
    env.insert(HANDS_ENV.to_owned(), "build-1".to_owned());
    assert_eq!(machine(&env), Some("build-1"));
}

#[test]
fn bash_answers_read_like_a_shell() {
    let (out, failed) =
        bash_text(&json!({"exit": 0, "timed_out": false, "stdout": "ok\n", "stderr": ""}));
    assert_eq!(out, "ok\n");
    assert!(!failed);
    let (out, failed) = bash_text(&json!({"exit": 2, "stdout": "a", "stderr": "boom"}));
    assert_eq!(out, "a\nboom\n[exit code 2]");
    assert!(failed);
    let (out, failed) =
        bash_text(&json!({"exit": null, "timed_out": true, "stdout": "", "stderr": ""}));
    assert!(out.contains("past its timeout"));
    assert!(failed);
    let (out, _) = bash_text(&json!({
        "exit": 0, "stdout": "head...tail", "stderr": "", "truncated": true,
        "stdout_bytes": 90000, "stdout_path": "/tmp/acpmux-hands/x.out"
    }));
    assert!(out.contains("90000 bytes") && out.contains("/tmp/acpmux-hands/x.out"), "{out}");
}

#[test]
fn relative_paths_are_from_the_chats_folder_there() {
    assert_eq!(at("/w/repo", Some("src/a.rs")), "/w/repo/src/a.rs");
    assert_eq!(at("/w/repo/", Some("/etc/hosts")), "/etc/hosts");
    assert_eq!(at("/w/repo", None), "/w/repo");
}

#[test]
fn target_errors_become_text() {
    assert_eq!(
        error_of(&json!({"error": {"code": "policy.denied", "message": "outside the roots"}})),
        Some("policy.denied: outside the roots".into())
    );
    assert_eq!(error_of(&json!({"error": null, "text": "x"})), None);
}

#[test]
fn the_local_file_and_shell_tools_go_off() {
    for tool in ["Bash", "Read", "Write", "Edit", "MultiEdit", "Glob", "Grep"] {
        assert!(DISALLOWED.contains(&tool), "{tool}");
    }
    assert!(!DISALLOWED.contains(&"WebFetch"), "web and other MCP tools stay local");
}

#[test]
fn a_hands_machine_is_a_plain_name() {
    assert!(is_machine_name("build-1.fleet"));
    assert!(!is_machine_name(""));
    assert!(!is_machine_name("a b"));
    assert!(!is_machine_name("../x"));
}

/// The gateway's session-key list and session_env name these by value (no feature there).
#[test]
fn keys_match_the_literals_outside_the_feature() {
    assert_eq!(SESSION_ENV, "ACPMUX_HANDS_SESSION");
}
