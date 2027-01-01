use super::*;

fn args(interrupt: bool, after_turn: bool, dry_run: bool) -> MoveArgs {
    MoveArgs {
        sessions: vec![],
        host: "vm-b".into(),
        all_idle: false,
        interrupt,
        after_turn,
        turn_timeout: std::time::Duration::from_secs(60),
        leave_dirty: false,
        carry_changes: false,
        cwd: None,
        dry_run,
        resume_there: false,
        from: None,
        slow_ok: false,
        from_snapshot: false,
        as_harness: None,
        send_env: Vec::new(),
    }
}

/// Leo: "any chat moves Mac↔Cloud and back in one action, keeping its live state". A hub move
/// of a chat mid-turn takes the turn along, as an ssh move does, instead of refusing it.
#[test]
fn a_hub_move_takes_a_running_turn_along() {
    let running = json!({"status": "running", "turn": {"id": "t1"}});
    assert_eq!(plan::refusal(&running, hub_running_ok(&args(false, false, false))), None);
    assert_eq!(plan::refusal(&running, hub_running_ok(&args(true, false, false))), None);
    assert_eq!(plan::refusal(&running, hub_running_ok(&args(false, true, false))), None);
    // A dry run only reports the running turn, as over ssh.
    assert!(plan::refusal(&running, hub_running_ok(&args(false, false, true))).is_some());
}

#[test]
fn a_hub_move_says_whether_it_carried_the_running_turn() {
    let timing = |carried| Timing {
        started: std::time::Instant::now(),
        begin_ms: 10,
        begun_ms: 20,
        sent_ms: 30,
        answer_ms: 50,
        carried,
        waits: if carried {
            vec![]
        } else {
            vec!["tool_in_flight", "tool_in_flight", "compacting"]
        },
        target: json!({"via": "circuit"}),
    };
    let carried = timing(true).value(80);
    assert_eq!(carried["carriedRunningTurn"], true);
    assert_eq!(carried["beginWaits"], 0);
    assert!(carried.get("beginWaitAnswers").is_none());
    let waited = timing(false).value(80);
    assert_eq!(waited["beginWaits"], 3);
    assert_eq!(waited["beginWaitAnswers"], json!({"tool_in_flight": 2, "compacting": 1}));
    assert_eq!(carried["freezeMs"], 70);
    assert_eq!(carried["via"], "circuit");
    assert_eq!(timing(false).value(80)["carriedRunningTurn"], false);
}

#[test]
fn a_hub_move_asks_about_the_recorded_env_and_keeps_what_its_target_lacks() {
    let info = json!({"manifestEnv": {"names": ["OPENAI_API_KEY"], "preset": "fast"}});
    assert_eq!(env_ask(&info), Some(json!({"names": ["OPENAI_API_KEY"], "preset": "fast"})));
    // Nothing recorded, or the manifest off on the source: nothing asked.
    assert_eq!(env_ask(&json!({})), None);
    assert_eq!(env_ask(&json!({"manifestEnv": {"names": []}})), None);
    // The row a move_out answers carries the names to the asking machine; an older one
    // without them still reads.
    let mut row = Row::new("s1", "vm-b", false);
    row.env_lacking = vec!["GITHUB_TOKEN".into()];
    let sent = serde_json::to_value(&row).unwrap();
    assert_eq!(sent["envLacking"], json!(["GITHUB_TOKEN"]));
    let back: Row = serde_json::from_value(sent).unwrap();
    assert_eq!(back.into_outcome().env_lacking, ["GITHUB_TOKEN"]);
    let old = serde_json::to_value(Row::new("s1", "vm-b", false)).unwrap();
    assert!(old.get("envLacking").is_none());
    assert!(serde_json::from_value::<Row>(old).unwrap().env_lacking.is_empty());
}

#[test]
fn a_hub_move_names_its_folder_as_the_target_can_make_it() {
    let home = Path::new("/home/me");
    let plain = Folder::Plain { cwd: "/home/me/notes/a".into() };
    assert_eq!(folder_value(&plain, home, false).unwrap(), json!({"home": "notes/a"}));
    assert_eq!(folder_value(&plain, home, true).unwrap(), json!({"cwd": "/home/me/notes/a"}));
    let outside = Folder::Plain { cwd: "/srv/x".into() };
    assert!(folder_value(&outside, home, false).is_err());
    let tree = Folder::Worktree {
        repo: "o/n".into(),
        url: "https://github.com/o/n.git".into(),
        branch: "lane/x".into(),
        subdir: "sub".into(),
        dirty: false,
        snapshot: false,
    };
    assert_eq!(
        folder_value(&tree, home, false).unwrap(),
        json!({"repo": "o/n", "url": "https://github.com/o/n.git", "branch": "lane/x", "subdir": "sub"})
    );
    let shared = Folder::Worktree {
        repo: "o/n".into(),
        url: "https://github.com/o/n.git".into(),
        branch: "main".into(),
        subdir: "sub".into(),
        dirty: false,
        snapshot: true,
    };
    assert!(folder_value(&shared, home, false).unwrap_err().to_string().contains("shared default"));
    let detached = Folder::Worktree {
        repo: "o/n".into(),
        url: "https://github.com/o/n.git".into(),
        branch: String::new(),
        subdir: "sub".into(),
        dirty: false,
        snapshot: true,
    };
    assert!(
        folder_value(&detached, home, false).unwrap_err().to_string().contains("detached HEAD")
    );
}

#[test]
fn a_hub_move_receipt_names_each_prep_step_and_the_whole_move() {
    let prep = PrepClock::start();
    let mut timings = json!({"freezeMs": 807});
    prep.finish(&mut timings, [120, 150, 1900], true);
    assert_eq!(timings["prepSteps"], json!({"resolve": 120, "checkout": 30, "precopy": 1750}));
    assert_eq!(timings["prepMs"], json!(1900));
    assert_eq!(timings["staged"], json!(true));
    assert_eq!(timings["freezeMs"], json!(807));
    assert!(timings["totalMs"].as_u64().is_some());
}

#[tokio::test(start_paused = true)]
async fn a_hub_move_stages_its_history_while_it_reads_the_folder() {
    let wait = std::time::Duration::from_millis(1500);
    let started = tokio::time::Instant::now();
    let read = async {
        tokio::time::sleep(wait).await;
        "read"
    };
    let stage = async {
        tokio::time::sleep(wait).await;
        Some("staged")
    };
    assert_eq!(read_while_staging(read, stage, false).await, ("read", Some("staged")));
    // Together, not one after the other (3000 ms).
    assert_eq!(started.elapsed(), wait);

    let staged = std::sync::atomic::AtomicBool::new(false);
    let stage = async {
        staged.store(true, std::sync::atomic::Ordering::SeqCst);
        Some(())
    };
    assert_eq!(read_while_staging(async { 1 }, stage, true).await, (1, None));
    assert!(!staged.load(std::sync::atomic::Ordering::SeqCst), "a dry run stages nothing");
}

#[tokio::test]
async fn the_freeze_rereads_only_a_checkouts_branch_and_changes() {
    // A folder that was no checkout (or a named --cwd) runs no git inside the freeze.
    assert_eq!(frozen_checkout(None).await.unwrap(), None);

    let dir = tempfile::tempdir().unwrap();
    let top = dir.path().canonicalize().unwrap();
    let git = |args: &[&str]| {
        let ok = std::process::Command::new("git")
            .arg("-C")
            .arg(&top)
            .args(args)
            .output()
            .unwrap()
            .status
            .success();
        assert!(ok, "git {args:?}");
    };
    git(&["init", "-q", "-b", "main"]);
    git(&["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "a"]);
    let before = Checkout {
        top: top.clone(),
        branch: Some("main".into()),
        origin: Some("https://example.com/o/r.git".into()),
        dirty: false,
        default_branch: Some("main".into()),
    };
    // The chat switched branch and wrote a file between the first read and the freeze.
    git(&["checkout", "-q", "-b", "work"]);
    std::fs::write(top.join("new.txt"), "x").unwrap();
    let after = frozen_checkout(Some(&before)).await.unwrap().unwrap();
    assert_eq!(after.branch.as_deref(), Some("work"));
    assert!(after.dirty);
    // What cannot change in those seconds is kept, not read again.
    assert_eq!(after.origin, before.origin);
    assert_eq!(after.default_branch, before.default_branch);
    assert_eq!(after.top, top);
}

/// A fake daemon on `socket` (a unix socket; the daemon client is unix-only here): it answers `initialize`, then every other request with `answer`,
/// or closes the connection when that is `None` (a daemon restarting under the move).
#[cfg(unix)] // a unix socket daemon; Windows dials a named pipe
fn fake_daemon(socket: &Path, answer: fn(&str) -> Option<Value>) -> tokio::task::JoinHandle<()> {
    use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader};
    let listener = tokio::net::UnixListener::bind(socket).unwrap();
    tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (read, mut write) = stream.into_split();
        let mut lines = BufReader::new(read).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let msg: Value = serde_json::from_str(&line).unwrap();
            let Some(id) = msg.get("id").cloned() else { continue };
            let m = msg["method"].as_str().unwrap_or_default();
            let reply = if m == "initialize" {
                json!({"jsonrpc": "2.0", "id": id, "result": {"protocolVersion": 1}})
            } else {
                let Some(error) = answer(m) else { return };
                json!({"jsonrpc": "2.0", "id": id, "error": error})
            };
            write.write_all(format!("{reply}\n").as_bytes()).await.unwrap();
        }
    })
}

/// Leo: "so we can move things around. so that just works". A drain's daemon restarted under it
/// (an update) and every chat after was cut on the dead connection. A move whose daemon goes
/// away is sent once more on the next daemon, which the rest of the drain then uses; a move the
/// daemon refuses for any other reason is not sent again.
#[cfg(unix)]
#[tokio::test]
async fn a_move_cut_by_a_daemon_restart_is_sent_again_on_the_next_daemon() {
    let dir = tempfile::tempdir().unwrap();
    let (old_sock, next_sock) = (dir.path().join("old.sock"), dir.path().join("next.sock"));
    let old = fake_daemon(&old_sock, |_| None);
    let next = fake_daemon(&next_sock, |_| Some(json!({"code": -32001, "message": "no chat c1"})));
    let mut src = Client::connect(&old_sock).await.unwrap();
    let next_client = Client::connect(&next_sock).await.unwrap();
    let machine = json!({"daemonId": "d-b", "host": "vm-b"});
    let home = dir.path().to_path_buf();
    let a = args(false, false, false);
    let given = next_client.clone();
    let row = one_across_restart(&mut src, "c1", &a, &home, &machine, || async { Ok(given) }).await;
    assert!(std::sync::Arc::ptr_eq(&src, &next_client), "the drain goes on on the next daemon");
    assert!(!row.daemon_gone, "{:?}", row.error);
    let error = row.error.unwrap_or_default();
    assert!(error.contains("no chat c1"), "the next daemon's answer: {error}");
    // The next daemon's refusal is the move's answer: no third daemon is dialed.
    let row = one_across_restart(&mut src, "c1", &a, &home, &machine, || async {
        panic!("a refusal is not a restart")
    })
    .await;
    assert!(row.error.unwrap_or_default().contains("no chat c1"));
    old.abort();
    next.abort();
}

/// A daemon that answers each method with `answer(method)` (a result, or an error object under
/// `"error"`), and notes every method it was asked.
#[cfg(unix)] // a unix socket daemon, as fake_daemon
fn answering_daemon(
    socket: &Path,
    answer: fn(&str) -> Value,
) -> (tokio::task::JoinHandle<()>, std::sync::Arc<std::sync::Mutex<Vec<String>>>) {
    use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader};
    let asked = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
    let noted = asked.clone();
    let listener = tokio::net::UnixListener::bind(socket).unwrap();
    let task = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (read, mut write) = stream.into_split();
        let mut lines = BufReader::new(read).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let msg: Value = serde_json::from_str(&line).unwrap();
            let Some(id) = msg.get("id").cloned() else { continue };
            let m = msg["method"].as_str().unwrap_or_default().to_owned();
            let reply = if m == "initialize" {
                json!({"jsonrpc": "2.0", "id": id, "result": {"protocolVersion": 1}})
            } else {
                noted.lock().unwrap().push(m.clone());
                let a = answer(&m);
                match a.get("error") {
                    Some(e) => json!({"jsonrpc": "2.0", "id": id, "error": e}),
                    None => json!({"jsonrpc": "2.0", "id": id, "result": a}),
                }
            };
            write.write_all(format!("{reply}\n").as_bytes()).await.unwrap();
        }
    });
    (task, asked)
}

/// The 2026-12-01 00:48Z offload probe: `precopy` took 1296 ms and 1950 ms of a 21 KB move. Its
/// first step was a whole `_acpmux/status` (host pressure over every live chat, each reading in
/// a 1 s budget) only to read a capability. The stage ask is the one request now, its steps
/// carried to the receipt; a daemon that cannot stage refuses it and the move goes whole.
#[cfg(unix)]
#[tokio::test]
async fn a_hub_precopy_asks_only_the_stage_and_keeps_its_steps() {
    let dir = tempfile::tempdir().unwrap();
    let sock = dir.path().join("d.sock");
    let (task, asked) = answering_daemon(&sock, |m| match m {
        "_acpmux/transfer_hub" => json!({"prepareId": "pre-1", "afterSeq": 41, "stageId": "st-1",
                                         "steps": {"prepare": 3, "control": 210, "totalMs": 213,
                                                   "target": {"dial": 90, "pages": 40}}}),
        _ => json!({"error": {"code": -32601, "message": "not asked for"}}),
    });
    let src = Client::connect(&sock).await.unwrap();
    let (staged, steps) = precopy(&src, "c1", "d-b", None).await;
    let staged = staged.expect("staged");
    assert_eq!((staged.prepare_id.as_str(), staged.after_seq), ("pre-1", 41));
    assert_eq!(staged.stage_id, "st-1");
    assert_eq!(steps.unwrap()["target"]["dial"], json!(90));
    assert_eq!(*asked.lock().unwrap(), vec!["_acpmux/transfer_hub".to_owned()], "no status read");
    task.abort();

    // A source daemon too old to stage refuses the ask: no stage, a whole move.
    let sock = dir.path().join("old.sock");
    let (task, _) = answering_daemon(
        &sock,
        |_| json!({"error": {"code": -32602, "message": "transfer: bad path \"\""}}),
    );
    let src = Client::connect(&sock).await.unwrap();
    let (staged, steps) = precopy(&src, "c1", "d-b", None).await;
    assert!(staged.is_none() && steps.is_none());
    task.abort();
}

#[test]
fn hub_history_later_triggers_for_large_or_forked_chats_and_honors_env_override() {
    assert_eq!(hub_history_later_turns_with(&json!({"historyBytes": 1024}), None), None);
    assert_eq!(
        hub_history_later_turns_with(&json!({"historyBytes": AUTO_HISTORY_LATER_BYTES}), None),
        Some(AUTO_HISTORY_LATER_KEEP_TURNS)
    );
    assert_eq!(
        hub_history_later_turns_with(&json!({"historyBytes": 1024, "forkSeq": 42}), None),
        Some(AUTO_HISTORY_LATER_KEEP_TURNS)
    );
    // Explicit override: 0 disables even for huge forks; N > 0 enables even for small chats.
    assert_eq!(
        hub_history_later_turns_with(&json!({"historyBytes": 100 << 20, "forkSeq": 42}), Some("0")),
        None
    );
    assert_eq!(hub_history_later_turns_with(&json!({"historyBytes": 10}), Some("2")), Some(2));
}

#[cfg(unix)]
#[tokio::test]
async fn a_hub_precopy_threads_history_later_and_reads_flag() {
    let dir = tempfile::tempdir().unwrap();
    let sock = dir.path().join("hl.sock");
    let (task, _) = answering_daemon(&sock, |m| match m {
        "_acpmux/transfer_hub" => json!({
            "prepareId": "pre-hl",
            "afterSeq": 99,
            "stageId": "st-hl",
            "historyLater": true,
            "steps": {"prepare": 2, "control": 10, "totalMs": 12}
        }),
        _ => json!({"error": {"code": -32601, "message": "not asked for"}}),
    });
    let src = Client::connect(&sock).await.unwrap();
    let (staged, _) = precopy(&src, "c1", "d-b", Some(4)).await;
    let staged = staged.expect("staged");
    assert_eq!(staged.prepare_id, "pre-hl");
    assert_eq!(staged.after_seq, 99);
    assert_eq!(staged.stage_id, "st-hl");
    assert!(staged.history_later, "history_later must be propagated from stage reply");
    task.abort();
}
