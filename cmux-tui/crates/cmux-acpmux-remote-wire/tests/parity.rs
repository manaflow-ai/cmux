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

mod fast_path_oracle {
    use cmux_acpmux_remote_wire::parse;
    use cmux_acpmux_remote_wire::wire::{Config, Effect, Event, Failure, Wire, chat_names};
    use serde::Deserialize;
    use serde_json::{Value, json};

    #[derive(Debug, Clone, Deserialize, PartialEq)]
    #[serde(tag = "kind", rename_all = "snake_case")]
    enum RefEvent {
        Record {
            data: String,
        },
        Permission {
            data: String,
        },
        Changed {
            data: String,
        },
        Presence {
            data: String,
        },
        Closed {
            reason: String,
        },
        HostCall {
            data: String,
        },
        #[serde(other)]
        Unknown,
    }

    fn event_tag_eq(actual: &Event, expected: &RefEvent) -> bool {
        match (actual, expected) {
            (Event::Record { data: a }, RefEvent::Record { data: b })
            | (Event::Permission { data: a }, RefEvent::Permission { data: b })
            | (Event::Changed { data: a }, RefEvent::Changed { data: b })
            | (Event::Presence { data: a }, RefEvent::Presence { data: b })
            | (Event::HostCall { data: a }, RefEvent::HostCall { data: b }) => a == b,
            (Event::Closed { reason: a }, RefEvent::Closed { reason: b }) => a == b,
            (Event::Unknown, RefEvent::Unknown) => true,
            _ => false,
        }
    }

    fn ref_remote_image_path(text: &str) -> Option<String> {
        const EXTS: [&str; 5] = ["png", "jpg", "jpeg", "gif", "webp"];
        let is_img = |path: &str| {
            let trimmed = path.trim_end_matches('/');
            let name = trimmed.rsplit('/').next().unwrap_or("");
            match name.rfind('.') {
                Some(dot) if dot > 0 => {
                    let ext = name.get(dot.saturating_add(1)..).unwrap_or("").to_lowercase();
                    EXTS.contains(&ext.as_str())
                }
                _ => false,
            }
        };
        let pct_decode = |t: &str| -> Option<String> {
            let bytes = t.as_bytes();
            let mut out = Vec::with_capacity(bytes.len());
            let mut i = 0usize;
            while let Some(&b) = bytes.get(i) {
                if b == b'%' {
                    let hex = t.get(i.saturating_add(1)..i.saturating_add(3))?;
                    out.push(u8::from_str_radix(hex, 16).ok()?);
                    i = i.saturating_add(3);
                } else {
                    out.push(b);
                    i = i.saturating_add(1);
                }
            }
            String::from_utf8(out).ok()
        };
        let is_file_url = text.get(..7).is_some_and(|p| p.eq_ignore_ascii_case("file://"));
        if is_file_url {
            let rest = text.get(7..)?;
            if rest
                .chars()
                .any(|c| c.is_control() || c.is_whitespace() || "<>\"\\^`{|}".contains(c))
            {
                return None;
            }
            let rest = rest.split(['?', '#']).next().unwrap_or("");
            let (host, path) = match rest.find('/') {
                Some(at) => (rest.get(..at)?, rest.get(at..)?),
                None => (rest, ""),
            };
            let host = pct_decode(host)?;
            if !(host.is_empty() || host == "localhost") {
                return None;
            }
            let path = pct_decode(path)?;
            return is_img(&path).then_some(path);
        }
        let path = text.trim_start_matches(['?', '#']).split(['?', '#']).next().unwrap_or("");
        (!path.is_empty() && is_img(path)).then(|| path.to_owned())
    }

    fn ref_is_first_token(frame: &str) -> bool {
        frame.contains("\"session/update\"")
            && (frame.contains("\"agent_message_chunk\"")
                || frame.contains("\"agent_thought_chunk\""))
    }

    fn fnv1a_update(mut h: u64, bytes: &[u8]) -> u64 {
        for &b in bytes {
            h ^= u64::from(b);
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
        }
        h
    }

    #[test]
    fn event_streaming_deserialize_matches_serde_tagged_enum() {
        let cases = [
            r#"{"kind":"record","data":"{\"seq\":1}"}"#,
            r#"{"data":"{\"seq\":2}","kind":"record"}"#,
            r#"{"extra":123,"kind":"permission","data":"{}","more":[1,2]}"#,
            r#"{"kind":"changed","data":"{\"sessionId\":\"s1\"}"}"#,
            r#"{"kind":"presence","data":"{}"}"#,
            r#"{"kind":"host_call","data":"{}"}"#,
            r#"{"kind":"closed","reason":"restart"}"#,
            r#"{"reason":"bye","kind":"closed"}"#,
            r#"{"kind":"future_kind","data":123,"reason":null,"nested":{"a":1}}"#,
            r#"{"data":[1,2],"kind":"future_kind"}"#,
            r#"{"kind":"record"}"#,
            r#"{"kind":"record","data":123}"#,
            r#"{"kind":"closed","data":"wrong"}"#,
            r#"{"data":"{}"}"#,
            r#"{"kind":123,"data":"{}"}"#,
            r#"{"kind":"record","kind":"permission","data":"{}"}"#,
            r#"{"kind":"record","data":"a","data":"b"}"#,
            r#"[]"#,
            r#"not json"#,
        ];
        for raw in cases {
            let expected = serde_json::from_str::<RefEvent>(raw);
            let actual = serde_json::from_str::<Event>(raw);
            match (expected, actual) {
                (Ok(e), Ok(a)) => assert!(event_tag_eq(&a, &e), "mismatch on {raw}"),
                (Err(_), Err(_)) => {}
                (e, a) => panic!("result mismatch on {raw}: expected={e:?}, actual={a:?}"),
            }
        }
    }

    #[test]
    fn parse_helpers_parity_and_fnv_checksum() {
        let paths = [
            "/tmp/a.png",
            "/tmp/a.PNG?v=1#frag",
            "/tmp/a.JpEg/",
            "/tmp/.png",
            "/tmp/readme.txt",
            "file:///tmp/photo.webp?x=1",
            "FILE://localhost/tmp/my%20pic.gif#top",
            "file://%6c%6f%63%61%6c%68%6f%73%74/a/b.jpg",
            "file://evil.example/a.png",
            "file:///tmp/caf\u{00e9}<bad>.png",
            "file:///tmp/caf\u{00e9}\u{00a0}space.png",
            "file:///tmp/bad%zz.png",
            "file:///tmp/bad%ff.png",
            "file:///tmp/ok%2Fsub.png",
            "??##/a/b.png?q",
            "",
            "file://",
            "file://localhost",
        ];
        let mut h_ref = 0xcbf2_9ce4_8422_2325u64;
        let mut h_opt = 0xcbf2_9ce4_8422_2325u64;
        for p in paths {
            let r = ref_remote_image_path(p);
            let a = parse::remote_image_path(p);
            assert_eq!(a, r, "remote_image_path mismatch for {p:?}");
            h_ref = fnv1a_update(h_ref, r.as_deref().unwrap_or("<none>").as_bytes());
            h_opt = fnv1a_update(h_opt, a.as_deref().unwrap_or("<none>").as_bytes());
        }
        assert_eq!(h_opt, h_ref);

        let frames = [
            r#"{"jsonrpc":"2.0","method":"_acpmux/event","params":{"method":"session/update","type":"agent_message_chunk"}}"#,
            r#"{"jsonrpc":"2.0","method":"_acpmux/event","params":{"method":"session/update","type":"agent_thought_chunk"}}"#,
            r#"{"jsonrpc":"2.0","method":"_acpmux/event","params":{"method":"session/update","type":"user_message_chunk"}}"#,
            r#"{"a":"x/y","b":"session/update","c":"agent_message_chunk"}"#,
            r#"{"a":"\"session/update\"","b":"\"agent_thought_chunk\""}"#,
            r#"short"#,
            "",
            r#"/"#,
            r#"_"#,
        ];
        for f in frames {
            assert_eq!(parse::is_first_token(f), ref_is_first_token(f), "frame={f:?}");
        }

        let blocks = vec![
            json!({"type": "text", "text": "hello"}),
            json!({"type": "text", "text": "world"}),
        ];
        assert_eq!(parse::text_blocks(&blocks), Some("hello\n\nworld".to_owned()));
        assert_eq!(parse::text_blocks(&[]), None);
        assert_eq!(parse::text_blocks(&[json!({"type": "image", "text": "x"})]), None);
    }

    #[test]
    fn link_inspect_and_task_table_overflow_and_duplicate_keys() {
        let mut w = Wire::new(Config { session: Some("s1".into()), ..Config::default() });

        // link.inspect: unsorted + duplicate + image + non-image + escaped path
        let step = w.frame(
            r#"{"id":"req-1","method":"link.inspect","params":{"paths":["/z.txt","/a.PNG","/a.PNG","file:///tmp/b%20c.webp","/m\"q.jpg"]}}"#,
        );
        assert!(step.accepted);
        let Effect::Emit { frame } = &step.effects[0] else { panic!() };
        let parsed: Value = serde_json::from_str(frame).expect("valid json");
        assert_eq!(parsed["id"], "req-1");
        assert_eq!(parsed["result"]["paths"]["/a.PNG"], json!({"place": "root", "folder": false}));
        assert_eq!(
            parsed["result"]["paths"]["/z.txt"],
            json!({"place": "outside", "folder": false})
        );
        assert_eq!(
            parsed["result"]["paths"]["file:///tmp/b%20c.webp"],
            json!({"place": "root", "folder": false})
        );
        assert_eq!(
            parsed["result"]["paths"]["/m\"q.jpg"],
            json!({"place": "root", "folder": false})
        );

        // Non-string element in paths array => empty paths map
        let step = w.frame(r#"{"id":2,"method":"link.inspect","params":{"paths":["/a.png", 42]}}"#);
        let Effect::Emit { frame } = &step.effects[0] else { panic!() };
        let parsed: Value = serde_json::from_str(frame).expect("valid json");
        assert_eq!(parsed["result"]["paths"], json!({}));

        // Duplicate keys in outer JSON-RPC frame: last key wins (matches serde_json::Map)
        let bad = w.frame(r#"{"method":"_acpmux/status","method":123,"id":1}"#);
        assert!(!bad.accepted);
        let ok = w.frame(r#"{"method":123,"method":"_acpmux/status","id":1,"id":2}"#);
        assert!(ok.accepted);
        let Effect::Emit { frame } = &ok.effects[0] else { panic!() };
        let parsed: Value = serde_json::from_str(frame).expect("valid json");
        assert_eq!(parsed["id"], 2);

        // TaskTable inline -> HashMap overflow (> 12 concurrent tasks)
        let mut tasks = Vec::new();
        for i in 0..16u64 {
            let f = format!(
                r#"{{"id":{i},"method":"_acpmux/typing","params":{{"sessionId":"s1","on":true}}}}"#
            );
            let s = w.frame(&f);
            let Effect::Call { task, .. } = s.effects[0] else { panic!() };
            tasks.push((i, task));
        }
        // Complete out of order
        for (i, task) in tasks.into_iter().rev() {
            let fx = w.done(task, Ok("{}".into()));
            let Effect::Emit { frame } = &fx[0] else { panic!() };
            let parsed: Value = serde_json::from_str(frame).expect("valid json");
            assert_eq!(parsed["id"], i);
            assert_eq!(parsed["result"], json!({}));
        }
    }

    #[test]
    fn wire_events_attach_prompt_and_chat_names_parity() {
        // 1. Large _acpmux/attach response with historical events + session summary + giant icon
        let mut w = Wire::new(Config {
            session: Some("s1".into()),
            host: Some("h".into()),
            notes_chat: true,
            ..Config::default()
        });
        let step = w.frame(r#"{"id":10,"method":"_acpmux/attach","params":{"sessionId":"s1"}}"#);
        let Effect::Call { task, verb, .. } = step.effects[0] else { panic!() };
        assert_eq!(verb, "attach");
        let events: Vec<Value> = (0..50)
            .map(|i| json!({"seq": i, "kind": "transcript", "payload": {"text": "chunk"}}))
            .collect();
        let attach_reply = json!({
            "session": {
                "sessionId": "r1",
                "title": "x".repeat(5000),
                "icon": "B".repeat(8192),
                "indicator": "working",
                "unread": true,
                "formerNames": ["0","1","2","3","4","5","6","7","8","9"]
            },
            "events": events
        })
        .to_string();
        let fx = w.done(task, Ok(attach_reply));
        let Effect::NoteChat { note: 1, summary, .. } = &fx[0] else { panic!() };
        assert_eq!(summary["sessionId"], "r1");
        assert_eq!(summary["title"].as_str().map(str::len), Some(4096));
        assert!(summary.get("icon").is_none());
        assert_eq!(summary["formerNames"], json!(["2", "3", "4", "5", "6", "7", "8", "9"]));

        // 2. Large _acpmux/events response (with_more zero-DOM splice)
        let step = w.frame(
            r#"{"id":11,"method":"_acpmux/events","params":{"sessionId":"r1","afterSeq":10,"limit":50,"kinds":["transcript", 123]}}"#,
        );
        let Effect::Call { task, verb, args } = &step.effects[0] else { panic!() };
        assert_eq!(*verb, "events");
        assert_eq!(args["page"]["after_seq"], 10);
        assert_eq!(args["page"]["limit"], 50);
        assert_eq!(args["page"]["kinds"], json!(["transcript"]));
        let page_raw = json!({"events": events, "hasMore": true}).to_string();
        let fx = w.done(*task, Ok(page_raw));
        let Effect::Emit { frame } = &fx[0] else { panic!() };
        let parsed: Value = serde_json::from_str(frame).expect("valid json");
        assert_eq!(parsed["result"]["hasMore"], true);
        assert_eq!(parsed["result"]["more"], true);
        assert_eq!(parsed["result"]["events"].as_array().map(Vec::len), Some(50));

        // 3. Failure done parity
        let ctx_step =
            w.frame(r#"{"id":12,"method":"_acpmux/context","params":{"sessionId":"r1"}}"#);
        let Effect::Call { task, .. } = ctx_step.effects[0] else { panic!() };
        let fx = w.done(
            task,
            Err(Failure {
                code: "agent_session.gone".into(),
                message: "gone \"now\"\n".into(),
                ..Failure::default()
            }),
        );
        let Effect::Emit { frame } = &fx[0] else { panic!() };
        let parsed: Value = serde_json::from_str(frame).expect("valid json");
        assert_eq!(parsed["error"]["data"]["code"], "agent_session.gone");
        assert_eq!(parsed["error"]["message"], "gone \"now\"\n");

        // 4. chat_names public API check (multibyte boundary)
        let mut m = serde_json::Map::new();
        m.insert("title".into(), Value::String("😀".repeat(4100)));
        assert_eq!(chat_names(&m)["title"].as_str().map(|s| s.chars().count()), Some(4096));
    }
}
