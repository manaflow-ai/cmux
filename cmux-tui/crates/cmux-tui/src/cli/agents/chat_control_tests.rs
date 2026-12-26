use super::{
    CODEX_AGENT_CHAT_STOP_CONDITION, no_app, on_target_words, parse_new, session_meta, take_attach,
};
use serde_json::json;

#[test]
fn inference_mode_is_a_session_choice_and_never_an_environment_override()
-> Result<(), super::UsageError> {
    for mode in ["free", "free_zdr", "zdr"] {
        let chat = parse_new(&[
            "--harness",
            "cmux",
            "--model",
            "particle-ai/particle-1",
            "--inference-mode",
            mode,
            "--mode",
            "plan",
            "--",
            "hello",
        ])?;
        let meta = session_meta(&chat, "workspace");
        assert_eq!(meta.get("inferenceMode"), Some(&json!(mode)));
        assert_eq!(meta.get("mode"), Some(&json!("plan")));
        assert_eq!(meta.get("env"), Some(&json!({"CMUX_WORKSPACE_ID": "workspace"})));
        assert_eq!(chat.prompt.as_deref(), Some("hello"));
    }
    let bridge = parse_new(&[
        "--harness",
        "cloud-v2",
        "--model",
        "claude/particle-ai/particle-1",
        "--inference-mode=free_zdr",
        "--peer",
        "studio",
    ])?;
    let meta = session_meta(&bridge, "workspace");
    assert_eq!(meta.get("inferenceMode"), Some(&json!("free_zdr")));
    assert_eq!(meta.get("env"), None);
    let regular = parse_new(&["--harness", "claude", "--", "--inference-mode free"])?;
    assert_eq!(session_meta(&regular, "workspace").get("inferenceMode"), None);
    Ok(())
}

#[test]
fn inference_mode_refuses_an_unknown_or_competing_route() {
    for flags in [
        &["--harness", "cmux", "--inference-mode", "paid"][..],
        &["--harness", "cmux", "--inference-mode=free", "--inference-mode=zdr"],
        &["--harness", "cmux", "--inference-mode"],
        &["--harness", "claude", "--inference-mode", "free"],
        &["--inference-mode", "free"],
    ] {
        assert!(parse_new(flags).is_err(), "{flags:?}");
    }
}

#[test]
fn attach_flags_come_before_the_text_and_repeat() {
    let words = ["--attach", "a.png", "--attach=b.txt", "--", "look"];
    let (attach, rest) = take_attach(&words, "agents chat send").unwrap();
    assert_eq!(attach, ["a.png", "b.txt"]);
    assert_eq!(rest, ["--", "look"]);
    let (attach, rest) = take_attach(&["look"], "agents chat send").unwrap();
    assert!(attach.is_empty());
    assert_eq!(rest, ["look"]);
    for bad in [&["--attach"][..], &["--attach="], &["--attach", "--"]] {
        assert!(take_attach(bad, "agents chat send").is_err(), "{bad:?}");
    }
}

#[test]
fn chat_new_takes_files_only_with_a_first_prompt() {
    let chat = parse_new(&["--attach", "a.png", "--attach=b.txt", "--", "look"]).unwrap();
    assert_eq!(chat.attach, ["a.png", "b.txt"]);
    assert_eq!(chat.prompt.as_deref(), Some("look"));
    assert!(parse_new(&["--attach", "a.png"]).is_err());
}

/// `--peer` starts the chat on that machine through this acpmux: the peer goes in
/// `_meta.acpmux.peer` and no session env goes with it (a peer refuses one from another
/// daemon); a chat here keeps its workspace env and names no peer.
#[test]
fn a_peer_chat_names_the_peer_and_carries_no_env() {
    let key = "0123456789abcdef0123456789abcdef";
    let here = parse_new(&["--harness", "codex", "--", "go"]).unwrap();
    let meta = session_meta(&here, key);
    assert_eq!(meta.get("peer"), None);
    assert_eq!(
        meta.get("env"),
        Some(&json!({"CMUX_WORKSPACE_ID": "01234567-89ab-cdef-0123-456789abcdef"}))
    );
    let there = parse_new(&["--peer", "studio", "--harness", "codex", "--", "go"]).unwrap();
    assert_eq!(there.peer.as_deref(), Some("studio"));
    let meta = session_meta(&there, key);
    assert_eq!(meta.get("peer"), Some(&json!("studio")));
    assert_eq!(meta.get("harness"), Some(&json!("codex")));
    assert_eq!(meta.get("env"), None);
    assert!(parse_new(&["--peer"]).is_err());
    assert!(parse_new(&["--peer="]).is_err());
}

/// A chat `chat new` starts here opens as one of the person's chats (cmux#74099): it asks acpmux
/// to start it as New Agent Chat's (`openedForPerson`), so Chief's chats take the warm spare and
/// the person's gateway class. A peer ignores the ask from another daemon, so none goes there.
#[test]
fn a_chat_here_is_opened_for_the_person() {
    let key = "0123456789abcdef0123456789abcdef";
    let here = parse_new(&["--harness", "claude", "--", "go"]).unwrap();
    assert_eq!(session_meta(&here, key).get("openedForPerson"), Some(&json!(true)));
    let there = parse_new(&["--peer", "studio", "--", "go"]).unwrap();
    assert_eq!(session_meta(&there, key).get("openedForPerson"), None);
}

/// `--role topic:T` (repeatable, `cmux chat --topic`) goes in `_meta.acpmux.roles`, here and on
/// a peer alike, so the daemon that starts it claims the address at the start.
#[test]
fn chat_new_roles_go_in_the_session_meta_on_every_route() {
    let key = "0123456789abcdef0123456789abcdef";
    let here = parse_new(&["--role", "topic:lane-x", "--role=goal:ci", "--", "go"]).unwrap();
    assert_eq!(here.roles, ["topic:lane-x", "goal:ci"]);
    assert_eq!(session_meta(&here, key).get("roles"), Some(&json!(["topic:lane-x", "goal:ci"])));
    let there = parse_new(&["--peer", "studio", "--role", "topic:lane-x", "--", "go"]).unwrap();
    assert_eq!(session_meta(&there, key).get("roles"), Some(&json!(["topic:lane-x"])));
    let none = parse_new(&["--", "go"]).unwrap();
    assert_eq!(session_meta(&none, key).get("roles"), None);
    assert!(parse_new(&["--role"]).is_err());
}

#[test]
fn a_codex_agent_chat_keeps_working_until_it_reports_completion() {
    let chat = parse_new(&[
        "--harness",
        "codex",
        "--",
        "fix the gateway and report the commit when it is done",
    ])
    .unwrap();
    let meta = session_meta(&chat, "0123456789abcdef0123456789abcdef");
    assert_eq!(meta.get("stopCondition"), Some(&json!(CODEX_AGENT_CHAT_STOP_CONDITION)));
}

fn strings(list: &[&str]) -> Vec<String> {
    list.iter().map(|word| (*word).to_owned()).collect()
}

/// cmux#46701: `agents chat new --on TARGET` is `chat new --on TARGET`, globals kept, so a
/// Cloud chat starts from either name with the composer's picks.
#[test]
fn a_chat_on_a_target_is_the_chat_start() {
    let args = strings(&[
        "--json",
        "agents",
        "chat",
        "new",
        "--on",
        "cloud",
        "--harness",
        "codex",
        "--effort",
        "high",
        "--no-folder",
        "--",
        "1+1?",
    ]);
    assert_eq!(
        on_target_words(&args).unwrap().unwrap(),
        strings(&[
            "--json",
            "chat",
            "new",
            "--on",
            "cloud",
            "--harness",
            "codex",
            "--effort",
            "high",
            "--no-folder",
            "--",
            "1+1?",
        ])
    );
    let inline = strings(&["agents", "chat", "new", "--on=vm:new", "go"]);
    assert_eq!(
        on_target_words(&inline).unwrap().unwrap()[..3],
        strings(&["chat", "new", "--on=vm:new"])
    );
    // No `--on` (a `--on` in the prompt is text): the chat here, as before.
    assert!(on_target_words(&strings(&["agents", "chat", "new", "--", "--on"])).is_none());
    assert!(on_target_words(&strings(&["agents", "chat", "send", "--on", "x"])).is_none());
    for placed in ["--workspace", "--pane", "--policy", "--peer"] {
        let args = strings(&["agents", "chat", "new", "--on", "cloud", placed, "x", "go"]);
        let error = on_target_words(&args).unwrap().unwrap_err();
        assert!(error.0.contains(placed), "{}", error.0);
    }
    let top = strings(&["agents", "chat", "new", "--top", "--on", "cloud", "go"]);
    assert!(on_target_words(&top).unwrap().is_err());
}

#[test]
fn a_chat_started_with_no_app_stays_and_an_app_refusal_ends_it() {
    // A fleet host or lane VM has no app: the new chat stays, reachable by id (RFD 0183).
    for code in ["app.not_found", "app.unreachable", "socket.no_app"] {
        assert!(no_app(&json!({"code": code})), "{code}");
    }
    // An app that is there and refused the open still ends a chat no workspace holds.
    for code in ["not_found", "action.failed", "timeout"] {
        assert!(!no_app(&json!({"code": code})), "{code}");
    }
}

#[test]
fn codex_service_tier_is_in_the_create_before_the_prompt() {
    let chat = parse_new(&["--harness", "codex", "--service-tier=fast", "--", "go"]).unwrap();
    assert_eq!(session_meta(&chat, "workspace").get("serviceTier"), Some(&json!("fast")));
    assert_eq!(chat.prompt.as_deref(), Some("go"));
}
