use super::*;

fn record(seq: u64) -> String {
    json!({"seq": seq, "at": 1, "dir": "agent", "kind": "agent_message_chunk", "msg": {"t": seq}})
        .to_string()
}

fn page(seqs: std::ops::RangeInclusive<u64>, last_seq: u64, has_more: bool) -> Page {
    Page { generation: 7, last_seq, lines: seqs.map(record).collect(), has_more }
}

fn done(reads: &Reads) -> Value {
    match next(reads) {
        Next::Done { tail } => tail,
        other => panic!("not done: {other:?}"),
    }
}

/// cmux#66354: a paused machine's chat draws from the copy kept outside it. The reads ask for
/// the newest seq, then the newest records after it; a short chat read from its first record is
/// whole, a long one is its newest records, as an attach page is.
#[test]
fn a_saved_chat_is_read_head_first_then_its_newest_records() {
    let mut reads = Reads::default();
    assert_eq!(next(&reads), Next::Read { after_seq: 0, limit: 1 });
    reads.head = Some(page(1..=1, 3, true));
    assert_eq!(next(&reads), Next::Read { after_seq: 0, limit: TAIL_RECORDS });
    reads.pages.push(page(1..=3, 3, false));
    let short = done(&reads);
    assert_eq!(short["events"].as_array().unwrap().len(), 3);
    assert_eq!(
        (short["historyExhausted"].clone(), short["usageFromSeq"].clone()),
        (json!(true), json!(0))
    );
    assert_eq!(short["savedCopy"], json!({"generation": 7, "lastSeq": 3}));

    let mut long = Reads { head: Some(page(1..=1, 1_000, true)), ..Reads::default() };
    assert_eq!(next(&long), Next::Read { after_seq: 600, limit: TAIL_RECORDS });
    long.pages.push(page(601..=900, 1_000, true));
    assert_eq!(next(&long), Next::Read { after_seq: 900, limit: TAIL_RECORDS });
    long.pages.push(page(901..=1_000, 1_000, false));
    let tail = done(&long);
    let seqs: Vec<u64> =
        tail["events"].as_array().unwrap().iter().map(|e| e["seq"].as_u64().unwrap()).collect();
    assert_eq!((seqs.first(), seqs.last(), seqs.len()), (Some(&601), Some(&1_000), 400));
    assert_eq!(
        (tail["historyExhausted"].clone(), tail["usageFromSeq"].clone()),
        (json!(false), json!(601))
    );
}

/// No kept copy is no tail; a line that is not an acpmux record, or one repeated, is not drawn
/// and the history is no longer whole; the reads stop at [`MAX_PAGES`] or a page that does not
/// move on.
#[test]
#[allow(clippy::reversed_empty_ranges, reason = "1..=0 is the empty page on purpose")]
fn a_saved_chat_skips_what_is_not_a_record_and_stops_its_reads() {
    assert_eq!(done(&Reads { missing: true, ..Reads::default() }), Value::Null);
    let empty = Reads {
        head: Some(page(1..=0, 0, false)),
        pages: vec![page(1..=0, 0, false)],
        ..Reads::default()
    };
    assert_eq!(done(&empty), Value::Null);

    let mut odd = page(1..=2, 2, false);
    odd.lines.insert(1, "not json".into());
    odd.lines.push(record(2));
    odd.lines.push(json!({"seq": 3, "kind": "x"}).to_string());
    let read =
        done(&Reads { head: Some(page(1..=1, 2, true)), pages: vec![odd], ..Reads::default() });
    assert_eq!(read["events"].as_array().unwrap().len(), 2);
    assert_eq!(read["historyExhausted"], json!(false));

    let stuck = Reads {
        head: Some(page(1..=1, 2_000, true)),
        pages: vec![page(1_600..=1_600, 2_000, true); MAX_PAGES],
        ..Reads::default()
    };
    assert!(matches!(next(&stuck), Next::Done { .. }));
    let same = Reads {
        head: Some(page(1..=1, 900, true)),
        pages: vec![page(500..=500, 900, true)],
        ..Reads::default()
    };
    assert!(
        matches!(next(&same), Next::Done { .. }),
        "a page that ends where the reads started does not move on"
    );
}
