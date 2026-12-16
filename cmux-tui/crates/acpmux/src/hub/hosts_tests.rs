#![cfg(acpmux_tests_hub)]
//! Adopting a host after a restart reads its chat's log (`open_work`, `last_host_seq`, the
//! remote env check, the process table). Those reads parse only the records they fold: a long
//! log is mostly closed turns' agent output (big-red, 2026-10-27: 84 hosted chats, 30 GB of
//! logs, a full core for minutes after each restart).

use super::*;
use crate::config::{Config, StoreMode};
use crate::store::{EventRecord, PARSED_LINES};

/// Sessions and closed turns per session the bench builds; each turn streams `UPDATES` tool
/// updates of about 1.5 KB, as a coding agent's log does.
const SESSIONS: usize = 4;
const TURNS: u64 = 50;
const UPDATES: u64 = 200;

struct Log {
    records: Vec<EventRecord>,
    host_seq: u64,
}

impl Log {
    fn push(&mut self, dir: &str, kind: &str, msg: Value, from_host: bool) {
        let host_seq = from_host.then(|| {
            self.host_seq += 1;
            self.host_seq
        });
        let seq = self.records.len() as u64 + 1;
        self.records.push(EventRecord {
            seq,
            at: 1_000 + seq,
            dir: dir.into(),
            kind: kind.into(),
            msg,
            host_seq,
        });
    }

    fn update(&mut self, update: Value) {
        self.update_of("own", update);
    }

    /// An update under `session_id`: the chat's own, or a subagent's.
    fn update_of(&mut self, session_id: &str, update: Value) {
        let kind = update["sessionUpdate"].as_str().unwrap().to_owned();
        let msg = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session_id, "update": update}});
        self.push("in", &kind, msg, true);
    }

    fn turn(&mut self, turn: u64, updates: u64) {
        let id = format!("t{turn}");
        self.push(
            "mux",
            "turn_started",
            json!({"turnId": id, "promptId": format!("p{turn}"), "prompt": "go", "client": "cli"}),
            false,
        );
        self.push("out", "session/prompt", json!({"jsonrpc": "2.0", "id": turn, "method": "session/prompt", "params": {"sessionId": "own"}}), true);
        let text = "x".repeat(1500);
        for n in 0..updates {
            let status = if n + 1 == updates { "completed" } else { "in_progress" };
            self.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": format!("c{turn}"), "status": status, "content": [{"type": "content", "content": {"type": "text", "text": text}}]}));
        }
    }

    fn end_turn(&mut self, turn: u64) {
        self.push(
            "in",
            "response",
            json!({"jsonrpc": "2.0", "id": turn, "result": {"stopReason": "end_turn"}}),
            true,
        );
        self.push(
            "mux",
            "turn_result",
            json!({"turnId": format!("t{turn}"), "status": "completed"}),
            false,
        );
    }

    fn ask(&mut self, id: u64, answered: bool) {
        self.push("in", "session/request_permission", json!({"jsonrpc": "2.0", "id": id, "method": "session/request_permission", "params": {"sessionId": "own", "options": [{"optionId": "always", "kind": "allow_always"}]}}), true);
        self.push("mux", "permission_request", json!({"permissionId": format!("perm{id}"), "agentRequestId": id, "request": {"options": [{"optionId": "always", "kind": "allow_always"}]}}), false);
        if answered {
            self.push("mux", "permission_decision", json!({"permissionId": format!("perm{id}"), "outcome": {"outcome": "selected", "optionId": "always"}}), false);
            self.push("out", "response", json!({"jsonrpc": "2.0", "id": id, "result": {}}), true);
        }
    }
}

/// A chat whose agent ran `TURNS` closed turns (an answered permission, a Codex legacy subagent
/// and a background process among them) under one host, and is in a turn with a tool in flight,
/// a steer, a subagent's update and an unanswered permission when the daemon stops.
fn hosted_log() -> Log {
    hosted_log_of(TURNS, UPDATES)
}

/// `hosted_log` with `turns` closed turns of `updates` updates each.
fn hosted_log_of(turns: u64, updates: u64) -> Log {
    let mut log = Log { records: Vec::new(), host_seq: 0 };
    log.push("mux", "host_started", json!({"incarnation": "old"}), false);
    log.turn(9_000, 3);
    log.end_turn(9_000);
    log.push("mux", "host_started", json!({"incarnation": "inc"}), false);
    for turn in 0..turns {
        log.turn(turn, updates);
        if turn == 1 {
            log.ask(5_000, true);
            log.update(json!({"sessionUpdate": "tool_call", "toolCallId": "spawn", "status": "completed", "rawInput": {"prompt": "dig"}, "_meta": {"codex": {"collaboration": {"tool": "spawnAgent", "receiverThreadIds": ["sub"]}}}}));
        }
        if turn == 2 {
            log.push("in", "background_task_update", json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "own", "update": {"sessionUpdate": "background_task_update", "toolCallId": "bg", "taskId": "bg", "state": "running", "command": "serve"}}}), true);
        }
        log.end_turn(turn);
    }
    log.turn(turns, 2);
    log.update(json!({"sessionUpdate": "tool_call", "toolCallId": "open", "title": "Run tests", "status": "in_progress"}));
    log.update_of("sub", json!({"sessionUpdate": "tool_call", "toolCallId": "sub-call", "title": "Sub", "status": "in_progress"}));
    log.push("out", "session/prompt", json!({"jsonrpc": "2.0", "id": 77, "method": "session/prompt", "params": {"sessionId": "own", "_meta": {"steer": true}}}), true);
    log.push(
        "in",
        "response",
        json!({"jsonrpc": "2.0", "id": 77, "result": {"stopReason": "steered"}}),
        true,
    );
    log.ask(6_000, false);
    // Two fenced lines the host took (protocol 3); the harness has only the first.
    let note =
        |method: &str, params: Value| json!({"jsonrpc": "2.0", "method": method, "params": params});
    for (method, params) in [
        (agent_host::QUEUED_METHOD, json!({"receipt": 41})),
        (agent_host::WRITTEN_METHOD, json!({"receipt": 41, "written": true})),
        (agent_host::QUEUED_METHOD, json!({"receipt": 42})),
    ] {
        log.push("out", method, note(method, params), true);
    }
    log.update(json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "working"}}));
    log
}

/// A hub over `sessions` chats that each hold `log`, written after the hub loaded so its start
/// settles nothing in them: the log is as the previous daemon left it.
async fn hub_with(sessions: usize, log: &Log) -> (Arc<Hub>, std::path::PathBuf) {
    hub_with_meta(sessions, log, json!({})).await
}

/// ``hub_with``, each chat's meta also holding `extra`'s fields.
async fn hub_with_meta(sessions: usize, log: &Log, extra: Value) -> (Arc<Hub>, std::path::PathBuf) {
    let root = std::env::temp_dir().join(format!("acpmux-adopt-reads-{}", uuid::Uuid::now_v7()));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let store = crate::store::open(&cfg.store, &root).unwrap();
    for n in 0..sessions {
        let id = format!("chat{n}");
        let mut meta = json!({
            "schema": crate::store::META_SCHEMA, "id": id, "name": id, "harness": "claude",
            "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2,
        });
        for (k, v) in extra.as_object().into_iter().flatten() {
            meta[k] = v.clone();
        }
        store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    }
    drop(store);
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root).unwrap());
    for n in 0..sessions {
        let id = format!("chat{n}");
        for record in &log.records {
            hub.store.append(&id, record).unwrap();
        }
        hub.store.close_log(&id);
        // These direct store appends stand in for the previous daemon's append path. The
        // already-loaded session must know their settled end before recovery snapshots it.
        let session = hub.resolve(&id).unwrap();
        session.seq.store(log.records.last().map_or(0, |record| record.seq), Ordering::SeqCst);
    }
    (hub, root)
}

/// The bench: the reads an adoption makes of `SESSIONS` hosted chats' logs, as lines parsed and
/// time taken. Every line of every log was parsed four times; now only the folded ones are.
#[tokio::test]
async fn adoption_reads_parse_only_the_records_they_fold() {
    let log = hosted_log();
    let (hub, root) = hub_with(SESSIONS, &log).await;
    let lines = (SESSIONS * log.records.len()) as u64;
    let bytes: u64 = (0..SESSIONS)
        .flat_map(|n| {
            std::fs::read_dir(root.join("sessions").join(format!("chat{n}")).join("events"))
                .unwrap()
        })
        .map(|e| e.unwrap().metadata().unwrap().len())
        .sum();
    let parsed_before = PARSED_LINES.with(std::cell::Cell::get);
    let started = std::time::Instant::now();
    let mut resumed = Vec::new();
    for n in 0..SESSIONS {
        let session = hub.resolve(&format!("chat{n}")).unwrap();
        let _ = hub.remote_host_env_current(&session, "inc");
        let after = hub.last_host_seq(&session, "inc");
        let work = hub.open_work(&session, "inc");
        hub.rebuild_processes_from(&session, None);
        resumed.push((after, work.turn.map(|t| t.1), work.requests.len()));
    }
    let elapsed = started.elapsed();
    let parsed = PARSED_LINES.with(std::cell::Cell::get) - parsed_before;
    eprintln!(
        "adoption reads: {SESSIONS} chats x {} records ({:.1} MB): parsed {parsed} lines in {} ms",
        log.records.len(),
        bytes as f64 / 1e6,
        elapsed.as_millis()
    );
    let open = (log.host_seq, Some(format!("t{TURNS}")), 1);
    assert!(resumed.iter().all(|r| *r == open), "{resumed:?}");
    assert!(parsed * 20 < lines, "parsed {parsed} of {lines} log lines");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test]
async fn a_withdrawal_after_the_recovery_snapshot_is_not_lost() {
    let mut log = Log { records: Vec::new(), host_seq: 0 };
    log.push("mux", "host_started", json!({"incarnation": "inc"}), false);
    log.ask(7, false);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.recovery_work(&session, "inc", log.host_seq);
    assert_eq!(work.requests.len(), 1);
    // The snapshot is complete, but the recovered handler has not run yet.
    hub.withdraw_permission(&session, Some("inc"), &json!(7));
    let key = super::super::permission_groups::AgentRequestKey::new(Some("inc"), &json!(7));
    assert!(
        session
            .permissions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .cancelled_requests
            .contains(&key),
        "the cancellation vanished before recovery admitted it"
    );
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(root);
}

/// A chat whose host asked permission 7 and is still waiting on it.
fn asking_log() -> Log {
    let mut log = Log { records: Vec::new(), host_seq: 0 };
    log.push("mux", "host_started", json!({"incarnation": "inc"}), false);
    log.ask(7, false);
    log
}

/// The recovery's fold of the log runs with the chat's permissions lock free, and a withdrawal
/// that lands during it is applied when its request is admitted, as when it waited for the lock.
#[tokio::test]
async fn a_withdrawal_during_the_recovery_fold_is_not_lost() {
    let log = asking_log();
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let (h, s) = (hub.clone(), session.clone());
    super::journal::AFTER_RECOVERY_FOLD.with(|hook| {
        hook.set(Some(Box::new(move || {
            assert!(s.permissions.try_lock().is_ok(), "the fold held the permissions lock");
            h.withdraw_permission(&s, Some("inc"), &json!(7));
        })))
    });
    let work = hub.recovery_work(&session, "inc", log.host_seq);
    assert_eq!(work.requests.len(), 1);
    let key = super::super::permission_groups::AgentRequestKey::new(Some("inc"), &json!(7));
    {
        let state = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
        assert!(state.active_requests.contains(&key), "the recovered request was not admitted");
        assert!(
            state.cancelled_requests.contains(&key),
            "the withdrawal during the fold vanished before recovery admitted its request"
        );
        assert_eq!(state.recovering, 0);
        assert!(state.unseen_withdrawn.is_empty() && state.unseen_finished.is_empty());
    }
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(root);
}

/// A cancel of every pending ask during the fold leaves none of its requests active, as when it
/// waited for the lock and cleared them after they were admitted.
#[tokio::test]
async fn a_cancel_during_the_recovery_fold_leaves_no_request_active() {
    let log = asking_log();
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let (h, s) = (hub.clone(), session.clone());
    super::journal::AFTER_RECOVERY_FOLD
        .with(|hook| hook.set(Some(Box::new(move || h.cancel_pending_permissions(&s)))));
    let work = hub.recovery_work(&session, "inc", log.host_seq);
    assert_eq!(work.requests.len(), 1);
    {
        let state = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
        assert!(state.active_requests.is_empty(), "a request cleared during the fold came back");
    }
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(root);
}

/// The bench: how long a row's read of a chat's pending asks (`Session::pending_permissions`,
/// which every delivery's row takes, `waiting_cut`) waits while a restart's recovery folds the
/// chat's log, for a short log and one 8x as long. It waited the whole fold: after a restart all
/// 15 runtime workers of a daemon with ~45 chats parked there (2026-12-07). Now it waits for
/// no read of the log at any length.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn rows_read_pending_asks_while_recovery_folds_a_long_log() {
    let mut failures = Vec::new();
    for turns in [25, 200] {
        let log = hosted_log_of(turns, UPDATES);
        let (hub, root) = hub_with(1, &log).await;
        let session = hub.resolve("chat0").unwrap();
        let done = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let (h, s, d) = (hub.clone(), session.clone(), done.clone());
        let fold = tokio::task::spawn_blocking(move || {
            let started = std::time::Instant::now();
            let work = h.recovery_work(&s, "inc", log.host_seq);
            d.store(true, Ordering::SeqCst);
            (work.requests.len(), started.elapsed())
        });
        let (mut longest, mut reads) = (std::time::Duration::ZERO, 0u64);
        while !done.load(Ordering::SeqCst) {
            let started = std::time::Instant::now();
            drop(session.pending_permissions());
            longest = longest.max(started.elapsed());
            reads += 1;
            std::thread::yield_now();
        }
        let (requests, took) = fold.await.unwrap();
        eprintln!(
            "recovery fold: {} records: fold {} ms; pending-asks reads {reads}, longest wait {} us",
            turns * (UPDATES + 4),
            took.as_millis(),
            longest.as_micros()
        );
        assert_eq!(requests, 1);
        if longest * 4 >= took {
            failures.push((turns, took, longest));
        }
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(root);
    }
    assert!(failures.is_empty(), "a row's read waited for the recovery's fold: {failures:?}");
}

#[tokio::test]
async fn adoption_recovers_a_main_compaction_in_progress() {
    let mut log = hosted_log();
    log.update(json!({"sessionUpdate": "compaction", "state": "running"}));
    log.update_of("sub", json!({"sessionUpdate": "compaction", "state": "completed"}));
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.recovery_work(&session, "inc", log.host_seq);
    assert!(work.compacting, "main compaction was not recovered from the host log");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(root);
}

/// Everything `open_work` recovers, in a fixed order.
fn work_fields(w: &OpenWork) -> String {
    let permissions: std::collections::BTreeMap<_, _> = w.permissions.iter().collect();
    format!(
        "{:?} {:?} {} {:?} {} {:?} {:?} {:?} {:?} {:?} {:?} {} {:?} {:?} {} {} {:?} {:?} {:?} {:?} {:?} {:?}",
        w.turn.as_ref().map(|t| (t.0, &t.1, &t.2, &t.3, &t.4, t.5)),
        w.turn_line,
        w.turn_carried,
        w.carry_next,
        w.turn_at,
        w.turn_activity,
        w.open_tools.iter().collect::<std::collections::BTreeSet<_>>(),
        w.prompt_request,
        w.prompt_response,
        w.steers,
        w.requests,
        w.last_host_seq,
        w.floor_cancelled,
        w.last_control,
        w.harness_grant,
        w.unsandboxed,
        w.doing,
        permissions,
        w.withdrawn.iter().collect::<std::collections::BTreeSet<_>>(),
        w.cancelled_permissions.iter().collect::<std::collections::BTreeSet<_>>(),
        w.withdrawn_asks.iter().collect::<std::collections::BTreeSet<_>>(),
        (&w.unwritten, w.receipts_unproven),
    )
}

/// A turn that carried into the next (`carried_turn.rs`): a restart before the next turn's start
/// still finds it named (`carriedTo`), and once it started, its steers sent before its prompt are
/// steers and its prompt is the hub's carried one.
#[tokio::test]
async fn adoption_finds_a_carried_turn_whose_prompt_had_not_gone_out() {
    let mut log = Log { records: Vec::new(), host_seq: 0 };
    log.push("mux", "host_started", json!({"incarnation": "inc"}), false);
    log.turn(1, 1);
    let carried = json!({"seq": 7, "promptIds": ["p-late"]});
    let answer = json!({"stopReason": "end_turn", "_meta": {"claude": {"carried": carried}}});
    log.push("in", "response", json!({"jsonrpc": "2.0", "id": 1, "result": answer}), true);
    let to = json!({"turnId": "t2", "promptId": "p-late", "prompt": "late", "client": "cli", "control": "local", "trustGate": true, "seq": 7, "promptIds": ["p-late"]});
    log.push(
        "mux",
        "turn_result",
        json!({"turnId": "t1", "status": "completed", "carriedTo": to}),
        false,
    );
    let result_at = log.records.last().map(|r| r.at);
    // A Web steer raised the carried turn before its start was logged.
    log.push("mux", "turn_control", json!({"turnId": "t2", "control": "web"}), false);
    let (hub, root) = hub_with(1, &log).await;
    let work = hub.open_work(&hub.resolve("chat0").unwrap(), "inc");
    assert!(work.turn.is_none());
    let (from, record, at) = work.carry_next.clone().expect("the carried turn is named");
    assert_eq!((from.as_str(), Some(at)), ("t1", result_at), "its sender as of its turn_result");
    let next = super::super::carried_turn::NextTurn::from_record(&record, &hub, 0).unwrap();
    assert_eq!((next.next.turn_id.as_str(), next.next.prompt_id.as_str()), ("t2", "p-late"));
    assert_eq!(next.next.control, Control::Web, "raised before its start");
    assert!(next.continues.trust_gate, "its trust gate");
    assert_eq!((next.carried.seq, next.carried.prompt_ids.clone()), (7, vec!["p-late".to_owned()]));
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);

    let started = json!({"turnId": "t2", "promptId": "p-late", "prompt": "[coord] late", "promptLine": "coord: late", "client": "cli", "carried": {"fromTurnId": "t1", "promptIds": ["p-late"]}});
    log.push("mux", "turn_started", started, false);
    let steer = json!({"jsonrpc": "2.0", "id": 3, "method": "session/prompt", "params": {"sessionId": "own", "_meta": {"steer": true}}});
    log.push("out", "session/prompt", steer, true);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.open_work(&session, "inc");
    assert_eq!(work.turn.as_ref().map(|t| t.1.as_str()), Some("t2"));
    assert_eq!(work.turn.as_ref().map(|t| t.5), Some(Control::Web), "raised before its start");
    assert!(work.turn_carried && work.carry_next.is_none());
    // The line the turn showed (`prompt_line.rs`), which its record keeps for a restart.
    assert_eq!(work.turn_line.as_deref(), Some("coord: late"));
    assert_eq!(work.prompt_request, None, "a steer is not a carried turn's prompt");
    assert_eq!(work.steers, vec![(json!(3), None)]);
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);

    let prompt = json!({"jsonrpc": "2.0", "id": 4, "method": "session/prompt", "params": {"sessionId": "own", "prompt": [], "_meta": {"carried": true}}});
    log.push("out", "session/prompt", prompt, true);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.open_work(&session, "inc");
    assert_eq!(work.prompt_request, Some(json!(4)));
    assert_eq!(work.steers, vec![(json!(3), None)], "its steers stay steers");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

/// A Web steer raised the turn the open turn carried into before the open turn's end was logged:
/// adoption knows the carried turn is a Web turn (`next_raised`).
#[tokio::test]
async fn adoption_knows_a_carried_turn_raised_before_its_turn_before_ended() {
    let mut log = Log { records: Vec::new(), host_seq: 0 };
    log.push("mux", "host_started", json!({"incarnation": "inc"}), false);
    log.turn(1, 1);
    log.push("mux", "turn_control", json!({"turnId": "t-next", "control": "web"}), false);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.open_work(&session, "inc");
    assert_eq!(work.turn.as_ref().map(|t| t.1.as_str()), Some("t1"));
    assert!(work.next_raised, "the carried turn's raise was not kept");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

/// A receipt note that can not be read (no number) leaves adoption nothing to rule out: it fails
/// closed (`OpenWork::receipts_unproven`), whatever the other notes say.
#[tokio::test]
async fn an_unreadable_receipt_note_fails_closed() {
    let mut log = hosted_log();
    let method = agent_host::WRITTEN_METHOD;
    let params = json!({"receipt": "42", "written": true});
    log.push("out", method, json!({"jsonrpc": "2.0", "method": method, "params": params}), true);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.open_work(&session, "inc");
    assert!(work.receipts_unproven, "an unreadable receipt note was taken as proof");
    assert!(!hub.open_work(&session, "old").receipts_unproven, "another host's note counted");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(root);
}

/// Review round 2: a log that can not be read to its end (a segment the store refuses: here one
/// others may write), or that has no start of the adopted incarnation, proves no receipt.
#[cfg(unix)]
#[tokio::test]
async fn a_log_read_short_proves_no_receipt() {
    use std::os::unix::fs::PermissionsExt;
    let (hub, root) = hub_with(1, &hosted_log()).await;
    let session = hub.resolve("chat0").unwrap();
    assert!(!hub.open_work(&session, "inc").receipts_unproven, "a whole log proved nothing");
    assert!(hub.open_work(&session, "gone").receipts_unproven, "a host the log never started");
    let events = hub.store.session_dir("chat0").unwrap().join("events");
    for segment in std::fs::read_dir(events).unwrap() {
        let path = segment.unwrap().path();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o620)).unwrap();
    }
    let work = hub.open_work(&session, "inc");
    assert!(work.receipts_unproven, "a log the store could not read was taken as proof");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(root);
}

/// What `open_work` recovers from the heads is what a parse of every record recovers: for the
/// adopted incarnation and an older one, with the last turn open and with it closed.
#[tokio::test]
async fn open_work_from_heads_matches_a_parse_of_every_record() {
    let mut open = hosted_log();
    open.push(
        "mux",
        "permission_withdrawn",
        json!({"agentRequestId": 6_000, "incarnation": "inc"}),
        false,
    );
    let mut closed = hosted_log();
    let last_start = closed.records.iter().rposition(|r| r.kind == "turn_started").unwrap();
    closed.records.truncate(last_start);
    for log in [&open, &closed] {
        let (hub, root) = hub_with(1, log).await;
        let session = hub.resolve("chat0").unwrap();
        for incarnation in ["inc", "old", "gone"] {
            let all = hub.open_work_reading(&session, incarnation, |_, _, _| true);
            let heads = hub.open_work(&session, incarnation);
            assert_eq!(work_fields(&heads), work_fields(&all), "{incarnation}");
        }
        let work = hub.open_work(&session, "inc");
        if std::ptr::eq(log, &open) {
            let turn = work.turn.as_ref().map(|t| t.1.as_str());
            assert_eq!(turn, Some(format!("t{TURNS}").as_str()));
            assert_eq!(work.requests.len(), 1, "{:?}", work.requests);
            assert!(work.cancelled_permissions.contains("6000"));
            assert_eq!(work.permissions["6000"].2, Some(json!({"outcome": "cancelled"})));
            assert_eq!(work.steers.len(), 1);
            // The #26241 residual risk: the line with no receipt logged is the one held again.
            assert_eq!(work.unwritten, std::collections::BTreeSet::from([42]));
            assert!(work.harness_grant, "the answered ask chose allow always");
            assert!(work.doing.open_tools.contains("open"), "{:?}", work.doing);
            assert!(
                !work.doing.open_tools.contains("sub-call"),
                "a subagent's tool is not the turn's"
            );
        } else {
            assert!(work.turn.is_none());
        }
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
    }
}

/// A Codex chat whose native root changed: its earlier root is a root, never one of its
/// subagents. A record that echoes the earlier root as legacy subagent activity makes no child
/// of it, so that root's tool in the open turn is still the turn's own (as the tap reads it).
#[tokio::test]
async fn open_work_never_reads_an_earlier_native_root_as_a_subagent() {
    let mut log = Log { records: Vec::new(), host_seq: 0 };
    log.push("mux", "host_started", json!({"incarnation": "inc"}), false);
    log.turn(1, 1);
    log.update_of("old-root", json!({"sessionUpdate": "tool_call", "toolCallId": "echo", "status": "in_progress", "_meta": {"codex": {"subagent": {"threadId": "old-root", "activity": "running"}}}}));
    log.update_of("old-root", json!({"sessionUpdate": "tool_call", "toolCallId": "root-call", "title": "Root", "status": "in_progress"}));
    let meta = json!({"agentSessionId": "own", "retiredAgentSessionIds": ["old-root"]});
    let (hub, root) = hub_with_meta(1, &log, meta).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.open_work(&session, "inc");
    assert!(work.turn.is_some());
    assert!(
        work.doing.open_tools.contains("root-call"),
        "an earlier root's tool is the turn's: {:?}",
        work.doing
    );
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

/// A line a crash cut short (`..."result":{"a":0,"hostSeq":999999}` with the record unclosed)
/// reads as a head whose `hostSeq` is its `msg`'s. The resume point and the recovered work are
/// still those of the whole records, before and after the daemon logs past it.
#[tokio::test]
async fn a_line_cut_short_never_moves_the_resume_point() {
    let mut log = hosted_log();
    let last_start = log.records.iter().rposition(|r| r.kind == "turn_started").unwrap();
    log.records.truncate(last_start);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let segment = std::fs::read_dir(hub.store.session_dir("chat0").unwrap().join("events"))
        .unwrap()
        .map(|e| e.unwrap().path())
        .max()
        .unwrap();
    let append = |line: String| {
        use std::io::Write;
        let mut file = std::fs::OpenOptions::new().append(true).open(&segment).unwrap();
        file.write_all(format!("{line}\n").as_bytes()).unwrap();
    };
    let whole = log.records.iter().filter_map(|r| r.host_seq).max().unwrap();
    let seq = log.records.len() + 1;
    append(format!(
        r#"{{"seq":{seq},"at":1,"dir":"in","kind":"response","msg":{{"id":7,"jsonrpc":"2.0","result":{{"a":0,"hostSeq":999999}}"#
    ));
    append(format!(
        r#"{{"seq":{seq},"at":1,"dir":"mux","kind":"permission_withdrawn","msg":{{"incarnation":"inc","hostSeq":999999}}"#
    ));
    for after in [whole, whole + 1] {
        assert_eq!(hub.last_host_seq(&session, "inc"), after);
        assert_eq!(hub.last_host_seq_parsed(&session, "inc"), after);
        let all = hub.open_work_reading(&session, "inc", |_, _, _| true);
        let heads = hub.open_work(&session, "inc");
        assert_eq!(heads.last_host_seq, after);
        assert_eq!(work_fields(&heads), work_fields(&all));
        if after > whole {
            break;
        }
        // The daemon logs on past the cut line.
        let next = seq + 1;
        append(format!(
            r#"{{"seq":{next},"at":2,"dir":"in","kind":"agent_message_chunk","msg":{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"own","update":{{"sessionUpdate":"agent_message_chunk"}}}}}},"hostSeq":{}}}"#,
            whole + 1,
        ));
    }
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

/// A controller's deferred withdrawal cannot stand for an entry of the next host, even if an
/// older record carried that host's sequence. Both adoption reads must retain the real cursor.
#[tokio::test]
async fn a_deferred_withdrawal_never_moves_either_adoption_cursor() {
    for incarnation in ["old", "inc"] {
        let mut log = Log { records: Vec::new(), host_seq: 0 };
        log.push("mux", "host_started", json!({"incarnation": "inc"}), false);
        log.ask(7, false);
        let real_cursor = if incarnation == "inc" { 900 } else { log.host_seq };
        log.push(
            "mux",
            "permission_withdrawn",
            json!({"agentRequestId": 7, "incarnation": incarnation}),
            false,
        );
        if let Some(marker) = log.records.last_mut() {
            marker.host_seq = Some(900);
        }
        // A crash may precede the raw copy; a stale copy may follow a replacement.
        if incarnation == "old" {
            log.push("in", method::CANCEL_REQUEST, json!({"params": {"requestId": 7}}), false);
        }
        let (hub, root) = hub_with(1, &log).await;
        let session = hub.resolve("chat0").unwrap();
        assert_eq!(hub.last_host_seq(&session, "inc"), real_cursor);
        assert_eq!(hub.last_host_seq_parsed(&session, "inc"), real_cursor);
        let all = hub.open_work_reading(&session, "inc", |_, _, _| true);
        let heads = hub.open_work(&session, "inc");
        assert_eq!(heads.last_host_seq, real_cursor);
        assert_eq!(work_fields(&heads), work_fields(&all));
        let expected = (incarnation == "inc").then(|| json!({"outcome": "cancelled"}));
        assert_eq!(heads.permissions["7"].2, expected);
        assert!(heads.withdrawn.is_empty());
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
    }
}

/// Bytes this thread has read (Linux `rchar`): other tests' reads are not counted.
#[cfg(target_os = "linux")]
fn read_bytes() -> u64 {
    std::fs::read_to_string("/proc/thread-self/io")
        .ok()
        .and_then(|io| {
            io.lines().find(|l| l.starts_with("rchar:"))?.split_whitespace().nth(1)?.parse().ok()
        })
        .unwrap_or(0)
}

/// The reads one adoption of host "inc" makes of `session`'s log (`hosts.rs` `adopt_held`), and
/// what they recovered.
#[cfg(target_os = "linux")]
fn adopt_reads(hub: &Arc<Hub>, session: &Arc<Session>) -> String {
    let env = hub.remote_host_env_current(session, "inc");
    let after = hub.last_host_seq(session, "inc");
    hub.seed_subagents(session, hub.subagents_from_log(session, "inc"));
    let work = hub.recovery_work(session, "inc", after);
    let running = session.subagents.lock().unwrap().running_count();
    format!("{env} {after} {running} {}", work_fields(&work))
}

/// The bytes a second adoption of the same host reads, after the host ran three more turns past
/// the first one, from a log of `turns` closed turns before it; and the log's size.
#[cfg(target_os = "linux")]
async fn second_adoption_reads(turns: u64) -> (u64, u64) {
    let log = hosted_log_of(turns, UPDATES);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    adopt_reads(&hub, &session);
    // The host runs on: its open turn ends and three more run, under the seqs the daemon hands
    // out after its own records.
    let mut tail = Log { records: Vec::new(), host_seq: log.host_seq };
    tail.end_turn(turns);
    for turn in turns + 1..turns + 4 {
        tail.turn(turn, UPDATES);
        tail.end_turn(turn);
    }
    tail.turn(turns + 4, 2);
    let base = hub.settled_seq(&session);
    for (n, record) in tail.records.iter_mut().enumerate() {
        record.seq = base + 1 + n as u64;
        record.at = 1_000 + record.seq;
        hub.store.append("chat0", record).unwrap();
    }
    session.seq.store(base + tail.records.len() as u64, Ordering::SeqCst);
    let read_before = read_bytes();
    let second = adopt_reads(&hub, &session);
    let read = read_bytes() - read_before;
    // What it recovered is what a read of every record recovers.
    let all = hub.open_work_reading(&session, "inc", |_, _, _| true);
    let whole = hub.last_host_seq_parsed(&session, "inc");
    assert!(second.ends_with(&work_fields(&{
        let mut all = all;
        all.requests.retain(|(_, _, _, h)| h.is_none_or(|h| h <= whole));
        all
    })));
    assert!(second.starts_with(&format!("false {whole} ")), "{second}");
    let size: u64 = std::fs::read_dir(hub.store.session_dir("chat0").unwrap().join("events"))
        .unwrap()
        .map(|e| e.unwrap().metadata().unwrap().len())
        .sum();
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
    (read, size)
}

/// A daemon restart that adopts a host it adopted before reads what the host logged since, not
/// the chat's history: the second adoption of a chat whose log is 10x longer reads within 1.2x
/// the bytes. Every adoption read the whole log four times (a 4 GB chat: 16 GB per restart).
#[cfg(target_os = "linux")]
#[tokio::test]
async fn a_second_adoption_reads_what_followed_the_first_not_the_log() {
    let (short, short_size) = second_adoption_reads(5).await;
    let (long, long_size) = second_adoption_reads(50).await;
    eprintln!(
        "second adoption: log {:.1} MB read {:.2} MB; log {:.1} MB read {:.2} MB",
        short_size as f64 / 1e6,
        short as f64 / 1e6,
        long_size as f64 / 1e6,
        long as f64 / 1e6
    );
    assert!(long_size > 5 * short_size, "{short_size} {long_size}");
    assert!(long * 5 <= short * 6, "read {long} bytes of a long log, {short} of a short one");
}

/// `value` with every array sorted: a set's order is its hasher's.
fn canonical(mut value: Value) -> Value {
    fn sort(value: &mut Value) {
        match value {
            Value::Array(items) => {
                items.iter_mut().for_each(sort);
                items.sort_by_key(|v| v.to_string());
            }
            Value::Object(map) => map.values_mut().for_each(sort),
            _ => {}
        }
    }
    sort(&mut value);
    value
}

/// Everything the adoption reads of host `incarnation` recover, in a fixed order.
fn adoption_state(hub: &Arc<Hub>, session: &Arc<Session>, incarnation: &str) -> String {
    let work = hub.open_work(session, incarnation);
    format!(
        "{} {} {} {} {}",
        hub.remote_host_env_current(session, incarnation),
        hub.last_host_seq(session, incarnation),
        canonical(serde_json::to_value(hub.subagents_from_log(session, incarnation)).unwrap()),
        canonical(serde_json::to_value(&work).unwrap()),
        work_fields(&work),
    )
}

/// The logs the equivalence test folds: an open last turn (a steer, an unanswered ask, receipts,
/// a subagent's tool), a withdrawal, a closed last turn, a carried turn, a later host started
/// under the remote env policy with a compaction running.
fn checkpoint_logs() -> Vec<Log> {
    let open = hosted_log_of(3, 2);
    let mut withdrawn = hosted_log_of(3, 2);
    withdrawn.push(
        "mux",
        "permission_withdrawn",
        json!({"agentRequestId": 6_000, "incarnation": "inc"}),
        false,
    );
    let mut closed = hosted_log_of(3, 2);
    let last_start = closed.records.iter().rposition(|r| r.kind == "turn_started").unwrap();
    closed.records.truncate(last_start);
    let mut carried = Log { records: Vec::new(), host_seq: 0 };
    carried.push("mux", "host_started", json!({"incarnation": "inc"}), false);
    carried.turn(1, 1);
    let to = json!({"turnId": "t2", "promptId": "p-late", "prompt": "late", "client": "cli", "seq": 7, "promptIds": ["p-late"]});
    carried.push(
        "mux",
        "turn_result",
        json!({"turnId": "t1", "status": "completed", "carriedTo": to}),
        false,
    );
    carried.push("mux", "turn_control", json!({"turnId": "t2", "control": "web"}), false);
    let started = json!({"turnId": "t2", "promptId": "p-late", "prompt": "late", "client": "cli", "carried": {"fromTurnId": "t1", "promptIds": ["p-late"]}});
    carried.push("mux", "turn_started", started, false);
    let steer = json!({"jsonrpc": "2.0", "id": 3, "method": "session/prompt", "params": {"sessionId": "own", "_meta": {"steer": true, "promptId": "p-steer"}}});
    carried.push("out", "session/prompt", steer, true);
    let mut next = hosted_log_of(3, 2);
    next.end_turn(3);
    let policy = crate::agent::REMOTE_ENV_POLICY_ID;
    next.push(
        "mux",
        "host_started",
        json!({"incarnation": "next", "remoteEnvPolicy": policy}),
        false,
    );
    next.turn(4, 2);
    next.ask(9_100, false);
    next.update(json!({"sessionUpdate": "compaction", "state": "running"}));
    vec![open, withdrawn, closed, carried, next]
}

/// An adoption resumed from a checkpoint recovers what a fold of the whole log recovers: for
/// each log, a checkpoint saved by an adoption of each host incarnation when the log ended at
/// every record, then the rest of the log, against a fresh read of it all.
#[tokio::test]
async fn an_adoption_resumed_from_its_checkpoint_matches_a_whole_read() {
    let incarnations = ["inc", "old", "gone", "next"];
    for (n, log) in checkpoint_logs().iter().enumerate() {
        let (hub, root) = hub_with(1, log).await;
        let session = hub.resolve("chat0").unwrap();
        hub.catch_up(&session);
        let whole: Vec<String> =
            incarnations.iter().map(|i| adoption_state(&hub, &session, i)).collect();
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
        let mut resumed = 0;
        for split in 1..log.records.len() {
            let head = Log { records: log.records[..split].to_vec(), host_seq: 0 };
            let (hub, root) = hub_with(1, &head).await;
            let session = hub.resolve("chat0").unwrap();
            // An adoption of each host when the log ended at `split`.
            let mut saved = Vec::new();
            let file = hub.store.session_dir("chat0").unwrap().join("adoption-checkpoint.json");
            for incarnation in incarnations {
                let _ = std::fs::remove_file(&file);
                hub.recovery_work(&session, incarnation, 0);
                saved.push(hub.store.adoption_checkpoint("chat0"));
            }
            for record in &log.records[split..] {
                hub.store.append("chat0", record).unwrap();
            }
            session.seq.store(log.records.len() as u64, Ordering::SeqCst);
            for ((incarnation, bytes), whole) in incarnations.iter().zip(saved).zip(&whole) {
                let _ = std::fs::remove_file(&file);
                if let Some(bytes) = bytes {
                    hub.store.save_adoption_checkpoint("chat0", bytes.clone()).unwrap();
                    let inputs = hub.fold_inputs(&session);
                    assert!(
                        hub.adoption_checkpoint(&session, incarnation, &inputs).is_some(),
                        "log {n} split {split} {incarnation}: its checkpoint was not used"
                    );
                    resumed += 1;
                }
                let state = adoption_state(&hub, &session, incarnation);
                assert_eq!(&state, whole, "log {n} split {split} {incarnation}");
            }
            hub.shutdown_all().await;
            let _ = std::fs::remove_dir_all(&root);
        }
        assert!(resumed * 2 > log.records.len() * incarnations.len(), "log {n}: {resumed} resumed");
    }
}

/// The process table an adoption rebuilds from its checkpoint's (`journal.rs` `keep_processes`)
/// is the one a read of the whole log gives: for each log ended at every record, the table kept
/// by an adoption then, then the rest of the log folded onto it, against a fresh read. A 4 GB
/// chat's restart spent 712 of its 900 ms reading every segment's copy for it (cmux#51494).
#[tokio::test]
async fn an_adoptions_process_table_resumed_from_its_checkpoint_matches_a_whole_read() {
    let mut logs = checkpoint_logs();
    let mut ended = hosted_log_of(3, 2);
    ended.push("in", "background_task_update", json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "own", "update": {"sessionUpdate": "background_task_update", "toolCallId": "bg", "taskId": "bg", "state": "completed", "command": "serve"}}}), true);
    ended.push("in", "background_task_update", json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "own", "update": {"sessionUpdate": "background_task_update", "toolCallId": "bg2", "taskId": "bg2", "state": "running", "command": "watch"}}}), true);
    logs.push(ended);
    let mut kept = 0;
    for (n, log) in logs.iter().enumerate() {
        let last = log.records.len() as u64;
        for split in 1..log.records.len() {
            let head = Log { records: log.records[..split].to_vec(), host_seq: 0 };
            let (hub, root) = hub_with(1, &head).await;
            let session = hub.resolve("chat0").unwrap();
            hub.recovery_work(&session, "inc", 0);
            for record in &log.records[split..] {
                hub.store.append("chat0", record).unwrap();
            }
            session.seq.store(last, Ordering::SeqCst);
            let work = hub.recovery_work(&session, "inc", 0);
            let whole = hub.processes_through(&session, None, last);
            if let Some(saved) = work.processes.clone() {
                kept += 1;
                assert_eq!(
                    hub.processes_through(&session, Some(saved), last),
                    whole,
                    "log {n} split {split}"
                );
            }
            hub.shutdown_all().await;
            let _ = std::fs::remove_dir_all(&root);
        }
    }
    assert!(kept > 0, "no adoption kept a process table");
}

/// A host's first adoption resumes from a checkpoint another host's adoption saved, or the one
/// folded in the background when it started (`prime_adoption_checkpoint`), through the folds of
/// an incarnation not started yet, and recovers what a fold of the whole log recovers. One whose
/// own start is in the checkpoint's records does not use it (cmux#51494).
#[tokio::test]
async fn a_new_hosts_adoption_resumed_from_the_unstarted_folds_matches_a_whole_read() {
    let incarnations = ["inc", "old", "gone", "next"];
    let saving = ["inc", "old", "gone", "next", super::checkpoint::UNSTARTED];
    let mut transferred = 0;
    for (n, log) in checkpoint_logs().iter().enumerate() {
        let (hub, root) = hub_with(1, log).await;
        let session = hub.resolve("chat0").unwrap();
        hub.catch_up(&session);
        let whole: Vec<String> =
            incarnations.iter().map(|i| adoption_state(&hub, &session, i)).collect();
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
        for split in 1..log.records.len() {
            let head = Log { records: log.records[..split].to_vec(), host_seq: 0 };
            let (hub, root) = hub_with(1, &head).await;
            let session = hub.resolve("chat0").unwrap();
            let file = hub.store.session_dir("chat0").unwrap().join("adoption-checkpoint.json");
            let mut saved = Vec::new();
            for saver in saving {
                let _ = std::fs::remove_file(&file);
                if saver == super::checkpoint::UNSTARTED {
                    hub.catch_up(&session);
                    let settled = hub.settled_seq(&session);
                    if let Some(point) = hub.fold_unstarted(&session, settled) {
                        hub.save_adoption_checkpoint(&session, point);
                    }
                } else {
                    hub.recovery_work(&session, saver, 0);
                }
                saved.push((saver, hub.store.adoption_checkpoint("chat0")));
            }
            for record in &log.records[split..] {
                hub.store.append("chat0", record).unwrap();
            }
            session.seq.store(log.records.len() as u64, Ordering::SeqCst);
            for (saver, bytes) in &saved {
                let Some(bytes) = bytes else { continue };
                for (incarnation, whole) in incarnations.iter().zip(&whole) {
                    if incarnation == saver {
                        continue;
                    }
                    let _ = std::fs::remove_file(&file);
                    hub.store.save_adoption_checkpoint("chat0", bytes.clone()).unwrap();
                    let inputs = hub.fold_inputs(&session);
                    let used = hub.adoption_checkpoint(&session, incarnation, &inputs).is_some();
                    // Its own start among the records folded: never resumed from.
                    let started_before = log.records[..split].iter().any(|r| {
                        r.kind == "host_started"
                            && r.msg.get("incarnation").and_then(Value::as_str)
                                == Some(*incarnation)
                    });
                    assert!(
                        !(used && started_before),
                        "log {n} split {split} {saver}->{incarnation}"
                    );
                    transferred += usize::from(used);
                    let state = adoption_state(&hub, &session, incarnation);
                    assert_eq!(&state, whole, "log {n} split {split} {saver}->{incarnation}");
                }
            }
            hub.shutdown_all().await;
            let _ = std::fs::remove_dir_all(&root);
        }
    }
    assert!(transferred > 0, "no adoption resumed from another host's checkpoint");
}

/// A checkpoint saved with no host running (a daemon's load of the log) is resumed by the
/// adoption of a host whose start the log holds after it (or nowhere), as a fold of the whole log
/// reads it, and never by a host that started at or before it.
#[tokio::test]
async fn a_checkpoint_saved_with_no_host_serves_the_hosts_started_after_it() {
    let incarnations = ["inc", "old", "gone", "next"];
    let mut resumed = 0;
    for (n, log) in checkpoint_logs().iter().enumerate() {
        let (hub, root) = hub_with(1, log).await;
        let session = hub.resolve("chat0").unwrap();
        hub.catch_up(&session);
        let whole: Vec<String> =
            incarnations.iter().map(|i| adoption_state(&hub, &session, i)).collect();
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
        for split in 1..log.records.len() {
            let head = Log { records: log.records[..split].to_vec(), host_seq: 0 };
            let (hub, root) = hub_with(1, &head).await;
            let session = hub.resolve("chat0").unwrap();
            hub.save_checkpoint_now(&session, super::checkpoint::UNSTARTED);
            let Some(bytes) = hub.store.adoption_checkpoint("chat0") else {
                hub.shutdown_all().await;
                let _ = std::fs::remove_dir_all(&root);
                continue;
            };
            let point: checkpoint::Checkpoint = serde_json::from_slice(&bytes).unwrap();
            // Its unstarted folds are its folds, written once.
            let raw: Value = serde_json::from_slice(&bytes).unwrap();
            assert!(raw.get("unstarted").is_none_or(Value::is_null), "log {n} split {split}");
            assert_eq!(raw["unstartedSame"], true, "log {n} split {split}");
            for record in &log.records[split..] {
                hub.store.append("chat0", record).unwrap();
            }
            session.seq.store(log.records.len() as u64, Ordering::SeqCst);
            for (incarnation, whole) in incarnations.iter().zip(&whole) {
                hub.store.save_adoption_checkpoint("chat0", bytes.clone()).unwrap();
                let inputs = hub.fold_inputs(&session);
                // Its folds are every host's that had not started by it (#58064): a host whose
                // start the log holds after it, or none at all, resumes from it; one that started
                // at or before it never does.
                let started_through = log.records.iter().any(|r| {
                    r.kind == "host_started"
                        && r.seq <= point.seq
                        && r.msg["incarnation"].as_str() == Some(incarnation)
                });
                let used = hub.adoption_checkpoint(&session, incarnation, &inputs).is_some();
                assert_eq!(used, !started_through, "log {n} split {split} {incarnation}");
                resumed += usize::from(used);
                let state = adoption_state(&hub, &session, incarnation);
                assert_eq!(&state, whole, "log {n} split {split} {incarnation}");
            }
            hub.shutdown_all().await;
            let _ = std::fs::remove_dir_all(&root);
        }
    }
    assert!(resumed > 0, "no adoption resumed a checkpoint saved with no host");
}

/// A new hub must use the durable checkpoint, and changing the log must invalidate it even
/// when its final record keeps the same sequence, timestamp and kind.
#[tokio::test]
async fn adoption_checkpoint_reopens_and_rejects_rewritten_content() {
    let mut log = hosted_log_of(3, 2);
    log.end_turn(3);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    hub.recovery_work(&session, "inc", u64::MAX);
    let expected = adoption_state(&hub, &session, "inc");
    hub.shutdown_all().await;
    drop(session);
    drop(hub);

    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let hub = Hub::new_deferred(
        cfg.clone(),
        crate::store::open(&cfg.store, &root).unwrap(),
        crate::mailbox::Mailbox::memory(),
    );
    let session = hub.resolve("chat0").unwrap();
    hub.catch_up(&session);
    let inputs = hub.fold_inputs(&session);
    let point = hub.adoption_checkpoint(&session, "inc", &inputs).unwrap();
    assert_eq!(adoption_state(&hub, &session, "inc"), expected);

    // Earlier records can change while the final one is identical. The log's existing
    // rewrite stamp is the discriminator for this case.
    hub.store.bump_log_stamp("chat0", 2).unwrap();
    assert!(hub.adoption_checkpoint(&session, "inc", &inputs).is_none());
    hub.save_adoption_checkpoint(&session, point);
    assert!(hub.adoption_checkpoint(&session, "inc", &inputs).is_none());
    hub.recovery_work(&session, "inc", u64::MAX);
    let point = hub.adoption_checkpoint(&session, "inc", &inputs).unwrap();

    // An imported/replaced file can retain those three header fields. Alter only its body,
    // leaving the stamp alone, so this specifically exercises the full-record digest.
    hub.store.close_log("chat0");
    let events = hub.store.session_dir("chat0").unwrap().join("events");
    let mut replaced = false;
    for entry in std::fs::read_dir(events).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().and_then(|s| s.to_str()) != Some("ndjson") {
            continue;
        }
        let text = std::fs::read_to_string(&path).unwrap();
        let mut rewritten = String::new();
        let mut changed = false;
        for line in text.lines() {
            let mut record: EventRecord = serde_json::from_str(line).unwrap();
            if record.seq == point.seq {
                record.msg = json!({"turnId": "different", "status": "completed"});
                changed = true;
            }
            rewritten.push_str(&serde_json::to_string(&record).unwrap());
            rewritten.push('\n');
        }
        if changed {
            std::fs::write(path, rewritten).unwrap();
            replaced = true;
        }
    }
    assert!(replaced);
    assert!(hub.adoption_checkpoint(&session, "inc", &inputs).is_none());
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

/// The paired device that drove a Web turn is logged with it (`turn_started`, `turn_control`
/// `device`) and read back on adoption: the owner's phone keeps the chat's mode across a restart,
/// for the open turn and between turns (Leo, 2026-11-21: "i did not mean to pause you. it must
/// be a bug?").
#[tokio::test]
async fn adoption_reads_back_the_phone_that_drove_the_turn() {
    let mut log = Log { records: Vec::new(), host_seq: 0 };
    log.push("mux", "host_started", json!({"incarnation": "inc"}), false);
    let started = json!({"turnId": "t1", "promptId": "p1", "prompt": "go", "client": "phone", "control": "web", "device": "dev-phone"});
    log.push("mux", "turn_started", started, false);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.open_work(&session, "inc");
    assert_eq!(work.turn_device.as_deref(), Some("dev-phone"), "the open turn's device");
    assert_eq!(work.last_device.as_deref(), Some("dev-phone"));
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);

    log.push("mux", "turn_result", json!({"turnId": "t1", "status": "completed"}), false);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.open_work(&session, "inc");
    assert_eq!(work.turn_device, None, "no turn is open");
    assert_eq!(work.last_device.as_deref(), Some("dev-phone"), "between turns");
    assert_eq!(work.last_control, Some(Control::Web));
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);

    // A local turn, then a steer from another device: the floor follows the steer's device.
    log.push("mux", "turn_started", json!({"turnId": "t2", "promptId": "p2", "prompt": "go", "client": "cli", "control": "local"}), false);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.open_work(&session, "inc");
    assert_eq!((work.turn_device.clone(), work.last_device.clone()), (None, None), "a local turn");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);

    log.push(
        "mux",
        "turn_control",
        json!({"turnId": "t2", "control": "web", "device": "dev-ipad"}),
        false,
    );
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.open_work(&session, "inc");
    assert_eq!(work.turn_device.as_deref(), Some("dev-ipad"));
    assert_eq!(work.last_device.as_deref(), Some("dev-ipad"));
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

/// `last_host_seq_parsed` reads back from the log's end; it answers what the fold from the start
/// did (the largest `hostSeq` under the last `host_started` of the incarnation), for logs whose
/// hosts start, restart and hand over in every order.
#[tokio::test]
async fn the_parsed_host_seq_read_from_the_end_is_the_fold_from_the_start() {
    fn forward(records: &[EventRecord], incarnation: &str) -> u64 {
        let (mut last, mut current) = (0, false);
        for e in records {
            if e.dir == "mux" && e.kind == "host_started" {
                current = e.msg.get("incarnation").and_then(Value::as_str) == Some(incarnation);
                if current {
                    last = 0;
                }
            } else if current
                && (e.kind != "permission_withdrawn"
                    || e.msg.get("incarnation").and_then(Value::as_str) == Some(incarnation))
                && let Some(h) = e.host_seq
            {
                last = last.max(h);
            }
        }
        last
    }
    // Each plan names the hosts started in order; each host logs `n` updates.
    let plans: &[&[(&str, u64)]] = &[
        &[],
        &[("inc", 3)],
        &[("old", 4)],
        &[("inc", 3), ("old", 5)],
        &[("old", 5), ("inc", 2)],
        &[("inc", 6), ("old", 2), ("inc", 1)],
        &[("inc", 2), ("inc", 4), ("old", 3)],
        &[("old", 1), ("inc", 0), ("old", 7)],
    ];
    for plan in plans {
        let mut log = Log { records: Vec::new(), host_seq: 0 };
        // Records before any host start count for none.
        log.update(json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "x"}}));
        for (incarnation, updates) in plan.iter() {
            log.push("mux", "host_started", json!({"incarnation": incarnation}), false);
            for _ in 0..*updates {
                log.update(json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "x"}}));
            }
            // A withdrawal deferred from the other host carries a later `hostSeq`.
            let other = if *incarnation == "inc" { "old" } else { "inc" };
            log.push("mux", "permission_withdrawn", json!({"incarnation": other}), false);
            if let Some(marker) = log.records.last_mut() {
                marker.host_seq = Some(10_000);
            }
        }
        let (hub, root) = hub_with(1, &log).await;
        let session = hub.resolve("chat0").unwrap();
        for incarnation in ["inc", "old", "none"] {
            assert_eq!(
                hub.last_host_seq_parsed(&session, incarnation),
                forward(&log.records, incarnation),
                "plan {plan:?}, incarnation {incarnation}"
            );
        }
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
    }
}

/// A turn-end save resumes the chat's last checkpoint and reads only the records since: what
/// decides whether it gives freed pages back (`save_checkpoint_now`), not the log's length. A
/// trim after each minute's save of a long chat walked every arena as the chat's sends ran: a
/// 100M chat's send p95 read 1.38x the 1M chat's. Leo, 2026-11-19: "we need to be able to have
/// infinite chats, infinitely long chats, that sort of thing on, you know, current day hardware".
#[tokio::test]
async fn a_resumed_checkpoint_save_reads_only_the_records_since() {
    let mut log = hosted_log_of(6, 2);
    let last_start = log.records.iter().rposition(|r| r.kind == "turn_started").unwrap();
    log.records.truncate(last_start);
    let split = log.records.iter().rposition(|r| r.kind == "turn_result").unwrap();
    let split = log.records[..split].iter().rposition(|r| r.kind == "turn_result").unwrap() + 1;
    let head = Log { records: log.records[..split].to_vec(), host_seq: 0 };
    let (hub, root) = hub_with(1, &head).await;
    let session = hub.resolve("chat0").unwrap();
    hub.catch_up(&session);
    let settled = hub.settled_seq(&session);
    let (point, read) = hub.fold_checkpoint_reading(&session, "inc", settled);
    assert!(read >= split as u64, "the first save reads the whole log: {read}");
    let _ = hub.save_adoption_checkpoint(&session, point.expect("a checkpoint"));
    for record in &log.records[split..] {
        hub.store.append("chat0", record).unwrap();
    }
    session.seq.store(log.records.len() as u64, Ordering::SeqCst);
    hub.catch_up(&session);
    let settled = hub.settled_seq(&session);
    let (point, read) = hub.fold_checkpoint_reading(&session, "inc", settled);
    assert!(point.is_some());
    assert_eq!(read, (log.records.len() - split) as u64, "a resumed save reads what followed");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

/// A chat's first checkpoint with no host running (`checkpoint_after_load`) folds the closed
/// segments from their kind copies (`Store::scan_adoption_heads`), not every line: each host's
/// adoption resumed from it recovers what a fold of the whole log does, and the checkpoint names
/// its line, so the next fold seeks past it (`scan_heads_from`). Read whole, a 1 GB god chat's
/// first start read 1.08 GB more in the background, and each later start a whole segment again
/// (`stress::god_chat`, nightly 46249700897).
#[tokio::test]
async fn a_first_unstarted_checkpoint_from_the_copies_matches_a_whole_read() {
    let incarnations = ["inc", "old", "gone", "next"];
    let mut open = hosted_log_of(40, 2);
    // A Claude subagent the log spawned and moved to the background in a closed turn.
    let mut claude = hosted_log_of(40, 2);
    let last_start = claude.records.iter().rposition(|r| r.kind == "turn_started").unwrap();
    claude.records.truncate(last_start);
    claude.turn(500, 1);
    claude.update(
        json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "kid", "name": "k"}),
    );
    claude.update(json!({"sessionUpdate": "subagent_progress", "subagentSessionId": "kid", "background": true}));
    claude.end_turn(500);
    for turn in 600..640 {
        claude.turn(turn, 2);
        claude.end_turn(turn);
    }
    open.push("mux", "stopped", json!({}), false);
    for (n, log) in [open, claude].iter().enumerate() {
        let root =
            std::env::temp_dir().join(format!("acpmux-adopt-copies-{}", uuid::Uuid::now_v7()));
        let mut cfg = Config::default();
        cfg.store.mode = StoreMode::Local;
        cfg.store.segment_bytes = 64 * 1024;
        let store = crate::store::open(&cfg.store, &root).unwrap();
        store.save(&serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": "chat0", "name": "chat0", "harness": "claude",
            "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2,
        })).unwrap()).unwrap();
        for record in &log.records {
            store.append("chat0", record).unwrap();
        }
        store.close_log("chat0");
        drop(store);
        let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root).unwrap());
        let session = hub.resolve("chat0").unwrap();
        session.seq.store(log.records.last().map_or(0, |record| record.seq), Ordering::SeqCst);
        let events = hub.store.session_dir("chat0").unwrap().join("events");
        let segments = std::fs::read_dir(&events).unwrap().count();
        assert!(segments > 2, "log {n}: {segments} segments, the fold reads no copy");
        hub.catch_up(&session);
        let whole: Vec<String> =
            incarnations.iter().map(|i| adoption_state(&hub, &session, i)).collect();
        let settled = hub.settled_seq(&session);
        let point = hub.fold_unstarted(&session, settled).expect("a checkpoint");
        assert!(point.next.is_some(), "log {n}: the checkpoint names no line to resume past");
        hub.save_adoption_checkpoint(&session, point);
        let bytes = hub.store.adoption_checkpoint("chat0").expect("saved");
        let file = hub.store.session_dir("chat0").unwrap().join("adoption-checkpoint.json");
        for (incarnation, whole) in incarnations.iter().zip(&whole) {
            let _ = std::fs::remove_file(&file);
            hub.store.save_adoption_checkpoint("chat0", bytes.clone()).unwrap();
            let inputs = hub.fold_inputs(&session);
            let used = hub.adoption_checkpoint(&session, incarnation, &inputs).is_some();
            assert!(used || *incarnation != "next", "log {n}: the next host did not resume");
            let state = adoption_state(&hub, &session, incarnation);
            assert_eq!(&state, whole, "log {n} {incarnation}");
        }
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
    }
}

/// A turn adopted after a restart counts its stall from the newest sign its log keeps, the
/// hub's own records among them (`turn_alive`, `turn_heard`, a retry the API answered), not
/// from its last logged chunk: one host, 12-01 04:48:20, 26 turns heard at 04:46:02 were
/// ended "no sign of work for 15m" 5 s after an exe swap. A retry with no answer is no sign.
#[tokio::test]
async fn adoption_counts_the_hubs_own_signs_of_work() {
    use super::stalled_turn::TurnProgress;

    let turn_id = format!("t{TURNS}");
    for (kind, msg, progress) in [
        ("turn_alive", json!({"turnId": turn_id}), Some(TurnProgress::RequestStarted)),
        (
            "turn_alive",
            json!({"turnId": turn_id, "progress": "modelAnswered"}),
            Some(TurnProgress::ModelAnswered),
        ),
        ("turn_heard", json!({"turnId": turn_id}), Some(TurnProgress::ModelAnswered)),
        (
            "turn_retrying",
            json!({"turnId": turn_id, "attempt": 2, "errorStatus": 429}),
            Some(TurnProgress::RequestStarted),
        ),
        ("turn_retrying", json!({"turnId": turn_id, "attempt": 2}), None),
        ("turn_retrying", json!({"turnId": "previous", "errorStatus": 429}), None),
    ] {
        let mut log = hosted_log_of(TURNS, 1);
        let prompt = log
            .records
            .iter()
            .position(|entry| {
                entry.kind == "session/prompt"
                    && entry.msg.get("id").and_then(Value::as_u64) == Some(TURNS)
            })
            .unwrap();
        log.records.truncate(prompt + 1);
        log.host_seq = log.records[prompt].host_seq.unwrap();
        log.push("mux", kind, msg.clone(), false);
        let sign_at = log.records.last().unwrap().at;
        if progress == Some(TurnProgress::ModelAnswered) {
            // A later API retry advances the clock without undoing the model answer.
            log.push("mux", "turn_retrying", json!({"turnId": turn_id, "errorStatus": 429}), false);
        }
        let (hub, root) = hub_with(1, &log).await;
        let session = hub.resolve("chat0").unwrap();
        let heads = hub.open_work(&session, "inc");
        let all = hub.open_work_reading(&session, "inc", |_, _, _| true);
        assert_eq!(work_fields(&heads), work_fields(&all), "{kind} {msg}");
        assert_eq!(heads.turn_activity.progress, progress.unwrap_or_default(), "{kind} {msg}");
        assert_eq!(
            heads.turn_activity.at,
            progress.map_or(0, |_| log.records.last().unwrap().at),
            "{kind} {msg} at {sign_at}",
        );
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
    }
    // A closed turn's records leave no clock to an adopted idle chat.
    let mut closed = hosted_log();
    let last_start = closed.records.iter().rposition(|r| r.kind == "turn_started").unwrap();
    closed.records.truncate(last_start);
    closed.push("mux", "turn_alive", json!({"turnId": "t0"}), false);
    let (hub, root) = hub_with(1, &closed).await;
    let session = hub.resolve("chat0").unwrap();
    assert!(hub.open_work(&session, "inc").turn.is_none());
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

/// A daemon ends a host only when it is the login at the screen now and the host is in another
/// session: an ended login keeps its graphic access, and an unknown never ends a host.
#[test]
fn only_a_daemon_in_the_login_at_the_screen_ends_a_host_of_another_session() {
    use super::super::login_hosts::ends_for_login;
    for (daemon, login, host, ends, why) in [
        (Some(7), Some(7), Some(7), false, "the host is in the login too"),
        (Some(7), Some(7), Some(9), true, "the host is in another session"),
        (Some(9), Some(7), Some(9), false, "the daemon is in an ended login"),
        (None, Some(7), Some(9), false, "the daemon's session is unknown"),
        (Some(7), None, Some(9), false, "the login at the screen is unknown"),
        (Some(7), Some(7), None, false, "the host's session is unknown"),
    ] {
        assert_eq!(ends_for_login(daemon, login, host), ends, "{why}");
    }
}

/// A process that holds `path`'s lock, as a live agent host holds its `.live` lock, until it is
/// ended. Returned once the lock is held.
#[cfg(unix)]
fn hold_live_lock(path: &Path) -> std::process::Child {
    use std::io::BufRead;
    let script = "import fcntl, sys, time\nf = open(sys.argv[1], 'a')\nfcntl.flock(f, fcntl.LOCK_EX)\nprint('locked', flush=True)\ntime.sleep(120)";
    let mut child = std::process::Command::new("python3")
        .args(["-c", script])
        .arg(path)
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let mut line = String::new();
    std::io::BufReader::new(child.stdout.as_mut().unwrap()).read_line(&mut line).unwrap();
    assert_eq!(line.trim(), "locked");
    child
}

/// Whether `host` exits within 10 s.
#[cfg(unix)]
fn exits(host: &mut std::process::Child) -> bool {
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while std::time::Instant::now() < deadline {
        if host.try_wait().unwrap().is_some() {
            return true;
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    false
}

/// A chat `chat0` with a conversation to resume (so adoption reaches its host instead of ending
/// a cut start) and a live fake host of it in its own hosts folder.
#[cfg(unix)]
struct FakeHost {
    hub: Arc<Hub>,
    root: std::path::PathBuf,
    host: std::process::Child,
    dir: cmux_unix_socket::TestDir,
    record: agent_host::HostRecord,
}

#[cfg(unix)]
impl FakeHost {
    async fn new() -> Self {
        let log = Log { records: Vec::new(), host_seq: 0 };
        let (hub, root) = hub_with_meta(1, &log, json!({"agentSessionId": "own"})).await;
        let dir = cmux_unix_socket::short_test_dir("acpmux-lh");
        let host = hold_live_lock(&dir.path().join("chat0.n1.live"));
        let record = agent_host::HostRecord {
            // As `agent_host::load_records` reads it back (`readopt`).
            record_version: agent_host::RECORD_VERSION,
            session_id: "chat0".into(),
            incarnation: "inc".into(),
            host_pid: host.id(),
            start_nonce: "n1".into(),
            harness_pid: None,
            owner_token: "t".into(),
            caller_token: None,
            protocol_min: agent_host::PROTOCOL_MIN,
            protocol_max: agent_host::PROTOCOL_MAX,
            host_build: "test".into(),
            socket: agent_host::socket_path(dir.path(), "chat0"),
            claude_translator: false,
            host_level: 0,
            holder: None,
            local_chatgpt_expiry: None,
            local_kimi_expiry: None,
        };
        agent_host::write_record_atomic(&agent_host::record_path(dir.path(), "chat0"), &record)
            .unwrap();
        Self { hub, root, host, dir, record }
    }

    /// The start's pass over this host, with `reads` as the daemon's session reads.
    async fn adopt(&self, reads: super::super::login_hosts::LoginReads) {
        super::super::login_hosts::LOGIN_READS.set(Some(reads));
        let off = self.hub.off_latch();
        let missed = self.hub.adopt_record(self.dir.path(), self.record.clone(), &off).await;
        super::super::login_hosts::LOGIN_READS.set(None);
        assert!(!missed, "no hello was waited for");
    }

    fn logged(&self, kind: &str) -> Option<Value> {
        let events = self.hub.events("chat0", 0, 10_000).unwrap();
        events.into_iter().find(|e| e.kind == kind).map(|e| e.msg)
    }

    fn record_kept(&self) -> bool {
        agent_host::record_path(self.dir.path(), &self.record.session_id).exists()
    }

    async fn finish(mut self) {
        let _ = self.host.kill();
        let _ = self.host.wait();
        self.hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

/// The daemon is the login at the screen; every host runs in the ended one.
#[cfg(unix)]
fn reads_of_a_new_login() -> super::super::login_hosts::LoginReads {
    super::super::login_hosts::LoginReads {
        login_now: || Some((103_876, 103_876)),
        session_of: |_| Some(100_024),
    }
}

/// The daemon came back in a new login (a WindowServer crash ended the old one, 2026-12-03): a
/// host left in the old session is ended, never adopted, so the chat's next prompt starts one
/// that can read the keychain.
#[cfg(unix)]
#[tokio::test]
async fn adoption_ends_a_host_left_in_another_login_session() {
    let mut fake = FakeHost::new().await;
    fake.adopt(reads_of_a_new_login()).await;
    let session = fake.hub.resolve("chat0").unwrap();
    assert!(session.child.lock().await.is_none(), "the host was adopted");
    assert!(exits(&mut fake.host), "the host ran on");
    assert_eq!(agent_host::liveness(fake.dir.path(), "chat0", "n1"), Liveness::Dead);
    assert!(!fake.record_kept(), "record kept");
    assert_eq!(fake.logged("host_ended"), Some(json!({"reason": "login_ended"})));
    fake.finish().await;
}

/// A prompt that reaches the chat before the start's pass (`readopt`) ends that host too, and
/// the caller then starts a fresh agent.
#[cfg(unix)]
#[tokio::test]
async fn a_prompts_readoption_ends_a_host_left_in_another_login_session() {
    let mut fake = FakeHost::new().await;
    let session = fake.hub.resolve("chat0").unwrap();
    super::super::login_hosts::LOGIN_READS.set(Some(reads_of_a_new_login()));
    let off = fake.hub.off_latch();
    let child = fake.hub.readopt_record(&session, fake.dir.path(), &off).await;
    super::super::login_hosts::LOGIN_READS.set(None);
    assert!(child.is_none(), "the host was adopted");
    assert!(exits(&mut fake.host), "the host ran on");
    assert!(!fake.record_kept(), "record kept");
    assert_eq!(fake.logged("host_ended"), Some(json!({"reason": "login_ended"})));
    fake.finish().await;
}

/// A host of another login whose end fails is not adopted either: the chat says it cannot be
/// adopted, and the host stays held (`hold_unresolved`) while it may still write a line.
#[cfg(unix)]
#[tokio::test]
async fn a_host_of_another_login_that_does_not_end_is_marked_and_held() {
    let mut fake = FakeHost::new().await;
    super::HOST_END_FAILS.set(true);
    fake.adopt(reads_of_a_new_login()).await;
    super::HOST_END_FAILS.set(false);
    let session = fake.hub.resolve("chat0").unwrap();
    assert!(session.child.lock().await.is_none(), "the host was adopted");
    assert!(fake.host.try_wait().unwrap().is_none(), "the host was ended");
    assert!(fake.record_kept(), "record removed");
    assert_eq!(fake.logged("host_unadoptable"), Some(json!({"reason": "login_ended"})));
    assert_eq!(fake.logged("host_ended"), None);
    assert!(fake.hub.family_gate.try_write().is_err(), "the host is not held");
    fake.finish().await;
}

/// A host in the daemon's own login goes on to adoption as before: it is not ended. (This fake
/// host has no socket, so the adoption itself fails after the check.)
#[cfg(unix)]
#[tokio::test]
async fn adoption_leaves_a_host_in_the_same_login_session_running() {
    use super::super::login_hosts::LoginReads;
    let mut fake = FakeHost::new().await;
    fake.adopt(LoginReads { login_now: || Some((7, 7)), session_of: |_| Some(7) }).await;
    assert!(fake.host.try_wait().unwrap().is_none(), "the host was ended");
    assert_eq!(agent_host::liveness(fake.dir.path(), "chat0", "n1"), Liveness::Live);
    assert!(fake.record_kept(), "record removed");
    assert_eq!(fake.logged("host_ended"), None);
    fake.finish().await;
}

/// The real read: a process this test starts runs in the test's own login session, and a pid
/// that is gone reads nothing (so its host is adopted, never ended on a guess).
#[cfg(target_os = "macos")]
#[test]
fn a_child_reads_its_parents_audit_session_and_a_gone_pid_reads_none() {
    use crate::daemon::login_session::audit_session_of;
    let own = audit_session_of(std::process::id());
    assert!(own.is_some(), "this process's session did not read");
    let mut child = std::process::Command::new("sleep").arg("30").spawn().unwrap();
    assert_eq!(audit_session_of(child.id()), own);
    let _ = child.kill();
    let _ = child.wait();
    let mut gone = std::process::Command::new("true").spawn().unwrap();
    let pid = gone.id();
    gone.wait().unwrap();
    assert_eq!(audit_session_of(pid), None);
}

/// Leo, 2026-12-16: "? what the heck happened here!/" (a chat said "Failed after 2m 15s" above a
/// turn that worked). A turn the harness heard, whose prompt went out, retried a 409 and ran
/// background subagents is still the turn its prompt opened when a host is adopted mid-turn.
#[tokio::test]
async fn adoption_keeps_the_prompt_of_a_heard_turn_that_retried_and_ran_subagents() {
    let mut log = Log { records: Vec::new(), host_seq: 0 };
    log.push("mux", "host_started", json!({"incarnation": "inc"}), false);
    log.push(
        "mux",
        "turn_started",
        json!({"turnId": "t", "promptId": "p", "prompt": "go", "client": "cli"}),
        false,
    );
    log.push("out", "session/prompt", json!({"jsonrpc": "2.0", "id": 782, "method": "session/prompt", "params": {"sessionId": "own"}}), true);
    log.push("mux", "turn_alive", json!({"progress": "modelAnswered", "turnId": "t"}), false);
    log.push("in", "claude.system.api_retry", json!({"attempt": 1, "error": "server_error", "error_status": 409, "type": "system", "subtype": "api_retry"}), true);
    log.push(
        "mux",
        "turn_retrying",
        json!({"attempt": 1, "errorStatus": 409, "turnId": "t"}),
        false,
    );
    log.push("mux", "turn_heard", json!({"turnId": "t"}), false);
    log.update(json!({"sessionUpdate": "tool_call", "toolCallId": "bash", "title": "Run", "status": "in_progress"}));
    log.push("in", "claude.system.task_started", json!({"type": "system", "subtype": "task_started", "is_backgrounded": true, "description": "lane", "task_id": "a1"}), true);
    log.push("mux", "subagents_running", json!({"count": 1}), false);
    log.push("mux", "host_adopted", json!({"incarnation": "inc", "resumedAfter": 0}), false);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.recovery_work(&session, "inc", 0);
    assert!(work.turn.is_some(), "the open turn");
    assert_eq!(work.prompt_request, Some(json!(782)), "the heard turn's prompt went out");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

/// The log of the first false failure (a heard turn that retried a 409 and launched a background
/// subagent, then a host adoption), as the daemon wrote it, its long strings cut short.
#[tokio::test]
async fn adoption_of_the_real_heard_turn_log_keeps_its_prompt() {
    let mut log = Log { records: Vec::new(), host_seq: 0 };
    log.push(
        "mux",
        "host_started",
        json!({"incarnation": "a55c5b7560db45ed9eaa7406a1dfe044"}),
        false,
    );
    for line in include_str!("hosts_tests_fixtures/heard_turn_log.jsonl").lines() {
        let r: Value = serde_json::from_str(line).unwrap();
        let dir = r["dir"].as_str().unwrap().to_owned();
        log.push(&dir, r["kind"].as_str().unwrap(), r["msg"].clone(), dir != "mux");
    }
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.recovery_work(&session, "a55c5b7560db45ed9eaa7406a1dfe044", 0);
    assert!(work.turn.is_some(), "the open turn");
    assert_eq!(work.prompt_request, Some(json!(782)), "the heard turn's prompt went out");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

/// The agent's own answer to a turn settled `outcome_unknown` ("never received this turn's
/// prompt") came after all: the turn ends as the agent ended it, not as a failure.
#[tokio::test]
async fn a_late_answer_settles_an_outcome_unknown_turn_as_done() {
    let log = Log { records: Vec::new(), host_seq: 0 };
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    hub.append(
        &session,
        "mux",
        "turn_started",
        json!({"turnId": "t", "promptId": "p", "prompt": "go", "client": "cli"}),
    );
    let failed = json!({"status": "failed", "detail": "outcome_unknown", "turnSeq": 1, "turnId": "t", "promptId": "p", "error": "never received", "errorText": "never received", "trigger": false});
    hub.append_unknown_outcome(&session, failed.clone());
    assert_eq!(session.read_meta(|m| m.last_turn.clone()).unwrap()["status"], "failed");
    hub.settle_late_answer(&session, &failed, &json!({"stopReason": "end_turn"}));
    let last = hub
        .events("chat0", 0, 10_000)
        .unwrap()
        .into_iter()
        .rfind(|e| e.kind == "turn_result")
        .expect("a turn_result");
    assert_eq!(last.msg["status"], "completed", "{:?}", last.msg);
    assert_eq!(last.msg["stopReason"], "end_turn");
    assert_eq!(last.msg["turnId"], "t");
    assert_eq!(session.read_meta(|m| m.last_turn.clone()).unwrap()["status"], "completed");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}
