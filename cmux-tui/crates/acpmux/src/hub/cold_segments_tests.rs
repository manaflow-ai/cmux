//! The cold segments' setting and worker (`hub/cold_segments.rs`).

use super::*;
use crate::store::{EventRecord, HistoryRef, LocalStore, SessionMeta, Store};

/// The smallest segment a store rolls at (`LocalStore::new`).
const SEGMENT: u64 = 64 * 1024;

fn hub(store: Box<dyn Store>) -> Arc<Hub> {
    let fake = crate::manifest_path("/tests/fake_agent.py");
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
        "schema": crate::store::META_SCHEMA, "id": id, "name": "coordinator", "harness": "codex",
        "cwd": "/tmp", "status": "running", "createdAt": 1, "updatedAt": 2,
    }))
    .unwrap()
}

fn record(seq: u64) -> EventRecord {
    let pad = "x".repeat((seq as usize * 37) % 900);
    EventRecord {
        seq,
        at: seq,
        dir: "in".into(),
        kind: "agent_message_chunk".into(),
        msg: json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "a",
            "update": {"sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": format!("{seq} {pad}")}}}}),
        host_seq: None,
    }
}

fn all(store: &dyn Store, id: &str) -> Vec<EventRecord> {
    store.events(id, 0, usize::MAX).unwrap()
}

/// The `.ndjson` segments of chat `id` but its newest: the sealed segments still hot.
fn hot_sealed(sessions: &Path, id: &str) -> usize {
    let names = std::fs::read_dir(sessions.join(id).join("events"))
        .map(|rd| {
            rd.flatten().filter(|e| e.file_name().to_string_lossy().ends_with(".ndjson")).count()
        })
        .unwrap_or(0);
    names.saturating_sub(1)
}

fn cold(sessions: &Path, id: &str) -> usize {
    std::fs::read_dir(sessions.join(id).join("cold-segments"))
        .map(|rd| {
            rd.flatten().filter(|e| e.file_name().to_string_lossy().ends_with(".zst")).count()
        })
        .unwrap_or(0)
}

/// `000000` goes cold too unless the setting is false.
#[test]
fn the_history_setting_is_on_unless_false() {
    assert!(history_of(&json!({})));
    assert!(history_of(&json!({"agents.chats.coldSegmentsHistory": true})));
    assert!(!history_of(&json!({"agents.chats.coldSegmentsHistory": false})));
    assert!(!history_of(&json!({"agents": {"chats": {"coldSegmentsHistory": false}}})));
}

/// Off unless the settings say so, at level 3 unless they name one from 1 to 19; flat and
/// nested keys alike.
#[test]
fn the_setting_is_off_by_default_and_names_the_level() {
    assert_eq!(level_of(&json!({})), Some(3));
    assert_eq!(level_of(&json!({"agents.chats.coldSegments": false})), None);
    assert_eq!(level_of(&json!({"agents.chats.coldSegmentsLevel": 9})), Some(9));
    assert_eq!(level_of(&json!({"agents.chats.coldSegments": true})), Some(3));
    assert_eq!(
        level_of(&json!({"agents": {"chats": {"coldSegments": true, "coldSegmentsLevel": 7}}})),
        Some(7)
    );
    assert_eq!(
        level_of(&json!({"agents.chats.coldSegments": true, "agents.chats.coldSegmentsLevel": 40})),
        Some(3)
    );
}

/// With the setting off a seal moves nothing; on, the one worker moves every sealed segment as
/// the chat seals them, the chat reads the same, and the worker ends at shutdown.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn one_worker_moves_sealed_segments_and_ends_at_shutdown() {
    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    let hub = hub(Box::new(LocalStore::new(sessions.clone(), SEGMENT).unwrap()));
    *hub.cold_segments_level.lock().unwrap() = Some(None);
    let worker = hub.cold_segments_worker();
    for seq in 1..=600 {
        hub.store.append("c", &record(seq)).unwrap();
    }
    let sealed = hot_sealed(&sessions, "c");
    assert!(sealed > 1, "{sealed} sealed segments");
    // The worker's round is in: with the setting off, nothing went.
    let quiet = std::time::Instant::now();
    while !hub.cold_sealed.lock().unwrap().is_empty() && quiet.elapsed().as_secs() < 10 {
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    assert_eq!(cold(&sessions, "c"), 0, "the setting is off");

    *hub.cold_segments_level.lock().unwrap() = Some(Some(3));
    for seq in 601..=1500 {
        hub.store.append("c", &record(seq)).unwrap();
    }
    let started = std::time::Instant::now();
    while hot_sealed(&sessions, "c") > 0 && started.elapsed().as_secs() < 20 {
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
    assert_eq!(hot_sealed(&sessions, "c"), 0, "every sealed segment went cold");
    assert!(cold(&sessions, "c") > 4);
    assert_eq!(all(hub.store.as_ref(), "c"), (1..=1500).map(record).collect::<Vec<_>>());

    hub.shutdown_all().await;
    tokio::time::timeout(std::time::Duration::from_secs(5), worker)
        .await
        .expect("the worker ends at shutdown")
        .unwrap();
}

/// A fork by reference reads its chat's history through the archives, and a read under way
/// while the chat's segments go cold reads every record once.
#[test]
fn a_fork_reads_its_history_while_the_chat_goes_cold() {
    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    let writer = LocalStore::new(sessions.clone(), SEGMENT).unwrap();
    writer.save(&meta("parent")).unwrap();
    for seq in 1..=1500 {
        writer.append("parent", &record(seq)).unwrap();
    }
    writer.flush().unwrap();
    drop(writer);
    let hub = hub(Box::new(LocalStore::new(sessions.clone(), SEGMENT).unwrap()));
    let mut fork = meta("fork");
    fork.history_from = Some(HistoryRef { session: "parent".into(), through_seq: 1400 });
    hub.store.save(&fork).unwrap();
    let before = all(hub.store.as_ref(), "fork");
    assert_eq!(before.len(), 1400);

    let mut moved = 0;
    let mut during = Vec::new();
    hub.store
        .scan("fork", 0, &mut |rec| {
            if moved == 0 {
                loop {
                    let (done, more) = hub.cold_segments_of("parent", Some(3)).unwrap();
                    moved += done.segments;
                    if !more {
                        break;
                    }
                }
            }
            during.push(rec);
            true
        })
        .unwrap();
    assert!(moved > 4, "{moved} segments went cold");
    assert_eq!(during, before, "the read under way");
    assert_eq!(hot_sealed(&sessions, "parent"), 0);
    assert_eq!(all(hub.store.as_ref(), "fork"), before, "the fork after");
}

/// `cmux chats warm`: refused while the setting is on (the worker would compress them again),
/// and with it off every cold segment of the chat is plain again, the chat and its fork reading
/// as before.
#[test]
fn warm_is_refused_while_the_setting_is_on_and_brings_a_chat_back_with_it_off() {
    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    let writer = LocalStore::new(sessions.clone(), SEGMENT).unwrap();
    writer.save(&meta("parent")).unwrap();
    for seq in 1..=1500 {
        writer.append("parent", &record(seq)).unwrap();
    }
    writer.flush().unwrap();
    drop(writer);
    let hub = hub(Box::new(LocalStore::new(sessions.clone(), SEGMENT).unwrap()));
    let mut fork = meta("fork");
    fork.history_from = Some(HistoryRef { session: "parent".into(), through_seq: 1400 });
    hub.store.save(&fork).unwrap();
    let before = (all(hub.store.as_ref(), "parent"), all(hub.store.as_ref(), "fork"));
    loop {
        let (_, more) = hub.cold_segments_of("parent", Some(3)).unwrap();
        if !more {
            break;
        }
    }
    let moved = cold(&sessions, "parent");
    assert!(moved > 4, "{moved}");

    *hub.cold_segments_level.lock().unwrap() = Some(Some(3));
    let refused = hub.warm_cold_segments(Some("parent")).expect_err("the setting is on");
    assert!(format!("{refused:#}").contains("agents.chats.coldSegments"), "{refused:#}");
    assert_eq!(cold(&sessions, "parent"), moved, "nothing changed");

    *hub.cold_segments_level.lock().unwrap() = Some(None);
    let warmed = hub.warm_cold_segments(Some("parent")).unwrap();
    assert_eq!(warmed["segments"], json!(moved), "{warmed}");
    assert_eq!(warmed["left"], json!([]), "{warmed}");
    assert_eq!(cold(&sessions, "parent"), 0);
    assert!(!sessions.join("parent").join("cold-segments").exists());
    assert_eq!((all(hub.store.as_ref(), "parent"), all(hub.store.as_ref(), "fork")), before);
}

/// The store budget (`session_store.rs`): a chat writing past its budget has its sealed segments
/// compressed, every record still read back, and its store shrinks. It is never told: nothing
/// is held for its next prompt (the model's input) and nothing lands in its log, pass after pass.
#[test]
fn a_chat_past_its_store_budget_is_compressed_losslessly_and_never_told() {
    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    let hub = hub(Box::new(LocalStore::new(sessions.clone(), SEGMENT).unwrap()));
    hub.store.save(&meta("w")).unwrap();
    for seq in 1..=1500 {
        hub.store.append("w", &record(seq)).unwrap();
    }
    hub.store.flush().unwrap();
    let before_records = all(hub.store.as_ref(), "w");
    let dir = hub.store.session_path("w").unwrap();
    let (before, _) = crate::session_store::measure(Some(&dir), &root.path().join("no-bg"));
    let budget = before / 2;
    let actions = hub.session_store_pass_of(vec!["w".into()], budget, true);
    assert_eq!(actions, vec![("w".into(), crate::session_store::Action::Compress)]);
    assert_eq!(hot_sealed(&sessions, "w"), 0, "every sealed segment compressed");
    assert!(cold(&sessions, "w") > 4);
    let (after, _) = crate::session_store::measure(Some(&dir), &root.path().join("no-bg"));
    eprintln!("store budget: {before} bytes before, {after} after, budget {budget}");
    assert!(after < before, "{after} < {before}");
    assert_eq!(all(hub.store.as_ref(), "w"), before_records, "nothing a person reads is lost");
    // More passes, the budget passed many times over (it was told again at each doubling
    // before): still nothing for the chat, in its next prompt or its log.
    let records = all(hub.store.as_ref(), "w").len();
    for budget in [budget, budget / 4, 1] {
        hub.session_store_pass_of(vec!["w".into()], budget, true);
    }
    assert_eq!(crate::hub::session_budget_watch::take_held("w"), None, "nothing for the model");
    assert_eq!(all(hub.store.as_ref(), "w").len(), records, "nothing in the transcript");
}

/// A synthetic month of a coordinator chat (30 days, ~1000 records a day): with the default
/// setting every sealed segment goes cold, the raw segments are retired, and the chat reads the
/// same. Prints the before and after bytes (`--nocapture`).
#[test]
fn a_month_long_chat_stops_at_a_fraction_of_its_raw_size() {
    fn dir_bytes(path: &Path) -> u64 {
        std::fs::read_dir(path)
            .map(|rd| rd.flatten().map(|e| e.metadata().map(|m| m.len()).unwrap_or(0)).sum())
            .unwrap_or(0)
    }
    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    let hub = hub(Box::new(LocalStore::new(sessions.clone(), SEGMENT).unwrap()));
    hub.store.save(&meta("month")).unwrap();
    let total = 30 * 1000;
    for seq in 1..=total {
        hub.store.append("month", &record(seq)).unwrap();
    }
    hub.store.flush().unwrap();
    let raw = dir_bytes(&sessions.join("month").join("events"));
    // The default: no setting file, no override.
    let level = level_of(&json!({}));
    assert!(level.is_some(), "on by default");
    loop {
        let (_, more) = hub.cold_segments_of("month", level).unwrap();
        if !more {
            break;
        }
    }
    let chat = sessions.join("month");
    let after = dir_bytes(&chat.join("events")) + dir_bytes(&chat.join("cold-segments"));
    eprintln!(
        "month-long chat: {total} records, {raw} bytes raw, {after} bytes after ({:.1}x)",
        raw as f64 / after as f64
    );
    assert_eq!(hot_sealed(&sessions, "month"), 0, "raw sealed segments retired");
    assert!(after * 3 < raw, "{raw} -> {after}");
    assert_eq!(all(hub.store.as_ref(), "month").len() as u64, total);
}

fn turn_records(day: u64, turn: u64, seq: &mut u64) -> Vec<EventRecord> {
    let mut out = Vec::new();
    let mut push = |kind: &str, msg: serde_json::Value| {
        *seq += 1;
        out.push(EventRecord {
            seq: *seq,
            at: *seq,
            dir: "in".into(),
            kind: kind.into(),
            msg,
            host_seq: None,
        });
    };
    let words = |n: u64| -> String {
        let mut s = n.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1;
        (0..300)
            .map(|_| {
                s ^= s << 13;
                s ^= s >> 7;
                s ^= s << 17;
                format!("w{:x}", s % 4096)
            })
            .collect::<Vec<_>>()
            .join(" ")
    };
    push(
        "user_message",
        json!({"text": format!("day {day} turn {turn} {}", words(day * 100_000 + turn * 100 + 99))}),
    );
    push("turn_started", json!({"turn": turn}));
    for chunk in 0..40 {
        push(
            "agent_message_chunk",
            json!({"jsonrpc": "2.0", "method": "session/update", "params": {"update": {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": words(day * 100_000 + turn * 100 + chunk)}}}}),
        );
    }
    push("turn_result", json!({"turn": turn, "stopReason": "end_turn"}));
    out
}

fn tree_bytes(path: &Path) -> u64 {
    let mut total = 0;
    if let Ok(rd) = std::fs::read_dir(path) {
        for e in rd.flatten() {
            match e.metadata() {
                Ok(m) if m.is_dir() => total += tree_bytes(&e.path()),
                Ok(m) => total += m.len(),
                Err(_) => {}
            }
        }
    }
    total
}

#[test]
fn a_month_of_real_turns_keeps_every_folder_of_the_chat_small() {
    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    let hub = hub(Box::new(LocalStore::new(sessions.clone(), 512 * 1024).unwrap()));
    hub.store.save(&meta("real")).unwrap();
    let mut seq = 0;
    for day in 0..30 {
        for turn in 0..12 {
            for r in turn_records(day, day * 12 + turn, &mut seq) {
                hub.store.append("real", &r).unwrap();
            }
        }
    }
    hub.store.flush().unwrap();
    let mut m = meta("real");
    m.last_seq = seq;
    hub.store.save(&m).unwrap();
    let session = hub.make_session(m);
    hub.sessions.lock().unwrap().insert("real".to_owned(), session);
    let chat = sessions.join("real");
    let sizes = |label: &str| {
        eprintln!(
            "{label}: events {} cold {} events-index {} history-pack {}",
            tree_bytes(&chat.join("events")),
            tree_bytes(&chat.join("cold-segments")),
            tree_bytes(&chat.join("events-index")),
            tree_bytes(&chat.join("history-pack")),
        );
    };
    sizes("raw");
    let raw = tree_bytes(&chat.join("events"));
    hub.seal_pack("real").unwrap().expect("a pack is sealed");
    sizes("packed");
    loop {
        let (_, more) = hub.cold_segments_of("real", level_of(&json!({}))).unwrap();
        if !more {
            break;
        }
    }
    sizes("cold");
    let (cold, index, pack) = (
        tree_bytes(&chat.join("events")) + tree_bytes(&chat.join("cold-segments")),
        tree_bytes(&chat.join("events-index")),
        tree_bytes(&chat.join("history-pack")),
    );
    // Each folder is a fraction of the raw log: the log's own bytes halve at least, and the two
    // regenerable copies (the kind index of a log load's records, the move pack) stay small.
    assert!(cold * 2 < raw, "log {raw} -> {cold}");
    assert!(index * 20 < raw, "events-index {index} of {raw}");
    // The pack, a second compressed copy of the log as large as the cold log, goes when the
    // log goes cold, and the as-it-grows worker leaves the chat unpacked after.
    assert_eq!(pack, 0, "history-pack kept beside a cold log");
    assert!(hub.seal_pack("real").unwrap().is_none());
    assert_eq!(tree_bytes(&chat.join("history-pack")), 0);
}

/// A prompt-heavy record: most of a coordinator chat's bytes are kinds the log load indexes
/// (`store/kind_index.rs` `INDEXED_KINDS`), so their copies in `events-index` are about as large
/// as the log. Words drawn from a small vocabulary compress about as well as real prompts.
fn prompt(seq: u64) -> EventRecord {
    const WORDS: &[&str] = &[
        "store", "chat", "segment", "compress", "review", "merge", "budget", "index", "copy",
        "daemon", "flat", "growth", "disk", "lane", "host", "test", "harness", "bytes", "read",
        "cold", "pack", "history", "seal", "chunk", "frame", "check", "pass", "round", "bound",
    ];
    let mut state = seq.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1;
    let words: Vec<&str> = (0..120)
        .map(|_| {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            WORDS[(state % WORDS.len() as u64) as usize]
        })
        .collect();
    let kind = if seq.is_multiple_of(10) { "agent_message_chunk" } else { "user_message" };
    EventRecord {
        seq,
        at: seq,
        dir: "mux".into(),
        kind: kind.into(),
        msg: json!({"text": format!("{seq} {}", words.join(" "))}),
        host_seq: None,
    }
}

/// The raw bytes of chat `id`'s log: its records as one line each.
fn log_bytes(store: &dyn Store, id: &str) -> u64 {
    all(store, id).iter().map(|r| serde_json::to_vec(r).unwrap().len() as u64 + 1).sum()
}

/// A growing chat whose log is mostly indexed kinds: each round appends, a log load's kinds
/// scan reads the copies, and the store pass compresses what sealed. Its whole store (cold
/// segments, kind copies, open segment) stays under 0.75x its raw log: the copies of its cold
/// segments are kept compressed (`store/kind_index_sealed.rs`). With them plain the store was
/// about 1.2x the log, the copies alone about as large as the log, and grew with it. Every
/// record reads back the same, by scan and by kinds.
#[test]
fn a_growing_chats_store_stays_under_its_bound_with_its_cold_copies_compressed() {
    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    let hub = hub(Box::new(LocalStore::new(sessions.clone(), SEGMENT).unwrap()));
    // Its own id: the store watch (`session_store::shared`) is one per process.
    hub.store.save(&meta("grows")).unwrap();
    let dir = hub.store.session_path("grows").unwrap();
    let mut seq = 0;
    let mut readings = Vec::new();
    for round in 1..=6 {
        for _ in 0..400 {
            seq += 1;
            hub.store.append("grows", &prompt(seq)).unwrap();
        }
        hub.store.flush().unwrap();
        let mut prompts = 0u64;
        hub.store
            .scan_kinds("grows", &["user_message"], &mut |_| {
                prompts += 1;
                true
            })
            .unwrap();
        assert_eq!(prompts, seq - seq / 10, "round {round}");
        hub.session_store_pass_of(vec!["grows".into()], 1, true);
        let (store, _) = crate::session_store::measure(Some(&dir), &root.path().join("no-bg"));
        let raw = log_bytes(hub.store.as_ref(), "grows");
        readings.push((round, store, raw));
    }
    for (round, store, raw) in &readings {
        eprintln!(
            "round {round}: store {store} bytes, raw log {raw} bytes, {:.2}x",
            *store as f64 / *raw as f64
        );
    }
    assert!(cold(&sessions, "grows") > 10, "{} cold segments", cold(&sessions, "grows"));
    for (round, store, raw) in readings.iter().skip(1) {
        assert!(
            (*store as f64) < 0.75 * *raw as f64,
            "round {round}: store {store} bytes past 0.75x its raw log of {raw}"
        );
    }
    assert_eq!(all(hub.store.as_ref(), "grows"), (1..=seq).map(prompt).collect::<Vec<_>>());
    let mut prompts = Vec::new();
    hub.store
        .scan_kinds("grows", &["user_message"], &mut |r| {
            prompts.push(r);
            true
        })
        .unwrap();
    let want: Vec<EventRecord> =
        (1..=seq).map(prompt).filter(|r| r.kind == "user_message").collect();
    assert_eq!(prompts, want, "a kinds scan reads every prompt from the compressed copies");
}
