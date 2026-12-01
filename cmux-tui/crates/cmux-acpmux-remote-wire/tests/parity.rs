//! The wire's behavior as `RemoteAcpmuxWire.swift` and CloudAgentChatTests expect it: what a page
//! frame is answered with, which daemon call it asks for, and what is refused.

use cmux_acpmux_remote_wire::wire::{Config, Effect, Event, Failure, Wire};
use serde_json::{Value, json};

fn attached(read_only: bool) -> Wire {
    Wire::new(Config { session: Some("s1".into()), read_only, ..Config::default() })
}

fn frames(fx: &[Effect]) -> Vec<Value> {
    fx.iter()
        .filter_map(|e| match e {
            Effect::Emit { frame } => serde_json::from_str(frame).ok(),
            _ => None,
        })
        .collect()
}

fn call(fx: &[Effect]) -> (u64, &'static str, Value) {
    fx.iter()
        .find_map(|e| match e {
            Effect::Call { task, verb, args } => Some((*task, *verb, args.clone())),
            _ => None,
        })
        .expect("a call effect")
}

fn code(frame: &Value) -> &str {
    frame["error"]["data"]["code"].as_str().unwrap_or("")
}

#[test]
fn unknown_method_is_unsupported() {
    let mut w = attached(false);
    let step = w.frame(r#"{"jsonrpc":"2.0","id":1,"method":"fs/read_text_file","params":{}}"#);
    assert!(step.accepted);
    assert_eq!(code(&frames(&step.effects)[0]), "remote.unsupported");
}

#[test]
fn garbage_frame_is_not_accepted() {
    let mut w = attached(false);
    assert!(!w.frame("nope").accepted);
    assert!(!w.frame("[1]").accepted);
}

#[test]
fn initialize_names_remote_origin_and_btw() {
    let mut w = attached(false);
    let step = w.frame(r#"{"id":1,"method":"initialize","params":{}}"#);
    let (task, _, _) = match &step.effects[0] {
        Effect::Probe { task, .. } => (*task, "", Value::Null),
        other => panic!("{other:?}"),
    };
    let fx = w.done(task, Ok(r#"{"owned":false,"login":true,"side":true}"#.into()));
    let f = &frames(&fx)[0];
    let acpmux = &f["result"]["_meta"]["acpmux"];
    assert_eq!(acpmux["origin"], "remote");
    assert_eq!(acpmux["features"], json!(["agent_login", "btw_inline", "side_chat"]));
}

#[test]
fn prompt_is_accepted_then_replied() {
    let mut w = attached(false);
    let step = w.frame(
        r#"{"id":7,"method":"session/prompt","params":{"sessionId":"s1","prompt":[{"type":"text","text":"hi"}],"_meta":{"acpmux":{"promptId":"p1"}}}}"#,
    );
    let (task, verb, args) = call(&step.effects);
    assert_eq!(verb, "prompt");
    assert_eq!(args["id"], "p1");
    assert_eq!(args["steer"], false);
    let fx = w.done(task, Ok(r#"{"turn_id":"t1","queued":false}"#.into()));
    let out = frames(&fx);
    assert_eq!(out[0]["method"], "_acpmux/prompt_accepted");
    assert_eq!(out[0]["params"]["turnId"], "t1");
    assert_eq!(out[1]["id"], 7);
    assert_eq!(out[1]["result"]["_meta"]["acpmux"]["turnId"], "t1");
}

#[test]
fn prompt_for_another_session_is_refused() {
    let mut w = attached(false);
    let step = w.frame(r#"{"id":1,"method":"session/prompt","params":{"sessionId":"other","prompt":[{"type":"text","text":"x"}]}}"#);
    assert_eq!(code(&frames(&step.effects)[0]), "remote.unsupported");
}

#[test]
fn read_only_refuses_writes() {
    let mut w = attached(true);
    for method in
        ["session/cancel", "session/prompt", "_acpmux/context", "_acpmux/permission_respond"]
    {
        let step =
            w.frame(&format!(r#"{{"id":1,"method":"{method}","params":{{"sessionId":"s1"}}}}"#));
        assert_eq!(code(&frames(&step.effects)[0]), "agent_session.read_only", "{method}");
    }
}

#[test]
fn picks_reach_the_daemon_in_order() {
    let mut w = attached(false);
    let a = w.frame(
        r#"{"id":1,"method":"session/set_model","params":{"sessionId":"s1","modelId":"m1"}}"#,
    );
    let b = w.frame(
        r#"{"id":2,"method":"session/set_mode","params":{"sessionId":"s1","modeId":"plan"}}"#,
    );
    let (ta, va, _) = call(&a.effects);
    assert_eq!(va, "set_model");
    assert!(b.effects.is_empty(), "the second pick waits");
    let fx = w.done(ta, Ok("{}".into()));
    assert_eq!(frames(&fx)[0]["id"], 1);
    assert_eq!(call(&fx).1, "set_mode");
}

#[test]
fn failure_becomes_a_coded_error() {
    let mut w = attached(false);
    let step = w.frame(r#"{"id":3,"method":"_acpmux/context","params":{"sessionId":"s1"}}"#);
    let (task, _, _) = call(&step.effects);
    let fx = w.done(
        task,
        Err(Failure {
            code: "agent_session.gone".into(),
            message: "gone".into(),
            ..Failure::default()
        }),
    );
    assert_eq!(code(&frames(&fx)[0]), "agent_session.gone");
}

#[test]
fn events_forward_as_notifications_and_close_ends_once() {
    let mut w = attached(false);
    let fx = w.event(Event::Record { data: r#"{"seq":1}"#.into() });
    assert_eq!(frames(&fx)[0]["method"], "_acpmux/event");
    let fx = w.event(Event::Closed { reason: "bye".into() });
    assert!(matches!(fx[0], Effect::CloseClient));
    assert!(matches!(fx[1], Effect::ClosePage { code: 1012, .. }));
    assert!(w.event(Event::Closed { reason: "again".into() }).is_empty());
    assert!(w.cancel().is_empty());
}

#[test]
fn events_page_sets_more() {
    let mut w = attached(false);
    let step = w.frame(
        r#"{"id":4,"method":"_acpmux/events","params":{"sessionId":"s1","afterSeq":3,"limit":10}}"#,
    );
    let (task, verb, args) = call(&step.effects);
    assert_eq!(verb, "events");
    assert_eq!(args["page"], json!({"after_seq": 3, "limit": 10}));
    let fx = w.done(task, Ok(r#"{"records":[],"hasMore":true}"#.into()));
    assert_eq!(frames(&fx)[0]["result"]["more"], true);
}

#[test]
fn image_load_wants_an_image_path() {
    let mut w = attached(false);
    let bad = w.frame(r#"{"id":1,"method":"image.load","params":{"src":"/etc/passwd"}}"#);
    assert_eq!(code(&frames(&bad.effects)[0]), "remote.unsupported");
    let ok =
        w.frame(r#"{"id":2,"method":"image.load","params":{"src":"file:///tmp/a%20b.PNG#x"}}"#);
    let (_, verb, args) = call(&ok.effects);
    assert_eq!(verb, "media");
    assert_eq!(args["path"], "/tmp/a b.PNG");
}

#[test]
fn new_chat_starts_once_and_then_has_a_session() {
    let mut w = Wire::new(Config { start: true, ..Config::default() });
    let step = w.frame(r#"{"id":1,"method":"session/new","params":{"cwd":"/work","_meta":{"acpmux":{"harness":"claude"}}}}"#);
    let Effect::Start { task, cwd, harness, .. } = &step.effects[0] else { panic!() };
    assert_eq!((cwd.as_deref(), harness.as_deref()), (Some("/work"), Some("claude")));
    let again = w.frame(r#"{"id":2,"method":"session/new","params":{}}"#);
    assert_eq!(code(&frames(&again.effects)[0]), "remote.unsupported");
    let fx = w.done(*task, Ok(r#"{"session":"abc"}"#.into()));
    assert_eq!(frames(&fx)[0]["result"]["sessionId"], "abc");
}

#[test]
fn a_newer_daemons_event_kind_is_skipped() {
    let mut w = attached(false);
    let event: Event = serde_json::from_str(r#"{"kind":"future_thing","data":"{}"}"#)
        .expect("an unknown kind still parses");
    assert!(w.event(event).is_empty());
    let fx = w.event(Event::Closed { reason: "bye".into() });
    assert!(matches!(fx[0], Effect::CloseClient));
}

fn hosted(cfg: Config) -> Wire {
    Wire::new(Config {
        session: Some("s1".into()),
        host: Some("mac-a".into()),
        notes_chat: true,
        ..cfg
    })
}

#[test]
fn known_capabilities_answer_initialize_without_a_probe() {
    let mut w = hosted(Config {
        known_capabilities: true,
        serves_login: true,
        serves_side: true,
        serves_fork: true,
        ..Config::default()
    });
    let step = w.frame(r#"{"id":1,"method":"initialize","params":{}}"#);
    assert!(!step.effects.iter().any(|e| matches!(e, Effect::Probe { .. })));
    let acpmux = &frames(&step.effects)[0]["result"]["_meta"]["acpmux"];
    assert_eq!(acpmux["operations"], json!(["acp.session.fork"]));
    assert_eq!(acpmux["features"], json!(["agent_login", "btw_inline", "side_chat"]));
}

#[test]
fn probe_asks_fork_and_lists_it() {
    let mut w = attached(false);
    let step = w.frame(r#"{"id":1,"method":"initialize","params":{}}"#);
    let task = match &step.effects[0] {
        Effect::Probe { task, fork: true, side: true, .. } => *task,
        other => panic!("{other:?}"),
    };
    let fx = w.done(task, Ok(r#"{"owned":false,"fork":true}"#.into()));
    let acpmux = &frames(&fx)[0]["result"]["_meta"]["acpmux"];
    assert_eq!(acpmux["operations"], json!(["acp.session.fork"]));
}

#[test]
fn fork_calls_through_seq_then_notes_the_child() {
    let mut w = hosted(Config { links_alias: Some("daemon-b".into()), ..Config::default() });
    let step = w.frame(
        r#"{"id":4,"method":"acp.session.fork","params":{"sessionId":"s1","throughSeq":12}}"#,
    );
    let (task, verb, args) = call(&step.effects);
    assert_eq!(verb, "fork");
    assert_eq!(args["through_seq"], 12);
    let fx = w.done(task, Ok(r#"{"sessionId":"f1"}"#.into()));
    assert_eq!(
        fx[0],
        Effect::NoteSide {
            side: "f1".into(),
            parent: "s1".into(),
            hosts: vec![Some("mac-a".into()), Some("daemon-b".into())],
        }
    );
    assert_eq!(frames(&fx)[0]["result"]["sessionId"], "f1");
}

#[test]
fn fork_refuses_other_chats_harnesses_and_empty_answers() {
    let mut w = attached(false);
    for params in [
        r#"{"sessionId":"s2","throughSeq":1}"#,
        r#"{"sessionId":"s1","throughSeq":1,"harness":"codex"}"#,
        r#"{"sessionId":"s1","throughSeq":1,"prompt":"hi"}"#,
    ] {
        let frame = format!(r#"{{"id":1,"method":"acp.session.fork","params":{params}}}"#);
        let fx = w.frame(&frame).effects;
        assert_eq!(code(&frames(&fx)[0]), "remote.unsupported", "{params}");
    }
    let step = w.frame(
        r#"{"id":2,"method":"acp.session.fork","params":{"sessionId":"s1","throughSeq":1}}"#,
    );
    let (task, _, _) = call(&step.effects);
    let fx = w.done(task, Ok("{}".into()));
    assert_eq!(code(&frames(&fx)[0]), "agent_session.refused");
    let mut ro = attached(true);
    let fx = ro.frame(
        r#"{"id":3,"method":"acp.session.fork","params":{"sessionId":"s1","throughSeq":1}}"#,
    );
    assert_ne!(code(&frames(&fx.effects)[0]), "");
}

#[test]
fn attach_and_own_change_note_the_chat_names() {
    let mut w = hosted(Config::default());
    let step = w.frame(r#"{"id":1,"method":"_acpmux/attach","params":{"sessionId":"s1"}}"#);
    let (task, verb, _) = call(&step.effects);
    assert_eq!(verb, "attach");
    let long = "x".repeat(5000);
    let summary = json!({"sessionId":"s1","title":long,"indicator":"🙂","icon":"bytes",
        "formerNames":["a","b","c","d","e","f","g","h","i","j"]});
    let fx = w.done(task, Ok(json!({"session": summary, "records": []}).to_string()));
    let noted = fx.iter().find_map(|e| match e {
        Effect::NoteChat { summary, alias, .. } => Some((summary.clone(), alias.clone())),
        _ => None,
    });
    let (names, alias) = noted.expect("a note_chat effect");
    assert_eq!(alias, None);
    assert_eq!(names["title"].as_str().unwrap().chars().count(), 4096);
    assert!(names.get("icon").is_none());
    assert_eq!(names["formerNames"].as_array().unwrap().len(), 8);
    let changed = json!({"sessionId":"s1","session":{"sessionId":"other","title":"T"}}).to_string();
    let fx = w.event(Event::Changed { data: changed });
    let names = fx.iter().find_map(|e| match e {
        Effect::NoteChat { summary, .. } => Some(summary.clone()),
        _ => None,
    });
    assert_eq!(names.expect("noted")["sessionId"], "s1");
}

#[test]
fn read_only_views_never_note_chat_names() {
    let mut w = hosted(Config { read_only: true, ..Config::default() });
    let changed = json!({"sessionId":"s1","session":{"title":"T"}}).to_string();
    let fx = w.event(Event::Changed { data: changed });
    assert!(!fx.iter().any(|e| matches!(e, Effect::NoteChat { .. })));
}

#[test]
fn claude_sign_in_finish_is_told_before_the_reply() {
    let mut w = hosted(Config { serves_login: true, ..Config::default() });
    let step = w.frame(
        r#"{"id":5,"method":"_acpmux/agent_login/finish","params":{"sessionId":"s1","loginId":"l1","code":"abc"}}"#,
    );
    let (task, verb, _) = call(&step.effects);
    assert_eq!(verb, "login");
    let fx = w.done(task, Ok(r#"{"agent":"claude","signedIn":true}"#.into()));
    assert_eq!(fx[0], Effect::ClaudeSignedIn);
    assert_eq!(frames(&fx)[0]["id"], 5);
}

fn noting() -> Wire {
    Wire::new(Config {
        session: Some("s1".into()),
        host: Some("h".into()),
        links_alias: Some("registry:1".into()),
        notes_chat: true,
        ..Config::default()
    })
}

#[test]
fn fork_through_a_turn_notes_the_child_then_answers() {
    let mut w = noting();
    let step = w.frame(
        r#"{"id":4,"method":"acp.session.fork","params":{"sessionId":"s1","throughSeq":7}}"#,
    );
    let (task, verb, args) = call(&step.effects);
    assert_eq!((verb, args), ("fork", json!({"through_seq": 7})));
    let fx = w.done(task, Ok(r#"{"sessionId":"f1"}"#.into()));
    assert_eq!(
        fx[0],
        Effect::NoteSide {
            side: "f1".into(),
            parent: "s1".into(),
            hosts: vec![Some("h".into()), Some("registry:1".into())]
        }
    );
    assert_eq!(frames(&fx)[0]["result"], json!({"sessionId": "f1"}));
    let step =
        w.frame(r#"{"id":5,"method":"acp.session.fork","params":{"sessionId":"s1","live":true}}"#);
    let (task, _, args) = call(&step.effects);
    assert_eq!(args, json!({"through_seq": null}));
    assert_eq!(code(&frames(&w.done(task, Ok("{}".into())))[0]), "agent_session.refused");
}

#[test]
fn fork_refuses_other_shapes_and_read_only() {
    let mut w = noting();
    for params in [
        r#"{"sessionId":"s1","throughSeq":7,"model":"m"}"#,
        r#"{"sessionId":"s1","throughSeq":7,"prompt":"hi"}"#,
        r#"{"sessionId":"s1","throughSeq":7,"live":true}"#,
        r#"{"sessionId":"s2","throughSeq":7}"#,
    ] {
        let frame = format!(r#"{{"id":1,"method":"acp.session.fork","params":{params}}}"#);
        assert_eq!(code(&frames(&w.frame(&frame).effects)[0]), "remote.unsupported", "{params}");
    }
    let mut r = attached(true);
    let fx =
        r.frame(r#"{"id":1,"method":"acp.session.fork","params":{"sessionId":"s1","live":true}}"#);
    assert_eq!(code(&frames(&fx.effects)[0]), "agent_session.read_only");
}

#[test]
fn initialize_lists_fork_where_served() {
    let mut w = Wire::new(Config { serves_fork: true, ..Config::default() });
    let f = &frames(&w.frame(r#"{"id":1,"method":"initialize"}"#).effects)[0];
    assert_eq!(f["result"]["_meta"]["acpmux"]["operations"], json!(["acp.session.fork"]));
    let mut a = attached(false);
    let step = a.frame(r#"{"id":1,"method":"initialize"}"#);
    let Effect::Probe { task, fork: true, .. } = step.effects[0] else { panic!() };
    let f = &frames(&a.done(task, Ok(r#"{"fork":false}"#.into())))[0];
    assert!(f["result"]["_meta"]["acpmux"].get("operations").is_none());
}

#[test]
fn attach_and_change_note_the_chat_and_close_detaches_once() {
    let mut w = noting();
    let step = w.frame(r#"{"id":2,"method":"_acpmux/attach","params":{"sessionId":"s1"}}"#);
    let (task, _, _) = call(&step.effects);
    let long = "x".repeat(5000);
    let summary = json!({"session": {"sessionId": "r1", "title": long, "icon": "bytes",
        "indicator": "working", "unread": true, "formerNames": (0..10).map(|i| i.to_string()).collect::<Vec<_>>()}});
    let fx = w.done(task, Ok(summary.to_string()));
    let Effect::NoteChat { note: 1, summary, hosts, alias } = &fx[0] else { panic!("{fx:?}") };
    assert_eq!(hosts, &vec!["h".to_owned(), "registry:1".to_owned()]);
    assert_eq!(alias.as_deref(), Some("s1"));
    assert_eq!(summary["title"].as_str().unwrap().len(), 4096);
    assert!(summary.get("icon").is_none());
    assert_eq!(summary["indicator"], "working");
    assert_eq!(summary["formerNames"], json!(["2", "3", "4", "5", "6", "7", "8", "9"]));
    // A change of this chat is noted under the id it was checked against.
    let change = json!({"sessionId": "r1", "session": {"sessionId": "other", "title": "t"}});
    let fx = w.event(Event::Changed { data: change.to_string() });
    let Effect::NoteChat { note: 2, summary, .. } = &fx[0] else { panic!("{fx:?}") };
    assert_eq!(summary["sessionId"], "r1");
    let fx = w.cancel();
    let Effect::DetachChats { notes } = &fx[0] else { panic!("{fx:?}") };
    assert_eq!(notes.len(), 4);
    assert!(w.cancel().is_empty());
}

#[test]
fn read_only_or_quiet_wire_notes_nothing() {
    let mut w = Wire::new(Config {
        session: Some("s1".into()),
        host: Some("h".into()),
        ..Config::default()
    });
    let change = json!({"sessionId": "s1", "session": {"title": "t"}});
    let fx = w.event(Event::Changed { data: change.to_string() });
    assert!(!fx.iter().any(|e| matches!(e, Effect::NoteChat { .. })));
    assert!(w.cancel().iter().all(|e| !matches!(e, Effect::DetachChats { .. })));
}

#[test]
fn host_calls_go_to_the_policy_unless_read_only() {
    let mut w = attached(false);
    let data = json!({"callId": 9, "operation": "tab.open", "params": {"url": "x"}}).to_string();
    let fx = w.event(Event::HostCall { data: data.clone() });
    assert_eq!(
        fx,
        vec![Effect::HostCall {
            call_id: 9,
            operation: "tab.open".into(),
            params: json!({"url": "x"})
        }]
    );
    let mut r = attached(true);
    let fx = r.event(Event::HostCall { data });
    assert!(matches!(fx[0], Effect::HostReply { call_id: 9, code: "agent_session.read_only", .. }));
    assert!(w.event(Event::HostCall { data: r#"{"operation":"x"}"#.into() }).is_empty());
}

#[test]
fn a_claude_finish_tells_the_app() {
    let mut w = attached(false);
    let step = w.frame(r#"{"id":3,"method":"_acpmux/agent_login/finish","params":{"sessionId":"s1","loginId":"l","code":"c"}}"#);
    let (task, verb, _) = call(&step.effects);
    assert_eq!(verb, "login");
    let fx = w.done(task, Ok(r#"{"agent":"claude","signedIn":true}"#.into()));
    assert_eq!(fx[0], Effect::ClaudeSignedIn);
}
