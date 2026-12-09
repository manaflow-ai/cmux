use super::*;
use std::os::unix::net::UnixListener;

/// A daemon on a socket that answers `identify` and `agent-session-attach` (the page), then pushes `pushed`.
fn daemon(
    capabilities: &[&str],
    page: Value,
    pushed: Vec<Value>,
) -> (tempfile::TempDir, std::path::PathBuf) {
    serve(capabilities, page, json!({"events": [], "hasMore": false}), pushed)
}

/// A daemon whose attach page has more and whose every `agent-session-events` page is `events`.
fn daemon_paging(events: Value) -> (tempfile::TempDir, std::path::PathBuf) {
    serve(&[ATTACH], json!({"events": [], "hasMore": true}), events, vec![])
}

fn serve(
    capabilities: &[&str],
    page: Value,
    events: Value,
    pushed: Vec<Value>,
) -> (tempfile::TempDir, std::path::PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("link.sock");
    let listener = UnixListener::bind(&path).unwrap();
    let capabilities: Vec<String> = capabilities.iter().map(|name| (*name).to_owned()).collect();
    std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let mut writer = stream.try_clone().unwrap();
        let mut lines = BufReader::new(stream);
        let mut line = String::new();
        while lines.read_line(&mut line).unwrap_or(0) > 0 {
            let request: Value = serde_json::from_str(line.trim()).unwrap();
            line.clear();
            let id = request["id"].clone();
            let data = match request["cmd"].as_str() {
                Some("identify") => json!({"capabilities": capabilities}),
                Some("agent-session-attach") => page.clone(),
                Some("agent-session-events") => events.clone(),
                _ => json!({}),
            };
            writeln!(writer, "{}", json!({"id": id, "ok": true, "data": data})).unwrap();
            if request["cmd"] == "agent-session-attach" {
                for push in &pushed {
                    writeln!(writer, "{push}").unwrap();
                }
            }
        }
    });
    (dir, path)
}

#[test]
fn the_turn_ends_at_its_turn_end_with_every_record_after_the_seq() {
    let record =
        |seq: u64, dir: &str, kind: &str| json!({"seq": seq, "dir": dir, "kind": kind, "msg": {}});
    let page = json!({"events": [record(1, "mux", "user_message"), record(2, "in", "notification")], "hasMore": false});
    let pushed = vec![
        json!({"event": "agent-session-record", "surface": 7, "record": record(2, "in", "notification")}),
        json!({"event": "agent-session-record", "surface": 7, "record": record(3, "mux", "turn_end")}),
        json!({"event": "agent-session-record", "surface": 7, "record": record(4, "mux", "user_message")}),
    ];
    let (_dir, path) = daemon(&[ATTACH], page, pushed);
    let answer = observe(&path, 7, 0, Duration::from_secs(5)).unwrap();
    assert_eq!(answer["ended"], "turn_end");
    assert_eq!(answer["last_seq"], 3);
    let seqs: Vec<u64> =
        answer["records"].as_array().unwrap().iter().map(|r| r["seq"].as_u64().unwrap()).collect();
    assert_eq!(seqs, [1, 2, 3], "each record once, none after the turn's end");
}

#[test]
fn a_permission_ends_the_wait_and_a_quiet_link_times_out() {
    let (_dir, path) = daemon(
        &[ATTACH],
        json!({"events": [], "hasMore": false}),
        vec![json!({"event": "agent-session-permission", "surface": 7, "request": {}})],
    );
    assert_eq!(observe(&path, 7, 0, Duration::from_secs(5)).unwrap()["ended"], "permission");
    let (_dir, path) = daemon(&[ATTACH], json!({"events": [], "hasMore": false}), vec![]);
    assert_eq!(observe(&path, 7, 0, Duration::from_millis(200)).unwrap()["ended"], "timeout");
}

#[test]
fn a_failed_turn_ends_the_wait_without_a_turn_end() {
    let record = |seq: u64, kind: &str, msg: Value| json!({"seq": seq, "dir": "mux", "kind": kind, "msg": msg});
    let page = json!({"events": [record(1, "user_message", json!({}))], "hasMore": false});
    let pushed = vec![json!({"event": "agent-session-record", "surface": 7,
                             "record": record(2, "turn_error", json!({"error": "agent process closed"}))})];
    let (_dir, path) = daemon(&[ATTACH], page, pushed);
    let answer = observe(&path, 7, 0, Duration::from_secs(5)).unwrap();
    assert_eq!(
        (answer["ended"].as_str(), answer["last_seq"].as_u64()),
        (Some("turn_end"), Some(2))
    );
    let failed = record(3, "turn_result", json!({"status": "failed", "error": "e"}));
    assert_eq!(turn_ended(&failed), Some(Some(&json!({"status": "failed", "error": "e"}))));
    assert_eq!(turn_ended(&record(3, "turn_result", json!({"status": "completed"}))), None);
}

#[test]
fn pages_follow_the_attach_and_pushes_during_them_are_kept() {
    let record = |seq: u64, kind: &str| json!({"seq": seq, "dir": "mux", "kind": kind, "msg": {}});
    // The attach answers one page with more; the fake's events answer is empty with no more, then the pushes.
    let page = json!({"events": [record(1, "user_message")], "hasMore": true});
    let pushed = vec![
        json!({"event": "agent-session-record", "surface": 7, "record": record(2, "turn_end")}),
    ];
    let (_dir, path) = daemon(&[ATTACH], page, pushed);
    let answer = observe(&path, 7, 0, Duration::from_secs(5)).unwrap();
    assert_eq!(
        answer["ended"], "turn_end",
        "the push that came while the page was asked ends the wait"
    );
    assert_eq!(answer["last_seq"], 2);
}

#[test]
fn a_permission_pending_at_the_attach_ends_the_wait() {
    let page =
        json!({"session": {"pending": [{"permissionId": "p1"}]}, "events": [], "hasMore": false});
    let (_dir, path) = daemon(&[ATTACH], page, vec![]);
    assert_eq!(observe(&path, 7, 0, Duration::from_secs(5)).unwrap()["ended"], "permission");
    let page = json!({"session": {"pending": []}, "events": [], "hasMore": false});
    let (_dir, path) = daemon(&[ATTACH], page, vec![]);
    assert_eq!(observe(&path, 7, 0, Duration::from_millis(200)).unwrap()["ended"], "timeout");
}

#[test]
fn a_replay_page_that_cannot_advance_hands_the_turn_to_exec() {
    // The attach page has more; the fake's events answer reads nothing, again with more.
    let (_dir, path) = daemon_paging(json!({"events": [], "hasMore": true}));
    assert!(matches!(observe(&path, 7, 0, Duration::from_secs(5)), Err(Failure::Link(_))));
}

#[test]
fn a_daemon_without_attach_is_refused_before_any_attach() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("not-ready.sock");
    let listener = UnixListener::bind(&path).unwrap();
    let requests = std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut writer = stream.try_clone().unwrap();
        let mut lines = BufReader::new(stream);
        let mut commands = Vec::new();
        let mut line = String::new();
        while lines.read_line(&mut line).unwrap() > 0 {
            let request: Value = serde_json::from_str(line.trim()).unwrap();
            line.clear();
            commands.push(request["cmd"].as_str().unwrap().to_owned());
            writeln!(
                writer,
                "{}",
                json!({"id": request["id"], "ok": true,
                "data": {"capabilities": ["workspace-registry-v1"]}})
            )
            .unwrap();
        }
        commands
    });
    assert!(observe(&path, 7, 0, Duration::from_secs(5)).is_err());
    assert_eq!(requests.join().unwrap(), ["identify"], "no attach before readiness");
    assert!(observe(Path::new("/nonexistent/link.sock"), 7, 0, Duration::from_secs(1)).is_err());
}

#[test]
fn a_prompt_goes_after_identify_and_attach_and_answers_the_daemons_receipt() {
    let (_dir, path) = daemon(&[ATTACH], json!({"events": [], "hasMore": false}), vec![]);
    let answer = send(&path, 7, &[], Some(("p1", "hello")), Duration::from_secs(5)).unwrap();
    assert_eq!(answer, json!({}));
}

#[test]
fn a_daemon_without_attach_is_not_sent_to() {
    let (_dir, path) = daemon(&[], json!({}), vec![]);
    assert!(matches!(
        send(&path, 7, &[], Some(("p1", "hello")), Duration::from_secs(5)),
        Err(SendFailure::NotSent(_))
    ));
}

#[test]
fn no_socket_is_not_sent_and_a_silent_prompt_is_unsure() {
    let dir = tempfile::tempdir().unwrap();
    assert!(matches!(
        send(&dir.path().join("none.sock"), 7, &[], Some(("p1", "x")), Duration::from_secs(1)),
        Err(SendFailure::NotSent(_))
    ));
    // A daemon that answers identify and attach, then says nothing to the prompt.
    let path = dir.path().join("quiet.sock");
    let listener = UnixListener::bind(&path).unwrap();
    std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let mut writer = stream.try_clone().unwrap();
        let mut lines = BufReader::new(stream);
        let mut line = String::new();
        while lines.read_line(&mut line).unwrap_or(0) > 0 {
            let request: Value = serde_json::from_str(line.trim()).unwrap();
            line.clear();
            let data = match request["cmd"].as_str() {
                Some("identify") => json!({"capabilities": [ATTACH]}),
                Some("agent-session-prompt") => continue,
                _ => json!({}),
            };
            writeln!(writer, "{}", json!({"id": request["id"], "ok": true, "data": data})).unwrap();
        }
    });
    assert!(matches!(
        send(&path, 7, &[], Some(("p1", "x")), Duration::from_millis(300)),
        Err(SendFailure::Unsure(_))
    ));
}

/// cmux#73990: the machine's daemon took the link connection and never answered the attach; the send waited its
/// whole 10 s before the exec route sent the prompt. A step before the prompt now gives up at
/// [`BEFORE_PROMPT_WAIT`], as NotSent (the prompt never went), however long the send's own wait.
#[test]
fn an_attach_that_never_answers_is_not_sent_within_the_before_prompt_wait() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("silent-attach.sock");
    let listener = UnixListener::bind(&path).unwrap();
    std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let mut writer = stream.try_clone().unwrap();
        let mut lines = BufReader::new(stream);
        let mut line = String::new();
        let mut held = Vec::new();
        while lines.read_line(&mut line).unwrap_or(0) > 0 {
            let request: Value = serde_json::from_str(line.trim()).unwrap();
            line.clear();
            if request["cmd"] == "identify" {
                let data = json!({"capabilities": [ATTACH]});
                writeln!(writer, "{}", json!({"id": request["id"], "ok": true, "data": data}))
                    .unwrap();
            } else {
                held.push(request);
            }
        }
    });
    let began = Instant::now();
    let sent = send(&path, 7, &[], Some(("p1", "x")), Duration::from_secs(10));
    let took = began.elapsed();
    assert!(matches!(sent, Err(SendFailure::NotSent(_))), "{sent:?}");
    assert!(took >= BEFORE_PROMPT_WAIT, "{took:?}");
    assert!(
        took < BEFORE_PROMPT_WAIT + Duration::from_secs(2),
        "gave up in {took:?}, not the send's 10 s"
    );
}

/// A daemon that serves `capabilities`, refuses the command `refuse`, and hands back every request it read.
fn recording(
    capabilities: &'static [&'static str],
    refuse: Option<&'static str>,
) -> (tempfile::TempDir, std::path::PathBuf, std::thread::JoinHandle<Vec<Value>>) {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("link.sock");
    let listener = UnixListener::bind(&path).unwrap();
    let requests = std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let mut writer = stream.try_clone().unwrap();
        let mut lines = BufReader::new(stream);
        let mut line = String::new();
        let mut seen = Vec::new();
        while lines.read_line(&mut line).unwrap_or(0) > 0 {
            let request: Value = serde_json::from_str(line.trim()).unwrap();
            line.clear();
            let answer = if request["cmd"].as_str() == refuse {
                json!({"id": request["id"], "ok": false, "error": {"code": "agent_session.refused"}})
            } else if request["cmd"] == "identify" {
                json!({"id": request["id"], "ok": true, "data": {"capabilities": capabilities}})
            } else {
                json!({"id": request["id"], "ok": true, "data": {}})
            };
            seen.push(request);
            writeln!(writer, "{answer}").unwrap();
        }
        seen
    });
    (dir, path, requests)
}

fn picks() -> Vec<Setting> {
    vec![
        Setting { key: "mode", value: "plan".into() },
        Setting { key: "effort", value: "low".into() },
    ]
}

/// Each setting goes after the attach and before the prompt, each answered before the next goes: the prompt runs
/// only at the effort and mode asked.
#[test]
fn settings_go_in_order_before_the_prompt_on_one_connection() {
    let (_dir, path, requests) = recording(&[ATTACH, SETTINGS], None);
    send(&path, 7, &picks(), Some(("p1", "hello")), Duration::from_secs(5)).unwrap();
    let seen = requests.join().unwrap();
    let commands: Vec<&str> = seen.iter().map(|r| r["cmd"].as_str().unwrap()).collect();
    assert_eq!(
        commands,
        [
            "identify",
            "agent-session-attach",
            "agent-session-set-mode",
            "agent-session-set-config",
            "agent-session-prompt"
        ]
    );
    assert_eq!(seen[2]["mode_id"], "plan");
    assert_eq!(
        (seen[3]["config_id"].as_str(), seen[3]["value"].as_str()),
        (Some("effort"), Some("low"))
    );
    assert_eq!(seen[4]["text"], "hello");
}

/// Settings alone (no prompt): answered `null`, no prompt frame.
#[test]
fn settings_alone_send_no_prompt() {
    let (_dir, path, requests) = recording(&[ATTACH, SETTINGS], None);
    assert_eq!(send(&path, 7, &picks(), None, Duration::from_secs(5)), Ok(Value::Null));
    let seen = requests.join().unwrap();
    assert!(seen.iter().all(|r| r["cmd"] != "agent-session-prompt"), "{seen:?}");
}

/// A daemon without the settings capability, or one that refuses a setting: the prompt is never written, and the
/// failure is `NotSent` so the caller sets the settings another way first.
#[test]
fn an_unserved_or_refused_setting_never_sends_the_prompt() {
    let (_dir, path, requests) = recording(&[ATTACH], None);
    let sent = send(&path, 7, &picks(), Some(("p1", "hello")), Duration::from_secs(5));
    assert!(matches!(sent, Err(SendFailure::NotSent(_))), "{sent:?}");
    let commands: Vec<Value> =
        requests.join().unwrap().into_iter().map(|r| r["cmd"].clone()).collect();
    assert_eq!(commands, [json!("identify")]);

    let (_dir, path, requests) = recording(&[ATTACH, SETTINGS], Some("agent-session-set-config"));
    let sent = send(&path, 7, &picks(), Some(("p1", "hello")), Duration::from_secs(5));
    assert!(matches!(sent, Err(SendFailure::NotSent(_))), "{sent:?}");
    let seen = requests.join().unwrap();
    assert!(seen.iter().all(|r| r["cmd"] != "agent-session-prompt"), "{seen:?}");
}

/// No settings asked: an older daemon without the settings capability still takes the prompt.
#[test]
fn no_settings_need_no_settings_capability() {
    let (_dir, path, requests) = recording(&[ATTACH], None);
    send(&path, 7, &[], Some(("p1", "hello")), Duration::from_secs(5)).unwrap();
    let seen = requests.join().unwrap();
    assert_eq!(seen.last().unwrap()["cmd"], "agent-session-prompt");
}
