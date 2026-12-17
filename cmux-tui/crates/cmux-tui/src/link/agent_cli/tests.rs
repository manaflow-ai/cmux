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
    // The source refusing it is not the machine's age, and any other refusal keeps its own code
    // and records which daemon side refused or dropped the call.
    let src_refused = Failed::call("source", &refused(raw));
    assert_eq!(src_refused.code, "rpc_error");
    assert_eq!(src_refused.side, Some("source"));
    let dst_refused =
        Failed::call("target", &refused("transfer.path: \"x\" is not in the manifest"));
    assert_eq!(dst_refused.code, "rpc_error");
    assert_eq!(dst_refused.side, Some("target"));
    let unavailable = Failed::call(
        "target",
        &CallError::Refused {
            code: "agent_transfer.unavailable".into(),
            message: "this daemon has no acpmux".into(),
            details: Value::Null,
        },
    );
    assert_eq!(unavailable.code, "agent_transfer.unavailable");
    assert_eq!(unavailable.side, Some("target"));
    let lost = Failed::call("source", &CallError::Lost("closed".into()));
    assert_eq!(lost.code, "source_unreachable");
    assert_eq!(lost.side, Some("source"));
}

#[test]
fn an_older_target_refusing_the_chat_by_a_changed_rule_reads_as_an_outdated_machine() {
    let refused = |message: &str| CallError::Refused {
        code: "agent_transfer.refused".into(),
        message: message.into(),
        details: Value::Null,
    };
    let raw = "acpmux refused the request: transfer.harness: agent \"claude-router\" is not \
               configured here: this machine needs a harness profile named \"claude-router\" (a \
               `harnesses` entry in its acpmux config) before the chat can move to it";
    let failed =
        super::transfer_rules::judged_by_age(Failed::call("target", &refused(raw)), || true);
    assert_eq!(failed.code, super::super::machine_gate::OUTDATED);
    assert_eq!(failed.side, Some("target"));
    assert!(failed.error.contains("claude-router") && failed.error.contains("update it"));

    let current =
        super::transfer_rules::judged_by_age(Failed::call("target", &refused(raw)), || false);
    assert_eq!(current.code, "agent_transfer.refused");
    assert_eq!(current.side, Some("target"));

    let asked = std::cell::Cell::new(false);
    let exists = refused("acpmux refused the request: transfer.exists: the chat is here already");
    let state = super::transfer_rules::judged_by_age(Failed::call("target", &exists), || {
        asked.set(true);
        true
    });
    assert_eq!(state.code, "agent_transfer.refused");
    assert!(!asked.get(), "a state refusal asked the machine's age");

    let lost = super::transfer_rules::judged_by_age(
        Failed::call("target", &CallError::Lost("closed".into())),
        || true,
    );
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

/// A fake daemon on `socket`: every connection gets its own thread, as the real one serves
/// several calls at once. `files` is what a source's move serves; a write appends at the size
/// written so far after `write_delay` (a Cloud link's round trip) and is refused for `refuse`.
fn fake_daemon(
    socket: &Path,
    files: std::collections::HashMap<String, Vec<u8>>,
    write_delay: Duration,
    refuse: Option<&'static str>,
) -> std::sync::Arc<std::sync::Mutex<std::collections::HashMap<String, Vec<u8>>>> {
    use std::io::{BufRead as _, BufReader, Write as _};
    let written = std::sync::Arc::new(std::sync::Mutex::new(std::collections::HashMap::new()));
    let listener = std::os::unix::net::UnixListener::bind(socket).unwrap();
    let (files, kept) = (std::sync::Arc::new(files), written.clone());
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(stream) = stream else { break };
            let (files, written) = (files.clone(), kept.clone());
            std::thread::spawn(move || {
                let mut out = stream.try_clone().unwrap();
                for line in BufReader::new(stream).lines() {
                    let Ok(line) = line else { break };
                    let call: Value = serde_json::from_str(&line).unwrap();
                    let (id, path) =
                        (call["id"].clone(), call["path"].as_str().unwrap_or("").to_owned());
                    let offset = call["offset"].as_u64().unwrap_or(0) as usize;
                    let answer = match call["cmd"].as_str() {
                        Some("agent-transfer-read") => {
                            let all = &files[&path];
                            let end =
                                all.len().min(offset + call["limit"].as_u64().unwrap() as usize);
                            json!({"id": id, "ok": true, "data": {"data": BASE64.encode(&all[offset..end])}})
                        }
                        Some("agent-transfer-write") if refuse == Some(path.as_str()) => {
                            json!({"id": id, "ok": false, "error_code": "agent_transfer.path", "error": "refused"})
                        }
                        Some("agent-transfer-write") => {
                            std::thread::sleep(write_delay);
                            let data = BASE64.decode(call["data"].as_str().unwrap()).unwrap();
                            let mut written = written.lock().unwrap();
                            let have = written.entry(path).or_insert_with(Vec::new);
                            assert_eq!(have.len(), offset, "pages of one file come in order");
                            have.extend_from_slice(&data);
                            json!({"id": id, "ok": true, "data": {"next": have.len()}})
                        }
                        _ => json!({"id": id, "ok": false, "error": "unknown"}),
                    };
                    let mut text = answer.to_string();
                    text.push('\n');
                    if out.write_all(text.as_bytes()).is_err() {
                        break;
                    }
                }
            });
        }
    });
    written
}

fn bundle() -> std::collections::HashMap<String, Vec<u8>> {
    let mut files = std::collections::HashMap::new();
    for n in 0..8 {
        files.insert(format!("events/{n}.ndjson"), vec![b'a' + n as u8; 1000 + n * 10]);
    }
    // Three pages: its pages still go in order on one lane.
    files.insert("native/session.jsonl".to_owned(), vec![b'z'; (2 * PAGE_BYTES + 5) as usize]);
    files
}

fn copy_lanes_args(dir: &Path) -> Args {
    let mut args = parsed(&[]).unwrap();
    args.from = dir.join("source.sock");
    args.to = dir.join("target.sock");
    args
}

#[test]
fn cmux_next_move_copy_a_bundle_of_many_files_copies_them_at_once_whole_and_in_order() {
    let dir = tempfile::tempdir().unwrap();
    let args = copy_lanes_args(dir.path());
    let files = bundle();
    fake_daemon(&args.from, files.clone(), Duration::ZERO, None);
    let delay = Duration::from_millis(150);
    let written = fake_daemon(&args.to, std::collections::HashMap::new(), delay, None);
    let listed: Vec<(String, u64)> =
        files.iter().map(|(p, b)| (p.clone(), b.len() as u64)).collect();
    let total: u64 = listed.iter().map(|(_, s)| s).sum();
    let mut source = Daemon::connect(&args.from).unwrap();
    let mut target = Daemon::connect(&args.to).unwrap();
    let (started, mut pages) = (Instant::now(), 0);
    let bytes = copy_files(&args, &mut source, &mut target, ("t", "r"), listed, &mut pages)
        .unwrap_or_else(|f| panic!("{}: {}", f.code, f.error));
    let took = started.elapsed();
    assert_eq!(bytes, total);
    assert_eq!(pages, 8 + 3);
    assert_eq!(*written.lock().unwrap(), files);
    // One after another, 11 writes of 150 ms take 1.65 s; six lanes take the longest lane's
    // three (the big file's pages), not the sum.
    assert!(took < delay * 6, "the copy took {took:?}");
}

#[test]
fn cmux_next_move_copy_a_refused_file_stops_the_copy_with_its_refusal() {
    let dir = tempfile::tempdir().unwrap();
    let args = copy_lanes_args(dir.path());
    let files = bundle();
    fake_daemon(&args.from, files.clone(), Duration::ZERO, None);
    fake_daemon(
        &args.to,
        std::collections::HashMap::new(),
        Duration::from_millis(5),
        Some("events/3.ndjson"),
    );
    let listed: Vec<(String, u64)> =
        files.iter().map(|(p, b)| (p.clone(), b.len() as u64)).collect();
    let mut source = Daemon::connect(&args.from).unwrap();
    let mut target = Daemon::connect(&args.to).unwrap();
    let failed =
        copy_files(&args, &mut source, &mut target, ("t", "r"), listed, &mut 0).unwrap_err();
    assert!(failed.error.contains("refused"), "{}", failed.error);
}

#[test]
fn cmux_next_move_copy_a_lane_that_cannot_connect_leaves_its_files_to_the_others() {
    let dir = tempfile::tempdir().unwrap();
    let mut args = copy_lanes_args(dir.path());
    let files = bundle();
    fake_daemon(&args.from, files.clone(), Duration::ZERO, None);
    let written = fake_daemon(&args.to, std::collections::HashMap::new(), Duration::ZERO, None);
    let mut source = Daemon::connect(&args.from).unwrap();
    let mut target = Daemon::connect(&args.to).unwrap();
    // Every other lane's target pid check fails: the first lane copies everything.
    args.to_pid = Some(u32::MAX);
    let listed: Vec<(String, u64)> =
        files.iter().map(|(p, b)| (p.clone(), b.len() as u64)).collect();
    copy_files(&args, &mut source, &mut target, ("t", "r"), listed, &mut 0)
        .unwrap_or_else(|f| panic!("{}: {}", f.code, f.error));
    assert_eq!(*written.lock().unwrap(), files);
}

#[test]
fn a_login_for_another_agent_than_the_moved_chats_stays_here() {
    // A Codex chat moved with the person's Claude login: the target refused the whole move
    // ("this credential does not serve this chat's agent"); now the login is not sent.
    let claude = login::read(br#"{"env":{"CLAUDE_CODE_OAUTH_TOKEN":"sk-ant-oat01-movedlogin"}}"#)
        .expect("a Claude login");
    let codex =
        login::read(br#"{"env":{"OPENAI_API_KEY":"sk-proj-movedlogin"}}"#).expect("a Codex login");
    let chat = |harness: &str| json!({"session": {"harness": harness}});
    assert!(!login_serves(&claude, &chat("codex")));
    assert!(login_serves(&codex, &chat("codex")));
    assert!(login_serves(&claude, &chat("claude")));
    assert!(!login_serves(&codex, &chat("claude-sr2")));
    // The harness the chat lands on (`asHarness`) is the one that must be served.
    assert!(login_serves(
        &claude,
        &json!({"session": {"harness": "codex"}, "asHarness": "claude"})
    ));
    // A harness this cannot name, or no harness: the target decides, as before.
    assert!(login_serves(&claude, &chat("my-profile")));
    assert!(login_serves(&claude, &Value::Null));
}
