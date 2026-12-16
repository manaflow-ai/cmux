//! `cmux app access`: the list and the revoke of the programs the person allowed on cmux's card.

use serde_json::{Value, json};

use super::super::{AppCommand, READ_TIMEOUT, parse};

fn args(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_owned()).collect()
}

fn call(words: &[&str]) -> (&'static str, Value) {
    match parse(&args(words)).unwrap().unwrap() {
        AppCommand::Call { method, params, timeout, .. } => {
            assert_eq!(timeout, Some(READ_TIMEOUT), "{words:?}");
            (method, params)
        }
        other => panic!("{words:?}: expected a call, got {other:?}"),
    }
}

#[test]
fn list_reads_the_approved_programs() {
    assert_eq!(call(&["app", "access"]), ("socket.approvals.list", json!({})));
    assert_eq!(call(&["app", "access", "list"]), ("socket.approvals.list", json!({})));
}

#[test]
fn revoke_takes_back_one_use_or_the_whole_program() {
    let key = "TEAM123.com.example.tool";
    assert_eq!(
        call(&["app", "access", "revoke", key]),
        ("socket.approvals.revoke", json!({ "key": key }))
    );
    assert_eq!(
        call(&["app", "access", "revoke", key, "--use", "browserCookies"]),
        ("socket.approvals.revoke", json!({ "key": key, "use": "browserCookies" }))
    );
}

/// There is no verb that adds a program: only the person's click on the card approves one.
#[test]
fn nothing_but_list_and_revoke_parses() {
    for words in [
        &["app", "access", "allow", "TEAM.tool"][..],
        &["app", "access", "add", "TEAM.tool"],
        &["app", "access", "revoke"],
        &["app", "access", "revoke", "--use", "secrets"],
        &["app", "access", "list", "--all"],
        &["app", "access", "revoke", "TEAM.tool", "--nope", "x"],
    ] {
        assert!(parse(&args(words)).is_err(), "{words:?} parsed");
    }
}
