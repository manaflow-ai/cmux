use super::*;

fn chunk(seq: u64, kind: &str, text: &str, segment: Option<&str>) -> EventRecord {
    let mut params = json!({
        "sessionId": "agent-1",
        "update": {
            "sessionUpdate": kind,
            "content": {"type": "text", "text": text},
        },
    });
    if let Some(seg) = segment {
        params["_meta"] = json!({"acpmux": {"segment": seg}});
    }
    EventRecord {
        seq,
        at: 1_700_000_000_000 + seq,
        dir: "in".into(),
        kind: kind.into(),
        msg: json!({"jsonrpc": "2.0", "method": "session/update", "params": params}),
        host_seq: None,
    }
}

#[test]
fn chunk_joiner_merges_runs_in_order_respects_room_and_envelope_boundaries() {
    // 1. Multi-chunk run in reverse order (newest first -> oldest last).
    let mut newest = chunk(100, "agent_message_chunk", "world!\n", Some("seg-1"));
    let mut joiner = ChunkJoiner::default();
    let older_b = chunk(99, "agent_message_chunk", "\"hello\" ", Some("seg-1"));
    let older_a = chunk(98, "agent_message_chunk", "café: ", Some("seg-1"));

    let grew_b = joiner.try_join(older_b, &newest, 1024).expect("older_b joins");
    let grew_a = joiner.try_join(older_a, &newest, 1024).expect("older_a joins");
    assert_eq!(grew_b, "\"hello\" ".len() + 2, "JSON quotes add 2 escape bytes");
    assert_eq!(grew_a, "café: ".len());

    // Different segment fails to join and returns the record intact.
    let diff_seg = chunk(97, "agent_message_chunk", "prev", Some("seg-2"));
    let returned = joiner.try_join(diff_seg.clone(), &newest, 1024).unwrap_err();
    assert_eq!(returned.seq, diff_seg.seq);
    assert_eq!(returned.msg, diff_seg.msg);

    // Tight room fails before mutating or consuming the record.
    let too_big = chunk(97, "agent_message_chunk", "1234567890", Some("seg-1"));
    let returned = joiner.try_join(too_big.clone(), &newest, 5).unwrap_err();
    assert_eq!(returned.msg, too_big.msg);

    joiner.flush(Some(&mut newest));
    assert_eq!(
        newest.msg.pointer("/params/update/content/text").and_then(Value::as_str),
        Some("café: \"hello\" world!\n")
    );
    assert_eq!(newest.msg.get(JOINED_FROM).and_then(Value::as_u64), Some(98));

    // Flushing again is a no-op.
    joiner.flush(Some(&mut newest));
    assert_eq!(
        newest.msg.pointer("/params/update/content/text").and_then(Value::as_str),
        Some("café: \"hello\" world!\n")
    );

    // 2. Parity between batched ChunkJoiner and sequential join() across 50 thought chunks.
    let mut seq_target = chunk(200, "agent_thought_chunk", "t200", None);
    let mut batch_target = seq_target.clone();
    let mut batch = ChunkJoiner::default();
    for seq in (151..200).rev() {
        let part = chunk(seq, "agent_thought_chunk", &format!("p{seq}|"), None);
        let g1 = join(part.clone(), &mut seq_target, JOINED_TEXT_BYTES).unwrap();
        let g2 = batch.try_join(part, &batch_target, JOINED_TEXT_BYTES).unwrap();
        assert_eq!(g1, g2);
    }
    batch.flush(Some(&mut batch_target));
    assert_eq!(batch_target.msg, seq_target.msg);
    assert_eq!(batch_target.msg.get(JOINED_FROM).and_then(Value::as_u64), Some(151));

    // 3. Different kind or non-text content does not join.
    let msg_chunk = chunk(150, "agent_message_chunk", "x", None);
    assert!(batch.try_join(msg_chunk, &batch_target, 1024).is_err());
    let mut img = chunk(149, "agent_thought_chunk", "x", None);
    img.msg["params"]["update"]["content"] = json!({"type": "image", "data": "abc"});
    assert!(batch.try_join(img, &batch_target, 1024).is_err());
}

#[test]
#[ignore = "manual performance benchmark for PR #1k"]
fn pr1k_measure_chunk_join_perf() {
    use std::time::Instant;
    let chunks: Vec<EventRecord> = (1..=2500)
        .map(|seq| chunk(seq, "agent_message_chunk", "token_word ", Some("seg-1")))
        .collect();

    let t0 = Instant::now();
    let mut batch_target = chunks.last().unwrap().clone();
    let mut joiner = ChunkJoiner::default();
    for c in chunks[..chunks.len() - 1].iter().rev() {
        let _ = joiner.try_join(c.clone(), &batch_target, JOINED_TEXT_BYTES).unwrap();
    }
    joiner.flush(Some(&mut batch_target));
    let fast_us = t0.elapsed().as_micros();

    let t1 = Instant::now();
    let mut seq_target = chunks.last().unwrap().clone();
    for c in chunks[..chunks.len() - 1].iter().rev() {
        let _ = join(c.clone(), &mut seq_target, JOINED_TEXT_BYTES).unwrap();
    }
    let naive_us = t1.elapsed().as_micros();

    assert_eq!(batch_target.msg, seq_target.msg);
    eprintln!(
        "PR1K_CHUNK_JOIN_2500: linear_joiner={}us vs sequential_prepend={}us ({:.2}x)",
        fast_us,
        naive_us,
        naive_us as f64 / fast_us.max(1) as f64
    );
}
