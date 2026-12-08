//! `optchat-chief send` from a CLI harness's shell (Antigravity, Codex):
//! the flag form and the JSON form post the same message, and a JSON
//! object is never posted as the message's words
//! (https://github.com/manaflow-ai/cmux/issues/77096).

use optchat_chief::tools::{Call, Command, command};
use serde_json::json;

fn call(args: &[&str]) -> Call {
    match command("send", args) {
        Ok(Command::Call(call)) => call,
        other => panic!("send {args:?} is no call: {other:?}"),
    }
}

fn send(v: serde_json::Value) -> Call {
    Call::parse("send", &v).unwrap()
}

fn usage(args: &[&str]) -> bool {
    matches!(command("send", args), Ok(Command::Usage(_)))
}

#[test]
fn flag_style_send_posts_the_words() {
    assert_eq!(
        call(&["Filing", "an", "issue."]),
        send(json!({"text": "Filing an issue."}))
    );
    assert_eq!(
        call(&["--reply-to", "25747", "Filing an issue."]),
        send(json!({"text": "Filing an issue.", "reply_to": 25747}))
    );
    // Words that only start with a brace are a message.
    assert_eq!(
        call(&["{curly}", "braces", "stay"]),
        send(json!({"text": "{curly} braces stay"}))
    );
}

#[test]
fn json_style_send_unwraps_the_payload() {
    // The issue's call, word for word.
    let raw = r#"{"text": "Filing an issue and sending Claude.", "reply_to": 25747}"#;
    let got = call(&[raw]);
    assert_eq!(
        got,
        send(json!({"text": "Filing an issue and sending Claude.", "reply_to": 25747}))
    );
    let Call::Send(s) = got else {
        panic!("not a send")
    };
    assert_eq!(s.text.as_deref(), Some("Filing an issue and sending Claude."));
    assert_eq!(s.reply_to, Some(25747));

    // Text alone, attachments alone, a string reply_to, padding.
    assert_eq!(call(&[r#"{"text": "hi"}"#]), send(json!({"text": "hi"})));
    assert_eq!(
        call(&[r#" {"attachments": ["/tmp/a.png"], "reply_to": "12"} "#]),
        send(json!({"attachments": ["/tmp/a.png"], "reply_to": 12}))
    );
    assert_eq!(
        call(&[r#"{"text": "see", "attachments": ["/tmp/a.png", "https://x.test/b"]}"#]),
        send(json!({"text": "see", "attachments": ["/tmp/a.png", "https://x.test/b"]}))
    );
}

#[test]
fn json_style_send_takes_the_reply_to_flag_too() {
    assert_eq!(
        call(&["--reply-to", "7", r#"{"text": "hi"}"#]),
        send(json!({"text": "hi", "reply_to": 7}))
    );
    // The payload's own reply_to wins over the flag.
    assert_eq!(
        call(&["--reply-to", "7", r#"{"text": "hi", "reply_to": 8}"#]),
        send(json!({"text": "hi", "reply_to": 8}))
    );
}

#[test]
fn a_json_object_that_is_no_send_is_refused_not_posted() {
    // No text or attachments, or broken JSON: usage, never a message.
    assert!(usage(&[r#"{"message": "hi", "reply_to": 7}"#]));
    assert!(usage(&[r#"{"text": "hi", "reply_to": 7 "}"#]));
    assert!(usage(&["{not json}"]));
    assert!(usage(&["--reply-to", "7", r#"{"body": "hi"}"#]));
    // A payload the send tool refuses is an error, not a post either.
    assert!(command("send", &[r#"{"text": "hi", "reply_to": "soon"}"#]).is_err());
}

#[test]
fn an_option_send_does_not_take_is_refused_not_posted() {
    // Guesses a model makes from other CLIs: never the message's words.
    assert!(usage(&["--text", "hi"]));
    assert!(usage(&["--message", "hi", "--reply-to", "7"]));
    assert!(usage(&["--reply-to", "7", "--attach", "/tmp/a.png", "hi"]));
    assert!(usage(&["--reply_to", "7", "hi"]));
    // An option inside the quoted message is words.
    assert_eq!(
        call(&["run it with --force first"]),
        send(json!({"text": "run it with --force first"}))
    );
}
