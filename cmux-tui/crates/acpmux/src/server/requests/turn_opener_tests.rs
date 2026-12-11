use super::*;
use crate::config::{Config, StoreMode};
use crate::store::{EventRecord, LocalStore, PARSED_LINES, SessionMeta, Store};

fn rec(seq: u64, kind: &str, msg: Value) -> EventRecord {
    EventRecord { seq, at: 0, dir: "mux".into(), kind: kind.into(), msg, ..Default::default() }
}

fn disk_hub(sessions: &std::path::Path, id: &str, max_segment: u64) -> Arc<Hub> {
    let store = LocalStore::new(sessions.to_path_buf(), max_segment).unwrap();
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": "opener", "harness": "claude",
        "cwd": "/tmp", "status": "idle", "createdAt": 3, "updatedAt": 3,
    }))
    .unwrap();
    store.save(&meta).unwrap();
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    Hub::new(config, Box::new(store))
}

fn agent_chunk(seq: u64, text: &str) -> EventRecord {
    EventRecord {
        seq,
        at: seq,
        dir: "in".into(),
        kind: "agent_message_chunk".into(),
        msg: json!({
            "method": "session/update",
            "params": {
                "sessionId": "c",
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}
            }
        }),
        ..Default::default()
    }
}

#[test]
fn a_steer_does_not_start_a_turn() {
    assert!(starts_turn(&rec(3, "user_message", json!({"text": "go"}))));
    assert!(!starts_turn(&rec(4, "user_message", json!({"text": "also", "steer": true}))));
    assert!(!starts_turn(&rec(5, "turn_result", json!({}))));
    let mut agent = rec(6, "user_message", json!({}));
    agent.dir = "in".into();
    assert!(!starts_turn(&agent));
}

/// Before wiring `turn_opener` to `Store::turn_offsets_before`, `PROMPTS_READ = 16` stopped after
/// 16 steers and returned `None`, losing the turn's opening prompt on attach.
#[test]
fn turn_opener_finds_opener_past_more_than_sixteen_steers() {
    let root =
        std::env::temp_dir().join(format!("acpmux-turn-opener-steers-{}", uuid::Uuid::now_v7()));
    let hub = disk_hub(&root, "c", 8 << 20);
    let mut seq = 0u64;
    seq += 1;
    let opener_seq = seq;
    hub.store.append("c", &rec(seq, "user_message", json!({"text": "open long turn"}))).unwrap();
    for i in 0..20u64 {
        seq += 1;
        hub.store
            .append(
                "c",
                &rec(seq, "user_message", json!({"text": format!("steer {i}"), "steer": true})),
            )
            .unwrap();
    }
    let mut tail = None;
    for i in 0..10u64 {
        seq += 1;
        let r = agent_chunk(seq, &format!("chunk {i}"));
        hub.store.append("c", &r).unwrap();
        tail = Some(r);
    }
    let page = crate::hub::EventPage { events: vec![tail.unwrap()], has_more: true };
    let got = turn_opener(&hub, "c", &page);
    let _ = std::fs::remove_dir_all(&root);
    let got = got.expect("turn_opener must find the opening prompt even past 20 steers");
    assert_eq!(got["seq"], json!(opener_seq));
    assert_eq!(got["msg"]["text"], json!("open long turn"));
}

/// With `turn_opener` wired to `Store::turn_offsets_before`, finding the opening prompt on a long
/// turn with intermediate steers seeks straight to the opener's byte offset and parses 1 line
/// instead of walking back through steers and turn body records.
#[test]
fn turn_opener_seeks_directly_with_one_parsed_line() {
    let root =
        std::env::temp_dir().join(format!("acpmux-turn-opener-seek-{}", uuid::Uuid::now_v7()));
    let hub = disk_hub(&root, "c", 64 << 10);
    let body = "x".repeat(400);
    let mut seq = 0u64;
    for t in 0..15u64 {
        seq += 1;
        hub.store
            .append("c", &rec(seq, "user_message", json!({"text": format!("turn {t}")})))
            .unwrap();
        for _ in 0..60 {
            seq += 1;
            hub.store.append("c", &agent_chunk(seq, &body)).unwrap();
        }
    }
    seq += 1;
    let opener_seq = seq;
    hub.store.append("c", &rec(seq, "user_message", json!({"text": "final turn opener"}))).unwrap();
    for s in 0..10u64 {
        seq += 1;
        hub.store
            .append(
                "c",
                &rec(seq, "user_message", json!({"text": format!("steer {s}"), "steer": true})),
            )
            .unwrap();
    }
    let mut tail = None;
    for _ in 0..150 {
        seq += 1;
        let r = agent_chunk(seq, &body);
        hub.store.append("c", &r).unwrap();
        tail = Some(r);
    }
    // Warm the turn index (as a live daemon / prior read has), and remove kind_index to show the
    // opener lookup needs neither kind_index copies nor scanning steers.
    let _ = hub.store.turn_offsets_before("c", u64::MAX, 1).unwrap();
    let _ = std::fs::remove_dir_all(root.join("c").join(crate::store::KIND_INDEX_DIR));
    let page = crate::hub::EventPage { events: vec![tail.unwrap()], has_more: true };
    let parsed_before = PARSED_LINES.with(std::cell::Cell::get);
    let t0 = std::time::Instant::now();
    let got = turn_opener(&hub, "c", &page).expect("opener found");
    let us = t0.elapsed().as_micros();
    let parsed = PARSED_LINES.with(std::cell::Cell::get) - parsed_before;
    let _ = std::fs::remove_dir_all(&root);
    eprintln!("TURN_OPENER_BENCH parsed={parsed} us={us}");
    assert_eq!(got["seq"], json!(opener_seq));
    assert_eq!(got["msg"]["text"], json!("final turn opener"));
    assert_eq!(parsed, 1, "turn_opener parsed {parsed} lines instead of 1 direct seek");
}

/// The first open after a restart, as the degenerate lab's god chat makes it (`stress/god_chat.rs`
/// "open bytes read"): the chat's newest segment has no turn index yet (only a segment that
/// filled and rotated wrote one). The opener is one turn back, so the open reads back about one
/// turn; it never indexes the whole newest segment first. Building that index read up to the
/// segment's 8 MiB on every first open: the lab's open read went from 161 KB (small) and 194 KB
/// (god) on 2026-12-04 to 2.2 MB and 5.2 MB on 2026-12-10 (run 48504371242, ratio 2.34 > 1.2).
#[test]
fn turn_opener_of_an_unindexed_newest_segment_reads_back_one_turn() {
    let root =
        std::env::temp_dir().join(format!("acpmux-turn-opener-cold-{}", uuid::Uuid::now_v7()));
    let hub = disk_hub(&root, "c", 8 << 20);
    let body = "x".repeat(400);
    let mut seq = 0u64;
    let mut opener_seq = 0;
    let mut tail = None;
    for t in 0..40u64 {
        seq += 1;
        opener_seq = seq;
        hub.store
            .append("c", &rec(seq, "user_message", json!({"text": format!("turn {t}")})))
            .unwrap();
        for _ in 0..60 {
            seq += 1;
            let r = agent_chunk(seq, &body);
            hub.store.append("c", &r).unwrap();
            tail = Some(r);
        }
    }
    let page = crate::hub::EventPage { events: vec![tail.unwrap()], has_more: true };
    let got = turn_opener(&hub, "c", &page);
    let index = root.join("c").join("turn-index");
    let indexed: Vec<_> = std::fs::read_dir(&index)
        .map(|d| d.filter_map(|e| e.ok()).map(|e| e.file_name()).collect())
        .unwrap_or_default();
    let _ = std::fs::remove_dir_all(&root);
    let got = got.expect("the opener of the newest turn");
    assert_eq!(got["seq"], json!(opener_seq));
    assert_eq!(got["msg"]["text"], json!("turn 39"));
    assert!(
        indexed.is_empty(),
        "the open scanned the whole newest segment to index it ({indexed:?}) for a prompt one turn back"
    );
}
