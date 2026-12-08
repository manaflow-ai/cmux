//! Tests for `hub/prompt_index.rs` withdrawn-steer filtering, cross-page withdrawals, and reply attachment.

use super::*;
use crate::store::{EventRecord, LocalStore, SessionMeta, Store};
use std::io::Write;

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

fn reply_chunk(seq: u64, msg_id: &str, text: &str) -> EventRecord {
    EventRecord {
        seq,
        at: seq,
        dir: "in".into(),
        kind: "agent_message_chunk".into(),
        msg: json!({
            "method": "session/update",
            "params": {"update": {"sessionUpdate": "agent_message_chunk", "messageId": msg_id, "content": {"type": "text", "text": text}}}
        }),
        host_seq: None,
    }
}

#[test]
fn the_prompt_index_omits_withdrawn_steers_and_keeps_prior_replies() {
    let hub = hub(Box::new(crate::store::MemoryStore::default()));
    hub.store.save(&meta("c")).unwrap();
    let records = vec![
        EventRecord {
            seq: 1,
            at: 1,
            dir: "mux".into(),
            kind: "user_message".into(),
            msg: json!({"text": "first prompt", "promptId": "p-1"}),
            host_seq: None,
        },
        EventRecord {
            seq: 2,
            at: 2,
            dir: "mux".into(),
            kind: "user_message".into(),
            msg: json!({"text": "withdrawn steer", "promptId": "p-withdrawn", "steer": true}),
            host_seq: None,
        },
        EventRecord {
            seq: 3,
            at: 3,
            dir: "mux".into(),
            kind: "steer_withdrawn".into(),
            msg: json!({"promptId": "p-withdrawn"}),
            host_seq: None,
        },
        reply_chunk(4, "m-1", "Reply to first prompt."),
        EventRecord {
            seq: 5,
            at: 5,
            dir: "mux".into(),
            kind: "user_message".into(),
            msg: json!({"text": "kept steer", "promptId": "p-kept", "steer": true}),
            host_seq: None,
        },
        reply_chunk(6, "m-2", "Reply to kept steer."),
    ];
    for rec in &records {
        hub.store.append("c", rec).unwrap();
    }
    let with_replies = hub.prompt_index("c", None, 5000, None).unwrap().events;
    let seqs: Vec<u64> = with_replies.iter().map(|r| r.seq).collect();
    assert_eq!(seqs, vec![1, 5], "withdrawn steer seq 2 must be omitted");
    assert_eq!(with_replies[0].msg["reply"], "Reply to first prompt.");
    assert_eq!(with_replies[1].msg["reply"], "Reply to kept steer.");

    let no_replies = hub.prompt_index_with_options("c", None, 5000, None, false).unwrap().events;
    assert_eq!(no_replies.iter().map(|r| r.seq).collect::<Vec<_>>(), vec![1, 5]);
}

#[test]
fn the_prompt_index_handles_cross_page_withdrawn_steers_and_non_person_steers() {
    let hub = hub(Box::new(crate::store::MemoryStore::default()));
    hub.store.save(&meta("c")).unwrap();
    let records = vec![
        EventRecord {
            seq: 1,
            at: 1,
            dir: "mux".into(),
            kind: "user_message".into(),
            msg: json!({"text": "first prompt", "promptId": "p-1"}),
            host_seq: None,
        },
        EventRecord {
            seq: 2,
            at: 2,
            dir: "mux".into(),
            kind: "user_message".into(),
            msg: json!({
                "text": "non-person inbox steer",
                "promptId": "p-inbox",
                "steer": true,
                "_meta": {"provenance": {"kind": "inbox_notice"}}
            }),
            host_seq: None,
        },
        EventRecord {
            seq: 3,
            at: 3,
            dir: "mux".into(),
            kind: "user_message".into(),
            msg: json!({"text": "cross-page withdrawn steer", "promptId": "p-xpage", "steer": true}),
            host_seq: None,
        },
        reply_chunk(4, "m-1", "Answer to first prompt."),
        EventRecord {
            seq: 5,
            at: 5,
            dir: "mux".into(),
            kind: "user_message".into(),
            msg: json!({"text": "second steer", "promptId": "p-2", "steer": true}),
            host_seq: None,
        },
        EventRecord {
            seq: 6,
            at: 6,
            dir: "mux".into(),
            kind: "steer_withdrawn".into(),
            msg: json!({"promptId": "p-xpage"}),
            host_seq: None,
        },
        reply_chunk(7, "m-2", "Answer to second steer."),
    ];
    for rec in &records {
        hub.store.append("c", rec).unwrap();
    }

    // Page cut at before = Some(5): seq 6 (`steer_withdrawn` for `p-xpage`) lies on the newer side.
    let older = hub.prompt_index("c", Some(5), 5000, None).unwrap();
    let older_seqs: Vec<u64> = older.events.iter().map(|r| r.seq).collect();
    assert_eq!(older_seqs, vec![1, 2], "cross-page withdrawn steer seq 3 must be omitted");
    assert_eq!(
        older.events[0].msg["reply"], "Answer to first prompt.",
        "neither the non-person steer nor the cross-page withdrawn steer may clear seq 1's reply"
    );

    // Even with limit = 1 right before the cut, omitting the lone withdrawn steer falls back to
    // the older prompt instead of returning an empty page with `has_more = true`.
    let single = hub.prompt_index_with_options("c", Some(5), 1, None, false).unwrap();
    assert_eq!(single.events.iter().map(|r| r.seq).collect::<Vec<_>>(), vec![2]);
}

#[test]
fn the_prompt_index_reads_withdrawn_steers_from_local_store_kind_index() {
    let root = std::env::temp_dir()
        .join(format!("acpmux-prompt-index-withdrawn-copy-{}", uuid::Uuid::now_v7()));
    let store = LocalStore::new(root.clone(), 16 << 10).unwrap();
    store.save(&meta("c")).unwrap();
    let pad = "p".repeat(2_500);
    let mut seq = 0u64;
    for i in 0..40u64 {
        seq += 1;
        store
            .append(
                "c",
                &EventRecord {
                    seq,
                    at: seq,
                    dir: "mux".into(),
                    kind: "user_message".into(),
                    msg: json!({"text": format!("prompt {i}"), "promptId": format!("p-{i}")}),
                    host_seq: None,
                },
            )
            .unwrap();
        if i == 5 {
            seq += 1;
            store
                .append(
                    "c",
                    &EventRecord {
                        seq,
                        at: seq,
                        dir: "mux".into(),
                        kind: "user_message".into(),
                        msg: json!({"text": "withdrawn steer", "promptId": "p-drop", "steer": true}),
                        host_seq: None,
                    },
                )
                .unwrap();
            seq += 1;
            store
                .append(
                    "c",
                    &EventRecord {
                        seq,
                        at: seq,
                        dir: "mux".into(),
                        kind: "steer_withdrawn".into(),
                        msg: json!({"promptId": "p-drop"}),
                        host_seq: None,
                    },
                )
                .unwrap();
        }
        seq += 1;
        store
            .append(
                "c",
                &EventRecord {
                    seq,
                    at: seq,
                    dir: "in".into(),
                    kind: "tool_call_update".into(),
                    msg: json!({"params": {"update": {"sessionUpdate": "tool_call_update", "toolCallId": format!("t-{i}"), "content": [{"type": "content", "content": {"type": "text", "text": pad}}]}}}),
                    host_seq: None,
                },
            )
            .unwrap();
    }
    store.flush().unwrap();
    let hub = hub(Box::new(store));
    // Materialize `events-index` copies, then blank raw segment files so reads must use copies.
    hub.store.scan_kinds("c", &["user_message", "steer_withdrawn"], &mut |_| true).unwrap();
    let events_dir = root.join("c").join("events");
    let segments: Vec<_> =
        std::fs::read_dir(&events_dir).unwrap().map(|e| e.unwrap().path()).collect();
    assert!(segments.len() >= 2, "{} segments", segments.len());
    for path in &segments {
        let len = std::fs::metadata(path).unwrap().len() as usize;
        let mut blank = " ".repeat(len - 1);
        blank.push('\n');
        std::fs::OpenOptions::new()
            .write(true)
            .open(path)
            .unwrap()
            .write_all(blank.as_bytes())
            .unwrap();
    }
    let page = hub.prompt_index_with_options("c", None, 5000, None, false).unwrap();
    assert_eq!(page.events.len(), 40);
    assert!(
        page.events.iter().all(|r| r.msg.get("promptId").and_then(Value::as_str) != Some("p-drop"))
    );
    let _ = std::fs::remove_dir_all(&root);
}
