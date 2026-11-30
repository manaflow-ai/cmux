use super::*;
use serde_json::json;

#[test]
fn shown_command_quotes_an_argv() {
    assert_eq!(
        shown_command(Some(&json!(["git", "commit", "-m", "a b"]))).unwrap(),
        "git commit -m 'a b'"
    );
    assert_eq!(shown_command(Some(&json!("ls -la"))).unwrap(), "ls -la");
    assert_eq!(shown_command(Some(&json!(["a", 1]))).unwrap(), "[\"a\",1]");
    assert_eq!(
        shown_command(Some(&json!({"b": "/x", "a": 2.0}))).unwrap(),
        "{\"a\":2,\"b\":\"/x\"}"
    );
    assert_eq!(shown_command(Some(&Value::Null)).unwrap(), "null");
    assert_eq!(shown_command(None), None);
}

#[test]
fn input_summary_shows_cwd_first_and_hides_env() {
    let input = json!({"command": "x", "cwd": "/r", "path": "a.txt", "env": {}});
    let summary = input_summary(input.as_object().unwrap()).unwrap();
    assert!(!summary.truncated);
    assert_eq!(summary.fields.len(), 2);
    let with_env = json!({"env": {"A": "1"}});
    assert!(input_summary(with_env.as_object().unwrap()).unwrap().truncated);
    assert_eq!(input_summary(json!({"command": "x"}).as_object().unwrap()), None);
    let many: Map<String, Value> = (0..9).map(|i| (format!("k{i}"), json!(i))).collect();
    let summary = input_summary(&many).unwrap();
    assert!(summary.truncated);
    assert_eq!(summary.fields.len(), 8);
    let secret = json!({"header": "token=abcdef123"});
    let summary = input_summary(secret.as_object().unwrap()).unwrap();
    assert!(summary.truncated);
    assert_eq!(summary.fields["header"], "token=[redacted]");
}

#[test]
fn options_match_exactly_one() {
    let offered = vec![
        json!({"optionId": "yes", "kind": "allow_once"}),
        json!({"optionId": "always", "kind": "allow_always"}),
        json!({"optionId": "never", "kind": "reject_always"}),
    ];
    assert_eq!(option(true, &offered).as_deref(), Some("yes"));
    assert_eq!(option(false, &offered).as_deref(), Some("never"));
    assert_eq!(once_option(false, &offered), None);
    assert_eq!(always_option(&offered).as_deref(), Some("always"));
    let twice = vec![
        json!({"optionId": "a", "kind": "allow_once"}),
        json!({"optionId": "b", "kind": "allow_once"}),
    ];
    assert_eq!(option(true, &twice), None);
}

#[test]
fn digest_is_order_free() {
    assert_eq!(digest(&json!({"a": 1, "b": [true]})), digest(&json!({"b": [true], "a": 1})));
    assert_eq!(digest(&json!({})), sha256_hex(b"{}"));
}

#[test]
fn summary_joins_distinct_lines() {
    let request = json!({"toolCall": {"title": "ls", "rawInput": {"command": ["ls"]}}});
    assert_eq!(summary(&request), "ls");
    let request = json!({"toolCall": {"title": "List", "rawInput": {"command": "ls"}}});
    assert_eq!(summary(&request), "List\nls");
}
