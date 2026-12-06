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

#[test]
fn a_launch_seats_32_chats_per_server_and_a_chat_goes_back_to_its_own() {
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

/// The relay's reap of the keeper it started (`connect_or_start`) ends when the keeper does: the
/// thread waits on that one child and nothing else, so it cannot outlive it.
#[cfg(unix)]
#[test]
fn the_keepers_reap_thread_ends_when_the_keeper_exits() {
    use std::time::{Duration, Instant};
    // As `start_keeper` starts and holds it: a session of its own, detached.
    let mut keeper = cmux_process::Command::new("/bin/sh")
        .args(["-c", "sleep 1"])
        .stdin(cmux_process::Stdio::null())
        .stdout(cmux_process::Stdio::null())
        .stderr(cmux_process::Stdio::null())
        .new_session()
        .spawn()
        .unwrap();
    keeper.detach(KEEPER_OUTLIVES);
    let pid = keeper.id() as libc::pid_t;
    let reap = children::reap_when_it_ends(keeper).expect("the reap thread starts");
    assert!(!reap.is_finished(), "the reap thread ended while the keeper still ran");
    let deadline = Instant::now() + Duration::from_secs(5);
    while !reap.is_finished() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
    }
    assert!(reap.is_finished(), "the reap thread was still waiting 5 s after the keeper's exit");
    reap.join().unwrap();
    // Reaped by that thread, not left a zombie: the pid is no child of this process any more.
    // SAFETY: waitpid with WNOHANG and no status pointer on this test's own child's pid.
    assert_eq!(unsafe { libc::waitpid(pid, std::ptr::null_mut(), libc::WNOHANG) }, -1);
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
