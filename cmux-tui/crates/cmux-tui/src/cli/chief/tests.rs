use std::path::Path;

use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use serde_json::{Value, json};

use super::adapter::{Draft, DraftKind, Drafts, UiEvent, adapt};
use super::chat::Chat;
use super::editor::{Editor, EditorAction};
use super::link::{is_brain_socket, select_chief};
use super::pipe::finish_text;
use super::render::wrap;
use super::turn::TurnWatch;
use super::{Args, parse_args};

#[path = "attachment_tests.rs"]
mod attachment_tests;

const CONV: &str = "conv_01J0000000000000000000000A";

fn strings(args: &[&str]) -> Vec<String> {
    args.iter().map(|a| (*a).to_owned()).collect()
}

fn message(seq: u64, author: &str, text: &str, key: &str) -> Value {
    json!({"id": format!("msg_{seq}"), "conversation": CONV, "seq": seq, "client_msg_id": key,
           "author": author, "parts": [{"type": "text", "text": text}],
           "created_at": "2026-10-08T21:04:05.000Z", "reactions": []})
}

fn item(message: Value) -> Value {
    json!({"type": "message", "conversation": CONV, "rev": 9, "message": message})
}

fn typing(on: bool) -> UiEvent {
    UiEvent::Typing { participant: "agent_mux".into(), on }
}

fn cursor(seq: u64) -> UiEvent {
    UiEvent::Cursor { participant: "agent_mux".into(), seq }
}

fn draft(seq: u64, text: &str, fresh: bool) -> Draft {
    Draft {
        participant: "agent_mux".into(),
        turn: "turn:optchat:7".into(),
        segment: 0,
        seq,
        kind: DraftKind::Talk,
        text: text.into(),
        fresh,
        done: false,
    }
}

fn key(code: KeyCode, modifiers: KeyModifiers) -> KeyEvent {
    KeyEvent::new(code, modifiers)
}

#[test]
fn args_select_pipe_text_timeout_and_history() {
    // Pipe mode never waits forever: 30 minutes unless --timeout says
    // otherwise (0 waits without a limit).
    assert_eq!(
        parse_args(&[]).unwrap(),
        Args { history: 20, timeout_secs: Some(1800), ..Args::default() }
    );
    assert_eq!(parse_args(&strings(&["--timeout", "0"])).unwrap().timeout_secs, None);
    let parsed = parse_args(&strings(&["-p", "hello", "--timeout=30", "--history", "5"])).unwrap();
    assert_eq!(parsed.prompt.as_deref(), Some("hello"));
    assert_eq!(parsed.timeout_secs, Some(30));
    assert_eq!(parsed.history, 5);
    assert!(parse_args(&strings(&["--help"])).unwrap().help);
    assert!(parse_args(&strings(&["-p"])).is_err());
    assert!(parse_args(&strings(&["--timeout", "soon"])).is_err());
    assert!(parse_args(&strings(&["--bogus"])).is_err());
    assert_eq!(parse_args(&strings(&["--history", "9000"])).unwrap().history, 500);
}

#[test]
fn an_agents_prompt_names_its_sender_and_a_persons_none() {
    use cmux_conversation::agent_sender::AgentSender;
    let parsed = parse_args(&strings(&[
        "-p", "hi", "--from", "lane-a", "--class", "question", "--thread", "t1",
    ]))
    .unwrap();
    let want = AgentSender::new("lane-a", Some("question"), Some("t1"));
    let session = |name: &'static str| {
        move |key: &str| (key == "ACPMUX_SESSION_NAME").then(|| name.to_owned())
    };
    let none = |_: &str| None::<String>;
    let host = || Some("mini-7.local".to_owned());
    assert_eq!(parsed.sender(&none, &host), want);
    // `--from` wins over the acpmux session this runs in.
    assert_eq!(parsed.sender(&session("other"), &host), want);
    let plain = parse_args(&strings(&["-p", "hi"])).unwrap();
    assert_eq!(plain.sender(&session("lane-b"), &host), AgentSender::new("lane-b", None, None));
    // The person at a terminal: no acpmux session and no coding agent, no sender.
    assert_eq!(plain.sender(&none, &host), None);
    assert_eq!(plain.sender(&session(""), &host), None);
    // A Claude Code terminal outside acpmux is that Claude, on this machine (u19922).
    let claude = |key: &str| match key {
        "CLAUDECODE" => Some("1".to_owned()),
        "CLAUDE_CODE_SESSION_ID" => Some("9d1c0e7a-1111".to_owned()),
        _ => None,
    };
    // The chat shows it as Claude Code › its session on this machine (u20190).
    assert_eq!(
        plain.sender(&claude, &host),
        AgentSender::new("claude-9d1c0e7a@mini-7", None, None)
            .map(|s| s.with_display("Claude Code", Some("9d1c0e7a@mini-7")))
    );
}

#[test]
fn a_prompt_goes_to_the_chief_it_names() {
    let to = parse_args(&strings(&["-p", "hi", "--chief", "Codex Chief"])).unwrap();
    assert_eq!(to.target.chat.as_deref(), Some("Codex Chief"));
    assert_eq!(to.chief, None);
    let alias = parse_args(&strings(&["-p", "hi", "--to", "muse"])).unwrap();
    assert_eq!(alias.target.chat.as_deref(), Some("muse"));
    assert!(parse_args(&strings(&["-p", "hi", "--to", "a", "--chat", "b"])).is_err());
    // With engine the flag still names the Chief to change.
    let engine = parse_args(&strings(&["engine", "--chief", "agent_7"])).unwrap();
    assert_eq!((engine.chief.as_deref(), engine.target.chat), (Some("agent_7"), None));
}

#[test]
fn a_chat_is_named_by_its_chiefs_name_or_id() {
    use super::backend::Owner;
    let chat = |id: &str, title: &str, chief: &str| {
        json!({"id": id, "title": title,
            "participants": [{"id": "user_local", "kind": "person"}, {"id": chief, "kind": "agent"}]})
    };
    let chats = vec![
        chat("conv_A", "Chief", "agent_mux"),
        chat("conv_B", "Codex Chief", "agent_01CODEX"),
        chat("conv_C", "Muse Chief", "agent_01MUSE"),
    ];
    let id = |wanted: Option<&str>| {
        super::pick_chat(&chats, wanted, Owner::Local)
            .map(|c| c["id"].as_str().unwrap_or_default().to_owned())
    };
    assert_eq!(id(Some("codex")).as_deref(), Ok("conv_B"));
    assert_eq!(id(Some("Muse Chief")).as_deref(), Ok("conv_C"));
    assert_eq!(id(Some("agent_01CODEX")).as_deref(), Ok("conv_B"));
    assert_eq!(id(Some("conv_C")).as_deref(), Ok("conv_C"));
    assert!(id(Some("Austin")).is_err());
}

#[test]
fn chief_conversation_is_the_oldest_with_agent_mux() {
    let conv = |id: &str, created: &str, chief: bool| {
        let mut participants =
            vec![json!({"id": "user_local", "kind": "human", "display_name": "Me"})];
        if chief {
            participants.push(json!({"id": "agent_mux", "kind": "agent", "display_name": "mux", "agent_class": "mux"}));
        }
        json!({"id": id, "created_at": created, "participants": participants})
    };
    let list = vec![
        conv("conv_c", "2026-10-03T00:00:00.000Z", true),
        conv("conv_a", "2026-10-01T00:00:00.000Z", false),
        conv("conv_b", "2026-10-02T00:00:00.000Z", true),
        conv("conv_0", "2026-10-02T00:00:00.000Z", true),
    ];
    assert_eq!(select_chief(&list).unwrap()["id"], "conv_0");
    assert!(select_chief(&list[1..2]).is_none());
}

#[test]
fn a_brain_session_socket_is_refused() {
    assert!(is_brain_socket(Path::new("/Users/me/.cmux/brains/chief/daemon.sock")));
    assert!(!is_brain_socket(Path::new("/tmp/cmux-501/main.sock")));
    assert!(!is_brain_socket(Path::new("/Users/me/brains/.cmux/x.sock")));
}

#[test]
fn adapter_reads_only_the_chief_conversation() {
    let line = item(message(4, "user_local", "hi", "k"));
    assert!(matches!(adapt(&line, CONV), Some(UiEvent::Message(m)) if m["seq"] == 4));
    assert_eq!(adapt(&line, "conv_other"), None);
    let typing_item =
        json!({"type": "typing", "conversation": CONV, "participant": "agent_mux", "on": true});
    assert_eq!(adapt(&typing_item, CONV), Some(typing(true)));
    let cursor_item = json!({"type": "read_cursor", "conversation": CONV, "rev": 3, "participant": "agent_mux", "seq": 4});
    assert_eq!(adapt(&cursor_item, CONV), Some(cursor(4)));
    let draft_item = json!({"type": "draft", "conversation": CONV, "participant": "agent_mux",
        "turn": "turn:optchat:7", "segment": 1, "seq": 1, "kind": "thought", "text": "hm", "fresh": true, "done": false});
    match adapt(&draft_item, CONV) {
        Some(UiEvent::Draft(d)) => {
            assert!(d.kind == DraftKind::Thought && d.fresh && d.text == "hm" && d.segment == 1);
        }
        other => panic!("{other:?}"),
    }
    let snapshot = json!({"type": "snapshot", "reset_reason": "initial", "conversation": {"id": CONV, "participants": []},
        "messages": [message(1, "user_local", "hi", "k")]});
    assert!(
        matches!(adapt(&snapshot, CONV), Some(UiEvent::Snapshot { messages, .. }) if messages.len() == 1)
    );
    assert_eq!(adapt(&json!({"type": "future_kind", "conversation": CONV}), CONV), None);
}

#[test]
fn drafts_append_in_order_and_wait_for_fresh_after_a_gap() {
    let mut drafts = Drafts::default();
    drafts.apply(&draft(1, "Hel", true));
    drafts.apply(&draft(2, "lo", false));
    assert_eq!(drafts.turns[0].talk(), "Hello");
    drafts.apply(&draft(4, " lost", false));
    drafts.apply(&draft(5, " more", false));
    assert_eq!(drafts.turns[0].talk(), "Hello", "a gap shows nothing new");
    drafts.apply(&draft(6, "Hello world", true));
    assert_eq!(drafts.turns[0].talk(), "Hello world", "a fresh resend replaces the segment");
    drafts.apply(&draft(7, "!", false));
    assert_eq!(drafts.turns[0].talk(), "Hello world!");
    drafts.apply(&Draft { segment: 1, ..draft(8, "Second part", true) });
    assert_eq!(
        drafts.turns[0].talk(),
        "Hello world!\n\nSecond part",
        "segment 1 follows segment 0"
    );
}

#[test]
fn drafts_end_with_the_posted_message_done_or_typing_off() {
    let mut drafts = Drafts::default();
    drafts.apply(&draft(1, "Hi", true));
    drafts.on_message(&message(9, "agent_mux", "Hi there", "turn:optchat:7"));
    assert!(drafts.is_empty());
    drafts.apply(&draft(1, "Hi", true));
    drafts.apply(&Draft { done: true, ..draft(2, "", false) });
    assert!(drafts.is_empty());
    drafts.apply(&draft(1, "Hi", true));
    drafts.on_typing_off("agent_mux");
    assert!(drafts.is_empty());
}

#[test]
fn the_answering_turn_is_the_one_after_the_cursor_reaches_the_message() {
    let mut watch = TurnWatch::new(10);
    // A turn already running stops for the new message: not the answer.
    watch.on(&typing(true));
    watch.on(&UiEvent::Message(message(9, "agent_mux", "old", "a")));
    watch.on(&typing(false));
    assert!(!watch.done);
    watch.on(&cursor(10));
    watch.on(&typing(true));
    assert!(watch.on(&UiEvent::Message(message(11, "agent_mux", "answer", "b"))).is_some());
    assert!(watch.on(&UiEvent::Message(message(12, "user_local", "from Home", "c"))).is_none());
    watch.on(&typing(false));
    assert!(watch.done);
    assert_eq!(watch.replies.len(), 1);
    assert_eq!(watch.replies[0]["seq"], 11);
}

#[test]
fn pipe_output_continues_the_streamed_draft() {
    assert_eq!(finish_text("", "Hello", false), "Hello");
    assert_eq!(finish_text("Hel", "Hello", true), "lo");
    assert_eq!(finish_text("Draft", "Final", true), "\nFinal");
    assert_eq!(finish_text("", "Second", true), "\nSecond");
}

#[test]
fn editor_sends_on_enter_and_adds_lines_with_alt_enter() {
    let mut editor = Editor::default();
    editor.insert("one");
    assert_eq!(editor.key(key(KeyCode::Enter, KeyModifiers::ALT)), EditorAction::None);
    editor.insert("two");
    assert_eq!(editor.cursor(), (1, 3));
    assert_eq!(
        editor.key(key(KeyCode::Enter, KeyModifiers::NONE)),
        EditorAction::Submit("one\ntwo".into())
    );
    assert_eq!(editor.text(), "");
    assert_eq!(editor.key(key(KeyCode::Enter, KeyModifiers::NONE)), EditorAction::None);
    assert_eq!(editor.key(key(KeyCode::Up, KeyModifiers::NONE)), EditorAction::None);
    assert_eq!(editor.text(), "one\ntwo", "Up recalls the sent message");
}

#[test]
fn editor_ctrl_keys_clear_stop_and_quit() {
    let mut editor = Editor::default();
    editor.insert("hello world");
    editor.key(key(KeyCode::Char('w'), KeyModifiers::CONTROL));
    assert_eq!(editor.text(), "hello ");
    assert_eq!(editor.key(key(KeyCode::Char('c'), KeyModifiers::CONTROL)), EditorAction::None);
    assert_eq!(editor.text(), "");
    assert_eq!(editor.key(key(KeyCode::Char('c'), KeyModifiers::CONTROL)), EditorAction::Interrupt);
    assert_eq!(editor.key(key(KeyCode::Char('d'), KeyModifiers::CONTROL)), EditorAction::Quit);
}

#[test]
fn chat_prints_each_message_once_and_reports_a_gap() {
    let mut chat = Chat::default();
    let lines = chat.message(&message(1, "user_local", "hi", "k"));
    assert!(lines.iter().any(|(_, l)| l.contains("hi")));
    assert!(chat.message(&message(1, "user_local", "hi", "k")).is_empty());
    let (_, gap) = chat.apply(&UiEvent::Message(message(5, "agent_mux", "late", "t")));
    assert_eq!(gap, Some(5));
}

#[test]
fn footer_shows_the_live_draft_status_and_input_cursor() {
    let mut chat = Chat::default();
    chat.apply(&typing(true));
    chat.apply(&UiEvent::Draft(draft(1, "Working on it", true)));
    let mut editor = Editor::default();
    editor.insert("ab");
    let (lines, (row, column)) = chat.footer(&editor, 40, 20);
    let text: Vec<&str> = lines.iter().map(|(_, l)| l.as_str()).collect();
    assert!(text[0].contains("Working on it"), "{text:?}");
    assert!(text.iter().any(|l| l.ends_with("› ab")), "{text:?}");
    assert_eq!(text[row], "› ab");
    assert_eq!(column, 4);
    chat.apply(&typing(false));
    let (lines, _) = chat.footer(&editor, 40, 20);
    assert!(!lines.iter().any(|(_, l)| l.contains("Working on it")));
}

#[test]
fn wrap_keeps_lines_and_breaks_at_spaces_by_width() {
    assert_eq!(wrap("one two three", 8), vec!["one two", "three"]);
    assert_eq!(wrap("a\nb", 8), vec!["a", "b"]);
    assert_eq!(wrap("日本語日本語", 8).len(), 2, "wide characters count two columns");
}

#[test]
fn the_chief_home_resolves_as_the_app_resolves_it() {
    use super::home::ChiefHome;
    use std::path::{Path, PathBuf};
    let user = Path::new("/Users/a");
    let cwd = Path::new("/work");
    let none = |_: &str| None::<String>;
    let default = ChiefHome::resolve(None, none, user, cwd);
    assert_eq!(default.root, PathBuf::from("/Users/a/.cmux/chief/default"));
    assert!(!default.isolated);
    // The app's FNV-1a 32 of the root path (ChiefHome.sessionName).
    assert_eq!(default.session(), "cmux-chief-aa441d8a");
    let env = |key: &str| match key {
        "CMUX_NEXT_CHIEF_ACCOUNT" => Some("work acct!".to_owned()),
        _ => None,
    };
    assert_eq!(
        ChiefHome::resolve(None, env, user, cwd).root,
        PathBuf::from("/Users/a/.cmux/chief/work-acct")
    );
    let isolated = |key: &str| (key == "CMUX_NEXT_NO_ACTIVATE").then(|| "1".to_owned());
    assert_eq!(
        ChiefHome::resolve(None, isolated, user, cwd).root,
        PathBuf::from("/Users/a/.cmux/chief/isolated/untagged")
    );
    // --chief-home wins over every variable, relative to the working
    // directory, standardized like Foundation's path.
    let both = |key: &str| (key == "CMUX_CHIEF_HOME").then(|| "/tmp/x/iso".to_owned());
    let explicit = ChiefHome::resolve(Some(Path::new("tests/../iso/")), both, user, cwd);
    assert_eq!(explicit.root, PathBuf::from("/work/iso"));
    assert!(explicit.isolated);
    let by_env = ChiefHome::resolve(None, both, user, cwd);
    assert_eq!(by_env.root, PathBuf::from("/tmp/x/iso"));
    assert_eq!(by_env.session(), "cmux-chief-36e35ec2");
}

/// One Chief, one acpmux (2026-12-01 18:35 PT): `cmux chief` started NIGHTLY's brain on the home's
/// own `acpmux/` while the app's Home runs it on the app's `~/.acpmux` (#22900); each host then
/// called the other daemon's live subagents gone. The CLI gives the brain the daemon the app
/// would, supervised as the app gives it.
#[test]
fn cmux_chief_starts_nightlys_brain_on_the_apps_acpmux() {
    use super::home::ChiefHome;
    use super::launch::brain_acpmux_env;
    use cmux_agent_pane_policy::build_identity::BuildIdentity;
    use std::path::{Path, PathBuf};
    let user = Path::new("/Users/a");
    let cwd = Path::new("/work");
    let env_of = |home: &ChiefHome| -> std::collections::BTreeMap<&str, Option<String>> {
        brain_acpmux_env(home, 501).into_iter().collect()
    };
    let nightly = BuildIdentity::new(Some("com.cmuxterm.app.nightly"), None);
    let named =
        |key: &str| (key == "CMUX_CHIEF_HOME").then(|| "/Users/a/.cmux/chief/default".to_owned());
    let work =
        |key: &str| (key == "CMUX_CHIEF_HOME").then(|| "/Users/a/.cmux/chief/work".to_owned());
    let homes = [
        ChiefHome::resolve_for(None, |_| None, user, cwd, Some(&nightly)),
        ChiefHome::resolve_for(None, |_| None, user, cwd, None),
        // A Chief's own turn names the home (CMUX_CHIEF_HOME).
        ChiefHome::resolve_for(None, named, user, cwd, Some(&nightly)),
        // ...another account's home, named with no CMUX_NEXT_CHIEF_ACCOUNT.
        ChiefHome::resolve_for(None, work, user, cwd, Some(&nightly)),
    ];
    for (build, home) in [0, 1, 2, 3].into_iter().zip(homes) {
        let account = if build == 3 { "work" } else { "default" };
        assert_eq!(home.root, PathBuf::from("/Users/a/.cmux/chief").join(account));
        let env = env_of(&home);
        assert_eq!(env["ACPMUX_HOME"].as_deref(), Some("/Users/a/.acpmux"), "{build:?}");
        assert_eq!(env["ACPMUX_SOCKET"].as_deref(), Some("/Users/a/.acpmux/acpmux.sock"));
        assert_eq!(env["OPTCHAT_ACPMUX_SUPERVISED"].as_deref(), Some("1"));
        assert_eq!(env["OPTCHAT_ACPMUX_SHARED"], None);
    }
    // The kill switch, a build with a home of its own, an isolated or explicit home: the home's
    // own daemon, which the brain starts.
    let own = |key: &str| (key == "CMUX_CHIEF_OWN_ACPMUX").then(|| "1".to_owned());
    let dev = BuildIdentity::new(Some("com.cmuxterm.app.debug.my-tag"), None);
    let isolated = |key: &str| (key == "CMUX_NEXT_NO_ACTIVATE").then(|| "1".to_owned());
    let homes = [
        ChiefHome::resolve_for(None, own, user, cwd, Some(&nightly)),
        ChiefHome::resolve_for(None, |_| None, user, cwd, Some(&dev)),
        ChiefHome::resolve_for(None, isolated, user, cwd, Some(&nightly)),
        ChiefHome::resolve_for(Some(Path::new("/tmp/c")), |_| None, user, cwd, Some(&nightly)),
    ];
    for home in homes {
        let env = env_of(&home);
        let own_home = home.root.join("acpmux").display().to_string();
        assert_eq!(env["ACPMUX_HOME"].as_deref(), Some(own_home.as_str()), "{home:?}");
        assert_eq!(env["OPTCHAT_ACPMUX_SUPERVISED"], None, "{home:?}");
    }
}

#[test]
fn the_acpmux_socket_follows_acpmux_length_rule() {
    use super::home::ChiefHome;
    let short = ChiefHome { root: "/h/c".into(), isolated: true, app_acpmux: None };
    assert_eq!(short.acpmux_socket(501), std::path::PathBuf::from("/h/c/acpmux/acpmux.sock"));
    let long = ChiefHome {
        root: format!("/{}", "x".repeat(100)).into(),
        isolated: true,
        app_acpmux: None,
    };
    let socket = long.acpmux_socket(501).to_string_lossy().into_owned();
    assert!(socket.starts_with("/tmp/acpmux-501/") && socket.ends_with(".sock"), "{socket}");
}

#[test]
fn engine_and_stop_are_one_call_each() {
    use super::control::{Control, engine_line};
    let parsed = parse_args(&strings(&["engine", "--model", "m", "--effort=high"])).unwrap();
    assert_eq!(
        parsed.control,
        Some(Control::Engine(vec![("model".into(), "m".into()), ("effort".into(), "high".into())]))
    );
    assert_eq!(parse_args(&strings(&["stop"])).unwrap().control, Some(Control::Stop(None)));
    let homed = parse_args(&strings(&["--chief-home", "/tmp/h", "engine"])).unwrap();
    assert_eq!(homed.control, Some(Control::Engine(vec![])), "a global flag may come first");
    assert!(parse_args(&strings(&["--model", "m"])).is_err(), "--model goes with engine");
    let report = json!({"engine": {"harness": "claude", "model": "", "effort": "high"}});
    assert_eq!(engine_line(&report), "claude · default · high");
    // An unset model names what the default runs, as the pickers do.
    let resolved = json!({"engine": {"harness": "claude", "model": null, "effort": "medium"},
        "offered": {"models": [{"id": "default", "name": "Default", "resolvedModel": "claude-opus-5-5"}]}});
    assert_eq!(engine_line(&resolved), "claude · claude-opus-5-5 · medium");
    let chosen = json!({"engine": {"harness": "claude", "model": "claude-sonnet-5-5", "effort": "high"},
        "offered": {"models": [{"id": "default", "name": "Default", "resolvedModel": "claude-opus-5-5"}]}});
    assert_eq!(engine_line(&chosen), "claude · claude-sonnet-5-5 · high", "a chosen model wins");
}

#[test]
fn a_dropped_typing_off_is_recovered_from_the_snapshot_after_a_gap() {
    let mut watch = TurnWatch::new(10);
    watch.on(&cursor(10));
    watch.on(&typing(true));
    watch.on(&UiEvent::Message(message(11, "agent_mux", "answer", "turn:optchat:10")));
    // The stream ended with a gap; the typing-off was lost. The reopened
    // stream's snapshot shows the Chief read the message and types no more.
    let summary = json!({"id": CONV, "participants": [], "read_cursors": {"agent_mux": 11}});
    let messages =
        vec![message(10, "user_local", "q", "k"), message(11, "agent_mux", "answer", "t")];
    watch.on(&UiEvent::Snapshot {
        summary: summary.clone(),
        messages: messages.clone(),
        typing: vec![],
    });
    assert!(watch.done, "the turn ended while the stream was down");
    assert_eq!(watch.replies.len(), 1, "a reply is printed once");

    // Still typing in the snapshot: wait for the live typing-off.
    let mut busy = TurnWatch::new(10);
    busy.on(&cursor(10));
    busy.on(&UiEvent::Snapshot { summary, messages, typing: vec!["agent_mux".into()] });
    assert!(!busy.done);
    assert_eq!(busy.replies.len(), 1, "a reply posted during the gap is kept");
    busy.on(&typing(false));
    assert!(busy.done);
}

#[test]
fn a_reply_posted_after_the_typing_off_still_ends_the_turn() {
    // The owner's agent rate limit can hold the brain's reply in its outbox
    // until after the turn's typing-off (seen live): the turn ends with the
    // reply, not with the typing-off.
    let mut watch = TurnWatch::new(3);
    watch.on(&cursor(3));
    watch.on(&typing(true));
    watch.on(&typing(false));
    assert!(!watch.done, "no reply yet");
    assert!(
        watch.on(&UiEvent::Message(message(4, "agent_mux", "late", "turn:optchat:2"))).is_some()
    );
    assert!(watch.done);
}

#[test]
fn a_brain_gets_the_harness_logins_and_nothing_else() {
    use super::launch::brain_env_allowed;
    for name in [
        "HOME",
        "CLAUDE_CODE_OAUTH_TOKEN",
        "CODEX_HOME",
        "ANTHROPIC_BASE_URL",
        "LC_ALL",
        "MUX_HARNESS",
        "OPTCHAT_CHIEF_HARNESS",
    ] {
        assert!(brain_env_allowed(name), "{name}");
    }
    for name in ["AWS_SECRET_ACCESS_KEY", "GITHUB_TOKEN", "DYLD_INSERT_LIBRARIES", "PWD"] {
        assert!(!brain_env_allowed(name), "{name}");
    }
}

/// The cmux-next app reads the same vectors (ChiefHomeVectorTests.swift).
#[test]
fn the_cli_resolves_every_chief_home_vector_as_the_app_does() {
    use super::home::ChiefHome;
    use std::path::Path;
    let vectors: Value =
        serde_json::from_str(include_str!("../../../../../../schemas/chief-home/vectors.json"))
            .unwrap();
    let cases = vectors["cases"].as_array().unwrap();
    assert!(cases.len() >= 6);
    for case in cases {
        let mut env: Vec<(String, String)> = case["environment"]
            .as_object()
            .unwrap()
            .iter()
            .map(|(k, v)| (k.clone(), v.as_str().unwrap().to_owned()))
            .collect();
        if let Some(tag) = case["tag"].as_str() {
            env.push(("CMUX_TAG".into(), tag.into()));
        }
        let lookup = |key: &str| env.iter().find(|(k, _)| k == key).map(|(_, v)| v.clone());
        let user = Path::new(case["user_home"].as_str().unwrap());
        let home = ChiefHome::resolve(None, lookup, user, Path::new("/"));
        let name = case["name"].as_str().unwrap();
        assert_eq!(home.root.to_str().unwrap(), case["root"].as_str().unwrap(), "{name}");
        assert_eq!(home.session(), case["session"].as_str().unwrap(), "{name}");
        if let Some(isolated) = case["isolated"].as_bool() {
            assert_eq!(home.isolated, isolated, "{name}");
        }
    }
}

#[test]
fn a_message_steered_into_a_running_turn_ends_with_that_turn() {
    // The brain delivers a message into the running turn (between tool
    // calls): its read cursor passes the message while the Chief already
    // types, and that turn's one reply answers it (parity run 2026-10-09:
    // `cmux chief -p` waited its whole --timeout).
    let mut watch = TurnWatch::new(5);
    watch.on(&typing(true));
    watch.on(&cursor(5));
    assert!(watch.on(&UiEvent::Message(message(6, "agent_mux", "both answered", "t"))).is_some());
    watch.on(&typing(false));
    assert!(watch.done);
}

#[test]
fn stop_takes_a_subagent_and_engine_takes_speeds() {
    use super::control::{Control, engine_line};
    assert_eq!(
        parse_args(&strings(&["stop", "a3"])).unwrap().control,
        Some(Control::Stop(Some("a3".into())))
    );
    assert_eq!(parse_args(&strings(&["stop"])).unwrap().control, Some(Control::Stop(None)));
    let parsed = parse_args(&strings(&[
        "engine",
        "--speed",
        "fast",
        "--compactor-speed=default",
        "--compactor-harness",
        "claude-sr",
        "--compactor-model=claude-haiku-5-5",
        "--reactions-can-wake=false",
        "--classifier-model",
        "claude-haiku-5-5",
    ]))
    .unwrap();
    assert_eq!(
        parsed.control,
        Some(Control::Engine(vec![
            ("speed".into(), "fast".into()),
            ("compactor_speed".into(), "default".into()),
            ("compactor_harness".into(), "claude-sr".into()),
            ("compactor_model".into(), "claude-haiku-5-5".into()),
            ("reactions_can_wake".into(), "false".into()),
            ("classifier_model".into(), "claude-haiku-5-5".into())
        ]))
    );
    let report = json!({"engine": {"harness": "codex", "model": "gpt-6-sol", "effort": "high", "speed": "fast"}});
    assert_eq!(engine_line(&report), "codex · gpt-6-sol · high · fast");
}

#[test]
fn chief_usage_runs_the_chief_tool_on_every_chief_by_default() {
    use super::usage::{Invocation, invocation};
    let home = Path::new("/u/.cmux/chief/default");
    let tool = std::path::PathBuf::from("/app/bin/optchat-chief");
    let all =
        invocation(&strings(&["--since", "30d", "--by=model"]), home, tool.clone(), false).unwrap();
    assert_eq!(
        all,
        Invocation {
            tool: tool.clone(),
            args: strings(&[
                "usage",
                "--since",
                "30d",
                "--by",
                "model",
                "--mux-home",
                "/u/.cmux/chief/default",
                "--chiefs"
            ]),
        }
    );
    // One Chief: its directory under the home, as the daemon names it.
    let one = invocation(
        &strings(&["--chief", "agent_01M5A0X7FW3AGR73KR0D4BS6C3", "--json"]),
        home,
        tool.clone(),
        false,
    )
    .unwrap();
    assert_eq!(
        one.args,
        strings(&["usage", "--mux-home", "/u/.cmux/chief/default/c/0d4bs6c3", "--json"])
    );
    // The global --json asks the same.
    let json = invocation(&[], home, tool.clone(), true).unwrap();
    assert_eq!(json.args.last().map(String::as_str), Some("--json"));
    assert!(invocation(&strings(&["--nope"]), home, tool, false).is_err());
}

#[test]
fn chief_usage_finds_the_tool_beside_the_cli_then_on_path() {
    use super::usage::find_tool;
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let beside = dir.path().join("bin");
    std::fs::create_dir_all(&beside).unwrap();
    let tool = beside.join("optchat-chief");
    std::fs::write(&tool, "#!/bin/sh\n").unwrap();
    std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o755)).unwrap();
    let none = |_: &str| None::<String>;
    assert_eq!(find_tool(&none, Some(&beside)), Some(tool.clone()));
    let path = format!("/nonexistent:{}", beside.display());
    let on_path = |k: &str| (k == "PATH").then(|| path.clone());
    assert_eq!(find_tool(&on_path, Some(dir.path())), Some(tool));
    let named = |k: &str| (k == "CMUX_OPTCHAT_CHIEF").then(|| "/x/optchat-chief".to_owned());
    assert_eq!(find_tool(&named, None), Some("/x/optchat-chief".into()));
    assert_eq!(find_tool(&none, Some(dir.path())), None);
}

// ---- Scriptable verbs and Home features (plans/cmux-next/chief-tui.md) ----

#[test]
fn message_refs_take_seq_hash_seq_and_ids_with_a_part() {
    use super::script::{MessageRef, parse_ref};
    assert_eq!(parse_ref("#12").unwrap(), (MessageRef::Seq(12), None));
    assert_eq!(parse_ref("12").unwrap(), (MessageRef::Seq(12), None));
    assert_eq!(parse_ref("#12:1").unwrap(), (MessageRef::Seq(12), Some(1)));
    assert_eq!(parse_ref("msg_01ABC").unwrap(), (MessageRef::Id("msg_01ABC".into()), None));
    assert_eq!(parse_ref("msg_01ABC:2").unwrap(), (MessageRef::Id("msg_01ABC".into()), Some(2)));
    for bad in ["#0", "#x", "", "msg_", "conv_1"] {
        assert!(parse_ref(bad).is_err(), "{bad}");
    }
}

#[test]
fn reactions_are_tapbacks_by_name_and_emoji_otherwise() {
    use super::script::reaction_kind;
    assert_eq!(reaction_kind("like").unwrap(), json!({"tapback": "like"}));
    assert_eq!(reaction_kind("question").unwrap(), json!({"tapback": "question"}));
    assert_eq!(reaction_kind("🎉").unwrap(), json!({"emoji": "🎉"}));
    assert!(reaction_kind(" ").is_err());
}

#[test]
fn script_verbs_parse_their_flags_and_the_chat_target() {
    use super::script::{Author, parse};
    let request = parse(&strings(&[
        "send",
        "hello",
        "there",
        "--reply-to",
        "#3",
        "--attach",
        "a.png",
        "--attach=b.txt",
        "--wait",
        "--timeout",
        "0",
        "--chat",
        "conv_X",
        "--json",
    ]))
    .unwrap();
    assert_eq!(request.word, "send");
    assert_eq!(request.words, vec!["hello", "there"]);
    assert_eq!(request.reply_to.as_deref(), Some("#3"));
    assert_eq!(request.attach.len(), 2);
    assert!(request.wait && request.json);
    assert_eq!(request.timeout_secs, None, "--timeout 0 waits without a limit");
    assert_eq!(request.target.chat.as_deref(), Some("conv_X"));
    let waiting =
        parse(&strings(&["wait", "--after", "7", "--from", "me", "--text", "ok"])).unwrap();
    assert_eq!(
        (waiting.after, waiting.from, waiting.contains.as_deref()),
        (Some(7), Author::Me, Some("ok"))
    );
    assert_eq!(
        parse(&strings(&["wait", "--from", "agent_x"])).unwrap().from,
        Author::Id("agent_x".into())
    );
    assert!(parse(&strings(&["read", "--last", "many"])).is_err());
    assert!(parse(&strings(&["read", "--bogus"])).is_err());
    // --cloud-api implies --cloud; tailnet auth needs no token.
    let cloud = parse(&strings(&[
        "chats",
        "--cloud-api",
        "http://100.64.0.9:8080",
        "--cloud-auth",
        "tailscale",
    ]))
    .unwrap();
    let target = cloud.target.resolve().unwrap();
    assert!(target.cloud);
    assert_eq!(target.lease.unwrap().access_token, None);
    assert!(parse(&strings(&["chats", "--cloud-auth", "magic"])).is_err());
    // The chat takes the same target flags.
    assert_eq!(
        parse_args(&strings(&["--chat", "conv_Y"])).unwrap().target.chat.as_deref(),
        Some("conv_Y")
    );
}

#[test]
fn cloud_events_become_conversation_events_items() {
    use super::backend::cloud_item;
    let message = message(4, "agent_01CHIEF", "hi", "k4");
    let changed = json!({"event": "cloud-conversation-changed", "conversation": CONV, "rev": 5,
        "seq": 9, "transaction": "tx", "change": {"kind": "message", "message": message}});
    let item = cloud_item(&changed, CONV).unwrap();
    assert_eq!(adapt(&item, CONV), Some(UiEvent::Message(message.clone())));
    let updated = json!({"event": "cloud-conversation-changed", "conversation": CONV, "rev": 6,
        "change": {"kind": "message-updated", "message": message}});
    assert_eq!(
        adapt(&cloud_item(&updated, CONV).unwrap(), CONV),
        Some(UiEvent::Updated(message.clone()))
    );
    let cursor = json!({"event": "cloud-conversation-changed", "conversation": CONV, "rev": 7,
        "change": {"kind": "read-cursor", "participant": "agent_01CHIEF", "seq": 4}});
    assert_eq!(
        adapt(&cloud_item(&cursor, CONV).unwrap(), CONV),
        Some(UiEvent::Cursor { participant: "agent_01CHIEF".into(), seq: 4 })
    );
    let typing = json!({"event": "cloud-conversation-typing", "conversation": CONV,
        "participant": "agent_01CHIEF", "on": true});
    assert_eq!(
        adapt(&cloud_item(&typing, CONV).unwrap(), CONV),
        Some(UiEvent::Typing { participant: "agent_01CHIEF".into(), on: true })
    );
    let resynced = json!({"event": "cloud-conversation-resynced", "conversation": CONV,
        "summary": {"id": CONV, "title": "Chief"}, "messages": [message]});
    assert!(matches!(
        adapt(&cloud_item(&resynced, CONV).unwrap(), CONV),
        Some(UiEvent::Snapshot { .. })
    ));
    // Another conversation's events and other events are not this chat's.
    assert_eq!(cloud_item(&changed, "conv_other"), None);
    assert_eq!(
        cloud_item(&json!({"event": "cloud-inbox-reset", "conversation": CONV}), CONV),
        None
    );
}

#[test]
fn a_chats_chief_is_agent_mux_else_its_agent_participant() {
    use super::backend::chief_of;
    let person = json!({"id": "user_local", "kind": "human", "display_name": "Me"});
    let mux = json!({"id": "agent_mux", "kind": "agent", "display_name": "mux"});
    let other = json!({"id": "agent_01OTHER", "kind": "agent", "display_name": "Ops"});
    assert_eq!(chief_of(&json!({"participants": [person, other, mux]})), "agent_mux");
    assert_eq!(chief_of(&json!({"participants": [person, other]})), "agent_01OTHER");
    assert_eq!(chief_of(&json!({"participants": [person]})), "agent_mux");
    assert_eq!(chief_of(&json!({"inbox": {"dm_peer": "agent_01CLOUD"}})), "agent_01CLOUD");
}

#[test]
fn wait_matches_the_author_seq_and_text() {
    use super::script::{Author, wait_matches};
    let reply = message(5, "agent_01OTHER", "done: 3 files", "k5");
    let mine = message(6, "user_local", "thanks", "k6");
    assert!(wait_matches(&reply, 4, &Author::Chief, "agent_01OTHER", None));
    assert!(!wait_matches(&reply, 5, &Author::Chief, "agent_01OTHER", None), "seq must be after");
    assert!(!wait_matches(&reply, 4, &Author::Chief, "agent_mux", None), "another Chief");
    assert!(wait_matches(&reply, 4, &Author::Anyone, "agent_mux", Some("3 files")));
    assert!(!wait_matches(&reply, 4, &Author::Anyone, "agent_mux", Some("4 files")));
    assert!(wait_matches(&mine, 4, &Author::Me, "agent_mux", None));
    assert!(!wait_matches(&mine, 4, &Author::Anyone, "agent_mux", None));
    assert!(wait_matches(&mine, 4, &Author::Id("user_local".into()), "agent_mux", None));
}

#[test]
fn the_chat_shows_seq_replies_and_reactions() {
    let mut chat = Chat { width: 60, ..Chat::default() };
    let first = message(3, "agent_mux", "the plan", "k3");
    let lines: Vec<String> = chat.message(&first).into_iter().map(|(_, l)| l).collect();
    assert!(lines[1].ends_with("#3"), "{lines:?}");
    let mut reply = message(4, "user_local", "ok", "k4");
    reply["reply_to"] = json!({"message_id": "msg_3", "part_index": 0});
    reply["reactions"] = json!([
        {"author": "agent_mux", "part_index": 0, "kind": {"tapback": "like"}, "at": "x"},
        {"author": "user_2", "part_index": 0, "kind": {"tapback": "like"}, "at": "x"},
        {"author": "user_2", "part_index": 0, "kind": {"emoji": "🎉"}, "at": "x"}]);
    let lines: Vec<String> = chat.message(&reply).into_iter().map(|(_, l)| l).collect();
    assert!(lines.iter().any(|l| l.trim() == "↳ #3"), "{lines:?}");
    assert_eq!(lines.last().unwrap().trim(), "👍 2 · 🎉 1");
    // A reaction to a message shown earlier is a note line (scrollback is not redrawn).
    let mut reacted = first.clone();
    reacted["reactions"] =
        json!([{"author": "user_local", "part_index": 0, "kind": {"tapback": "love"}, "at": "x"}]);
    let (lines, gap) = chat.apply(&UiEvent::Updated(reacted));
    assert_eq!(gap, None);
    assert!(lines[0].1.contains("#3 ♥ 1"), "{lines:?}");
}

#[test]
fn turn_watch_follows_the_chats_own_chief() {
    let other = "agent_01OTHER";
    let mut watch = TurnWatch::new(1).of_chief(other);
    // agent_mux typing in a group chat is not this chat's Chief.
    watch.on(&UiEvent::Cursor { participant: "agent_mux".into(), seq: 1 });
    assert!(!watch.read);
    watch.on(&UiEvent::Cursor { participant: other.into(), seq: 1 });
    watch.on(&UiEvent::Typing { participant: other.into(), on: true });
    watch.on(&UiEvent::Message(message(2, other, "hi", "k2")));
    watch.on(&UiEvent::Typing { participant: other.into(), on: false });
    assert!(watch.done);
    assert_eq!(watch.replies.len(), 1);
}

#[test]
fn chat_rows_name_the_chief_and_unread() {
    use super::script::{chat_row, chat_row_text};
    let summary = json!({"id": CONV, "title": "Chief", "last_seq": 9,
        "read_cursors": {"user_local": 6},
        "participants": [{"id": "agent_mux", "kind": "agent", "display_name": "mux"}]});
    let row = chat_row(&summary, true);
    assert_eq!(row["unread"], 3);
    assert_eq!(row["chief"], "agent_mux");
    let line = chat_row_text(1, &row);
    assert!(line.starts_with("*  1  "), "{line}");
    assert!(line.contains("#9  unread 3"), "{line}");
}

/// `cmux chief primary CHIEF` runs the app's `home primary-chief` with the Chief (the same path as
/// Chief Settings' Primary row and the `/primary` text); no Chief, or two, is a usage error.
#[test]
fn chief_primary_runs_the_home_action_with_the_chief() {
    use super::primary::{ACTION, action_args};
    assert_eq!(ACTION, "home primary-chief");
    assert_eq!(action_args(&strings(&["muse"])), Ok(Some(strings(&["--chief", "muse"]))));
    assert_eq!(
        action_args(&strings(&["agent_7J78"])),
        Ok(Some(strings(&["--chief", "agent_7J78"])))
    );
    assert_eq!(action_args(&strings(&["--help"])), Ok(None));
    assert!(action_args(&strings(&[])).is_err());
    assert!(action_args(&strings(&["muse", "codex"])).is_err());
    assert!(action_args(&strings(&["--force"])).is_err());
}

#[test]
fn runs_plain_text_makes_agent_terminal_controls_inert() {
    use super::script::{run_row_text, step_line};
    let osc52 = "\u{1b}]52;c;cHduZWQ=\u{7}";
    let clear = "\u{1b}[2J";
    let step = serde_json::json!({"kind": "talk", "status": "done",
                                  "text": format!("hi{osc52}{clear}\u{9b}31m there\nsecond")});
    let line = step_line(&step);
    assert!(!line.chars().any(|c| c.is_control()), "{line:?}");
    assert!(line.contains("hi") && line.contains("there") && !line.contains("second"), "{line:?}");
    let run =
        serde_json::json!({"id": "turn:1", "status": "done", "title": format!("t{clear}{osc52}")});
    let row = run_row_text(&run);
    assert!(!row.chars().any(|c| c.is_control()), "{row:?}");
    assert!(row.starts_with("turn:1  done"), "{row:?}");
}

#[test]
fn runs_steps_updated_between_pages_keep_the_newest_copy_once() {
    use super::script::merge_steps;
    let mut steps = Vec::new();
    merge_steps(
        &mut steps,
        vec![
            serde_json::json!({"id": "tool:1", "rev": 1, "status": "running"}),
            serde_json::json!({"id": "talk:1", "rev": 2}),
        ],
        "rev",
    );
    // The next page: tool:1 was updated (newer rev), and an older copy of
    // talk:1 must not replace the newer one.
    merge_steps(
        &mut steps,
        vec![
            serde_json::json!({"id": "tool:1", "rev": 3, "status": "done"}),
            serde_json::json!({"id": "talk:1", "rev": 1}),
            serde_json::json!({"id": "talk:2", "rev": 4}),
        ],
        "rev",
    );
    let ids: Vec<&str> = steps.iter().map(|s| s["id"].as_str().unwrap()).collect();
    assert_eq!(ids, ["tool:1", "talk:1", "talk:2"]);
    assert_eq!(steps[0]["status"], "done");
    assert_eq!(steps[1]["rev"], 2);
}

#[test]
fn an_overflow_receipt_links_only_a_person_to_the_correct_batch() {
    let mut batch = message(11, "agent_mux", "our answer", "turn:optchat:10");
    batch["answers"] =
        json!((1..=cmux_conversation::MAX_ANSWERS).map(|i| format!("m{i}")).collect::<Vec<_>>());
    let mut unrelated = batch.clone();
    unrelated["client_msg_id"] = json!("turn:optchat:another");
    unrelated["seq"] = json!(12);
    unrelated["parts"][0]["text"] = json!("other batch");
    let mut receipt = message(13, "agent_mux", "", "chief-receipt-af080daa7944b896-0");
    receipt["parts"] =
        json!([{"type":"work","session":"chief-receipt-af080daa7944b896","status":"done"}]);
    receipt["answers"] = json!(["m0"]);
    receipt["answers_pending"] = json!(["m0"]);
    for exact in [true, false] {
        let mut watch = TurnWatch::new(10).answering("m0", true, None);
        watch.exact_reply = exact;
        watch.on(&cursor(10));
        watch.on(&typing(true));
        for msg in [&batch, &unrelated, &receipt, &receipt] {
            watch.on(&UiEvent::Message(msg.clone()));
        }
        watch.on(&typing(false));
        assert!(!watch.done);
        assert_eq!(watch.replies.len(), 1);
        assert_eq!(watch.replies[0], if exact { receipt.clone() } else { batch.clone() });
        let mut final_answer = message(14, "agent_mux", "final", "turn:optchat:last");
        final_answer["answers"] = json!(["m0"]);
        watch.on(&UiEvent::Message(final_answer));
        assert!(watch.done);
    }
}

#[test]
fn a_stale_overflow_receipt_cannot_claim_an_unrelated_reply() {
    let mut watch = TurnWatch::new(10).answering("m0", true, None);
    let mut other = message(11, "agent_mux", "foreign", "turn:optchat:10");
    other["answers"] = json!(["m1"]);
    let mut receipt = message(12, "agent_mux", "", "chief-receipt-af080daa7944b896-0");
    receipt["parts"] =
        json!([{"type":"work","session":"chief-receipt-af080daa7944b896","status":"done"}]);
    receipt["answers"] = json!(["m0"]);
    watch.on(&UiEvent::Snapshot {
        summary: json!({}),
        messages: vec![other, receipt.clone()],
        typing: vec![],
    });
    assert!(watch.done);
    assert_eq!(watch.replies, vec![receipt]);
}

#[test]
fn an_exact_wait_without_its_reply_cannot_complete_on_an_unrelated_typing_stop() {
    let mut watch = TurnWatch::new(10).answering("m0", true, None);
    watch.exact_reply = true;
    watch.on(&cursor(10));
    watch.on(&typing(true));
    watch.on(&UiEvent::Message(message(11, "agent_mux", "owner only", "turn:optchat:8")));
    watch.on(&typing(false));
    assert!(!watch.ended && !watch.done && watch.replies.is_empty());
    let mut own = message(12, "agent_mux", "answer", "turn:optchat:9");
    own["answers"] = json!(["m0"]);
    watch.on(&UiEvent::Message(own.clone()));
    assert!(watch.done);
    assert_eq!(watch.replies, [own]);
}

#[test]
fn an_agents_shared_pending_receipt_never_prints_home_text_or_hides_its_own_final_reply() {
    use cmux_conversation::agent_sender::AgentSender;
    let agent = AgentSender::new("Basil", Some("question"), None).unwrap();
    let mut watch = TurnWatch::new(10).answering("m0", true, Some(&agent));
    watch.on(&cursor(10));
    watch.on(&typing(true));
    let mut shared = message(11, "agent_mux", "home text", "turn:optchat:10");
    shared["answers"] = json!(["m0", "owner"]);
    shared["answers_pending"] = json!(["m0"]);
    assert!(watch.on(&UiEvent::Message(shared)).is_none());
    watch.on(&typing(false));
    assert!(!watch.done && watch.replies.is_empty());
    let mut mine = message(12, "agent_mux", "for Basil", "turn:optchat:11");
    mine["answers"] = json!(["m0"]);
    assert_eq!(watch.on(&UiEvent::Message(mine.clone())), Some(mine.clone()));
    assert!(watch.done);
    assert_eq!(watch.replies, [mine]);
}

#[test]
fn a_gap_after_the_direct_reply_cannot_reopen_a_mixed_pending_receipt() {
    use cmux_conversation::agent_sender::AgentSender;
    let agent = AgentSender::new("Basil", Some("question"), None).unwrap();
    let mut watch = TurnWatch::new(10).answering("m0", true, Some(&agent));
    watch.on(&cursor(10));
    watch.on(&typing(true));
    let mut shared = message(11, "agent_mux", "home text", "turn:optchat:10");
    shared["answers"] = json!(["m0", "owner"]);
    shared["answers_pending"] = json!(["m0"]);
    assert!(watch.on(&UiEvent::Message(shared.clone())).is_none());
    assert!(!watch.done && watch.replies.is_empty());
    let mut mine = message(12, "agent_mux", "for Basil", "turn:optchat:11");
    mine["answers"] = json!(["m0"]);
    assert_eq!(watch.on(&UiEvent::Message(mine.clone())), Some(mine.clone()));
    assert!(!watch.done);
    watch.on(&UiEvent::Snapshot {
        summary: json!({"read_cursors":{"agent_mux":10}}),
        messages: vec![shared, mine.clone()],
        typing: vec![],
    });
    assert!(watch.done);
    assert_eq!(watch.replies, [mine]);
}

#[test]
fn a_named_reply_during_a_gap_waits_for_typing_even_with_a_lagging_cursor() {
    use cmux_conversation::agent_sender::AgentSender;
    let agent = AgentSender::new("Basil", Some("question"), None).unwrap();
    let mut watch = TurnWatch::new(10).answering("m0", true, Some(&agent));
    let mut first = message(11, "agent_mux", "partial", "turn:optchat:10");
    first["answers"] = json!(["m0"]);
    watch.on(&UiEvent::Snapshot {
        summary: json!({"read_cursors":{"agent_mux":9}}),
        messages: vec![first.clone()],
        typing: vec!["agent_mux".to_owned()],
    });
    assert!(!watch.done);
    let mut last = message(12, "agent_mux", "ready", "turn:optchat:11");
    last["answers"] = json!(["m0"]);
    watch.on(&UiEvent::Message(last.clone()));
    watch.on(&typing(false));
    assert!(watch.done);
    assert_eq!(watch.replies, [first, last]);
}
