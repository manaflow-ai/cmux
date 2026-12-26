use serde_json::json;

use super::{enabled, helper_args};

fn words(line: &str) -> Vec<String> {
    line.split_whitespace().map(str::to_owned).collect()
}

#[test]
fn off_unless_the_person_turns_it_on() {
    assert!(!enabled(None, None));
    assert!(!enabled(None, Some(&json!({}))));
    assert!(!enabled(None, Some(&json!({"cloud": {"sharedAccounts": "true"}}))));
    assert!(!enabled(None, Some(&json!({"cloud": {"sharedAccounts": 1}}))));
    assert!(!enabled(Some(""), Some(&json!({"cloud": {}}))));
    assert!(enabled(None, Some(&json!({"cloud": {"sharedAccounts": true}}))));
    assert!(enabled(Some("1"), None));
    assert!(!enabled(Some("0"), Some(&json!({"cloud": {"sharedAccounts": true}}))));
}

#[test]
fn passes_each_command_on_unchanged() {
    for line in [
        "list",
        "add claude",
        "add codex --for api,web",
        "add google --api-key --for api",
        "use me@example.com",
        "use me@example.com api web",
        "use default api",
        "remove a1b2",
    ] {
        assert_eq!(helper_args(&words(line), false), Ok(words(line)), "{line}");
    }
    assert_eq!(helper_args(&[], false), Ok(words("list")));
    assert_eq!(helper_args(&[], true), Ok(words("list --json")));
}

#[test]
fn refuses_other_words_without_repeating_them() {
    for line in [
        "add",
        "add other",
        "add claude SECRET",
        "add claude --api-key SECRET",
        "add claude --api-key=SECRET",
        "add codex --for",
        "add codex --for api,,web",
        "add codex --for --api-key",
        "use",
        "use default",
        "use --all",
        "use a1 --for",
        "remove",
        "remove a1 b2",
        "remove --all",
        "list SECRET",
        "SECRET",
    ] {
        let refusal = helper_args(&words(line), false).expect_err(line);
        assert!(!refusal.contains("SECRET"), "{line}: {refusal}");
    }
    assert!(helper_args(&words("remove a1"), true).is_err());
}
