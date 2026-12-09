//! `acpmux machine drain` end to end: two real daemons, the real moves, a stand-in ssh. A
//! machine of twenty chats (plain ones, drafts, timers, a task that ends, chats that report to
//! one another) is emptied of everything that can leave, every chat that stays is named with
//! what holds it, and no chat is lost or runs twice, also when the drain is cut mid-way.
use super::*;

/// A chat in its own folder under the source's home, prompted once so it has a history.
async fn chat(src: &mut Rpc, source: &Daemon, n: usize) -> String {
    let cwd = daemon_env::home(&source.home).join(format!("drain-{n}"));
    std::fs::create_dir_all(&cwd).unwrap();
    std::fs::write(cwd.join("notes.txt"), format!("notes of chat {n}\n")).unwrap();
    let made = src.call("session/new", json!({"cwd": cwd, "mcpServers": []})).await;
    let id = made["sessionId"].as_str().unwrap_or_else(|| panic!("{made}")).to_owned();
    src.call("session/prompt", session_move::prompt(&id, &format!("p-{n}"), "hi")).await;
    id
}

/// A connection that is the chat `id`'s own agent: it proves the chat's caller token, which the
/// stand-in agent says when asked. A chat's background tasks are its own (`server/bg_tasks.rs`).
async fn as_chat(src: &mut Rpc, socket: &Path, id: &str) -> Rpc {
    src.call("session/prompt", session_move::prompt(id, "p-env", "env: ACPMUX_SESSION_TOKEN"))
        .await;
    let said = src.texts(id, "agent_message_chunk").await;
    let token = said
        .iter()
        .find_map(|t| t.strip_prefix("ACPMUX_SESSION_TOKEN="))
        .unwrap_or_else(|| panic!("the agent said its token: {said:?}"))
        .to_owned();
    let s = tokio::net::UnixStream::connect(socket).await.expect("connect to daemon socket");
    let (rd, wr) = s.into_split();
    let mut rpc = Rpc { lines: tokio::io::BufReader::new(rd).lines(), wr, next: 0 };
    let caller = json!({"callerSession": {"sessionId": id, "token": token}});
    rpc.call("initialize", json!({"protocolVersion": 1, "_meta": {"acpmux": caller}})).await;
    rpc
}

/// Starts `command` as a background task of the chat `id`, and keeps the chat's connection.
async fn task(src: &mut Rpc, source: &Daemon, id: &str, command: &str) -> Rpc {
    let mut own = as_chat(src, &source.socket, id).await;
    let made = own.call("_acpmux/bg/start", json!({"sessionId": id, "command": command})).await;
    assert!(made["id"].is_string(), "{made}");
    own
}

fn drain(source: &Daemon, args: &[&str]) -> tokio::process::Command {
    let mut command = daemon_env::tokio_command(&source.home, daemon_env::Agents::Deny);
    command
        .args(["--json", "machine"])
        .args(args)
        .env(
            "PATH",
            format!("{}:{}", source.home.join("bin").display(), daemon_env::bare_path(&[])),
        )
        .env("ACPMUX_HOME", &source.home)
        .env("ACPMUX_SOCKET", &source.socket)
        .kill_on_drop(true);
    command
}

async fn report_of(mut command: tokio::process::Command, bound: u64) -> (bool, Value) {
    let out = tokio::time::timeout(Duration::from_secs(bound), command.output())
        .await
        .expect("the drain ended")
        .expect("run the drain");
    let stdout = String::from_utf8_lossy(&out.stdout);
    let report = serde_json::from_str::<Value>(stdout.trim()).unwrap_or_else(|_| {
        panic!("stdout={stdout} stderr={}", String::from_utf8_lossy(&out.stderr))
    });
    (out.status.success(), report)
}

/// Where each of `ids` is open: on the source, on the target, or both (never both). A chat its
/// move froze on the source (`moving`) takes no prompt there (`hub/queue.rs` `moving_error`), so
/// it is not open there: a cut between the target's finish and the source's commit leaves it
/// frozen on the source and open on the target until the move is committed
/// (`hub/transfer_watch.rs`, or the next run's `cli/run/move_end.rs`).
async fn open_on(src: &mut Rpc, dst: &mut Rpc, ids: &[String]) -> Vec<(bool, bool)> {
    let mut out = Vec::new();
    for id in ids {
        let here = src.call("_acpmux/info", json!({"sessionIds": [id], "row": true})).await;
        let row = &here["rows"][0];
        let on_source =
            row["status"] != "closed" && row["movedTo"].is_null() && row["moving"] != true;
        let there = dst.call("_acpmux/info", json!({"sessionIds": [id], "row": true})).await;
        let on_target =
            there["rows"][0]["sessionId"] == id.as_str() && there["rows"][0]["status"] != "closed";
        out.push((on_source, on_target));
    }
    out
}

#[tokio::test]
async fn a_drain_empties_a_machine_of_twenty_chats_and_names_every_one_that_stays() {
    let target = Daemon::start("drain-target").await;
    let source = Daemon::with_peer("drain-source", Some(&target)).await;
    let mut src = Rpc::connect(&source.socket).await;
    let mut ids = Vec::new();
    for n in 0..20 {
        ids.push(chat(&mut src, &source, n).await);
    }
    // 0..3: a draft each. 12, 13: a task that ends in a few seconds. 14..17: a long timer.
    // 17: a command that does not end. 18, 19: report to chat 0.
    for id in &ids[0..3] {
        src.call("_acpmux/draft_set", json!({"sessionId": id, "text": "unsent words"})).await;
    }
    let mut own = Vec::new();
    for id in &ids[12..14] {
        own.push(task(&mut src, &source, id, "sleep 4; echo done").await);
    }
    for id in &ids[14..17] {
        own.push(task(&mut src, &source, id, "sleep 3600").await);
    }
    own.push(task(&mut src, &source, &ids[17], "tail -f /dev/null").await);
    for id in &ids[18..20] {
        let tagged = src
            .call("_acpmux/tag", json!({"sessionId": id, "set": {"lane.reportsTo": ids[0]}}))
            .await;
        assert!(tagged.get("error").is_none(), "{tagged}");
    }

    // The plan first: it changes nothing.
    let (ok, plan) =
        report_of(drain(&source, &["drain", "local", "--to", "target", "--dry-run"]), 60).await;
    assert!(ok, "{plan}");
    assert_eq!(plan["sessions"].as_array().map(Vec::len), Some(20), "{plan}");
    assert!(
        open_on(&mut src, &mut Rpc::connect(&target.socket).await, &ids)
            .await
            .iter()
            .all(|at| *at == (true, false))
    );

    let started = std::time::Instant::now();
    let (ok, report) =
        report_of(drain(&source, &["drain", "local", "--to", "target", "--wait", "40s"]), 240)
            .await;
    let took = started.elapsed();
    assert!(!ok, "chats stay, so the drain says the machine is not empty: {report}");
    let mut dst = Rpc::connect(&target.socket).await;
    let at = open_on(&mut src, &mut dst, &ids).await;
    // No chat is lost, and none is open on both machines.
    for (n, place) in at.iter().enumerate() {
        assert!(place.0 != place.1, "chat {n} is open on exactly one machine: {place:?} {report}");
    }
    let moved: Vec<usize> = (0..20).filter(|n| at[*n].1).collect();
    // 1..14 hold nothing a move loses (12 and 13 once their task ended). 0 is reported to,
    // 14..18 run a timer or a command, 18 and 19 report: each stays, named.
    assert_eq!(moved, (1..14).collect::<Vec<_>>(), "{report}");
    assert_eq!(report["moved"].as_array().map(Vec::len), Some(13), "{report}");
    assert_eq!(report["empty"], false);
    let stays = report["stays"].as_array().unwrap();
    assert_eq!(stays.len(), 7, "{report}");
    let why_of = |n: usize| {
        let stay = stays.iter().find(|s| s["sessionId"] == ids[n].as_str());
        stay.unwrap_or_else(|| panic!("chat {n} stays: {report}"))["why"].to_string()
    };
    assert!(why_of(0).contains("2 chats report to it"), "{}", why_of(0));
    assert!(why_of(14).contains("a timer `sleep 3600`"), "{}", why_of(14));
    assert!(why_of(17).contains("task `tail -f /dev/null`"), "{}", why_of(17));
    assert!(why_of(18).contains("it reports to"), "{}", why_of(18));
    assert!(report["lost"].as_array().unwrap().is_empty(), "{report}");
    // What moved kept its history, its draft and its folder's files.
    for n in &moved {
        let id = &ids[*n];
        let said = dst.texts(id, "user_message").await;
        assert_eq!(said[0], "hi", "chat {n}: {said:?}");
        assert_eq!(said.len(), if *n >= 12 { 2 } else { 1 }, "chat {n} has its history once");
        let info = dst.call("_acpmux/info", json!({"sessionId": id})).await;
        let notes = Path::new(info["cwd"].as_str().unwrap()).join("notes.txt");
        let text = std::fs::read_to_string(&notes).unwrap_or_else(|e| panic!("{notes:?}: {e}"));
        assert_eq!(text, format!("notes of chat {n}\n"));
    }
    for id in &ids[1..3] {
        let draft = dst.call("_acpmux/draft_get", json!({"sessionId": id})).await;
        assert_eq!(draft["draft"], "unsent words");
    }
    // What stays still runs what it ran.
    for (id, own) in ids[14..18].iter().zip(own.iter_mut().skip(2)) {
        let list = own.call("_acpmux/bg/list", json!({"sessionId": id})).await;
        let running = list["tasks"].as_array().unwrap().iter().filter(|t| t["endedAt"].is_null());
        assert_eq!(running.count(), 1, "{list}");
    }
    eprintln!(
        "host drain duress: 20 chats, {} moved, {} stay, 0 lost, {:.1}s wall; unavailable ms {}",
        moved.len(),
        stays.len(),
        took.as_secs_f64(),
        report["unavailableMs"]
    );

    // The hold stands until undrain, and a second drain resumes with nothing new to move.
    let (ok, again) =
        report_of(drain(&source, &["drain", "local", "--to", "target", "--wait", "1s"]), 120).await;
    assert!(!ok);
    assert_eq!(again["moved"].as_array().map(Vec::len), Some(13), "the same drain: {again}");
    let (ok, released) = report_of(drain(&source, &["undrain", "local"]), 30).await;
    assert!(ok && released["released"] == true && released["moved"] == 13, "{released}");
}

#[tokio::test]
async fn a_drain_cut_mid_way_resumes_and_no_chat_is_lost_or_runs_twice() {
    let target = Daemon::start("drain-cut-target").await;
    let source = Daemon::with_peer("drain-cut-source", Some(&target)).await;
    let mut src = Rpc::connect(&source.socket).await;
    let mut ids = Vec::new();
    for n in 0..12 {
        ids.push(chat(&mut src, &source, n).await);
    }
    // The drain in a process group of its own, so the cut takes its moves and their ssh
    // forwards with it: both daemons lose the client mid-transfer, as when the link drops.
    let mut command = drain(&source, &["drain", "local", "--to", "target"]);
    command
        .process_group(0)
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null());
    let mut child = command.spawn().expect("start the drain");
    let pid = child.id().expect("its pid") as i32;
    let log = source.home.join("host-drain.jsonl");
    let deadline = tokio::time::Instant::now() + Duration::from_secs(90);
    // Cut once the first move has landed and others are under way.
    while std::fs::read_to_string(&log).unwrap_or_default().lines().count() < 1 {
        assert!(tokio::time::Instant::now() < deadline, "no move landed");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    // SAFETY: a signal to the process group this test started.
    unsafe { libc::killpg(pid, libc::SIGKILL) };
    let _ = child.wait().await;
    let mut dst = Rpc::connect(&target.socket).await;
    let cut = open_on(&mut src, &mut dst, &ids).await;
    let landed = cut.iter().filter(|at| at.1).count();
    assert!(cut.iter().all(|at| !(at.0 && at.1)), "no chat is open on both: {cut:?}");

    // Run again: it resumes. A move the cut left half done ends by itself first
    // (`transfer_watch.rs`), so the drain may need more than one pass.
    let started = std::time::Instant::now();
    let (ok, report) = report_of(drain(&source, &["drain", "local", "--to", "target"]), 240).await;
    assert!(ok, "{report}");
    assert_eq!(report["empty"], true, "{report}");
    let at = open_on(&mut src, &mut dst, &ids).await;
    assert!(at.iter().all(|place| *place == (false, true)), "every chat is on the target: {at:?}");
    for (n, id) in ids.iter().enumerate() {
        assert_eq!(dst.texts(id, "user_message").await, ["hi"], "chat {n} has its history once");
        // Its move ended: the source does not still hold it frozen, uncommitted.
        let here = src.call("_acpmux/info", json!({"sessionIds": [id], "row": true})).await;
        assert_ne!(here["rows"][0]["moving"], true, "chat {n}'s move was committed: {here}");
    }
    eprintln!(
        "host drain cut: 12 chats, {landed} landed before the cut, all 12 on the target after the \
         resume in {:.1}s; unavailable ms {}",
        started.elapsed().as_secs_f64(),
        report["unavailableMs"]
    );
}
