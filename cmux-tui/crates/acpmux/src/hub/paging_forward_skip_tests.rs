//! A forward page of some kinds passes the log's other lines unparsed (`Hub::events_page`).

use super::*;
use crate::store::{EventRecord, HEADS_READ, LocalStore, PARSED_LINES, SessionMeta, Store};

fn hub(store: Box<dyn Store>) -> Arc<Hub> {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    Hub::new(cfg, store)
}

fn meta(id: &str) -> SessionMeta {
    serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": "codex chat", "harness": "codex",
        "cwd": "/tmp", "status": "running", "createdAt": 1, "updatedAt": 2,
    }))
    .unwrap()
}

fn chunk(seq: u64, text: &str) -> EventRecord {
    let update =
        json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}});
    let msg = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "a", "update": update}});
    EventRecord {
        seq,
        at: seq,
        dir: "in".into(),
        kind: "agent_message_chunk".into(),
        msg,
        host_seq: None,
    }
}

/// A raw app-server line: a resumed thread's `codex.response` holds its whole history.
fn raw(seq: u64, n: usize) -> EventRecord {
    let msg = json!({"jsonrpc": "2.0", "id": n, "result": {"items": vec!["history"; 40]}});
    EventRecord {
        seq,
        at: seq,
        dir: "in".into(),
        kind: "codex.response".into(),
        msg,
        host_seq: None,
    }
}

/// The app's `_acpmux/events` read with kinds and no `beforeSeq` is a forward page from the
/// log's start: it parsed every line of a long chat to keep the few of its kinds, on each read
/// (about 30% of the daemon's busy CPU on Leo's Mac; Leo, 2026-11-29: "why is cmux still
/// loading so high. we benched vs claude code. so keep optimizing against that and keep thinking
/// of ways."). It now parses the lines its kinds may hold, and still stops at `before`.
#[test]
fn a_forward_kinds_page_parses_only_lines_its_kinds_may_hold() {
    let root = std::env::temp_dir().join(format!("acpmux-forward-skip-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    let mut log = Vec::new();
    let mut seq = 0;
    for n in 0..3000 {
        seq += 1;
        log.push(if n % 10 == 0 { chunk(seq, &format!("words {n}")) } else { raw(seq, n) });
    }
    {
        let writer = LocalStore::new(sessions.clone(), 8 << 20).unwrap();
        writer.save(&meta("c")).unwrap();
        for rec in &log {
            writer.append("c", rec).unwrap();
        }
    }
    let hub = hub(Box::new(LocalStore::new(sessions.clone(), 8 << 20).unwrap()));
    let filter = EventFilter::parse(Some(&json!(["transcript"]))).unwrap();
    let want: Vec<u64> = log.iter().filter(|r| filter.matches(r)).map(|r| r.seq).collect();
    assert_eq!(want.len(), 300);

    let parsed_before = PARSED_LINES.with(std::cell::Cell::get);
    let page = hub.events_page("c", 0, None, 5000, None, false, &filter).unwrap();
    let parsed = PARSED_LINES.with(std::cell::Cell::get) - parsed_before;
    assert_eq!(page.events.iter().map(|r| r.seq).collect::<Vec<_>>(), want);
    assert!(!page.has_more);
    // Its own 300 lines, never the 2,700 raw ones.
    assert!(parsed <= 300, "the page parsed {parsed} of {} lines", log.len());

    // Bounded by `before`, the page ends there and reads no further than the line at it.
    let parsed_before = PARSED_LINES.with(std::cell::Cell::get);
    let page = hub.events_page("c", 0, Some(1500), 5000, None, false, &filter).unwrap();
    let parsed = PARSED_LINES.with(std::cell::Cell::get) - parsed_before;
    let early: Vec<u64> = want.iter().copied().filter(|&s| s < 1500).collect();
    assert_eq!(page.events.iter().map(|r| r.seq).collect::<Vec<_>>(), early);
    assert!(parsed <= early.len() as u64 + 1, "the page parsed {parsed} lines");

    // Every kind still reads every line.
    let page = hub.events_page("c", 0, None, 5000, None, false, &EventFilter::all()).unwrap();
    assert_eq!(page.events.len(), log.len());
    let _ = std::fs::remove_dir_all(&root);
}

/// An agent message the chat recorded (`Hub::record_session_message`).
fn message(seq: u64, n: usize) -> EventRecord {
    EventRecord {
        seq,
        at: seq,
        dir: "mux".into(),
        kind: "_acpmux/message".into(),
        msg: json!({"messageId": format!("m{n}"), "sessionId": "c", "text": "hi"}),
        host_seq: None,
    }
}

/// A forward page of kinds the log keeps copies of (`_acpmux/message`, as a peer's outbox pages
/// it from seq 0 to learn whether a chat holds its message) reads the copies, not every line of
/// the log. It looked at every line's head on each page: with 8 messages held against 1-3 GB
/// chats, a peer's once-a-minute checks took 38% of a core of the NIGHTLY daemon on a person's
/// Mac (Leo, 2026-12-03: "you guys are fucking using 100% cpu all of you rn so figure out how to
/// do better"). The pages are the same records, in order, paged by `afterSeq` and `limit`.
#[test]
fn a_forward_page_of_copied_kinds_reads_the_copies_not_the_log() {
    let root = std::env::temp_dir().join(format!("acpmux-forward-copied-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    let mut log = Vec::new();
    for n in 0..4000 {
        let seq = n as u64 + 1;
        log.push(if n % 100 == 0 { message(seq, n) } else { raw(seq, n) });
    }
    {
        // 64 KiB segments: the log is many closed segments and one open one, as a long chat's is.
        let writer = LocalStore::new(sessions.clone(), 64 << 10).unwrap();
        writer.save(&meta("c")).unwrap();
        for rec in &log {
            writer.append("c", rec).unwrap();
        }
        writer.flush().unwrap();
    }
    let segments = std::fs::read_dir(sessions.join("c").join("events")).unwrap().count();
    assert!(segments > 10, "the log is {segments} segments");
    let hub = hub(Box::new(LocalStore::new(sessions.clone(), 64 << 10).unwrap()));
    let filter = EventFilter::parse(Some(&json!(["_acpmux/message"]))).unwrap();
    let want: Vec<u64> =
        log.iter().filter(|r| r.kind == "_acpmux/message").map(|r| r.seq).collect();
    assert_eq!(want.len(), 40);

    // The first read may make the closed segments' copies; every later one reads them.
    let page = hub.events_page("c", 0, None, 5000, None, false, &filter).unwrap();
    assert_eq!(page.events.iter().map(|r| r.seq).collect::<Vec<_>>(), want);

    let heads_before = HEADS_READ.with(std::cell::Cell::get);
    let mut got = Vec::new();
    let mut after = 0;
    loop {
        let page = hub.events_page("c", after, None, 16, None, false, &filter).unwrap();
        got.extend(page.events.iter().map(|r| r.seq));
        match page.events.last() {
            Some(last) if page.has_more => after = last.seq,
            _ => break,
        }
    }
    let heads = HEADS_READ.with(std::cell::Cell::get) - heads_before;
    assert_eq!(got, want);
    // Before: every page looked at the head of every line past `afterSeq` (about 4,000 here
    // over the three pages). Now: the open segment's lines at most, once per page.
    let open_lines = log.len() as u64 / segments as u64 + 1;
    assert!(heads <= 3 * open_lines, "3 pages read {heads} line heads of {} lines", log.len());

    // Bounded by `before`, the page still ends there.
    let page = hub.events_page("c", 0, Some(2000), 5000, None, false, &filter).unwrap();
    let early: Vec<u64> = want.iter().copied().filter(|&s| s < 2000).collect();
    assert_eq!(page.events.iter().map(|r| r.seq).collect::<Vec<_>>(), early);
    let _ = std::fs::remove_dir_all(&root);
}
