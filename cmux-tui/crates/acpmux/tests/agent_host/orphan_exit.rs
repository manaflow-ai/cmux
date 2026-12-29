//! A host whose daemon never comes back ends once its agent is idle (`SpawnSpec::orphan_exit`),
//! never while a controller is connected and never mid-turn: hosts outlive their daemon on
//! purpose (an update, a crash, a restart, the app's Quit), but with nothing to adopt them they
//! ran forever (Leo, 2026-10-30: "Just remove the old damemons").

use super::*;

/// The test's wait for a controller, far below the daemon's ([`agent_host::ORPHAN_IDLE`]).
const WAIT: Duration = Duration::from_millis(1000);

fn orphan_spec(dir: &Path, session: &str) -> SpawnSpec {
    let mut spec = spec(dir, session);
    spec.orphan_exit = Some(agent_host::OrphanExit {
        idle_ms: WAIT.as_millis() as u64,
        servers: Vec::new(),
        path: String::new(),
        cwd: std::path::PathBuf::new(),
    });
    spec
}

fn live(dir: &Path, record: &HostRecord) -> bool {
    agent_host::liveness(&dir.join("hosts"), &record.session_id, &record.start_nonce)
        == Liveness::Live
}

/// Whether the host ended within `within` (test polling): one that never ends fails the test
/// instead of holding it.
async fn ends_within(dir: &Path, record: &HostRecord, within: Duration) -> bool {
    let deadline = std::time::Instant::now() + within;
    while live(dir, record) {
        if std::time::Instant::now() >= deadline {
            return false;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    true
}

/// `initialize` and `session/new`, every entry logged: the session's id.
async fn started(owner: &Link, dir: &Path, logged: &mut u64) -> String {
    request(owner, 1, "initialize", json!({"protocolVersion": 1})).await;
    read_until(owner, logged, |e| is_response(e, 1)).await;
    request(owner, 2, "session/new", json!({"cwd": dir, "mcpServers": []})).await;
    let new = read_until(owner, logged, |e| is_response(e, 2)).await;
    let Entry::In { msg } = &new.last().unwrap().1 else { unreachable!() };
    msg["result"]["sessionId"].as_str().unwrap().to_owned()
}

#[tokio::test]
async fn an_idle_host_whose_controller_is_gone_ends_after_its_wait() {
    let _env = crate::env_guard::read().await;
    let dir = scratch("orph-idle");
    let record = link::spawn(&launcher(), &orphan_spec(&dir, "s-orph-idle")).await.unwrap();
    let (owner, _) = connected(&record, 0).await;
    let mut logged = 0;
    started(&owner, &dir, &mut logged).await;
    // Every entry's ack is on the host's socket, as a daemon's long since are.
    owner.ack_written(logged, Duration::from_secs(10)).await.unwrap();
    // The daemon dies: no detach, and no daemon comes back.
    drop(owner);
    tokio::time::sleep(WAIT / 4).await;
    assert!(live(&dir, &record), "the host ended before its wait");
    assert!(
        ends_within(&dir, &record, Duration::from_secs(15)).await,
        "the idle host outlived its wait"
    );
    assert!(
        !agent_host::record_path(&dir.join("hosts"), "s-orph-idle").exists(),
        "the host left its record behind"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn a_host_with_its_controller_connected_never_ends_for_idleness() {
    let _env = crate::env_guard::read().await;
    let dir = scratch("orph-kept");
    let record = link::spawn(&launcher(), &orphan_spec(&dir, "s-orph-kept")).await.unwrap();
    let lock = live_lock(&dir, &record);
    let (owner, _) = connected(&record, 0).await;
    let mut logged = 0;
    started(&owner, &dir, &mut logged).await;
    tokio::time::sleep(WAIT * 3).await;
    assert!(live(&dir, &record), "an idle host ended while its controller was connected");
    // A restarted daemon reconnects within its wait: the wait starts again from there.
    owner.detach().await.expect("detach acknowledged");
    tokio::time::sleep(WAIT / 2).await;
    let (next, _) = connected(&record, logged).await;
    tokio::time::sleep(WAIT * 2).await;
    assert!(live(&dir, &record), "a host ended though a daemon came back within its wait");
    next.terminate(Duration::from_millis(500)).await.unwrap();
    read_until(&next, &mut logged, |e| matches!(e, Entry::Exit { .. })).await;
    wait_dead(lock).await;
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn a_host_keeps_a_running_turn_and_its_unlogged_end_for_the_next_daemon() {
    let _env = crate::env_guard::read().await;
    let dir = scratch("orph-turn");
    let record = link::spawn(&launcher(), &orphan_spec(&dir, "s-orph-turn")).await.unwrap();
    let (first, _) = connected(&record, 0).await;
    let mut logged = 0;
    let sid = started(&first, &dir, &mut logged).await;
    let gate = dir.join("gate");
    make_fifo(&gate);
    let prompt = json!({"sessionId": sid, "prompt": [{"type":"text","text": format!("gate: {}", gate.display())}]});
    request(&first, 3, "session/prompt", prompt).await;
    read_until(&first, &mut logged, |e| chunk_text(e).as_deref() == Some("before-gate")).await;
    // The daemon dies mid-turn.
    drop(first);
    tokio::time::sleep(WAIT * 3).await;
    assert!(live(&dir, &record), "the host ended mid-turn");
    // The turn ends with no daemon: its end is in no log yet.
    std::fs::write(&gate, b"go").unwrap();
    tokio::time::sleep(WAIT * 3).await;
    assert!(live(&dir, &record), "the host ended with output no daemon logged");
    // A daemon comes back, logs the turn's end and hands the host off (the app's Quit); none
    // comes back again, and now the agent is idle.
    let (second, _) = connected(&record, logged).await;
    let rest = read_until(&second, &mut logged, |e| is_response(e, 3)).await;
    assert!(rest.iter().any(|(_, e)| chunk_text(e).as_deref() == Some("after-gate")), "{rest:?}");
    second.detach().await.expect("detach acknowledged");
    drop(second);
    assert!(
        ends_within(&dir, &record, Duration::from_secs(15)).await,
        "the idle host outlived its wait"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

/// A daemon that died after it started a host but before it connected: the harness never wrote
/// a line, so no event ever came. The host's wait starts as it starts serving (review 1).
#[tokio::test]
async fn a_host_no_controller_ever_reached_ends_after_its_wait() {
    let _env = crate::env_guard::read().await;
    let dir = scratch("orph-never");
    let record = link::spawn(&launcher(), &orphan_spec(&dir, "s-orph-never")).await.unwrap();
    assert!(
        ends_within(&dir, &record, Duration::from_secs(15)).await,
        "a host no controller reached outlived its wait"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

/// A daemon that connects while the host ends its harness (between SIGTERM and SIGKILL) is
/// answered only once the harness's exit is in, so it never starts a turn on a dying harness and
/// is told it exited; it logs the exit and the host ends as every host does (review 4).
#[tokio::test]
async fn a_daemon_connecting_while_the_harness_ends_is_told_it_exited() {
    let _env = crate::env_guard::read().await;
    let dir = scratch("orph-late");
    let term = dir.join("term");
    let agent = dir.join("agent");
    // Notes its SIGTERM and runs on until the SIGKILL, with nothing running under it (the
    // census would keep a harness with a child up).
    write_executable(
        &agent,
        "#!/usr/bin/env python3\nimport os, signal, sys\n\
         signal.signal(signal.SIGTERM, lambda *_: open(os.environ['TERM_NOTE'], 'w').close())\n\
         while True: signal.pause()\n",
    );
    let mut launch = orphan_spec(&dir, "s-orph-late");
    launch.program = agent.to_string_lossy().into_owned();
    launch.args.clear();
    launch.env.push(("TERM_NOTE".into(), term.to_string_lossy().into_owned()));
    let record = link::spawn(&launcher(), &launch).await.unwrap();
    let lock = live_lock(&dir, &record);
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    while !term.exists() {
        assert!(std::time::Instant::now() < deadline, "the idle host never ended its harness");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let (late, adopted) = connected(&record, 0).await;
    // The harness wrote nothing: its exit is the one entry, numbered before the answer. (A
    // killed harness's `exited` is `Some(None)`, which reads back as none on the wire.)
    assert_eq!(adopted.last_h, 1, "a hello during the end was answered before the exit");
    let mut logged = 0;
    read_until(&late, &mut logged, |e| matches!(e, Entry::Exit { .. })).await;
    wait_dead(lock).await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// What the harness writes as it ends (on its SIGTERM) is kept for a daemon for one more wait:
/// one that connects then logs it with the exit (review 5).
#[tokio::test]
async fn what_the_harness_writes_as_it_ends_waits_for_a_daemon() {
    let _env = crate::env_guard::read().await;
    let dir = scratch("orph-last");
    let agent = dir.join("agent");
    write_executable(
        &agent,
        "#!/usr/bin/env python3\nimport signal, sys\n\
         def last(*_):\n    \
         print('{\"jsonrpc\":\"2.0\",\"method\":\"note\",\"params\":{\"text\":\"bye\"}}', flush=True)\n    \
         sys.exit(0)\n\
         signal.signal(signal.SIGTERM, last)\n\
         while True: signal.pause()\n",
    );
    let mut launch = orphan_spec(&dir, "s-orph-last");
    launch.program = agent.to_string_lossy().into_owned();
    launch.args.clear();
    let record = link::spawn(&launcher(), &launch).await.unwrap();
    let lock = live_lock(&dir, &record);
    let harness = record.harness_pid.unwrap() as i32;
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    // SAFETY: signal 0 only checks that the harness still exists.
    while unsafe { libc::kill(harness, 0) } == 0 {
        assert!(std::time::Instant::now() < deadline, "the idle host never ended its harness");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    tokio::time::sleep(WAIT / 2).await;
    assert!(live(&dir, &record), "the host let go of its harness's last line at once");
    let (late, _) = connected(&record, 0).await;
    let mut logged = 0;
    let read = read_until(&late, &mut logged, |e| matches!(e, Entry::Exit { .. })).await;
    assert!(read.iter().any(|(_, e)| format!("{e:?}").contains("bye")), "{read:?}");
    wait_dead(lock).await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// What the harness writes as it ends can be more than the buffer cap holds with no daemon to
/// read it: the exit entry then never comes, and the host ends at the end's own deadline
/// instead of running on for good (review 6).
#[tokio::test]
async fn an_end_whose_output_the_buffer_cap_holds_back_still_ends() {
    let _env = crate::env_guard::read().await;
    let dir = scratch("orph-cap");
    let agent = dir.join("agent");
    write_executable(
        &agent,
        "#!/usr/bin/env python3\nimport signal, sys\n\
         def last(*_):\n    \
         for i in range(400):\n        \
         print('{\"jsonrpc\":\"2.0\",\"method\":\"note\",\"params\":{\"text\":\"%s\"}}' % ('x' * 64), flush=True)\n    \
         sys.exit(0)\n\
         signal.signal(signal.SIGTERM, last)\n\
         while True: signal.pause()\n",
    );
    let mut launch = orphan_spec(&dir, "s-orph-cap");
    launch.program = agent.to_string_lossy().into_owned();
    launch.args.clear();
    launch.buffer_cap = 4096;
    let record = link::spawn(&launcher(), &launch).await.unwrap();
    assert!(
        ends_within(&dir, &record, Duration::from_secs(20)).await,
        "a host whose last output the buffer cap held back outlived its end"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

/// A daemon that connects while the host ends a harness whose last output is more than the
/// buffer cap holds is answered: it drains that output, so the exit entry can come, and it reads
/// every line up to the exit (review of #30897: a hold until the exit entry alone would wait for
/// an exit that waits for this daemon).
#[tokio::test]
async fn a_daemon_connecting_during_a_capped_end_reads_every_line_and_the_exit() {
    let _env = crate::env_guard::read().await;
    let dir = scratch("orph-cap-late");
    let term = dir.join("term");
    let agent = dir.join("agent");
    write_executable(
        &agent,
        "#!/usr/bin/env python3\nimport os, signal, sys\n\
         def last(*_):\n    \
         open(os.environ['TERM_NOTE'], 'w').close()\n    \
         for i in range(400):\n        \
         print('{\"jsonrpc\":\"2.0\",\"method\":\"note\",\"params\":{\"n\":%d,\"text\":\"%s\"}}' % (i, 'x' * 64), flush=True)\n    \
         sys.exit(0)\n\
         signal.signal(signal.SIGTERM, last)\n\
         while True: signal.pause()\n",
    );
    let mut launch = orphan_spec(&dir, "s-orph-cap-late");
    launch.program = agent.to_string_lossy().into_owned();
    launch.args.clear();
    launch.buffer_cap = 4096;
    launch.env.push(("TERM_NOTE".into(), term.to_string_lossy().into_owned()));
    let record = link::spawn(&launcher(), &launch).await.unwrap();
    let lock = live_lock(&dir, &record);
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    while !term.exists() {
        assert!(std::time::Instant::now() < deadline, "the idle host never ended its harness");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let (late, _) = tokio::time::timeout(Duration::from_secs(20), connected(&record, 0))
        .await
        .expect("a daemon that connected during the end was never answered");
    let mut logged = 0;
    let read = read_until(&late, &mut logged, |e| matches!(e, Entry::Exit { .. })).await;
    let notes = read.iter().filter(|(_, e)| format!("{e:?}").contains("\"note\"")).count();
    assert_eq!(notes, 400, "every line the harness wrote as it ended comes before the exit");
    wait_dead(lock).await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// A non-Claude ACP harness (`translator: None`) running an in-process background subagent
/// (`subagent_spawned`) must not be orphan-killed after its parent turn ends while the daemon is
/// disconnected, and exits cleanly once the subagent finishes (`subagent_state_update`).
#[tokio::test]
async fn a_non_claude_host_with_live_acp_subagent_outlives_wait_until_subagent_ends() {
    let _env = crate::env_guard::read().await;
    let dir = scratch("orph-acp-sub");
    let finish = dir.join("finish");
    let agent = dir.join("agent");
    write_executable(
        &agent,
        "#!/usr/bin/env python3\nimport json, os, sys, threading, time\n\
         finish = os.environ['FINISH_FILE']\n\
         def emit(obj): print(json.dumps(obj), flush=True)\n\
         def finish_later(sid):\n    \
             while not os.path.exists(finish): time.sleep(0.05)\n    \
             emit({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':sid,'update':{'sessionUpdate':'subagent_state_update','subagentSessionId':'s1/bg-1','state':'completed'}}})\n\
         for line in sys.stdin:\n    \
             msg = json.loads(line)\n    \
             m = msg.get('method')\n    \
             mid = msg.get('id')\n    \
             if m == 'initialize': emit({'jsonrpc':'2.0','id':mid,'result':{'protocolVersion':1}})\n    \
             elif m == 'session/new': emit({'jsonrpc':'2.0','id':mid,'result':{'sessionId':'s1'}})\n    \
             elif m == 'session/prompt':\n        \
                 emit({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'s1','update':{'sessionUpdate':'subagent_spawned','subagentSessionId':'s1/bg-1','background':True}}})\n        \
                 emit({'jsonrpc':'2.0','id':mid,'result':{'stopReason':'end_turn'}})\n        \
                 threading.Thread(target=finish_later, args=('s1',), daemon=True).start()\n",
    );
    let mut launch = orphan_spec(&dir, "s-orph-acp-sub");
    launch.program = agent.to_string_lossy().into_owned();
    launch.args.clear();
    launch.env.push(("FINISH_FILE".into(), finish.to_string_lossy().into_owned()));
    let record = link::spawn(&launcher(), &launch).await.unwrap();
    let (owner, _) = connected(&record, 0).await;
    let mut logged = 0;
    let sid = started(&owner, &dir, &mut logged).await;
    request(
        &owner,
        3,
        "session/prompt",
        json!({"sessionId": sid, "prompt": [{"type": "text", "text": "go"}]}),
    )
    .await;
    read_until(&owner, &mut logged, |e| is_response(e, 3)).await;
    owner.ack_written(logged, Duration::from_secs(10)).await.unwrap();
    // Controller disconnects while the parent turn is idle (`open` is empty), but `s1/bg-1` runs.
    drop(owner);
    tokio::time::sleep(WAIT * 2 + Duration::from_millis(400)).await;
    assert!(
        live(&dir, &record),
        "non-Claude host killed its harness while a background ACP subagent was still running"
    );
    // Finish the subagent, reconnect to ack its completion notification, then disconnect again.
    std::fs::write(&finish, b"done").unwrap();
    let (next, _) = connected(&record, logged).await;
    read_until(&next, &mut logged, |e| format!("{e:?}").contains("subagent_state_update")).await;
    next.ack_written(logged, Duration::from_secs(10)).await.unwrap();
    drop(next);
    assert!(
        ends_within(&dir, &record, Duration::from_secs(15)).await,
        "non-Claude host failed to exit after its background ACP subagent completed"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

/// An Antigravity-style ACP harness (`translator: None`) that spawns a background subagent via
/// `invoke_subagent` (returning a child `conversationId` + `logAbsoluteUri`) must not be
/// orphan-killed while the child is still running, and reconciles completion from the child's
/// `transcript.jsonl` once the child finishes so the orphaned host still cleans up.
#[tokio::test]
async fn an_antigravity_host_with_live_invoke_subagent_outlives_wait_and_ends_when_transcript_completes()
 {
    let _env = crate::env_guard::read().await;
    let dir = scratch("orph-agy-sub");
    let cid = "7d937ffe-46a3-4a30-a067-e04b3951b29d";
    let log_dir =
        dir.join(".gemini/antigravity-cli/brain").join(cid).join(".system_generated/logs");
    std::fs::create_dir_all(&log_dir).unwrap();
    let transcript = log_dir.join("transcript.jsonl");
    std::fs::write(
        &transcript,
        "{\"type\":\"SYSTEM_MESSAGE\",\"status\":\"DONE\",\"content\":\"Begin\"}\n\
         {\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"tool_calls\":[{\"name\":\"read_file\"}]}\n",
    )
    .unwrap();
    let agent = dir.join("agent");
    write_executable(
        &agent,
        "#!/usr/bin/env python3\nimport json, os, sys\n\
         cid = os.environ['CHILD_CID']\n\
         uri = 'file://' + os.environ['CHILD_LOG']\n\
         def emit(obj): print(json.dumps(obj), flush=True)\n\
         for line in sys.stdin:\n    \
             msg = json.loads(line)\n    \
             m = msg.get('method')\n    \
             mid = msg.get('id')\n    \
             if m == 'initialize': emit({'jsonrpc':'2.0','id':mid,'result':{'protocolVersion':1}})\n    \
             elif m == 'session/new': emit({'jsonrpc':'2.0','id':mid,'result':{'sessionId':'s1'}})\n    \
             elif m == 'session/prompt':\n        \
                 emit({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'s1','update':{'sessionUpdate':'tool_call','toolCallId':'call_1','name':'invoke_subagent','status':'in_progress'}}})\n        \
                 emit({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'s1','update':{'sessionUpdate':'tool_call_update','toolCallId':'call_1','status':'completed','rawOutput':'Created the following subagent:\\n' + json.dumps({'conversationId': cid, 'logAbsoluteUri': uri})}}})\n        \
                 emit({'jsonrpc':'2.0','id':mid,'result':{'stopReason':'end_turn'}})\n",
    );
    let mut launch = orphan_spec(&dir, "s-orph-agy-sub");
    launch.program = agent.to_string_lossy().into_owned();
    launch.args.clear();
    launch.env.push(("HOME".into(), dir.to_string_lossy().into_owned()));
    launch.env.push(("CHILD_CID".into(), cid.into()));
    launch.env.push(("CHILD_LOG".into(), transcript.to_string_lossy().into_owned()));
    let record = link::spawn(&launcher(), &launch).await.unwrap();
    let (owner, _) = connected(&record, 0).await;
    let mut logged = 0;
    let sid = started(&owner, &dir, &mut logged).await;
    request(
        &owner,
        3,
        "session/prompt",
        json!({"sessionId": sid, "prompt": [{"type": "text", "text": "spawn"}]}),
    )
    .await;
    read_until(&owner, &mut logged, |e| is_response(e, 3)).await;
    owner.ack_written(logged, Duration::from_secs(10)).await.unwrap();
    drop(owner);
    // While child transcript is still running, the orphaned host must stay alive past its wait.
    tokio::time::sleep(WAIT * 2 + Duration::from_millis(400)).await;
    assert!(
        live(&dir, &record),
        "Antigravity host killed its harness while an in-process invoke_subagent child was running"
    );
    // Once the child writes its final DONE step to transcript.jsonl, the host reconciles and exits.
    {
        use std::io::Write;
        let mut f = std::fs::OpenOptions::new().append(true).open(&transcript).unwrap();
        writeln!(
            f,
            "{{\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"content\":\"Finished.\"}}"
        )
        .unwrap();
    }
    assert!(
        ends_within(&dir, &record, Duration::from_secs(15)).await,
        "Antigravity host failed to exit after its child transcript settled DONE"
    );
    let _ = std::fs::remove_dir_all(&dir);
}
