//! Tests for read-only Antigravity SQLite history enrichment (`antigravity_history.rs`).

use super::{enrich_from_db, parse_fields, parse_timestamp_ms};
use crate::hub::load_history::{LoadedTurn, records};
use rusqlite::Connection;
use serde_json::{Value, json};
use std::path::PathBuf;

fn encode_varint(mut v: u64, out: &mut Vec<u8>) {
    loop {
        let mut byte = (v & 0x7f) as u8;
        v >>= 7;
        if v != 0 {
            byte |= 0x80;
        }
        out.push(byte);
        if v == 0 {
            break;
        }
    }
}

fn pb_varint(field: u32, value: u64) -> Vec<u8> {
    let mut out = Vec::new();
    encode_varint(u64::from(field) << 3, &mut out);
    encode_varint(value, &mut out);
    out
}

fn pb_bytes(field: u32, data: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    encode_varint((u64::from(field) << 3) | 2, &mut out);
    encode_varint(data.len() as u64, &mut out);
    out.extend_from_slice(data);
    out
}

fn pb_msg(parts: &[Vec<u8>]) -> Vec<u8> {
    parts.concat()
}

fn pb_timestamp(secs: u64, nanos: u64) -> Vec<u8> {
    pb_msg(&[pb_varint(1, secs), pb_varint(2, nanos)])
}

fn temp_db(name: &str) -> PathBuf {
    let dir =
        std::env::temp_dir().join(format!("acpmux-agy-history-{}-{name}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&dir).unwrap();
    dir.join("conv.db")
}

fn create_steps_table(conn: &Connection) {
    conn.execute_batch(
        "CREATE TABLE steps (
            idx INTEGER PRIMARY KEY,
            step_type INTEGER NOT NULL DEFAULT 0,
            status INTEGER NOT NULL DEFAULT 0,
            metadata BLOB,
            step_payload BLOB
        );",
    )
    .unwrap();
}

fn insert_step(
    conn: &Connection,
    idx: i64,
    step_type: i64,
    status: i64,
    metadata: &[u8],
    payload: &[u8],
) {
    conn.execute(
        "INSERT INTO steps (idx, step_type, status, metadata, step_payload) VALUES (?1, ?2, ?3, ?4, ?5)",
        rusqlite::params![idx, step_type, status, metadata, payload],
    )
    .unwrap();
}

fn replayed_answer(sid: &str, text: &str) -> (&'static str, Value) {
    (
        "agent_message_chunk",
        json!({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}
            }
        }),
    )
}

fn replayed_tool(sid: &str, id: &str, title: &str) -> (&'static str, Value) {
    (
        "tool_call",
        json!({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "tool_call", "toolCallId": id, "title": title, "kind": "execute", "status": "completed"}
            }
        }),
    )
}

#[test]
fn malformed_protobuf_blobs_never_panic() {
    assert!(parse_fields(&[]).is_empty());
    assert!(
        parse_fields(&[0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff])
            .is_empty()
    );
    // Truncated length-delimited field claiming 100 bytes with only 2 remaining.
    assert!(parse_fields(&[0x0a, 100, b'a', b'b']).is_empty());
    // Unknown wire type 6.
    assert!(parse_fields(&[0x0e, 0x01]).is_empty());
    // Non-Unix small timestamp is rejected.
    assert_eq!(parse_timestamp_ms(&pb_timestamp(42, 0)), None);
    // Valid Unix timestamp converts to ms.
    assert_eq!(
        parse_timestamp_ms(&pb_timestamp(1_796_548_240, 904_590_000)),
        Some(1_796_548_240_904)
    );
}

#[test]
fn enriches_real_durations_and_synthesizes_compacted_tools_without_duplicates() {
    let db_path = temp_db("enrich");
    let conn = Connection::open(&db_path).unwrap();
    create_steps_table(&conn);

    // Turn 0: compacted (`status == 5`), 3m 14s (194_273ms), 2 compacted tools omitted by session/load.
    let t0_prompt_meta = pb_msg(&[pb_bytes(1, &pb_timestamp(1_796_548_240, 904_000_000))]);
    let t0_prompt_payload = pb_msg(&[pb_bytes(
        19,
        &pb_msg(&[
            pb_bytes(3, &pb_bytes(1, b"From another agent (Chief), not the person:")),
            pb_bytes(3, &pb_bytes(1, b"[cmux agent message] check PR #75207")),
            pb_bytes(3, &pb_bytes(1, b"<cmux-default-context>ignored</cmux-default-context>")),
        ]),
    )]);
    insert_step(&conn, 1529, 14, 5, &t0_prompt_meta, &t0_prompt_payload);

    let t0_cmd_meta = pb_msg(&[
        pb_bytes(1, &pb_timestamp(1_796_548_250, 100_000_000)),
        pb_bytes(4, &pb_msg(&[pb_bytes(1, b"call_cmd_1"), pb_bytes(2, b"run_command")])),
        pb_bytes(6, &pb_timestamp(1_796_548_250, 200_000_000)),
        pb_bytes(8, &pb_timestamp(1_796_548_252, 700_000_000)),
    ]);
    let t0_cmd_f3 = pb_msg(&[
        pb_bytes(5, b"Ran"),
        pb_bytes(7, b"terminal"),
        pb_bytes(9, &pb_bytes(1, b"confirm PR #75207 checks")),
        pb_bytes(
            10,
            &pb_bytes(
                3,
                &pb_msg(&[
                    pb_bytes(1, b"gh pr checks 75207"),
                    pb_bytes(2, b"/repo"),
                    pb_varint(3, 0),
                    pb_bytes(4, b"all green"),
                ]),
            ),
        ),
    ]);
    let t0_cmd_payload = pb_msg(&[pb_bytes(140, &pb_bytes(2, &pb_bytes(3, &t0_cmd_f3)))]);
    insert_step(&conn, 1532, 132, 5, &t0_cmd_meta, &t0_cmd_payload);

    let t0_read_meta = pb_msg(&[
        pb_bytes(1, &pb_timestamp(1_796_548_260, 0)),
        pb_bytes(4, &pb_msg(&[pb_bytes(1, b"call_read_1"), pb_bytes(2, b"read_file")])),
        pb_bytes(6, &pb_timestamp(1_796_548_260, 50_000_000)),
        pb_bytes(8, &pb_timestamp(1_796_548_260, 150_000_000)),
    ]);
    let t0_read_f3 = pb_msg(&[
        pb_bytes(5, b"Analyzed"),
        pb_bytes(7, b"files"),
        pb_bytes(9, &pb_bytes(2, &pb_bytes(1, b"file:///repo/src/lib.rs"))),
    ]);
    let t0_read_payload = pb_msg(&[pb_bytes(140, &pb_bytes(2, &pb_bytes(3, &t0_read_f3)))]);
    insert_step(&conn, 1535, 132, 5, &t0_read_meta, &t0_read_payload);

    let t0_ans_meta = pb_msg(&[
        pb_bytes(1, &pb_timestamp(1_796_548_400, 0)),
        pb_bytes(8, &pb_timestamp(1_796_548_435, 177_000_000)),
    ]);
    insert_step(&conn, 1551, 15, 5, &t0_ans_meta, &[]);

    // Turn 1: mixed (1 compacted tool + 1 non-compacted tool already replayed).
    let t1_prompt_meta = pb_msg(&[pb_bytes(1, &pb_timestamp(1_796_549_000, 0))]);
    let t1_prompt_payload = pb_msg(&[pb_bytes(19, &pb_bytes(2, b"Fix the build"))]);
    insert_step(&conn, 1552, 14, 3, &t1_prompt_meta, &t1_prompt_payload);

    let t1_compacted_meta = pb_msg(&[
        pb_bytes(1, &pb_timestamp(1_796_549_010, 0)),
        pb_bytes(4, &pb_msg(&[pb_bytes(1, b"call_old_edit"), pb_bytes(2, b"edit_file")])),
        pb_bytes(8, &pb_timestamp(1_796_549_011, 0)),
    ]);
    let t1_compacted_f3 = pb_msg(&[
        pb_bytes(5, b"Edited"),
        pb_bytes(7, b"edits"),
        pb_bytes(9, &pb_bytes(4, &pb_bytes(1, b"file:///repo/src/main.rs"))),
    ]);
    insert_step(
        &conn,
        1553,
        132,
        5,
        &t1_compacted_meta,
        &pb_msg(&[pb_bytes(140, &pb_bytes(2, &pb_bytes(3, &t1_compacted_f3)))]),
    );

    let t1_live_meta = pb_msg(&[
        pb_bytes(1, &pb_timestamp(1_796_549_020, 0)),
        pb_bytes(4, &pb_msg(&[pb_bytes(1, b"call_live_1"), pb_bytes(2, b"run_command")])),
        pb_bytes(6, &pb_timestamp(1_796_549_021, 0)),
        pb_bytes(8, &pb_timestamp(1_796_549_045, 0)),
    ]);
    insert_step(&conn, 1554, 132, 3, &t1_live_meta, &[]);
    drop(conn);

    let sid = "d9676535-5c18-4188-bf52-861d4c36d37a";
    let mut loaded = vec![
        LoadedTurn {
            prompt:
                "From another agent (Chief), not the person:[cmux agent message] check PR #75207"
                    .to_owned(),
            updates: vec![replayed_answer(sid, "PR #75207 is green.")],
            ..LoadedTurn::default()
        },
        LoadedTurn {
            prompt: "Fix the build".to_owned(),
            updates: vec![
                replayed_tool(sid, "call_live_1", "cargo test"),
                replayed_answer(sid, "Fixed."),
            ],
            ..LoadedTurn::default()
        },
    ];

    enrich_from_db(&db_path, sid, &mut loaded);

    // Turn 0 got real timestamps (194_273ms = 3m 14s) and both compacted tools prepended.
    assert_eq!(loaded[0].started_at, Some(1_796_548_240_904));
    assert_eq!(loaded[0].ended_at, Some(1_796_548_435_177));
    let kinds0: Vec<&str> = loaded[0].updates.iter().map(|(k, _)| *k).collect();
    assert_eq!(
        kinds0,
        ["tool_call", "tool_call_update", "tool_call", "tool_call_update", "agent_message_chunk"]
    );
    assert_eq!(
        loaded[0].updates[0].1.pointer("/params/update/title"),
        Some(&json!("Ran confirm PR #75207 checks"))
    );
    assert_eq!(
        loaded[0].updates[0].1.pointer("/params/update/rawInput/command"),
        Some(&json!("gh pr checks 75207"))
    );
    assert_eq!(loaded[0].updates[1].1.pointer("/params/update/status"), Some(&json!("completed")));
    assert_eq!(
        loaded[0].updates[2].1.pointer("/params/update/locations/0/path"),
        Some(&json!("/repo/src/lib.rs"))
    );

    let recs0 = records(&loaded[0], sid, "adopted-0", "adopted-prompt-0");
    let started0 = recs0.iter().find(|r| r.kind == "turn_started").unwrap();
    let result0 = recs0.iter().find(|r| r.kind == "turn_result").unwrap();
    assert_eq!(started0.at, Some(1_796_548_240_904));
    assert_eq!(result0.at, Some(1_796_548_435_177));
    assert_eq!(result0.msg["durationMs"], json!(194_273));
    assert!(result0.msg.get("untimed").is_none());

    // Turn 1 got compacted tool prepended, did NOT duplicate `call_live_1`, and stamped `call_live_1` time.
    let ids1: Vec<&str> = loaded[1]
        .updates
        .iter()
        .filter_map(|(_, m)| m.pointer("/params/update/toolCallId").and_then(Value::as_str))
        .collect();
    assert_eq!(ids1, ["call_old_edit", "call_old_edit", "call_live_1"]);
    assert_eq!(loaded[1].update_times[2], Some(1_796_549_021_000));
    let recs1 = records(&loaded[1], sid, "adopted-1", "adopted-prompt-1");
    let result1 = recs1.iter().find(|r| r.kind == "turn_result").unwrap();
    assert_eq!(result1.msg["durationMs"], json!(45_000));
}

#[test]
fn unmatched_turns_remain_untimed() {
    let db_path = temp_db("unmatched");
    let conn = Connection::open(&db_path).unwrap();
    create_steps_table(&conn);
    insert_step(
        &conn,
        0,
        14,
        3,
        &pb_msg(&[pb_bytes(1, &pb_timestamp(1_796_548_240, 0))]),
        &pb_msg(&[pb_bytes(19, &pb_bytes(2, b"different prompt"))]),
    );
    drop(conn);

    let sid = "conv-unmatched";
    let mut loaded = vec![LoadedTurn {
        prompt: "unrelated prompt".to_owned(),
        updates: vec![replayed_answer(sid, "ok")],
        ..LoadedTurn::default()
    }];
    enrich_from_db(&db_path, sid, &mut loaded);

    assert_eq!(loaded[0].started_at, None);
    assert_eq!(loaded[0].ended_at, None);
    let recs = records(&loaded[0], sid, "adopted-0", "adopted-prompt-0");
    let result = recs.iter().find(|r| r.kind == "turn_result").unwrap();
    assert_eq!(result.msg["untimed"], json!(true));
    assert!(result.msg.get("durationMs").is_none());
}
