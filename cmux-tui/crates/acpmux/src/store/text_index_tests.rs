//! A segment's text copy (`store/text_index.rs`): the messages a search reads, kept current by
//! reading only the bytes appended past it.

use super::*;
use crate::session_search::{Entry, Role};
use serde_json::json;
use std::io::Write;

fn chunk(seq: u64, message: &str, text: &str) -> EventRecord {
    let msg = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "c",
        "update": {"sessionUpdate": "agent_message_chunk", "messageId": message,
            "content": {"type": "text", "text": text}}}});
    EventRecord {
        seq,
        at: seq,
        dir: "in".into(),
        kind: "agent_message_chunk".into(),
        msg,
        host_seq: None,
    }
}

fn prompt(seq: u64, text: &str) -> EventRecord {
    let msg = json!({"text": text});
    EventRecord {
        seq,
        at: seq,
        dir: "mux".into(),
        kind: "user_message".into(),
        msg,
        host_seq: None,
    }
}

fn noise(seq: u64) -> EventRecord {
    let msg = json!({"params": {"update": {"sessionUpdate": "tool_call_update", "pad": "x".repeat(8000)}}});
    EventRecord {
        seq,
        at: seq,
        dir: "in".into(),
        kind: "tool_call_update".into(),
        msg,
        host_seq: None,
    }
}

/// A memory store holds a chat's records only once its meta is saved.
fn memory() -> MemoryStore {
    let store = MemoryStore::default();
    let meta = serde_json::from_value(json!({
        "schema": META_SCHEMA, "id": "c", "name": "c", "harness": "claude",
        "family": "claude", "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    store.save(&meta).unwrap();
    store
}

fn root() -> PathBuf {
    std::env::temp_dir().join(format!("acpmux-text-index-{}", uuid::Uuid::now_v7()))
}

fn entries(store: &dyn Store) -> Vec<Entry> {
    let mut out = Vec::new();
    store.text_entries("c", &mut |e| out.push(e)).unwrap();
    out
}

fn entry(seq: u64, role: Role, text: &str) -> Entry {
    Entry { seq, at: seq, role, steer: false, text: text.into() }
}

/// The first search writes the copy; the second reads it, not the segment: a segment whose bytes
/// are gone (the same file and length, other bytes) still gives its messages.
#[test]
fn a_second_search_reads_the_copy_not_the_segment() {
    let root = root();
    let store = LocalStore::new(root.clone(), 1 << 30).unwrap();
    let log = [
        prompt(1, "find the sentence"),
        chunk(2, "m1", "the queue "),
        noise(3),
        chunk(4, "m1", "waits for "),
        chunk(5, "m1", "the owner"),
        prompt(6, "next"),
        chunk(7, "m2", "done"),
    ];
    for r in &log {
        store.append("c", r).unwrap();
    }
    store.flush().unwrap();
    let want = vec![
        entry(1, Role::User, "find the sentence"),
        entry(2, Role::Assistant, "the queue waits for the owner"),
        entry(6, Role::User, "next"),
        entry(7, Role::Assistant, "done"),
    ];
    assert_eq!(entries(&store), want);
    let copy = root.join("c").join(DIR).join("000001.ndjson");
    assert!(copy.exists(), "the first search saves the copy");
    for (_, path) in store.segments("c").unwrap() {
        let len = std::fs::metadata(&path).unwrap().len();
        let blank = " ".repeat(usize::try_from(len).unwrap());
        std::fs::OpenOptions::new()
            .write(true)
            .open(&path)
            .unwrap()
            .write_all(blank.as_bytes())
            .unwrap();
    }
    assert_eq!(entries(&store), want, "the copy holds every message");
    let _ = std::fs::remove_dir_all(&root);
}

/// A reply still being written when the copy was saved takes the chunks appended after it, and a
/// prompt after it is a message of its own.
#[test]
fn a_reply_open_at_the_copys_end_takes_the_chunks_appended_later() {
    let root = root();
    let store = LocalStore::new(root.clone(), 1 << 30).unwrap();
    store.append("c", &chunk(1, "m1", "cmux-platform#469 ")).unwrap();
    store.flush().unwrap();
    assert_eq!(entries(&store), vec![entry(1, Role::Assistant, "cmux-platform#469 ")]);
    store.append("c", &chunk(2, "m1", "and cmux-platform#470.")).unwrap();
    store.append("c", &prompt(3, "thanks")).unwrap();
    store.flush().unwrap();
    assert_eq!(
        entries(&store),
        vec![
            entry(1, Role::Assistant, "cmux-platform#469 and cmux-platform#470."),
            entry(3, Role::User, "thanks"),
        ]
    );
    let _ = std::fs::remove_dir_all(&root);
}

/// A copy of another file (the segment replaced, as retention does) is read past and made again.
#[test]
fn a_copy_of_a_replaced_segment_is_made_again() {
    let root = root();
    let store = LocalStore::new(root.clone(), 1 << 30).unwrap();
    store.append("c", &prompt(1, "old words")).unwrap();
    store.flush().unwrap();
    assert_eq!(entries(&store), vec![entry(1, Role::User, "old words")]);
    let (_, path) = store.segments("c").unwrap().last().unwrap().clone();
    let mut line = serde_json::to_vec(&prompt(1, "new words, longer than the old")).unwrap();
    line.push(b'\n');
    let next = path.with_extension("tmp");
    std::fs::write(&next, &line).unwrap();
    std::fs::rename(&next, &path).unwrap();
    assert_eq!(entries(&store), vec![entry(1, Role::User, "new words, longer than the old")]);
    let _ = std::fs::remove_dir_all(&root);
}

/// Across many small segments the file store gives what the plain scan gives (`Store`'s default,
/// the memory store's), each message once and in order.
#[test]
fn every_segment_gives_its_messages_once_in_order() {
    let root = root();
    let store = LocalStore::new(root.clone(), 4096).unwrap();
    let memory = memory();
    let mut seq = 0_u64;
    for turn in 0..40_u64 {
        let mut next = || {
            seq += 1;
            seq
        };
        let records = [
            prompt(next(), &format!("prompt {turn}")),
            noise(next()),
            chunk(next(), &format!("m{turn}"), &format!("reply {turn}")),
        ];
        for r in &records {
            store.append("c", r).unwrap();
            memory.append("c", r).unwrap();
        }
    }
    store.flush().unwrap();
    assert!(store.segments("c").unwrap().len() > 3);
    let first = entries(&store);
    assert_eq!(first.len(), 80);
    assert_eq!(first, entries(&memory));
    assert_eq!(entries(&store), first, "read again from the copies");
    let _ = std::fs::remove_dir_all(&root);
}

// Fill the current segment with non-message events so the next record rolls over.
fn rollover(store: &LocalStore, seq: &mut u64) {
    for _ in 0..9 {
        *seq += 1;
        store.append("c", &noise(*seq)).unwrap();
    }
    store.flush().unwrap();
}

#[test]
fn rollover_search_joins_words_and_returns_a_reply_only_once() {
    let root = root();
    let store = LocalStore::new(root.clone(), 64 * 1024).unwrap();
    let mut seq = 1;
    store.append("c", &chunk(seq, "m", "shared alpha ")).unwrap();
    rollover(&store, &mut seq);
    seq += 1;
    store.append("c", &chunk(seq, "m", "beta shared")).unwrap();
    store.flush().unwrap();
    assert_eq!(store.segments("c").unwrap().len(), 2);
    for query in ["alpha beta", "shared", "alpha beta", "shared"] {
        let query = crate::session_search::Query::from_params(&json!({"query": query})).unwrap();
        let result = crate::session_search::search(&store, "c", &query).unwrap();
        assert_eq!(result["entries"], 1);
        assert_eq!(result["hits"].as_array().unwrap().len(), 1);
        assert_eq!(result["hits"][0]["seq"], 1);
        assert_eq!(result["hits"][0]["at"], 1);
    }
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn rollover_carries_through_noise_and_cached_appends_without_rereading_history() {
    let root = root();
    let store = LocalStore::new(root.clone(), 64 * 1024).unwrap();
    let mut seq = 1;
    store.append("c", &chunk(seq, "m", "alpha ")).unwrap();
    rollover(&store, &mut seq);
    rollover(&store, &mut seq);
    seq += 1;
    store.append("c", &chunk(seq, "m", "beta ")).unwrap();
    store.flush().unwrap();
    assert!(store.segments("c").unwrap().len() >= 3);
    assert_eq!(entries(&store), vec![entry(1, Role::Assistant, "alpha beta ")]);
    // Same file and length: only the cached projection can supply these words now.
    for (_, path) in store.segments("c").unwrap() {
        let len = std::fs::metadata(&path).unwrap().len();
        std::fs::OpenOptions::new()
            .write(true)
            .open(path)
            .unwrap()
            .write_all(&vec![b' '; usize::try_from(len).unwrap()])
            .unwrap();
    }
    seq += 1;
    store.append("c", &chunk(seq, "m", "gamma")).unwrap();
    store.flush().unwrap();
    let want = vec![entry(1, Role::Assistant, "alpha beta gamma")];
    assert_eq!(entries(&store), want);
    assert_eq!(entries(&store), want);
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn rollover_keeps_real_message_boundaries_even_when_ids_repeat() {
    for kind in ["user_message", "tool_call", "turn_started", "turn_result", "new_id"] {
        let root = root();
        let store = LocalStore::new(root.clone(), 64 * 1024).unwrap();
        let memory = memory();
        let first = chunk(1, "m", "alpha ");
        store.append("c", &first).unwrap();
        memory.append("c", &first).unwrap();
        let mut seq = 1;
        rollover(&store, &mut seq);
        seq += 1;
        let mut boundary = prompt(seq, "next");
        boundary.kind = kind.into();
        if kind == "tool_call" {
            boundary.dir = "in".into();
            boundary.msg = json!({"params": {"update": {"title": "read"}}});
        }
        let last = chunk(seq + 1, if kind == "new_id" { "other" } else { "m" }, "beta");
        for record in [boundary, last] {
            store.append("c", &record).unwrap();
            memory.append("c", &record).unwrap();
        }
        store.flush().unwrap();
        for _ in 0..2 {
            assert_eq!(entries(&store), entries(&memory), "boundary {kind}");
        }
        let _ = std::fs::remove_dir_all(&root);
    }
}

#[test]
fn rollover_rebuilds_cached_successors_when_the_predecessor_changes_or_disappears() {
    let root = root();
    let store = LocalStore::new(root.clone(), 64 * 1024).unwrap();
    let mut seq = 1;
    store.append("c", &chunk(seq, "m", "old ")).unwrap();
    rollover(&store, &mut seq);
    seq += 1;
    let last_seq = seq;
    store.append("c", &chunk(seq, "m", "tail")).unwrap();
    store.flush().unwrap();
    assert_eq!(entries(&store), vec![entry(1, Role::Assistant, "old tail")]);
    let path = store.segments("c").unwrap()[0].1.clone();
    let replacement = path.with_extension("replacement");
    let mut bytes = serde_json::to_vec(&chunk(1, "m", "new ")).unwrap();
    bytes.push(b'\n');
    std::fs::write(&replacement, bytes).unwrap();
    std::fs::rename(&replacement, &path).unwrap();
    for _ in 0..2 {
        assert_eq!(entries(&store), vec![entry(1, Role::Assistant, "new tail")]);
    }
    std::fs::remove_file(&path).unwrap();
    for _ in 0..2 {
        assert_eq!(entries(&store), vec![entry(last_seq, Role::Assistant, "tail")]);
    }
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn rollover_preserves_the_message_text_cap_and_utf8_boundary() {
    let root = root();
    let store = LocalStore::new(root.clone(), 64 * 1024).unwrap();
    let memory = memory();
    let first = chunk(1, "m", &"x".repeat(crate::session_search::MAX_TEXT - 1));
    let last = chunk(2, "m", "é tail");
    for record in [first, last] {
        store.append("c", &record).unwrap();
        memory.append("c", &record).unwrap();
    }
    store.flush().unwrap();
    assert_eq!(store.segments("c").unwrap().len(), 2);
    for _ in 0..2 {
        assert_eq!(entries(&store), entries(&memory));
    }
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn rollover_rebuilds_old_or_damaged_copies() {
    let root = root();
    let store = LocalStore::new(root.clone(), 64 * 1024).unwrap();
    let mut seq = 1;
    store.append("c", &chunk(seq, "m", "alpha ")).unwrap();
    rollover(&store, &mut seq);
    seq += 1;
    store.append("c", &chunk(seq, "m", "beta")).unwrap();
    store.flush().unwrap();
    let want = vec![entry(1, Role::Assistant, "alpha beta")];
    assert_eq!(entries(&store), want);
    for damage in [false, true] {
        for (index, _) in store.segments("c").unwrap() {
            let path = store.text_index_path("c", index);
            let bytes = std::fs::read(&path).unwrap();
            let end = bytes.iter().position(|b| *b == b'\n').unwrap();
            let mut header: serde_json::Value = serde_json::from_slice(&bytes[..end]).unwrap();
            if damage {
                header["incomingHash"] = json!(0);
            } else {
                header["schema"] = json!("acpmux.search-index.v1");
                header.as_object_mut().unwrap().remove("incomingHash");
            }
            let mut broken = serde_json::to_vec(&header).unwrap();
            broken.extend_from_slice(&bytes[end..]);
            std::fs::write(path, broken).unwrap();
        }
        assert_eq!(entries(&store), want);
        assert_eq!(entries(&store), want);
    }
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn text_index_survives_shifted_st_dev_across_reboot() {
    let root = root();
    let store = LocalStore::new(root.clone(), 64 * 1024).unwrap();
    std::fs::create_dir_all(store.dir("c")).unwrap();
    let before = Stamp { id: (16_777_230, 900_001, 1_793_665_237_000_000_001), len: 256 };
    let after = Stamp { id: (16_777_232, 900_001, 1_793_665_237_000_000_001), len: 256 };
    let wrong_ino = Stamp { id: (16_777_232, 900_002, 1_793_665_237_000_000_001), len: 256 };
    let mut projector = Projector::default();
    projector.entries.push(entry(1, Role::User, "hello"));
    store.write_text_index("c", 1, &before, 256, &projector, 42).unwrap();

    let hit = store
        .read_text_index("c", 1, &after, 42)
        .expect("shifted st_dev must hit existing text index");
    assert_eq!(hit.0, projector.entries);
    assert_eq!(hit.1, 256);
    assert!(store.read_text_index("c", 1, &wrong_ino, 42).is_none());
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn canonical_zero_dom_projection_matches_full_parse_on_edge_cases() {
    let dir = tempfile::tempdir().unwrap();
    let store = LocalStore::new(dir.path().to_path_buf(), 64 * 1024 * 1024).unwrap();
    let huge = "x".repeat(300 * 1024);
    let lines: Vec<String> = vec![
        serde_json::to_string(&EventRecord {
            seq: 1,
            at: 100,
            dir: "in".into(),
            kind: "user_message".into(),
            msg: json!({"text": "hello \"world\"\nline2", "steer": true}),
            host_seq: None,
        })
        .unwrap(),
        serde_json::to_string(&EventRecord {
            seq: 2,
            at: 101,
            dir: "in".into(),
            kind: "user_message".into(),
            msg: json!({"text": "harness injected", "_meta": {"lineOrigin": "task-notification"}}),
            host_seq: None,
        })
        .unwrap(),
        serde_json::to_string(&EventRecord {
            seq: 3,
            at: 102,
            dir: "in".into(),
            kind: "agent_message_chunk".into(),
            msg: json!({"params": {"update": {"messageId": "m1", "content": {"text": "part1 "}}}}),
            host_seq: Some(1),
        })
        .unwrap(),
        serde_json::to_string(&EventRecord {
            seq: 4,
            at: 103,
            dir: "in".into(),
            kind: "agent_message_chunk".into(),
            msg: json!({"params": {"_meta": {"acpmux": {"subagent": null}}, "update": {"messageId": "m1", "content": {"text": "subagent-null-ignored"}}}}),
            host_seq: None,
        })
        .unwrap(),
        serde_json::to_string(&EventRecord {
            seq: 5,
            at: 104,
            dir: "in".into(),
            kind: "agent_message_chunk".into(),
            msg: json!({"params": {"_meta": {"acpmux": {"subagent": {"id": "sub1"}}}, "update": {"messageId": "m1", "content": {"text": "subagent-obj-ignored"}}}}),
            host_seq: None,
        })
        .unwrap(),
        serde_json::to_string(&EventRecord {
            seq: 6,
            at: 105,
            dir: "out".into(),
            kind: "agent_message_chunk".into(),
            msg: json!({"params": {"update": {"messageId": "m1", "content": {"text": "wrong-dir"}}}}),
            host_seq: None,
        })
        .unwrap(),
        serde_json::to_string(&EventRecord {
            seq: 7,
            at: 106,
            dir: "in".into(),
            kind: "agent_message_chunk.replay".into(),
            msg: json!({"params": {"update": {"messageId": "m1", "content": {"text": "replay-ignored"}}}}),
            host_seq: None,
        })
        .unwrap(),
        serde_json::to_string(&EventRecord {
            seq: 8,
            at: 107,
            dir: "in".into(),
            kind: "agent_message_chunk".into(),
            msg: json!({"params": {"update": {"messageId": "m1", "content": {"text": "part2"}}}}),
            host_seq: None,
        })
        .unwrap(),
        serde_json::to_string(&EventRecord {
            seq: 9,
            at: 108,
            dir: "in".into(),
            kind: "tool_call".into(),
            msg: json!({"params": null}),
            host_seq: None,
        })
        .unwrap(),
        serde_json::to_string(&EventRecord {
            seq: 10,
            at: 109,
            dir: "in".into(),
            kind: "agent_message_chunk".into(),
            msg: json!({"params": {"update": {"messageId": "m1", "content": {"text": "after-null-params-tool"}}}}),
            host_seq: None,
        })
        .unwrap(),
        serde_json::to_string(&EventRecord {
            seq: 11,
            at: 110,
            dir: "in".into(),
            kind: "tool_call".into(),
            msg: json!({"params": {"update": {"title": "huge-tool", "rawInput": huge}}}),
            host_seq: None,
        })
        .unwrap(),
        serde_json::to_string(&EventRecord {
            seq: 12,
            at: 111,
            dir: "in".into(),
            kind: "user_message".into(),
            msg: json!({"text": 12345, "steer": "not-bool"}),
            host_seq: None,
        })
        .unwrap(),
        serde_json::to_string(&EventRecord {
            seq: 13,
            at: 112,
            dir: "mux".into(),
            kind: "turn_result".into(),
            msg: json!({"stopReason": "end_turn"}),
            host_seq: None,
        })
        .unwrap(),
        r#"{"kind":"user_message","dir":"in","at":113,"seq":14,"msg":{"text":"non-canonical"}}"#
            .to_owned(),
        r#"{"seq":15,"at":114,"dir":"in","kind":"user_message","msg":{"text":"broken""#.to_owned(),
    ];

    let seg_dir = store.dir("edge").join("events");
    std::fs::create_dir_all(&seg_dir).unwrap();
    let seg_path = seg_dir.join("000001.ndjson");
    let mut payload = lines.join("\n");
    payload.push('\n');
    payload.push_str(
        r#"{"seq":16,"at":115,"dir":"in","kind":"user_message","msg":{"text":"partial-tail"}}"#,
    );
    std::fs::write(&seg_path, &payload).unwrap();

    let mut expected = Projector::default();
    for line in &lines {
        if let Ok(rec) = serde_json::from_str::<EventRecord>(line) {
            expected.feed(&rec);
        }
    }

    let mut actual = Vec::new();
    store.text_entries_in("edge", &mut |e| actual.push(e)).unwrap();
    assert_eq!(actual, expected.entries);

    let mut cached = Vec::new();
    store.text_entries_in("edge", &mut |e| cached.push(e)).unwrap();
    assert_eq!(cached, expected.entries);
}

#[test]
#[ignore = "Wave 30 benchmark: zero-DOM text_index cold build vs legacy full Value parse"]
fn bench_wave30_text_index_cold_build() {
    let dir = tempfile::tempdir().unwrap();
    let store = LocalStore::new(dir.path().to_path_buf(), 64 * 1024 * 1024).unwrap();
    let seg_dir = store.dir("bench").join("events");
    std::fs::create_dir_all(&seg_dir).unwrap();
    let seg_path = seg_dir.join("000001.ndjson");

    let payload_2k = "a".repeat(2048);
    let mut buf = Vec::with_capacity(16 * 1024 * 1024);
    let mut seq = 1_u64;
    for turn in 0..200_u64 {
        let user = EventRecord {
            seq,
            at: 1_700_000_000_000 + seq,
            dir: "in".into(),
            kind: "user_message".into(),
            msg: json!({"text": format!("Prompt number {turn} asking to refactor module {turn}")}),
            host_seq: None,
        };
        serde_json::to_writer(&mut buf, &user).unwrap();
        buf.push(b'\n');
        seq += 1;

        for c in 0..50_u64 {
            let chunk = EventRecord {
                seq,
                at: 1_700_000_000_000 + seq,
                dir: "in".into(),
                kind: "agent_message_chunk".into(),
                msg: json!({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "bench",
                        "update": {
                            "sessionUpdate": "agent_message_chunk",
                            "messageId": format!("m-{turn}"),
                            "content": {"type": "text", "text": format!("token-{c} ")}
                        }
                    }
                }),
                host_seq: Some(seq),
            };
            serde_json::to_writer(&mut buf, &chunk).unwrap();
            buf.push(b'\n');
            seq += 1;
        }

        for t in 0..10_u64 {
            let tc = EventRecord {
                seq,
                at: 1_700_000_000_000 + seq,
                dir: "in".into(),
                kind: "tool_call".into(),
                msg: json!({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "bench",
                        "update": {
                            "sessionUpdate": "tool_call",
                            "toolCallId": format!("call-{turn}-{t}"),
                            "title": format!("Read file_{t}.rs"),
                            "rawInput": {"path": format!("src/file_{t}.rs"), "blob": payload_2k},
                            "rawOutput": {"content": payload_2k}
                        }
                    }
                }),
                host_seq: Some(seq),
            };
            serde_json::to_writer(&mut buf, &tc).unwrap();
            buf.push(b'\n');
            seq += 1;
        }

        for n in 0..38_u64 {
            let noise = EventRecord {
                seq,
                at: 1_700_000_000_000 + seq,
                dir: "in".into(),
                kind: "tool_call_update".into(),
                msg: json!({"params": {"update": {"sessionUpdate": "tool_call_update", "n": n, "body": payload_2k}}}),
                host_seq: Some(seq),
            };
            serde_json::to_writer(&mut buf, &noise).unwrap();
            buf.push(b'\n');
            seq += 1;
        }

        let end = EventRecord {
            seq,
            at: 1_700_000_000_000 + seq,
            dir: "mux".into(),
            kind: "turn_result".into(),
            msg: json!({"stopReason": "end_turn"}),
            host_seq: None,
        };
        serde_json::to_writer(&mut buf, &end).unwrap();
        buf.push(b'\n');
        seq += 1;
    }
    std::fs::write(&seg_path, &buf).unwrap();

    let run_legacy = || -> Vec<Entry> {
        let file = std::fs::File::open(&seg_path).unwrap();
        let mut reader = BufReader::with_capacity(256 * 1024, file);
        let mut line = Vec::new();
        let mut projector = Projector::default();
        loop {
            line.clear();
            if reader.read_until(b'\n', &mut line).unwrap() == 0 || !line.ends_with(b"\n") {
                break;
            }
            if wanted(&line)
                && let Ok(rec) = parse_record(&line)
            {
                projector.feed(&rec);
            }
        }
        projector.entries
    };

    let run_new_scan = || -> Vec<Entry> {
        let file = std::fs::File::open(&seg_path).unwrap();
        let mut reader = BufReader::with_capacity(256 * 1024, file);
        let mut carry = Vec::new();
        let mut projector = Projector::default();
        let mut feed_one = |line: &[u8]| {
            if let Some((_, _, dir, kind)) = log_line::parse_canonical_prefix(line) {
                projector.feed_canonical_line(line, dir, kind);
            } else if wanted(line)
                && let Ok(rec) = parse_record(line)
            {
                projector.feed(&rec);
            }
        };
        loop {
            let buf = reader.fill_buf().unwrap();
            if buf.is_empty() {
                break;
            }
            if carry.is_empty() {
                let mut consumed = 0_usize;
                let mut rest = buf;
                while let Some(nl) = memchr::memchr(b'\n', rest) {
                    let end = nl + 1;
                    feed_one(&rest[..end]);
                    consumed += end;
                    rest = &rest[end..];
                }
                if !rest.is_empty() {
                    carry.extend_from_slice(rest);
                    consumed = buf.len();
                }
                reader.consume(consumed);
            } else if let Some(nl) = memchr::memchr(b'\n', buf) {
                let end = nl + 1;
                carry.extend_from_slice(&buf[..end]);
                reader.consume(end);
                feed_one(&carry);
                carry.clear();
            } else {
                carry.extend_from_slice(buf);
                let len = buf.len();
                reader.consume(len);
            }
        }
        projector.entries
    };

    let run_new_full = || -> Vec<Entry> {
        let _ = std::fs::remove_dir_all(store.dir("bench").join(DIR));
        let mut out = Vec::new();
        store.text_entries_in("bench", &mut |e| out.push(e)).unwrap();
        out
    };

    let ref_entries = run_legacy();
    assert_eq!(ref_entries, run_new_scan());
    assert_eq!(ref_entries, run_new_full());

    let iters = 5;
    let t0 = std::time::Instant::now();
    for _ in 0..iters {
        std::hint::black_box(run_legacy());
    }
    let legacy_ms = t0.elapsed().as_secs_f64() * 1000.0 / f64::from(iters);

    let t1 = std::time::Instant::now();
    for _ in 0..iters {
        std::hint::black_box(run_new_scan());
    }
    let new_scan_ms = t1.elapsed().as_secs_f64() * 1000.0 / f64::from(iters);

    let t2 = std::time::Instant::now();
    for _ in 0..iters {
        std::hint::black_box(run_new_full());
    }
    let new_full_ms = t2.elapsed().as_secs_f64() * 1000.0 / f64::from(iters);

    eprintln!(
        "WAVE30_BENCH text_index_cold_build ({} lines, {:.1} MiB): legacy_scan={:.2}ms new_scan={:.2}ms ({:.2}x) new_full_with_index_write={:.2}ms ({:.2}x)",
        seq - 1,
        buf.len() as f64 / (1024.0 * 1024.0),
        legacy_ms,
        new_scan_ms,
        legacy_ms / new_scan_ms,
        new_full_ms,
        legacy_ms / new_full_ms,
    );
}
