use super::*;
use serde_json::json;

fn env(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
    pairs.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect()
}

#[test]
fn split_env_keeps_the_chats_values_out_of_the_key() {
    let a = split_env(env(&[
        ("CODEX_HOME", "/h/.codex"),
        ("PATH", "/bin"),
        ("ACPMUX_SESSION_ID", "chat-a"),
        ("TMPDIR", "/tmp/a"),
        (THREAD_ENV, "ACPMUX_SESSION_ID,TMPDIR"),
    ]));
    let b = split_env(env(&[
        ("CODEX_HOME", "/h/.codex"),
        ("PATH", "/bin"),
        ("ACPMUX_SESSION_ID", "chat-b"),
        ("TMPDIR", "/tmp/b"),
        (THREAD_ENV, "ACPMUX_SESSION_ID,TMPDIR"),
    ]));
    assert_eq!(a.server, b.server);
    assert!(!a.server.contains_key(THREAD_ENV));
    assert_eq!(a.thread.get("ACPMUX_SESSION_ID").map(String::as_str), Some("chat-a"));
    let args = vec!["app-server".to_owned()];
    assert_eq!(key(501, "codex", &args, &a.server), key(501, "codex", &args, &b.server));
}

#[test]
fn another_login_or_config_is_another_server() {
    let args = vec!["app-server".to_owned()];
    let one = env(&[("CODEX_HOME", "/h/one")]);
    let two = env(&[("CODEX_HOME", "/h/two")]);
    assert_ne!(key(501, "codex", &args, &one), key(501, "codex", &args, &two));
    let other_args = vec!["app-server".to_owned(), "-c".to_owned(), "model=x".to_owned()];
    assert_ne!(key(501, "codex", &args, &one), key(501, "codex", &other_args, &one));
    assert_ne!(key(501, "codex", &args, &one), key(502, "codex", &args, &one));
}

#[test]
fn changed_names_are_the_ones_set_or_changed() {
    let before =
        vec![("A".to_owned(), Some("1".to_owned())), ("B".to_owned(), Some("2".to_owned()))];
    let after = vec![
        ("A".to_owned(), Some("1".to_owned())),
        ("B".to_owned(), Some("3".to_owned())),
        ("C".to_owned(), Some("4".to_owned())),
        ("D".to_owned(), None),
    ];
    assert_eq!(changed_names(&before, &after), vec!["B".to_owned(), "C".to_owned()]);
}

#[test]
fn socket_path_stays_short() {
    let short = socket_for(Path::new("/h/.acpmux"), 501, "abc");
    assert_eq!(short, PathBuf::from("/h/.acpmux/run/codex-pool/abc.sock"));
    let long = socket_for(Path::new(&"/x".repeat(60)), 501, "abc");
    assert_eq!(long, PathBuf::from("/tmp/acpmux-codex-pool-501/abc.sock"));
}

#[test]
fn thread_requests_carry_the_chats_env() {
    let thread_env = env(&[("ACPMUX_SESSION_ID", "chat-a"), ("TMPDIR", "/tmp/a")]);
    let mut f = Filter::default();
    let mut start = json!({"id": 3, "method": "thread/start", "params": {"cwd": "/w",
        "config": {"mcp_servers": {"cmux": {}}, "shell_environment_policy": {"set": {"TMPDIR": "/own"}}}}});
    f.from_client(&mut start, &thread_env);
    let set = &start["params"]["config"]["shell_environment_policy"]["set"];
    assert_eq!(set["ACPMUX_SESSION_ID"], "chat-a");
    // The request's own value wins.
    assert_eq!(set["TMPDIR"], "/own");
    assert!(start["params"]["config"]["mcp_servers"]["cmux"].is_object());
    let mut resume = json!({"id": 4, "method": "thread/resume", "params": {"threadId": "t1"}});
    f.from_client(&mut resume, &thread_env);
    assert_eq!(resume["params"]["config"]["shell_environment_policy"]["set"]["TMPDIR"], "/tmp/a");
    let mut turn = json!({"id": 5, "method": "turn/start", "params": {"threadId": "t1"}});
    f.from_client(&mut turn, &thread_env);
    assert!(turn["params"].get("config").is_none());
}

fn started(tid: &str, parent: Option<&str>) -> Value {
    json!({"method": "thread/started", "params": {"thread": {"id": tid, "parentThreadId": parent}}})
}

fn status(tid: &str) -> Value {
    json!({"method": "thread/status/changed", "params": {"threadId": tid, "status": {"type": "idle"}}})
}

#[test]
fn another_chats_threads_are_dropped() {
    let mut f = Filter::default();
    let none = BTreeMap::new();
    let mut start = json!({"id": 1, "method": "thread/start", "params": {}});
    f.from_client(&mut start, &none);
    // The server says the thread started before it answers: held, then passed on.
    assert!(f.from_server(started("mine", None)).is_empty());
    let out = f.from_server(json!({"id": 1, "result": {"thread": {"id": "mine"}}}));
    assert_eq!(out.len(), 2);
    assert_eq!(out[1]["method"], "thread/started");
    // Another chat's thread: dropped, its status changes too.
    assert!(f.from_server(started("theirs", None)).is_empty());
    assert!(f.from_server(status("theirs")).is_empty());
    assert_eq!(f.from_server(status("mine")).len(), 1);
    // A subagent of ours is ours.
    assert_eq!(f.from_server(started("sub", Some("mine"))).len(), 1);
    assert_eq!(f.from_server(status("sub")).len(), 1);
    // Items and turns reach only subscribers: passed on.
    let item = json!({"method": "item/completed", "params": {"threadId": "mine", "item": {}}});
    assert_eq!(f.from_server(item).len(), 1);
    // Global notices pass.
    let limits = json!({"method": "account/rateLimits/updated", "params": {}});
    assert_eq!(f.from_server(limits).len(), 1);
    // A broadcast about a thread never seen, with nothing of ours starting: dropped.
    assert!(f.from_server(status("older")).is_empty());
}

#[test]
fn a_held_start_of_another_chat_is_dropped_once_ours_answers() {
    let mut f = Filter::default();
    let mut start = json!({"id": "s", "method": "thread/start", "params": {}});
    f.from_client(&mut start, &BTreeMap::new());
    assert!(f.from_server(started("theirs", None)).is_empty());
    assert!(f.from_server(status("theirs")).is_empty());
    let out = f.from_server(json!({"id": "s", "result": {"thread": {"id": "mine"}}}));
    assert_eq!(out.len(), 1, "only the answer: {out:?}");
    assert!(f.from_server(status("theirs")).is_empty());
}

#[test]
fn server_requests_and_own_answers() {
    let mut f = Filter::default();
    let ask = json!({"id": 9, "method": "item/commandExecution/requestApproval", "params": {"threadId": "x"}});
    assert_eq!(f.from_server(ask).len(), 1);
    let own = json!({"id": format!("{OWN_ID}unsubscribe.0"), "result": {"status": "unsubscribed"}});
    assert!(f.from_server(own).is_empty());
    f.mine.insert("b".into());
    f.mine.insert("a".into());
    let unsub = f.unsubscribes();
    assert_eq!(unsub.len(), 2);
    assert_eq!(unsub[0]["method"], "thread/unsubscribe");
    assert_eq!(unsub[0]["params"]["threadId"], "a");
}

#[test]
fn the_switch_turns_it_off() {
    assert!(!wanted(&env(&[(SWITCH_ENV, "0")])));
}

#[cfg(unix)]
#[test]
fn only_a_codex_that_listens_on_a_socket_is_pooled() {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = tempfile::tempdir().unwrap();
    let write = |name: &str, body: &str| {
        let p = dir.path().join(name);
        std::fs::write(&p, body).unwrap();
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        p
    };
    let codex = |name: &str, version: &str, help: &str| {
        write(
            name,
            &format!(
                "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 'codex-cli {version}'; else echo '{help}'; fi\n"
            ),
        )
    };
    let unix = "--listen <URL>  stdio://, unix://, unix://PATH";
    let new = codex("codex-new", "0.174.0", unix);
    let old = codex("codex-old", "0.130.0", "--listen <URL>  stdio://, ws://IP:PORT");
    // Listens on a socket but keeps unsubscribed threads loaded (0.131 to 0.153).
    let no_unload = codex("codex-no-unload", "0.153.0", unix);
    let first = codex("codex-first", "0.154.0", unix);
    let dev = codex("codex-dev", "0.0.0", unix);
    // Before 0.131, `app-server --help` serves stdio and never ends.
    let hangs = write(
        "codex-hangs",
        "#!/bin/sh\n[ \"$1\" = --version ] && echo 'codex-cli 0.120.0' && exit 0\nexec sleep 30\n",
    );
    assert!(serves_unix(new.to_str().unwrap(), None));
    assert!(serves_unix(first.to_str().unwrap(), None));
    assert!(!serves_unix(old.to_str().unwrap(), None));
    assert!(!serves_unix(no_unload.to_str().unwrap(), None));
    assert!(!serves_unix(dev.to_str().unwrap(), None));
    let began = std::time::Instant::now();
    assert!(!serves_unix(hangs.to_str().unwrap(), None));
    assert!(began.elapsed() < std::time::Duration::from_secs(1), "the version decides first");
    let path = dir.path().to_str().unwrap();
    assert!(serves_unix("codex-new", Some(path)));
    assert!(!serves_unix("codex-missing", Some(path)));
}

fn server(rejoin: &mut Rejoin, mut msg: Value) -> (bool, Value, Vec<Value>) {
    let mut besides = Vec::new();
    let pass = rejoin.from_server(&mut msg, &mut besides);
    (pass, msg, besides)
}

/// A chat with thread `t` (opened with a cwd and the chat's env) and a turn running on it.
fn running(rejoin: &mut Rejoin, items: &[&str]) {
    let mut open = json!({"id": 1, "method": "thread/start",
                          "params": {"cwd": "/w", "sandbox": "read-only", "ephemeral": false,
                                     "config": {"shell_environment_policy": {"set": {"S": "1"}}}}});
    rejoin.from_client(&mut open);
    server(rejoin, json!({"id": 1, "result": {"thread": {"id": "t"}}}));
    let mut turn = json!({"id": 2, "method": "turn/start",
                          "params": {"threadId": "t", "input": [], "approvalPolicy": "never"}});
    rejoin.from_client(&mut turn);
    server(rejoin, json!({"id": 2, "result": {"turn": {"id": "chat-turn"}}}));
    for kind in items {
        server(
            rejoin,
            json!({"method": "item/started",
                              "params": {"threadId": "t", "turnId": "chat-turn", "item": {"type": kind}}}),
        );
    }
}

#[test]
fn a_turn_cut_before_any_tool_runs_again_under_the_chats_turn_id() {
    let mut rejoin = Rejoin::default();
    running(&mut rejoin, &["userMessage", "reasoning"]);
    let (to_server, to_chat) = rejoin.server_ended(true);
    assert!(to_chat.is_empty(), "{to_chat:?}");
    assert_eq!(to_server.len(), 1);
    let retry = &to_server[0];
    assert_eq!(retry["method"], "turn/start");
    assert!(retry["id"].as_str().unwrap().starts_with(OWN_ID));
    assert_eq!(retry["params"]["approvalPolicy"], "never");
    // The retry's answer is the relay's; the new turn's lines carry the chat's id.
    let (pass, _, _) =
        server(&mut rejoin, json!({"id": retry["id"], "result": {"turn": {"id": "new-turn"}}}));
    assert!(!pass);
    let (pass, msg, _) = server(
        &mut rejoin,
        json!({"method": "item/completed",
        "params": {"threadId": "t", "turnId": "new-turn", "item": {"type": "agentMessage"}}}),
    );
    assert!(pass);
    assert_eq!(msg["params"]["turnId"], "chat-turn");
    let (_, done, _) = server(
        &mut rejoin,
        json!({"method": "turn/completed",
        "params": {"threadId": "t", "turn": {"id": "new-turn", "status": "completed"}}}),
    );
    assert_eq!(done["params"]["turn"]["id"], "chat-turn");
    assert_eq!(rejoin.retried, 1);
    assert_eq!(rejoin.failed, 0);
}

#[test]
fn a_turn_cut_after_a_tool_or_twice_ends_failed_never_hangs() {
    let mut rejoin = Rejoin::default();
    running(&mut rejoin, &["userMessage", "commandExecution"]);
    let (to_server, to_chat) = rejoin.server_ended(true);
    assert!(to_server.is_empty(), "{to_server:?}");
    assert_eq!(to_chat.len(), 1);
    assert_eq!(to_chat[0]["method"], "turn/completed");
    assert_eq!(to_chat[0]["params"]["turn"]["id"], "chat-turn");
    assert_eq!(to_chat[0]["params"]["turn"]["status"], "failed");
    assert_eq!(to_chat[0]["params"]["turn"]["error"]["message"], INTERRUPTED);

    // Retried once; the second end fails it.
    let mut rejoin = Rejoin::default();
    running(&mut rejoin, &[]);
    assert_eq!(rejoin.server_ended(true).0.len(), 1);
    let (to_server, to_chat) = rejoin.server_ended(true);
    assert!(to_server.is_empty());
    assert_eq!(to_chat[0]["params"]["turn"]["status"], "failed");

    // No server to rejoin: every turn fails.
    let mut rejoin = Rejoin::default();
    running(&mut rejoin, &[]);
    let (to_server, to_chat) = rejoin.server_ended(false);
    assert!(to_server.is_empty());
    assert_eq!(to_chat[0]["params"]["turn"]["status"], "failed");
}

#[test]
fn unanswered_requests_are_sent_again_or_answered_with_an_error() {
    let mut rejoin = Rejoin::default();
    let mut start = json!({"id": 1, "method": "thread/start", "params": {}});
    let mut resume = json!({"id": 2, "method": "thread/resume", "params": {"threadId": "r"}});
    let mut turn =
        json!({"id": 3, "method": "turn/start", "params": {"threadId": "r", "input": []}});
    let mut list = json!({"id": 4, "method": "model/list", "params": {}});
    for msg in [&mut start, &mut resume, &mut turn, &mut list] {
        rejoin.from_client(msg);
    }
    let (to_server, to_chat) = rejoin.server_ended(true);
    let sent: Vec<&Value> = to_server.iter().map(|m| &m["id"]).collect();
    assert_eq!(sent, [&json!(3), &json!(2)], "{to_server:?}");
    // Client-originated resumes may request the transcript; keep their params intact.
    assert_eq!(to_server[1], resume);
    let errored: Vec<&Value> = to_chat.iter().map(|m| &m["id"]).collect();
    assert_eq!(errored, [&json!(1), &json!(4)], "{to_chat:?}");
    assert!(to_chat.iter().all(|m| m["error"]["message"] == UNANSWERED));
}

#[test]
fn resumes_on_a_new_server_carry_the_threads_params_and_env() {
    let mut rejoin = Rejoin::default();
    running(&mut rejoin, &[]);
    let threads: HashSet<String> = ["t".to_owned(), "sub".to_owned()].into();
    let resumes = rejoin.resumes(&threads, &env(&[("ACPMUX_SESSION_ID", "chat")]));
    assert_eq!(resumes.len(), 2);
    let t = resumes.iter().find(|r| r["params"]["threadId"] == "t").unwrap();
    assert!(t["id"].as_str().unwrap().starts_with(OWN_ID));
    assert_eq!(t["params"]["cwd"], "/w");
    assert_eq!(t["params"]["sandbox"], "read-only");
    assert_eq!(t["params"]["approvalPolicy"], "never");
    assert_eq!(t["params"]["excludeTurns"], true);
    assert!(t["params"].get("ephemeral").is_none());
    let set = &t["params"]["config"]["shell_environment_policy"]["set"];
    assert_eq!(set["S"], "1");
    assert_eq!(set["ACPMUX_SESSION_ID"], "chat");
    let sub = resumes.iter().find(|r| r["params"]["threadId"] == "sub").unwrap();
    assert_eq!(sub["params"]["excludeTurns"], true);
    assert_eq!(
        sub["params"]["config"]["shell_environment_policy"]["set"]["ACPMUX_SESSION_ID"],
        "chat"
    );

    // After the rejoin the thread's next turn sends its settings again.
    rejoin.server_ended(true);
    let mut next =
        json!({"id": 9, "method": "turn/start", "params": {"threadId": "t", "input": []}});
    rejoin.server_ended(true);
    rejoin.from_client(&mut next);
    assert_eq!(next["params"]["approvalPolicy"], "never");
}

/// Held by a test that frees a seat and by one that starts processes: a child between its fork
/// and its exec still holds a copy of every lock this process has open, so a seat freed at that
/// moment reads as taken until the exec.
static SEATS_AND_SPAWNS: std::sync::Mutex<()> = std::sync::Mutex::new(());

#[test]
fn a_launch_seats_32_chats_per_server_and_a_chat_goes_back_to_its_own() {
    let _alone = SEATS_AND_SPAWNS.lock().unwrap_or_else(|e| e.into_inner());
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("h");
    let mut seats: Vec<Seat> =
        (0..33).map(|i| take_seat(&home, 501, "k", Some(&format!("c{i}"))).unwrap()).collect();
    assert!(seats[..32].iter().all(|s| s.shard == 0));
    assert_eq!(seats[32].shard, 1);
    assert_eq!(seats[32].socket, shard_socket(&home, 501, "k", 1));
    // c32 ends; c0 too, so shard 0 has room; c32 still goes back to shard 1.
    seats.pop();
    seats.remove(0);
    assert_eq!(take_seat(&home, 501, "k", Some("c32")).unwrap().shard, 1);
    assert_eq!(take_seat(&home, 501, "k", Some("new")).unwrap().shard, 0);
}

#[cfg(unix)]
#[test]
fn a_launch_accepts_the_last_pool_seat_then_refuses_the_next_chat() {
    let _alone = SEATS_AND_SPAWNS.lock().unwrap_or_else(|e| e.into_inner());
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("h");
    let first = shard_socket(&home, 501, "capacity", 0);
    let seat_dir = first.parent().unwrap();
    private_dir(seat_dir).unwrap();
    let total = MAX_SHARDS * SHARD_CHATS;
    let mut locks = Vec::with_capacity(total - 1);
    for shard in 0..MAX_SHARDS {
        for slot in 0..SHARD_CHATS {
            if shard == MAX_SHARDS - 1 && slot == SHARD_CHATS - 1 {
                continue;
            }
            let path = seat_dir.join(format!("capacity-{shard}.seat{slot}"));
            locks.push(try_lock(&path).unwrap().unwrap());
        }
    }

    let last = take_seat(&home, 501, "capacity", Some("last")).unwrap();
    assert_eq!(last.shard, MAX_SHARDS - 1);
    let refused = match take_seat(&home, 501, "capacity", Some("overflow")) {
        Ok(_) => panic!("the pool admitted a chat past its capacity"),
        Err(error) => error,
    };
    assert!(refused.to_string().contains("all 128 shared Codex app-servers"), "{refused}");
}

#[test]
fn a_launch_accepts_the_last_pool_seat_then_refuses_the_next_chat() {
    let _alone = SEATS_AND_SPAWNS.lock().unwrap_or_else(|e| e.into_inner());
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("h");
    let first = shard_socket(&home, 501, "capacity", 0);
    let seat_dir = first.parent().unwrap();
    private_dir(seat_dir).unwrap();
    let total = MAX_SHARDS * SHARD_CHATS;
    let mut locks = Vec::with_capacity(total - 1);
    for shard in 0..MAX_SHARDS {
        for slot in 0..SHARD_CHATS {
            if shard == MAX_SHARDS - 1 && slot == SHARD_CHATS - 1 {
                continue;
            }
            let path = seat_dir.join(format!("capacity-{shard}.seat{slot}"));
            locks.push(try_lock(&path).unwrap().unwrap());
        }
    }

    let last = take_seat(&home, 501, "capacity", Some("last")).unwrap();
    assert_eq!(last.shard, MAX_SHARDS - 1);
    let refused = match take_seat(&home, 501, "capacity", Some("overflow")) {
        Ok(_) => panic!("the pool admitted a chat past its capacity"),
        Err(error) => error,
    };
    assert!(refused.to_string().contains("all 128 shared Codex app-servers"), "{refused}");
}

#[test]
fn an_upgraded_codex_is_another_server() {
    let dir = tempfile::tempdir().unwrap();
    let bin = dir.path().join("codex");
    std::fs::write(&bin, "old").unwrap();
    let before = fingerprint("codex", dir.path().to_str());
    assert!(!before.is_empty());
    assert_eq!(before, fingerprint(bin.to_str().unwrap(), None));
    // An upgrade puts a new file in its place.
    let new = dir.path().join("codex.new");
    std::fs::write(&new, "new binary").unwrap();
    std::fs::rename(&new, &bin).unwrap();
    assert_ne!(before, fingerprint("codex", dir.path().to_str()));
}

#[test]
fn a_resume_refused_while_another_server_holds_the_thread_is_sent_again() {
    let mut rejoin = Rejoin::default();
    let mut resume = json!({"id": 7, "method": "thread/resume", "params": {"threadId": "t"}});
    rejoin.from_client(&mut resume);
    let refused = json!({"id": 7, "error": {"code": -32600,
                         "message": "thread t already has an active writer"}});
    let (pass, _, _) = server(&mut rejoin, refused.clone());
    assert!(!pass, "the chat does not see the refusal");
    let due = rejoin.next_due().unwrap();
    assert!(rejoin.due(due - std::time::Duration::from_millis(1)).is_empty());
    let again = rejoin.due(due);
    assert_eq!(again, vec![resume.clone()]);
    // Answered the second time: the chat gets it.
    let (pass, _, _) = server(&mut rejoin, json!({"id": 7, "result": {"thread": {"id": "t"}}}));
    assert!(pass);
    assert!(rejoin.next_due().is_none());
    // Another error, or another method, goes to the chat at once.
    let mut list = json!({"id": 8, "method": "thread/list", "params": {}});
    rejoin.from_client(&mut list);
    let (pass, _, _) = server(&mut rejoin, json!({"id": 8, "error": {"message": "active writer"}}));
    assert!(pass);
}

/// Leo: "synthetically just ... break it fast and repeatedly". A chat woken while its turn is
/// busy resumes the thread; the server refuses (`active writer`) until the turn ends. However
/// often the retry clock fires during the turn, and whether the server announced the turn
/// (`turn/started`) before or after the refusal, the resume reaches the server exactly once,
/// after the turn's `turn/completed`, and the chat never sees the refusal.
#[test]
fn a_wake_during_a_busy_turn_resumes_once_after_the_turn_completes() {
    use super::rejoin::{BUSY_EVERY, BUSY_WAIT};
    use std::time::{Duration, Instant};
    let mut seed = 0x9e37_79b9_7f4a_7c15_u64;
    let mut next = move || {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        seed
    };
    for round in 0..2_000 {
        let mut rejoin = Rejoin::default();
        let own_turn = next() % 2 == 0;
        let announced_first = next() % 2 == 0;
        if own_turn {
            running(&mut rejoin, &[]);
        }
        let started = json!({"method": "turn/started",
                             "params": {"threadId": "t", "turn": {"id": "turn-1"}}});
        if !own_turn && announced_first {
            server(&mut rejoin, started.clone());
        }
        let mut resume = json!({"id": 70 + round, "method": "thread/resume",
                                "params": {"threadId": "t"}});
        rejoin.from_client(&mut resume);
        let refused = json!({"id": 70 + round, "error": {"code": -32600,
                             "message": "thread t already has an active writer"}});
        let (pass, _, told) = server(&mut rejoin, refused.clone());
        assert!(!pass && told.is_empty(), "round {round}: the chat saw the refusal");
        if !own_turn && !announced_first {
            server(&mut rejoin, started.clone());
        }
        // The clock fires, again and again, while the turn runs: nothing goes to the server.
        let mut now = Instant::now();
        for _ in 0..(1 + next() % 40) {
            now += BUSY_EVERY + Duration::from_millis(next() % 500);
            let early = rejoin.due(now);
            assert!(
                early.is_empty(),
                "round {round}: resume sent into the running turn: {early:?}"
            );
        }
        // Past BUSY_WAIT the turn still runs: the chat still is not told of an error.
        now += BUSY_WAIT;
        assert!(rejoin.due(now).is_empty(), "round {round}: resume sent past BUSY_WAIT");
        let done = json!({"method": "turn/completed",
                          "params": {"threadId": "t", "turn": {"id": "turn-1", "status": "completed"}}});
        let (pass, _, _) = server(&mut rejoin, done.clone());
        assert!(pass);
        let due = rejoin.next_due().expect("the turn's end makes the resume due");
        assert!(due <= Instant::now(), "round {round}: due at once, not on a clock");
        let mut sent = rejoin.due(Instant::now());
        // A duplicate completion or more clock fires send nothing more.
        server(&mut rejoin, done);
        sent.extend(rejoin.due(Instant::now() + BUSY_WAIT));
        assert_eq!(sent, vec![resume.clone()], "round {round}: exactly once, after completion");
        assert!(rejoin.next_due().is_none());
        let (pass, _, _) =
            server(&mut rejoin, json!({"id": 70 + round, "result": {"thread": {"id": "t"}}}));
        assert!(pass, "round {round}: the chat gets the resume's answer");
    }
}

/// A resume held for its thread's running turn when the server ends is the chat's unanswered
/// request: the new server gets it once (with the cut turn's retry), and nothing stays held
/// to fire again later.
#[test]
fn a_resume_held_for_a_busy_turn_goes_once_to_the_next_server() {
    let mut rejoin = Rejoin::default();
    running(&mut rejoin, &[]);
    let mut resume = json!({"id": 50, "method": "thread/resume", "params": {"threadId": "t"}});
    rejoin.from_client(&mut resume);
    let refused = json!({"id": 50, "error": {"message": "thread t already has an active writer"}});
    let (pass, _, _) = server(&mut rejoin, refused);
    assert!(!pass);
    assert!(rejoin.next_due().is_none(), "held for the turn, not on a clock");
    let (to_server, _) = rejoin.server_ended(true);
    let resumes: Vec<_> =
        to_server.iter().filter(|m| m["method"] == "thread/resume").cloned().collect();
    assert_eq!(resumes, vec![resume], "sent once to the new server");
    // The old turn's end, should it still arrive, releases nothing more.
    server(
        &mut rejoin,
        json!({"method": "turn/completed",
                               "params": {"threadId": "t", "turn": {"id": "turn-1"}}}),
    );
    assert!(rejoin.next_due().is_none());
}

#[test]
fn the_pool_needs_codex_0_154_or_later() {
    for (text, pools) in [
        ("codex-cli 0.174.0", true),
        ("codex-cli 0.154.0", true),
        ("codex-cli 0.154.0-alpha.2", true),
        ("codex-cli 1.0.0", true),
        ("codex-cli 0.153.0", false),
        ("codex-cli 0.140.0", false),
        ("codex-cli 0.0.0", false),
        ("codex-cli", false),
        ("", false),
    ] {
        assert_eq!(version_pools(text), pools, "{text}");
    }
}

#[test]
fn a_slow_or_failed_reload_is_trouble_and_a_fast_one_is_not() {
    use std::time::Duration;
    assert!(resume_trouble(Duration::from_millis(13), None).is_none());
    assert!(resume_trouble(Duration::from_secs(6), None).is_some_and(|w| w.contains("6000 ms")));
    assert!(
        resume_trouble(Duration::from_millis(5), Some("no rollout"))
            .is_some_and(|w| w.contains("no rollout"))
    );
}

#[test]
fn a_trip_holds_for_the_cooldown_and_then_lets_the_pool_back() {
    let home = std::env::temp_dir().join(format!("codex-pool-trip-{}", std::process::id()));
    std::fs::create_dir_all(&home).unwrap();
    assert!(tripped(&home, 1_000).is_none());
    trip(&home, "thread/resume took 9000 ms (over 5000 ms)");
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs();
    assert!(tripped(&home, now).is_some_and(|w| w.contains("9000 ms")));
    assert!(tripped(&home, now + TRIP_COOLDOWN.as_secs() + 1).is_none());
    let _ = std::fs::remove_dir_all(&home);
}

/// A live relay's `ACPMUX_CODEX_POOL_THREAD_ENV` (cmux NIGHTLY f41fd1174ed1, 2026-12-06): the
/// daemon makes the list before the agent host adds its mark and before the profile's env adds
/// the workspace, so neither is on it.
const LISTED: &str = "ACPMUX_BIN,ACPMUX_ENV,ACPMUX_HOME,ACPMUX_SESSION_ID,ACPMUX_SESSION_NAME,\
                      ACPMUX_SESSION_TMPDIR,ACPMUX_SESSION_TOKEN,ACPMUX_SESSION_TOKEN_SOCKET,\
                      ACPMUX_SOCKET,CMUX_AGENT_SESSION,CMUX_BROWSER_HOST_SOCKET,TMPDIR,\
                      XDG_RUNTIME_DIR";

/// A chat's launch env as its relay gets it: every chat's account and config, and its own
/// session, host mark and workspace.
fn launch_of(session: &str, nonce: &str, workspace: &str) -> SplitEnv {
    split_env(env(&[
        ("CODEX_HOME", "/h/.codex"),
        ("HOME", "/h"),
        ("PATH", "/bin"),
        ("ACPMUX_SESSION_ID", session),
        ("ACPMUX_SESSION_NAME", session),
        ("CMUX_AGENT_SESSION", session),
        ("TMPDIR", "/tmp/its-own"),
        ("ACPMUX_HOST_NONCE", nonce),
        ("CMUX_WORKSPACE_ID", workspace),
        (THREAD_ENV, LISTED),
    ]))
}

/// 113 chats ran 113 servers: each launch's key held its host's mark and its workspace. The two
/// are the chat's own, so launches that differ only there share a key, the server's env names
/// neither (a server that carried one chat's mark would end with that chat's leftovers,
/// `agent_host::end_left_behind`), and each chat's threads still carry its own.
#[test]
fn chats_that_differ_only_in_host_mark_and_workspace_share_a_server() {
    let a = launch_of("chat-a", "nonce-a", "ws-a");
    let b = launch_of("chat-b", "nonce-b", "ws-b");
    assert_eq!(a.server, b.server);
    let args = vec!["app-server".to_owned()];
    assert_eq!(key(501, "codex", &args, &a.server), key(501, "codex", &args, &b.server));
    assert_eq!(a.server, env(&[("CODEX_HOME", "/h/.codex"), ("HOME", "/h"), ("PATH", "/bin")]));
    for (split, nonce, workspace) in [(&a, "nonce-a", "ws-a"), (&b, "nonce-b", "ws-b")] {
        for method in ["thread/start", "thread/resume", "thread/fork"] {
            let mut msg = json!({"id": 1, "method": method, "params": {"threadId": "t"}});
            Filter::default().from_client(&mut msg, &split.thread);
            let set = &msg["params"]["config"]["shell_environment_policy"]["set"];
            assert_eq!(set["ACPMUX_HOST_NONCE"], nonce, "{method}: {msg}");
            assert_eq!(set["CMUX_WORKSPACE_ID"], workspace, "{method}: {msg}");
        }
        // A rejoin's resumes on a new server too.
        let threads: HashSet<String> = ["t".to_owned()].into();
        let resumes = Rejoin::default().resumes(&threads, &split.thread);
        let set = &resumes[0]["params"]["config"]["shell_environment_policy"]["set"];
        assert_eq!(set["ACPMUX_HOST_NONCE"], nonce, "{resumes:?}");
        assert_eq!(set["CMUX_WORKSPACE_ID"], workspace, "{resumes:?}");
    }
}

/// The marks a chat's processes are found and ended by never reach a shared server, listed or
/// not: a relay with no list at all (started another way) keeps them out of it too.
#[test]
fn a_chats_marks_are_its_own_whatever_the_list_says() {
    let split = split_env(env(&[
        ("CODEX_HOME", "/h/.codex"),
        ("ACPMUX_HOST_NONCE", "nonce"),
        ("ACPMUX_SESSION_ID", "chat"),
        ("ACPMUX_SESSION_NAME", "name"),
        ("ACPMUX_BG_TASK", "task"),
        ("CMUX_WORKSPACE_ID", "ws"),
    ]));
    assert_eq!(split.server, env(&[("CODEX_HOME", "/h/.codex")]));
    for mark in crate::starter_session_marks::STARTER_SESSION_MARKS {
        assert!(chats_own(mark) && split.thread.contains_key(mark), "{mark}");
    }
    assert_eq!(split.thread.get("CMUX_WORKSPACE_ID").map(String::as_str), Some("ws"));
    // The account and the launch still key the server.
    assert!(!chats_own("CODEX_HOME") && !chats_own("PATH") && !chats_own("HOME"));
}

/// The keeper is no child of the relay (`codex_pool_start.rs`), so the relay knows it by the
/// pid its starter prints: a starter that names none is an error (the next way to start is
/// tried, or the chat runs its own), and a keeper that ended is heard by its pid.
#[cfg(unix)]
#[test]
fn the_relay_knows_the_keeper_by_the_pid_its_starter_prints() {
    let _alone = SEATS_AND_SPAWNS.lock().unwrap_or_else(|e| e.into_inner());
    let starter = |script: &str| {
        let mut cmd = cmux_process::Command::new("/bin/sh");
        cmd.args(["-c", script])
            .stdin(cmux_process::Stdio::null())
            .stdout(cmux_process::Stdio::piped())
            .stderr(cmux_process::Stdio::null());
        start::started(&mut cmd)
    };
    assert_eq!(starter("echo 4242").unwrap(), 4242);
    assert!(starter("exit 3").is_err(), "a starter that failed named a keeper");
    assert!(starter("echo no-scope").is_err(), "a starter that printed no pid named a keeper");
    assert!(start::runs(std::process::id()));
    let mut ended = cmux_process::Command::new("/bin/sh").args(["-c", "exit 0"]).spawn().unwrap();
    let pid = ended.id();
    ended.wait().unwrap();
    assert!(!start::runs(pid), "a reaped process read as a running keeper");
}

/// On Linux without `pidfd_open` (before 5.3, or a sandbox that refuses it) `wait_timeout` has no
/// exit event and errs: the version check then checks every 10 ms to the same 3 s bound, so a
/// Codex that pools is still read as pooling (not "0", kept on disk for that binary for good) and
/// one that hangs is killed at the bound. A seccomp filter refuses the call on this test's thread
/// alone (and the children it starts).
#[cfg(target_os = "linux")]
#[test]
fn the_version_check_waits_on_a_host_without_pidfd_open() {
    use std::os::unix::fs::PermissionsExt as _;
    use std::time::{Duration, Instant};
    let dir = tempfile::tempdir().unwrap();
    let write = |name: &str, body: &str| {
        let p = dir.path().join(name);
        std::fs::write(&p, body).unwrap();
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        p
    };
    let codex = write(
        "codex-no-pidfd",
        // Still running when the check starts waiting, so the wait is the one without an event.
        "#!/bin/sh\nsleep 0.2\n[ \"$1\" = --version ] && echo 'codex-cli 0.174.0' || echo unix://\n",
    );
    let hangs = write("codex-no-pidfd-hangs", "#!/bin/sh\nexec sleep 30\n");
    refuse_pidfd_open_on_this_thread();
    let mut probe = cmux_process::Command::new("/bin/sleep").arg("5").spawn().unwrap();
    assert!(probe.wait_timeout(Duration::from_millis(100)).is_err(), "pidfd_open is refused here");
    drop(probe);
    assert!(serves_unix(codex.to_str().unwrap(), None), "a pooling Codex read as not pooling");
    let began = Instant::now();
    assert_eq!(quick_output(&hangs, &["--version"]), None);
    let took = began.elapsed();
    assert!(took >= Duration::from_secs(3) && took < Duration::from_secs(5), "{took:?}");
}

/// A seccomp filter on the calling thread (and what it starts): `pidfd_open` fails with ENOSYS,
/// as on a kernel before 5.3; every other call is let through.
#[cfg(target_os = "linux")]
fn refuse_pidfd_open_on_this_thread() {
    // Classic BPF: load the call's number, refuse `pidfd_open`, allow the rest.
    const LOAD_NR: u16 = 0x20; // BPF_LD | BPF_W | BPF_ABS, offset 0: seccomp_data.nr
    const JUMP_EQ: u16 = 0x15; // BPF_JMP | BPF_JEQ | BPF_K
    const RET: u16 = 0x06; // BPF_RET | BPF_K
    let step = |code, jt, jf, k| libc::sock_filter { code, jt, jf, k };
    let mut filter = [
        step(LOAD_NR, 0, 0, 0),
        step(JUMP_EQ, 0, 1, libc::SYS_pidfd_open as u32),
        step(RET, 0, 0, libc::SECCOMP_RET_ERRNO | libc::ENOSYS as u32),
        step(RET, 0, 0, libc::SECCOMP_RET_ALLOW),
    ];
    let program = libc::sock_fprog { len: filter.len() as u16, filter: filter.as_mut_ptr() };
    // SAFETY: prctl on this thread, with a filter that outlives the call (the kernel copies it).
    unsafe {
        assert_eq!(libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0), 0, "no_new_privs");
        assert_eq!(
            libc::prctl(libc::PR_SET_SECCOMP, libc::SECCOMP_MODE_FILTER, &program as *const _),
            0,
            "seccomp: {}",
            std::io::Error::last_os_error()
        );
    }
}
