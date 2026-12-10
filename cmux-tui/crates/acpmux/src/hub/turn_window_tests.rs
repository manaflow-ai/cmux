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

/// Opening a generated long chat today (a newest page of 400 records under 128 KiB, then older
/// pages until 20 turns show) against windows of its newest turns, at the hub, one thread:
/// `ACPMUX_WINDOW_BENCH_SESSIONS=<acpmux-home>/sessions cargo test -p acpmux --lib
/// turn_window_bench -- --ignored --nocapture --test-threads=1` (`scripts/measure/turn-window-bench.sh`
/// makes the chat with coord-sim and runs it). Prints `WINDOW` lines: wall ms, bytes sent, CPU ms.
#[test]
#[ignore = "bench: needs a generated chat (scripts/measure/turn-window-bench.sh)"]
fn turn_window_bench() {
    let Some(sessions) =
        std::env::var_os("ACPMUX_WINDOW_BENCH_SESSIONS").map(std::path::PathBuf::from)
    else {
        eprintln!("ACPMUX_WINDOW_BENCH_SESSIONS unset");
        return;
    };
    let id = std::fs::read_dir(&sessions)
        .unwrap()
        .filter_map(|e| e.ok())
        .filter(|e| e.path().is_dir())
        .max_by_key(|e| dir_bytes(&e.path()))
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .expect("a chat in the sessions folder");
    let open = || hub(Box::new(LocalStore::new(sessions.clone(), 8 << 20).unwrap()));
    let want = 20usize;
    let opens_turn = |r: &EventRecord| {
        r.dir == "mux" && r.kind == "user_message" && r.msg.get("steer") != Some(&Value::Bool(true))
    };
    let bytes = |events: &[EventRecord]| serde_json::to_vec(events).unwrap().len();
    // Today: the open page, then older pages until `want` turns show.
    let today = |hub: &Hub, through: bool| {
        let (mut sent, mut reads, mut turns, mut records) = (0usize, 0usize, 0usize, 0usize);
        let mut before = None;
        loop {
            let page =
                hub.events_page(&id, 0, before, 400, Some(128 << 10), true, &transcript()).unwrap();
            reads += 1;
            sent += bytes(&page.events);
            records += page.events.len();
            turns += page.events.iter().filter(|r| opens_turn(r)).count();
            before = page.events.first().map(|r| r.seq);
            if !through || !page.has_more || turns >= want || reads >= 5000 {
                return (sent, reads, turns, records);
            }
        }
    };
    // Windows: one read of the newest turns, then the cursor until `want` turns show.
    let windows = |hub: &Hub, through: bool| {
        let (mut sent, mut reads, mut turns, mut records) = (0usize, 0usize, 0usize, 0usize);
        let mut cursor = None;
        loop {
            let w = hub
                .turn_window(
                    &id,
                    cursor,
                    want - turns.min(want - 1),
                    5000,
                    Some(1 << 20),
                    &transcript(),
                )
                .unwrap();
            reads += 1;
            sent += bytes(&w.page.events);
            records += w.page.events.len();
            turns += w.page.events.iter().filter(|r| opens_turn(r)).count();
            cursor = w.before;
            if !through || cursor.is_none() || turns >= want || reads >= 5000 {
                return (sent, reads, turns, records);
            }
        }
    };
    let measure = |name: &str, run: &dyn Fn(&Hub) -> (usize, usize, usize, usize)| {
        let hub = open();
        let (cpu0, t0, p0) = (cpu_ms(), std::time::Instant::now(), PARSED_LINES.with(|n| n.get()));
        let (sent, reads, turns, records) = run(&hub);
        let (wall, cpu, parsed) = (
            t0.elapsed().as_secs_f64() * 1e3,
            cpu_ms() - cpu0,
            PARSED_LINES.with(|n| n.get()) - p0,
        );
        println!(
            "WINDOW {name} wall_ms {wall:.1} cpu_ms {cpu:.1} bytes {sent} reads {reads} turns {turns} records {records} parsed_lines {parsed}"
        );
    };
    println!("WINDOW chat {id} bytes {}", dir_bytes(&sessions.join(&id)));
    // The first read of a chat whose prompt copies are not on disk yet makes them (a live
    // daemon's appends already have, `store/kind_index.rs`).
    measure("cold_window_open", &|h| windows(h, false));
    for round in 1..=3 {
        measure(&format!("today_open_page.r{round}"), &|h| today(h, false));
        measure(&format!("today_open_{want}_turns.r{round}"), &|h| today(h, true));
        measure(&format!("window_open.r{round}"), &|h| windows(h, false));
        measure(&format!("window_open_{want}_turns.r{round}"), &|h| windows(h, true));
    }
}

fn dir_bytes(dir: &std::path::Path) -> u64 {
    std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .filter_map(|e| e.ok())
        .map(|e| {
            let path = e.path();
            if path.is_dir() { dir_bytes(&path) } else { e.metadata().map_or(0, |m| m.len()) }
        })
        .sum()
}

#[cfg(unix)]
fn cpu_ms() -> f64 {
    // SAFETY: getrusage writes the struct it is given.
    let mut usage: libc::rusage = unsafe { std::mem::zeroed() };
    unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut usage) };
    let ms = |t: libc::timeval| t.tv_sec as f64 * 1e3 + t.tv_usec as f64 / 1e3;
    ms(usage.ru_utime) + ms(usage.ru_stime)
}

/// Windows: no getrusage in libc there; the window's wall time and bytes still print.
#[cfg(not(unix))]
fn cpu_ms() -> f64 {
    0.0
}

/// With the per-segment turn-to-byte-offset index wired into `Hub::turn_window`, a window read
/// parses only its own window's lines: no 64-records-per-turn overshoot on short turns and no
/// doubling retries on long turns. Fails before wiring `turn_offsets_before` (short turns parsed
/// `20 * 64 = 1280` lines instead of `200`, and long turns doubled `320 -> 640 -> 1280`, parsing
/// ~1960 lines instead of `1000`).
#[test]
fn turn_window_reads_only_window_lines_for_short_and_long_turns() {
    let measure = |turns_total: u64, per_turn: u64, ask_turns: usize| -> (u64, usize) {
        let path =
            std::env::temp_dir().join(format!("acpmux-turn-window-index-{}", uuid::Uuid::now_v7()));
        let hub = filled(&path, &chat(turns_total, per_turn, 0), 64 << 10);
        // Warm segment starts and turn indexes, as a running daemon has.
        hub.turn_window("c", None, ask_turns, 5000, None, &transcript()).unwrap();
        let before = PARSED_LINES.with(|n| n.get());
        let w = hub.turn_window("c", None, ask_turns, 5000, None, &transcript()).unwrap();
        let parsed = PARSED_LINES.with(|n| n.get()) - before;
        let _ = std::fs::remove_dir_all(&path);
        (parsed, w.page.events.len())
    };
    // Short turns: 20 turns × 10 records = 200 records (before: take = 20 * 64 = 1280 lines parsed).
    let (short_parsed, short_len) = measure(200, 10, 20);
    assert_eq!(short_len, 200);
    assert!(
        short_parsed <= short_len as u64 + 16,
        "short-turn window parsed {short_parsed} lines for {short_len} records"
    );

    // Long turns: 5 turns × 200 records = 1000 records (before: 320 + 640 + 1000 ≈ 1960 lines parsed).
    let (long_parsed, long_len) = measure(40, 200, 5);
    assert_eq!(long_len, 1000);
    assert!(
        long_parsed <= long_len as u64 + 16,
        "long-turn window parsed {long_parsed} lines for {long_len} records"
    );
    eprintln!(
        "TURN_WINDOW_INDEX_BENCH short_parsed={short_parsed}/{short_len} long_parsed={long_parsed}/{long_len}"
    );
}

/// Filtered turn windows (whose filter omits `user_message`, such as a single-kind or subagent
/// filter) must still page past a turn whose opener sits before the cursor and whose remaining
/// prefix holds no matching events, rather than returning `hasMore: false` early.
#[test]
fn filtered_turn_window_pages_past_turns_omitting_opener() {
    let path =
        std::env::temp_dir().join(format!("acpmux-turn-window-filter-{}", uuid::Uuid::now_v7()));
    let mut records = Vec::new();
    let mut seq = 0u64;
    for turn in 0..4u64 {
        seq += 1;
        records.push(EventRecord {
            seq,
            at: seq,
            dir: "mux".into(),
            kind: "user_message".into(),
            msg: json!({"text": format!("prompt {turn}")}),
            ..Default::default()
        });
        seq += 1;
        records.push(EventRecord {
            seq,
            at: seq,
            dir: "in".into(),
            kind: "agent_message_chunk".into(),
            msg: json!({
                "method": "session/update",
                "params": {"sessionId": "c", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": format!("reply {turn}")}}}
            }),
            ..Default::default()
        });
        if turn != 1 {
            // Turn 1 has no `tool_call` at all, exercising both an omitted-opener prefix and an
            // empty-under-filter intermediate turn.
            seq += 1;
            records.push(EventRecord {
                seq,
                at: seq,
                dir: "in".into(),
                kind: "tool_call".into(),
                msg: json!({
                    "method": "session/update",
                    "params": {"sessionId": "c", "update": {"sessionUpdate": "tool_call", "toolCallId": format!("t{turn}"), "title": "ls"}}
                }),
                ..Default::default()
            });
        }
    }
    let hub = filled(&path, &records, 64 << 10);
    let filter = EventFilter::parse(Some(&json!("tool_call"))).unwrap();
    let mut cursor = None;
    let mut seen_seqs = Vec::new();
    for _ in 0..10 {
        let w = hub.turn_window("c", cursor, 1, 5000, None, &filter).unwrap();
        for rec in &w.page.events {
            seen_seqs.push(rec.seq);
        }
        if !w.page.has_more {
            break;
        }
        cursor = w.before;
    }
    let _ = std::fs::remove_dir_all(&path);
    seen_seqs.sort_unstable();
    let expected: Vec<u64> =
        records.iter().filter(|r| r.kind == "tool_call").map(|r| r.seq).collect();
    assert_eq!(seen_seqs, expected, "filtered turn_window dropped older matching turns");
}
