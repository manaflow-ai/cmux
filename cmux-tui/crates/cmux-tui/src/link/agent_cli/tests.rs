use super::*;
use std::path::Path;

fn args(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_owned()).collect()
}

const BASE: &[&str] =
    &["move", "--from-socket", "/a", "--surface", "7", "--to-socket", "/b", "--cwd", "/w"];

fn parsed(extra: &[&str]) -> Option<Args> {
    parse(&args(&[BASE, extra].concat()))
}

fn shape(sync: &Sync) -> (bool, bool, String, String, String) {
    let way = (sync.way == Way::Pull, sync.way == Way::Seed);
    (
        way.0,
        way.1,
        sync.socket.display().to_string(),
        sync.local.display().to_string(),
        sync.remote.clone(),
    )
}

#[test]
fn no_sync_and_one_sync_parse_as_before() {
    assert!(parsed(&[]).is_some_and(|a| a.syncs.is_empty()));
    let one = parsed(&[
        "--sync-local",
        "/l",
        "--sync",
        "seed",
        "--sync-remote",
        "/r/",
        "--sync-socket",
        "/s",
    ])
    .expect("one group, flags in any order");
    assert_eq!(
        one.syncs.iter().map(shape).collect::<Vec<_>>(),
        [(false, true, "/s".to_owned(), "/l".to_owned(), "/r".to_owned())]
    );
}

#[test]
fn a_second_sync_group_runs_after_the_first() {
    let two = parsed(&[
        "--sync",
        "pull",
        "--sync-socket",
        "/old",
        "--sync-local",
        "/l",
        "--sync-remote",
        "/r1",
        "--sync",
        "seed",
        "--sync-socket",
        "/new",
        "--sync-local",
        "/l",
        "--sync-remote",
        "/r2",
    ])
    .expect("two groups");
    assert_eq!(
        two.syncs.iter().map(shape).collect::<Vec<_>>(),
        [
            (true, false, "/old".to_owned(), "/l".to_owned(), "/r1".to_owned()),
            (false, true, "/new".to_owned(), "/l".to_owned(), "/r2".to_owned()),
        ]
    );
}

#[test]
fn an_incomplete_or_relative_group_is_bad_usage() {
    assert!(parsed(&["--sync", "seed", "--sync-socket", "/s", "--sync-local", "/l"]).is_none());
    assert!(
        parsed(&[
            "--sync",
            "seed",
            "--sync-socket",
            "/s",
            "--sync-local",
            "/l",
            "--sync-remote",
            "r"
        ])
        .is_none()
    );
    // A second group missing its remote.
    assert!(
        parsed(&[
            "--sync",
            "pull",
            "--sync-socket",
            "/a",
            "--sync-local",
            "/l",
            "--sync-remote",
            "/r",
            "--sync",
            "seed",
            "--sync-socket",
            "/b",
            "--sync-local",
            "/l",
        ])
        .is_none()
    );
}

#[test]
fn a_relay_group_names_both_machines_and_its_seed() {
    let relay = [
        "--sync",
        "relay",
        "--sync-from-socket",
        "/one",
        "--sync-socket",
        "/two",
        "--sync-local",
        "/home/a",
        "--sync-remote",
        "/home/b",
        "--sync-seed-local",
        "/Users/me/app",
    ];
    let one = parsed(&relay).expect("a relay group");
    let sync = one.syncs.first().expect("one group");
    assert!(sync.way == Way::Relay);
    assert_eq!(sync.from_socket.as_deref(), Some(Path::new("/one")));
    assert_eq!(sync.seed_local.as_deref(), Some(Path::new("/Users/me/app")));
    // A relay without its source, and a seed record on anything but a relay, are bad usage.
    let no_source: Vec<&str> =
        relay.iter().copied().filter(|w| *w != "--sync-from-socket" && *w != "/one").collect();
    assert!(parsed(&no_source).is_none());
    assert!(
        parsed(&[
            "--sync",
            "seed",
            "--sync-socket",
            "/s",
            "--sync-local",
            "/l",
            "--sync-remote",
            "/r",
            "--sync-seed-local",
            "/m"
        ])
        .is_none()
    );
}

#[test]
fn history_later_is_off_unless_asked() {
    assert!(parsed(&[]).is_some_and(|a| a.history_later.is_none()));
    assert_eq!(parsed(&["--history-later", "4"]).and_then(|a| a.history_later), Some(4));
    assert!(parsed(&["--history-later", "many"]).is_none(), "a word is bad usage");
    assert!(parsed(&["--history-later"]).is_none(), "the flag takes a count");
    assert_eq!(history_later::turns(None, None), None);
    assert_eq!(history_later::turns(None, Some("12")), Some(12));
    assert_eq!(history_later::turns(None, Some(" 3\n")), Some(3));
    assert_eq!(history_later::turns(None, Some("0")), None, "0 is off");
    assert_eq!(history_later::turns(None, Some("yes")), None);
    assert_eq!(history_later::turns(Some(2), Some("9")), Some(2), "the flag wins");
    assert_eq!(history_later::turns(Some(0), Some("9")), None);
}

#[test]
fn a_target_refusing_a_bundle_file_reads_as_an_outdated_machine() {
    let refused = |message: &str| CallError::Refused {
        code: "rpc_error".into(),
        message: message.into(),
        details: Value::Null,
    };
    let raw = r#"transfer.path: "composers.json" is not a file a guarded move takes"#;
    let failed = Failed::call("target", &refused(raw));
    assert_eq!(failed.code, super::super::machine_gate::OUTDATED);
    assert_eq!(failed.side, Some("target"));
    assert!(failed.error.contains("update the machine"), "{}", failed.error);
    // The source refusing it is not the machine's age, and any other refusal keeps its own code.
    assert_eq!(Failed::call("source", &refused(raw)).code, "rpc_error");
    assert_eq!(
        Failed::call("target", &refused("transfer.path: \"x\" is not in the manifest")).code,
        "rpc_error"
    );
}

#[test]
fn an_older_target_refusing_the_chat_by_a_changed_rule_reads_as_an_outdated_machine() {
    let refused = |message: &str| CallError::Refused {
        code: "agent_transfer.refused".into(),
        message: message.into(),
        details: Value::Null,
    };
    // The 2026-12-03 refusal (its profile renamed), from a machine on a build before cmux#73327.
    let raw = "acpmux refused the request: transfer.harness: agent \"claude-router\" is not \
               configured here: this machine needs a harness profile named \"claude-router\" (a \
               `harnesses` entry in its acpmux config) before the chat can move to it";
    let failed = Failed::call("target", &refused(raw)).judged_by_age(|| true);
    assert_eq!(failed.code, super::super::machine_gate::OUTDATED);
    assert_eq!(failed.side, Some("target"));
    assert!(failed.error.contains("claude-router") && failed.error.contains("update it"));
    // A target of this build or newer refuses by today's rule: its own words, no update.
    let current = Failed::call("target", &refused(raw)).judged_by_age(|| false);
    assert_eq!(current.code, "agent_transfer.refused");
    assert_eq!(current.side, None);
    // A refusal of the chat's state never asks the target's age: updating would not change it.
    let asked = std::cell::Cell::new(false);
    let exists = refused("acpmux refused the request: transfer.exists: the chat is here already");
    let state = Failed::call("target", &exists).judged_by_age(|| {
        asked.set(true);
        true
    });
    assert_eq!(state.code, "agent_transfer.refused");
    assert!(!asked.get(), "a state refusal asked the machine's age");
    // An unreachable target is not outdated.
    let lost = Failed::call("target", &CallError::Lost("closed".into())).judged_by_age(|| true);
    assert_eq!(lost.code, "target_unreachable");
}

#[test]
fn tool_wait_is_off_unless_asked() {
    assert!(parsed(&[]).is_some_and(|a| a.tool_wait.is_none()));
    let asked = parsed(&["--tool-wait", "900"]).and_then(|a| a.tool_wait);
    assert_eq!(asked, Some(Duration::from_secs(900)));
    assert!(parsed(&["--tool-wait", "long"]).is_none(), "a word is bad usage");
    assert!(parsed(&["--tool-wait"]).is_none(), "the flag takes seconds");
    assert_eq!(tool_wait(None, None), None);
    assert_eq!(tool_wait(None, Some(" 60\n")), Some(Duration::from_secs(60)));
    assert_eq!(tool_wait(None, Some("0")), None, "0 is off");
    assert_eq!(tool_wait(None, Some("yes")), None);
    assert_eq!(tool_wait(Some(Duration::from_secs(5)), Some("9")), Some(Duration::from_secs(5)));
    assert_eq!(tool_wait(Some(Duration::ZERO), Some("9")), None);
}

#[test]
fn a_tool_boundary_begin_waits_only_for_a_running_tool_or_compaction() {
    assert!(waits_for_turn("acpmux: transfer.tool_in_flight: the turn runs a tool call"));
    assert!(waits_for_turn("transfer.busy: the chat is compacting"));
    assert!(!waits_for_turn("transfer.busy: the chat's turn is running"));
    assert!(!waits_for_turn("transfer.diverged"));
    let params = json!({"surface": 7, "interrupt": true, "checks_shares": true});
    assert_eq!(
        boundary_params(&params, false),
        json!({"surface": 7, "interrupt": false, "at_tool_boundary": true, "checks_shares": true})
    );
    // Past the wait the begin is the one asked for (`--interrupt` stops the turn).
    assert_eq!(boundary_params(&params, true), params);
}
