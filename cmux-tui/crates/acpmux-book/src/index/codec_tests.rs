use super::*;

#[test]
fn pre_peer_form_records_still_decode() {
    // Fields of 5b's length-prefixed record, followed by its text object.
    let mut bytes = 7u64.to_le_bytes().to_vec();
    bytes.push(0);
    key(&mut bytes, &RowKey::new("local", "old")).unwrap();
    bytes.push(0);
    bytes.extend_from_slice(br#"{"title":"old","harness":"claude","state":"closed","lastActivity":42,"unread":0,"workspace":null,"pinned":false,"extra":{"name":"old"}}"#);
    let row = match decode(&bytes).unwrap() {
        LogRecord::Row(row) => row,
        LogRecord::Origin(_) | LogRecord::Mark(_) => panic!("expected a row record"),
    };
    assert_eq!(row.seq, 7);
    assert_eq!(row.summary.chat_id, "old");
    assert!(row.summary.peer_form.is_none());
    assert!(!row.summary.archived);
    assert_eq!(row.summary.extra.get(), r#"{"name":"old"}"#);
}

#[test]
fn snapshot_slice_decode_and_seek_probe_match_full_codec() {
    let mut rich = Summary::new("chat-escaped-🚀");
    rich.origin = "peer-日本語".to_owned();
    rich.title = "Title with \"quotes\", \\backslash\\, and \n newline".to_owned();
    rich.harness = "claude".to_owned();
    rich.state = "live".to_owned();
    rich.last_activity = 9_876_543_210;
    rich.unread = 3;
    rich.workspace = Some("/tmp/ws/\"quoted\"".to_owned());
    rich.pinned = true;
    rich.archived = true;
    rich.peer_form = Some(RawValue::from_string(r#"{"kind":"peer"}"#.to_owned()).unwrap());
    rich.parent = Some(RowKey::new("peer-日本語", "parent-1"));
    rich.fork_of = Some(ForkOf { key: RowKey::new("peer-日本語", "base-1"), seq: 77 });
    rich.folder = Some("folder/sub".to_owned());
    rich.extra = RawValue::from_string(r#"{"custom":[1,2,3]}"#.to_owned()).unwrap();

    let mut buf = Vec::new();
    encode_row_into(42, &rich.origin, &rich.chat_id, Some(&rich), &mut buf).unwrap();
    let owned_encoded = encode(&IndexRecord {
        seq: 42,
        origin: rich.origin.clone(),
        chat_id: rich.chat_id.clone(),
        summary: rich.clone(),
        gone: false,
    })
    .unwrap();
    assert_eq!(buf, owned_encoded);

    // Direct slice decode matches full Summary content.
    let decoded = decode_snapshot_summary_slice(&buf, 42).unwrap().unwrap();
    assert!(decoded.same_content(&rich));
    assert_eq!(decoded.parent, rich.parent);
    assert_eq!(decoded.fork_of, rich.fork_of);
    assert_eq!(decoded.folder, rich.folder);

    // Wrong seq or gone record returns None.
    assert!(decode_snapshot_summary_slice(&buf, 41).unwrap().is_none());
    let mut gone_buf = Vec::new();
    encode_row_into(42, "local", "gone-chat", None, &mut gone_buf).unwrap();
    assert!(decode_snapshot_summary_slice(&gone_buf, 42).unwrap().is_none());
    assert!(read_snapshot_sort_key_slice(&gone_buf, 42).is_none());

    // Zero-alloc seek probe extracts exact sort key tuple.
    assert_eq!(
        read_snapshot_sort_key_slice(&buf, 42),
        Some((9_876_543_210, "peer-日本語", "chat-escaped-🚀"))
    );
    assert_eq!(read_snapshot_sort_key_slice(&buf, 99), None);

    // Corrupt CRC is rejected by both slice decoders.
    let mut bad_crc = buf.clone();
    if let Some(last) = bad_crc.last_mut() {
        *last ^= 0xff;
    }
    assert!(decode_snapshot_summary_slice(&bad_crc, 42).is_err());
    assert!(read_snapshot_sort_key_slice(&bad_crc, 42).is_none());

    // Pre-peerForm record (omitted peerForm and archived) succeeds in seek probe too.
    let mut legacy = Vec::new();
    legacy.extend_from_slice(&[0u8; 8]);
    legacy.extend_from_slice(&7u64.to_le_bytes());
    legacy.push(0);
    key_parts(&mut legacy, "local", "old-row").unwrap();
    legacy.push(0);
    legacy.extend_from_slice(br#"{"title":"old","harness":"claude","state":"closed","lastActivity":42,"unread":0,"workspace":null,"pinned":false,"extra":{"name":"old"}}"#);
    finish_frame_from(&mut legacy, 0).unwrap();
    assert_eq!(read_snapshot_sort_key_slice(&legacy, 7), Some((42, "local", "old-row")));
    assert_eq!(decode_snapshot_summary_slice(&legacy, 7).unwrap().unwrap().chat_id, "old-row");
}

#[test]
fn read_any_slice_and_into_roundtrip_multi_record_batch() {
    let mut batch = Vec::new();
    let row = Summary::new("chat-1");
    encode_row_into(1, &row.origin, &row.chat_id, Some(&row), &mut batch).unwrap();
    let origin = OriginRecord {
        seq: 2,
        id: "peer-a".to_owned(),
        state: OriginState::Connected,
        since: 100,
        extra: Some(RawValue::from_string(r#"{"v":1}"#.to_owned()).unwrap()),
    };
    encode_origin_into(2, &origin, &mut batch).unwrap();
    let mark = MarkRecord {
        seq: 2,
        origin: "peer-a".to_owned(),
        mark: Some(MirrorMark { cursor: 5, edition: 1, whole: true }),
    };
    encode_mark_into(&mark, &mut batch).unwrap();

    // Slice reader decodes all 3 records with zero copy.
    let mut slice = batch.as_slice();
    let (r1, _) = read_any_slice(&mut slice).unwrap().unwrap();
    let (r2, _) = read_any_slice(&mut slice).unwrap().unwrap();
    let (r3, _) = read_any_slice(&mut slice).unwrap().unwrap();
    assert!(read_any_slice(&mut slice).unwrap().is_none());
    assert!(matches!(r1, LogRecord::Row(r) if r.seq == 1 && r.chat_id == "chat-1"));
    assert!(matches!(r2, LogRecord::Origin(o) if o.seq == 2 && o.id == "peer-a"));
    assert!(matches!(r3, LogRecord::Mark(m) if m.seq == 2 && m.origin == "peer-a"));

    // Reusable scratch reader decodes all 3 records into a single buffer.
    let mut reader = batch.as_slice();
    let mut scratch = Vec::new();
    let mut count = 0usize;
    while read_any_into(&mut reader, &mut scratch).unwrap().is_some() {
        count += 1;
    }
    assert_eq!(count, 3);
}
