#![cfg(acpmux_tests_hub)]
//! A long chat's turns cost their own records, not the chat's length (Leo, 2026-11-06: "we need
//! to be able to work with a 1 million event chat ... it's not like you're reading 1 million
//! events on each turn"). Each read below runs per turn, per prompt or per open; each read the
//! whole log (a million-record chat's log is 1.3 GB) until it took the log's copies of its kinds
//! (`store/kind_index.rs`) or a saved fold (`time_breakdown.rs`). A new read of that kind that
//! reads the whole log fails here: add its kinds to `INDEXED_KINDS`, or read from the end.

use super::*;
use crate::store::{EventRecord, LocalStore, SessionMeta, SessionStatus, Store};

/// Bytes this thread has read (Linux `rchar`): other tests' reads are not counted.
fn read_bytes() -> u64 {
    std::fs::read_to_string("/proc/thread-self/io")
        .ok()
        .and_then(|io| {
            io.lines().find(|l| l.starts_with("rchar:"))?.split_whitespace().nth(1)?.parse().ok()
        })
        .unwrap_or(0)
}

fn record(seq: u64, dir: &str, kind: &str, msg: Value) -> EventRecord {
    EventRecord { seq, at: seq, dir: dir.into(), kind: kind.into(), msg, host_seq: None }
}

/// `turns` finished turns, each a prompt, its start, 100 answer chunks and its end.
fn long_log(turns: u64) -> Vec<EventRecord> {
    let mut log = Vec::new();
    let mut seq = 0;
    let mut push = |dir: &str, kind: &str, msg: Value| {
        seq += 1;
        log.push(record(seq, dir, kind, msg));
    };
    let chunk = "word ".repeat(60);
    for turn in 0..turns {
        let (prompt, id) = (format!("p{turn}"), format!("t{turn}"));
        push("mux", "user_message", json!({"text": "go on", "promptId": prompt, "turnId": id}));
        push("mux", "turn_started", json!({"promptId": prompt, "turnId": id}));
        for _ in 0..100 {
            let update = json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": chunk}});
            push(
                "in",
                "agent_message_chunk",
                json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "a", "update": update}}),
            );
        }
        push(
            "mux",
            "turn_result",
            json!({"status": "completed", "turnId": id, "promptId": prompt}),
        );
    }
    log
}

fn hub_over(sessions: &std::path::Path) -> Arc<Hub> {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    Hub::new_deferred(
        cfg,
        Box::new(LocalStore::new(sessions.to_path_buf(), 8 << 20).unwrap()),
        crate::mailbox::Mailbox::memory(),
    )
}

#[test]
fn a_long_chats_per_turn_reads_never_read_its_whole_log() {
    if !cfg!(target_os = "linux") {
        return; // A thread's reads are counted on Linux only.
    }
    let over = per_turn_reads(200, false);
    assert!(
        over.is_empty(),
        "whole-log reads on a long chat's per-turn paths:\n{}",
        over.join("\n")
    );
}

/// The same reads on a chat of `LONG_CHAT_TURNS` turns (default 9,800: a million records), each
/// timed: run with `cargo test -p acpmux --release --lib -- --ignored --nocapture
/// long_chat_perf`.
#[test]
#[ignore = "a measurement, not a check"]
fn long_chat_perf() {
    let turns = std::env::var("LONG_CHAT_TURNS").ok().and_then(|v| v.parse().ok()).unwrap_or(9_800);
    per_turn_reads(turns, true);
}

/// Each per-turn read of a chat of `turns` turns, the ones over a tenth of its log named.
fn per_turn_reads(turns: u64, print: bool) -> Vec<String> {
    let root = std::env::temp_dir().join(format!("acpmux-long-chat-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    {
        let writer = LocalStore::new(sessions.clone(), 8 << 20).unwrap();
        let log = long_log(turns);
        for rec in &log {
            writer.append("c", rec).unwrap();
        }
        let mut meta: SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": "c", "name": "long chat", "harness": "fake",
            "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2,
        }))
        .unwrap();
        meta.status = SessionStatus::Idle;
        meta.last_seq = log.last().unwrap().seq;
        meta.event_count = log.len() as u64;
        writer.save(&meta).unwrap();
        writer.flush().unwrap();
    }
    let log_bytes: u64 = std::fs::read_dir(sessions.join("c").join("events"))
        .unwrap()
        .map(|e| e.unwrap().metadata().unwrap().len())
        .sum();
    let budget = log_bytes / 10;

    let hub = hub_over(&sessions);
    let s = hub.resolve("c").unwrap();
    // Once per chat, ever: the log load makes the copies of the indexed kinds, and the one fold
    // of the log (a turn's end, `start_time_breakdown_backfill`) saves the fold.
    hub.load_session_log(&s);
    hub.seed_time_breakdown(&s, true);
    let folded = hub.session_detail(&s)["timeBreakdown"].clone();
    assert!(folded.is_object(), "{folded}");

    let mut over = Vec::new();
    let mut measure = |what: &str, read: &mut dyn FnMut()| {
        let (before, started) = (read_bytes(), std::time::Instant::now());
        read();
        let bytes = read_bytes() - before;
        if print {
            println!(
                "{what}: {:.1} ms, {:.2} MB read of a {:.0} MB log ({} records)",
                started.elapsed().as_secs_f64() * 1000.0,
                bytes as f64 / 1e6,
                log_bytes as f64 / 1e6,
                turns * 103
            );
        }
        if bytes > budget {
            over.push(format!("{what} read {bytes} bytes of a {log_bytes}-byte log"));
        }
    };
    measure("a resent prompt's state (prompt_ledger.rs)", &mut || {
        assert!(!hub.knows_prompt(&s, "never-sent", true));
    });
    measure("a child's offer result at its turn end (offer_results.rs)", &mut || {
        assert!(hub.started_by_offer(&s, "a-child").is_none());
    });
    measure("a withdraw (withdraw.rs)", &mut || {
        assert!(hub.find_withdrawn(&s, false, "never-sent").is_none());
    });
    measure("a retry's held prompts (auto_resume.rs)", &mut || {
        let _ = hub.held_by(&s, "p1", "t1");
    });
    measure("the chat's process table (processes.rs)", &mut || {
        let _ = hub.any_process_running(&s);
    });
    measure("a sent team message (team_sent.rs)", &mut || {
        assert!(!hub.sent_team_message("c", "never-sent"));
    });
    measure("machine_info's secrets (machine_info.rs)", &mut || {
        let _ = hub.machine_info(&s);
    });
    // A later daemon's first open of the chat: Session Info's seed restores the saved fold.
    let later = hub_over(&sessions);
    let again = later.resolve("c").unwrap();
    // Its open resumes from the last quiet load's restore point: a scan of the whole log at
    // every start (#80353's prompt dedupe seed) cost a god chat's restart 12 MB of reads.
    measure("a later daemon's open of the chat (log_load.rs)", &mut || {
        later.load_session_log(&again);
    });
    // The prompt dedupe index loads at the first resend that asks for it, not at an open: a
    // seed at every open scanned the log's copies of its kinds again on each start.
    assert!(
        again.prompt_index.lock().unwrap_or_else(|e| e.into_inner()).is_none(),
        "a chat's open built its prompt dedupe index"
    );
    measure("a later daemon's Session Info (views.rs seed_time_breakdown)", &mut || {
        later.seed_time_breakdown(&again, false);
        let saved = later.session_detail(&again)["timeBreakdown"].clone();
        assert_eq!(saved, folded, "the saved fold is the log's");
    });
    let _ = std::fs::remove_dir_all(&root);
    over
}

/// A start's reads back to a chat's newest turn boundary (`restore_rate_hold`, a completed turn
/// or a hold; `restore_auto_resume`, a turn start or result) read the log's copies, not the log:
/// on a chat with no boundary near its end (a watched chat, a long streamed turn) each read the
/// whole log back from its end at every daemon start, one thread's CPU for seconds on a god chat
/// (ask-5136ca7948: "that stuff i was saying about startup time and whatnot").
#[test]
fn a_starts_reads_back_to_the_newest_turn_never_read_a_long_chats_whole_log() {
    if !cfg!(target_os = "linux") {
        return; // A thread's reads are counted on Linux only.
    }
    let root = std::env::temp_dir().join(format!("acpmux-long-boundless-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    let last = {
        let writer = LocalStore::new(sessions.clone(), 8 << 20).unwrap();
        // Turns with no `turn_started` or `turn_result`: a prompt and its answer's chunks.
        let mut log = long_log(400);
        log.retain(|r| r.kind != "turn_started" && r.kind != "turn_result");
        for (i, rec) in log.iter_mut().enumerate() {
            rec.seq = i as u64 + 1;
            writer.append("c", rec).unwrap();
        }
        let mut meta: SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": "c", "name": "long chat", "harness": "fake",
            "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2,
        }))
        .unwrap();
        meta.last_seq = log.len() as u64;
        meta.event_count = log.len() as u64;
        writer.save(&meta).unwrap();
        writer.flush().unwrap();
        meta.last_seq
    };
    let log_bytes: u64 = std::fs::read_dir(sessions.join("c").join("events"))
        .unwrap()
        .map(|e| e.unwrap().metadata().unwrap().len())
        .sum();
    // The first load makes the copies of the indexed kinds; a later daemon's start reads them.
    let first = hub_over(&sessions);
    first.load_session_log(&first.resolve("c").unwrap());
    let later = hub_over(&sessions);
    let s = later.resolve("c").unwrap();
    later.load_session_log(&s);
    // The first load may close the unfinished turns it found (records past `last`).
    assert!(s.meta().last_seq >= last, "{} < {last}", s.meta().last_seq);
    let measure = |what: &str, read: &dyn Fn()| {
        let before = read_bytes();
        read();
        let bytes = read_bytes() - before;
        assert!(bytes <= log_bytes / 10, "{what} read {bytes} bytes of a {log_bytes}-byte log");
    };
    measure("restore_rate_hold", &|| later.restore_rate_hold(&s));
    measure("restore_auto_resume", &|| later.restore_auto_resume(&s));
    let _ = std::fs::remove_dir_all(&root);
}

/// Session Info of a fork of a long chat keeps its history a reference: the saved fold is written
/// at the fork's folder path, which copies none of the chat's records into the fork (review of
/// #39975, F1: `session_dir` would write the whole history into the fork first).
#[test]
fn a_forks_session_info_never_copies_its_chats_history() {
    let root = std::env::temp_dir().join(format!("acpmux-long-fork-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    {
        let writer = LocalStore::new(sessions.clone(), 8 << 20).unwrap();
        let log = long_log(20);
        for rec in &log {
            writer.append("chat", rec).unwrap();
        }
        let meta = |id: &str, last: u64| -> SessionMeta {
            let mut meta: SessionMeta = serde_json::from_value(json!({
                "schema": crate::store::META_SCHEMA, "id": id, "name": id, "harness": "fake",
                "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2,
            }))
            .unwrap();
            meta.last_seq = last;
            meta
        };
        let last = log.last().unwrap().seq;
        writer.save(&meta("chat", last)).unwrap();
        let mut fork = meta("fork", last);
        fork.history_from =
            Some(crate::store::HistoryRef { session: "chat".into(), through_seq: last });
        writer.save(&fork).unwrap();
        writer.flush().unwrap();
    }
    let hub = hub_over(&sessions);
    let fork = hub.resolve("fork").unwrap();
    hub.seed_time_breakdown(&fork, true);
    let breakdown = hub.session_detail(&fork)["timeBreakdown"].clone();
    assert!(breakdown.is_object(), "{breakdown}");
    assert!(fork.meta().history_from.is_some(), "the fork's history is still a reference");
    let copied = sessions.join("fork").join("events").join("000000.ndjson");
    assert!(!copied.exists(), "the chat's history was copied into the fork");
    let _ = std::fs::remove_dir_all(&root);
}

/// A sub-session's turn ends read its parent's records once, not once a turn: a chat no accepted
/// offer started (spawned with its parent, as every side chat is) is never one later, so its
/// first look is its answer (`offer_results.rs`). Each turn end of each side chat read its
/// parent's whole kind index, and a parent is often the longest chat there is.
#[tokio::test]
async fn a_sub_sessions_turn_ends_read_its_parents_log_once() {
    let root = std::env::temp_dir().join(format!("acpmux-long-parent-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    {
        let writer = LocalStore::new(sessions.clone(), 8 << 20).unwrap();
        let log = long_log(20);
        for rec in &log {
            writer.append("parent", rec).unwrap();
        }
        let meta = |id: &str| -> SessionMeta {
            serde_json::from_value(json!({
                "schema": crate::store::META_SCHEMA, "id": id, "name": id, "harness": "fake",
                "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2,
            }))
            .unwrap()
        };
        let mut parent = meta("parent");
        parent.last_seq = log.last().unwrap().seq;
        writer.save(&parent).unwrap();
        let mut child = meta("child");
        child.parent_id = Some("parent".into());
        child.last_turn = Some(json!({"status": "completed", "turnId": "t", "promptId": "p"}));
        writer.save(&child).unwrap();
        writer.flush().unwrap();
    }
    let hub = hub_over(&sessions);
    let child = hub.resolve("child").unwrap();
    // Done: nothing is due, and no later turn end of the chat looks again.
    let first = read_bytes();
    let done = hub.offer_result(&child, "parent").await;
    let first = read_bytes() - first;
    eprintln!("a side chat's turn end read {first} bytes of its parent; done: {done}");
    assert!(done, "a side chat's turn end looks again");
    let _ = std::fs::remove_dir_all(&root);
}
