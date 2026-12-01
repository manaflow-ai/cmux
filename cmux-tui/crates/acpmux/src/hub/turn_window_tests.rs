//! A window of a chat's newest turns (`Hub::turn_window`, `_acpmux/events` `turns`): what it
//! holds, how its cursor pages back to the log's start, and that one read costs the window, not
//! the chat.

use super::*;
use crate::store::{EventRecord, LocalStore, PARSED_LINES, SessionMeta, Store};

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
        "schema": crate::store::META_SCHEMA, "id": id, "name": "long chat", "harness": "claude",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2,
    }))
    .unwrap()
}

fn rec(seq: u64, dir: &str, kind: &str, msg: Value) -> EventRecord {
    EventRecord { seq, at: seq, dir: dir.into(), kind: kind.into(), msg, ..Default::default() }
}

fn chunk(seq: u64, text: &str) -> EventRecord {
    let update =
        json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}});
    let msg = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "c", "update": update}});
    rec(seq, "in", "agent_message_chunk", msg)
}

/// `turns` turns of `per_turn` records each: a prompt, its replies, and its result. Turn `t`
/// (0-based) starts at seq `t * per_turn + 1`. Every `steer_every`th turn also takes a steer
/// mid-turn, which opens no turn.
fn chat(turns: u64, per_turn: u64, steer_every: u64) -> Vec<EventRecord> {
    assert!(per_turn >= 4);
    let mut out = Vec::new();
    for t in 0..turns {
        let first = t * per_turn + 1;
        out.push(rec(
            first,
            "mux",
            "user_message",
            json!({"text": format!("prompt {t}"), "promptId": format!("p{t}")}),
        ));
        for i in 1..per_turn - 1 {
            let seq = first + i;
            if steer_every > 0 && t % steer_every == 0 && i == per_turn / 2 {
                out.push(rec(seq, "mux", "user_message", json!({"text": "steer", "steer": true})));
            } else {
                out.push(chunk(seq, &format!("reply {t}.{i} ")));
            }
        }
        out.push(rec(
            first + per_turn - 1,
            "mux",
            "turn_result",
            json!({"stopReason": "end_turn"}),
        ));
    }
    out
}

fn filled(dir: &std::path::Path, records: &[EventRecord], segment_bytes: u64) -> Arc<Hub> {
    let sessions = dir.join("sessions");
    let writer = LocalStore::new(sessions.clone(), segment_bytes).unwrap();
    writer.save(&meta("c")).unwrap();
    for r in records {
        writer.append("c", r).unwrap();
    }
    drop(writer);
    hub(Box::new(LocalStore::new(sessions, segment_bytes).unwrap()))
}

fn transcript() -> EventFilter {
    EventFilter::parse(Some(&json!(["transcript"]))).unwrap()
}

fn seqs(page: &EventPage) -> Vec<u64> {
    page.events.iter().map(|r| r.seq).collect()
}

#[test]
fn a_window_holds_the_newest_turns_and_its_cursor_pages_back_to_the_start() {
    let home = tempfile::tempdir().unwrap();
    let (turns, per_turn) = (23u64, 6u64);
    let hub = filled(home.path(), &chat(turns, per_turn, 4), 4 << 10);
    let window = hub.turn_window("c", None, 5, 5000, None, &transcript()).unwrap();
    let start = (turns - 5) * per_turn + 1;
    assert_eq!(seqs(&window.page), (start..=turns * per_turn).collect::<Vec<_>>());
    assert_eq!(window.turns, 5);
    assert!(window.page.has_more);
    assert_eq!(window.before, Some(start));

    // Page back: every record once, newest windows first, to a window with no cursor.
    let mut seen: Vec<u64> = seqs(&window.page);
    let mut before = window.before;
    let mut reads = 1;
    while let Some(cursor) = before {
        let older = hub.turn_window("c", Some(cursor), 5, 5000, None, &transcript()).unwrap();
        let mut page = seqs(&older.page);
        assert!(
            page.iter().all(|seq| *seq < cursor),
            "a window holds only records before its cursor"
        );
        assert!(older.turns <= 5);
        page.extend(seen);
        seen = page;
        before = older.before;
        assert_eq!(older.page.has_more, before.is_some());
        reads += 1;
        assert!(reads < 50, "the cursor moves back each read");
    }
    assert_eq!(seen, (1..=turns * per_turn).collect::<Vec<_>>());
    // 23 turns, 5 at a time.
    assert_eq!(reads, 5);
}

#[test]
fn a_steer_opens_no_turn() {
    let home = tempfile::tempdir().unwrap();
    // Every turn takes a steer: a window of 2 turns still starts at the 2nd newest turn's prompt.
    let hub = filled(home.path(), &chat(6, 8, 1), 8 << 20);
    let window = hub.turn_window("c", None, 2, 5000, None, &transcript()).unwrap();
    assert_eq!(window.page.events.first().unwrap().seq, 4 * 8 + 1);
    assert_eq!(window.turns, 2);
}

#[test]
fn a_chat_with_fewer_turns_than_asked_is_one_window_with_no_cursor() {
    let home = tempfile::tempdir().unwrap();
    let hub = filled(home.path(), &chat(3, 5, 0), 8 << 20);
    let window = hub.turn_window("c", None, 10, 5000, None, &transcript()).unwrap();
    assert_eq!(seqs(&window.page), (1..=15).collect::<Vec<_>>());
    assert_eq!(window.turns, 3);
    assert!(!window.page.has_more);
    assert_eq!(window.before, None);
}

#[test]
fn a_window_past_max_bytes_ends_at_its_oldest_record_and_goes_on_from_there() {
    let home = tempfile::tempdir().unwrap();
    let hub = filled(home.path(), &chat(4, 200, 0), 8 << 20);
    let window = hub.turn_window("c", None, 1, 5000, Some(4 << 10), &transcript()).unwrap();
    let oldest = window.page.events.first().unwrap().seq;
    assert!(oldest > 3 * 200 + 1, "the cap cut the turn short");
    assert!(window.page.has_more);
    assert_eq!(window.before, Some(oldest));
    let next = hub.turn_window("c", window.before, 1, 5000, None, &transcript()).unwrap();
    assert_eq!(next.page.events.last().unwrap().seq, oldest - 1);
    assert_eq!(next.page.events.first().unwrap().seq, 3 * 200 + 1, "the rest of the cut turn");
}

/// One window read parses about the same lines in a chat 40 times longer: it costs the window.
#[test]
fn a_window_read_costs_the_window_not_the_chat() {
    let parsed = |turns: u64| {
        let home = tempfile::tempdir().unwrap();
        let hub = filled(home.path(), &chat(turns, 40, 3), 64 << 10);
        // Warm the segment starts and kind copies, as a daemon that has listed the chat has.
        hub.turn_window("c", None, 3, 5000, None, &transcript()).unwrap();
        let before = PARSED_LINES.with(|n| n.get());
        let window = hub.turn_window("c", None, 3, 5000, None, &transcript()).unwrap();
        assert_eq!(window.page.events.len(), 3 * 40);
        let older = hub.turn_window("c", window.before, 3, 5000, None, &transcript()).unwrap();
        assert_eq!(older.page.events.len(), 3 * 40);
        PARSED_LINES.with(|n| n.get()) - before
    };
    let (small, large) = (parsed(50), parsed(2000));
    assert!(
        large <= small + small / 2 + 64,
        "a window of a 2000-turn chat parsed {large} lines, of a 50-turn chat {small}"
    );
}
