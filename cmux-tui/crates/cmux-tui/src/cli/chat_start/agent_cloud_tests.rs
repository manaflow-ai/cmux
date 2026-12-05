//! cmux#74706: an agent's (a Chief's) `agents chat new --on cloud` starts a real Cloud chat.

use serde_json::{Value, json};

use super::super::super::cloud_start_chat::Machine;
use super::super::hybrid_start::agent_caller;
use super::super::{Parsed, Start, cloud_words, parse};
use super::{cloud_word_hint, session_name_of};

fn words(list: &[&str]) -> Vec<String> {
    list.iter().map(|word| (*word).to_owned()).collect()
}

fn start(list: &[&str]) -> Start {
    match parse(&words(list), None).unwrap() {
        Parsed::Run(start) => start,
        Parsed::Help => panic!("help"),
    }
}

fn env<'a>(pairs: &'a [(&'a str, &'a str)]) -> impl Fn(&str) -> Option<String> + 'a {
    move |key| pairs.iter().find(|(name, _)| *name == key).map(|(_, value)| (*value).to_owned())
}

/// The hybrid start's driver moves the chat as its caller, and the app lets an agent move only its
/// own chat: an agent's or a Chief's start never takes it; a person's terminal does.
#[test]
fn an_agent_or_chief_start_is_never_the_hybrid_one() {
    assert!(agent_caller(env(&[("CMUX_AGENT_SESSION", "01a2437b-6e7a")])));
    assert!(agent_caller(env(&[("CMUX_CALLER_HOME_CHAT", "1")])));
    assert!(agent_caller(env(&[("CMUX_AGENT_SESSION", "chief"), ("CMUX_CALLER_HOME_CHAT", "1"),])));
    assert!(!agent_caller(env(&[("CMUX_TUI_TERMINAL_ID", "term_1")])));
    assert!(!agent_caller(env(&[])));
    // An empty claim is no claim.
    assert!(!agent_caller(env(&[("CMUX_AGENT_SESSION", ""), ("CMUX_CALLER_HOME_CHAT", "0")])));
}

/// A chat here takes any name, a Cloud chat's must be a session name: the start sends the name's
/// words, never a refusal before anything starts.
#[test]
fn a_display_name_becomes_the_cloud_chats_session_name() {
    assert_eq!(session_name_of("lane-a").as_deref(), Some("lane-a"));
    assert_eq!(session_name_of("74706 repro").as_deref(), Some("74706-repro"));
    assert_eq!(session_name_of("#123: short words").as_deref(), Some("123-short-words"));
    assert_eq!(session_name_of("  -.fix  the/build!! ").as_deref(), Some("fix-the-build"));
    assert_eq!(session_name_of("v1.2 notes").as_deref(), Some("v1.2-notes"));
    assert_eq!(session_name_of("#: ?"), None);
    assert_eq!(session_name_of(&"word ".repeat(40)).map(|name| name.len() <= 80), Some(true));
    assert_eq!(
        cloud_words(&start(&["--name", "#123: short words", "go"]), &Machine::New).unwrap(),
        words(&["--prompt", "go", "--chat-name", "123-short-words"])
    );
    assert_eq!(
        cloud_words(&start(&["--name", "?!", "go"]), &Machine::New).unwrap(),
        words(&["--prompt", "go"])
    );
}

fn unknown(device: &str) -> Value {
    json!({"code": "chat_target.unknown_device", "message": format!("no device {device}"),
           "details": {"next": "run `cmux machine list`"}, "retryable": false})
}

/// `--on new` said only `unknown_device`; it now names the Cloud selectors.
#[test]
fn an_unknown_cloud_word_names_the_cloud_selectors() {
    let hinted = cloud_word_hint("new", unknown("new"));
    assert_eq!(hinted["code"], "chat_target.unknown_device");
    let message = hinted["message"].as_str().unwrap();
    assert!(message.contains("--on cloud") && message.contains("--on vm:new"), "{message}");
    assert!(hinted["details"]["next"].as_str().unwrap().contains("vm:new"));
    // Another name, or another refusal, is unchanged.
    assert_eq!(cloud_word_hint("studio-mac", unknown("studio-mac")), unknown("studio-mac"));
    let other = json!({"code": "chat_target.not_running", "message": "m", "details": {}});
    assert_eq!(cloud_word_hint("new", other.clone()), other);
}
