//! Launch settings must reach the selected machine or be rejected before starting a chat.

use super::super::{UsageError, auto_place, hybrid_start};
use super::{
    Carrier, JoinedMachine, Machine, TAKES_VALUE, USAGE, cloud_words, here_preflight, here_words,
    joined, new_args, parse, start, words,
};

/// The effort and mode of a chat here go to `agents chat new` (they used to be refused).
#[test]
fn a_chat_here_takes_effort_and_mode_too() {
    let here = start(&["--effort", "low", "--mode", "plan", "hi"]);
    assert_eq!(
        here_words(&[], &here).unwrap(),
        words(&["agents", "chat", "new", "--effort", "low", "--mode", "plan", "--", "hi"])
    );
    here_preflight(&here).unwrap();
}

#[test]
fn inference_mode_survives_chat_shortcuts_and_rejects_an_unsupported_placement()
-> Result<(), UsageError> {
    let args = [
        "--harness",
        "cmux",
        "--model",
        "particle-ai/particle-1",
        "--inference-mode",
        "free_zdr",
        "--",
        "hello",
    ];
    let chat = start(&args);
    assert_eq!(new_args(&chat)?, words(&args));
    here_preflight(&chat)?;
    assert!(TAKES_VALUE.contains(&"--inference-mode"));
    assert!(USAGE.get().contains("--inference-mode free|free_zdr|zdr"));
    assert!(!auto_place::applies(&chat));
    assert!(hybrid_start::takes(&chat, &Machine::New, false).is_none());
    assert!(cloud_words(&chat, &Machine::New).is_err());
    let mut machine = JoinedMachine {
        id: None,
        name: "studio".into(),
        host: "studio".into(),
        carrier: Carrier::Hub,
    };
    assert!(joined::start_words(&chat, &machine, "name").is_err());
    machine.carrier = Carrier::Peer;
    let sent = joined::start_words(&chat, &machine, "name")?;
    assert!(sent.windows(2).any(|pair| pair == ["--inference-mode", "free_zdr"]));
    for invalid in [
        &["--agent", "cmux", "--inference-mode", "unsupported"][..],
        &["--agent", "cmux", "--inference-mode=free", "--inference-mode=zdr"],
        &["--agent", "codex", "--inference-mode=free"],
    ] {
        assert!(parse(&words(invalid), None).is_err(), "{invalid:?}");
    }
    Ok(())
}

/// A joined machine's start takes no effort or mode: refused, never dropped.
#[test]
fn a_joined_machine_refuses_effort_and_mode() {
    let machine = JoinedMachine {
        id: None,
        name: "studio".into(),
        host: "studio".into(),
        carrier: Carrier::Hub,
    };
    let error = joined::start_words(&start(&["--effort", "low", "go"]), &machine, "n").unwrap_err();
    assert!(error.0.contains("--effort and --mode"), "{}", error.0);
}
