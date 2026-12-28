use super::*;

/// A pack that goes on past a summary (a `fresh` read packed further): the summary's outline
/// names the turns through the summary's line and nothing after it.
#[test]
fn an_outline_from_a_pack_that_goes_on_past_the_summary_ends_at_the_summary() {
    let dir = tempfile::tempdir().unwrap();
    let lines = [
        r#"{"seq":1,"at":10,"dir":"mux","kind":"turn_started","msg":{"promptLine":"one"}}"#,
        r#"{"seq":2,"at":11,"dir":"in","kind":"agent_message_chunk","msg":{"params":{"update":{"content":{"text":"done"}}}}}"#,
        r#"{"seq":3,"at":12,"dir":"mux","kind":"turn_started","msg":{"promptLine":"compact"}}"#,
        r#"{"seq":4,"at":13,"dir":"in","kind":"compaction_summary","msg":{"text":"summary"}}"#,
        r#"{"seq":5,"at":14,"dir":"in","kind":"agent_message_chunk","msg":{"params":{"update":{"content":{"text":"after"}}}}}"#,
        r#"{"seq":6,"at":15,"dir":"mux","kind":"turn_started","msg":{"promptLine":"three"}}"#,
        r#"{"seq":7,"at":16,"dir":"in","kind":"agent_message_chunk","msg":{"params":{"update":{"content":{"text":"later"}}}}}"#,
    ];
    let file = dir.path().join("history.ndjson");
    std::fs::write(&file, lines.join("\n") + "\n").unwrap();
    let store = pack::Store::new(dir.path().join("store"));
    let (manifest, _) =
        pack::pack(&store, "chat", &[file], &pack::Params::default(), false).unwrap();
    assert_eq!(packed_through(&manifest), 7);
    let record = outline_record(&pack::Pack::with_manifest(&store, manifest), "chat", 4).unwrap();
    assert_eq!(record["lastLine"], 3);
    let turns = record["turns"].as_array().unwrap();
    assert_eq!(turns.len(), 2, "{record}");
    assert_eq!(turns[1]["range"], "chat@2-3");
    assert_eq!(turns[1]["records"], 2);
    assert_eq!(record["omitted"], 0);
}

#[test]
fn scan_seqs_filters_by_range_explicit_seqs_and_kinds_without_reading_unmatched_blobs() {
    let dir = tempfile::tempdir().unwrap();
    let big = "x".repeat(12_000);
    let lines = [
        r#"{"seq":10,"at":100,"dir":"mux","kind":"user_message","msg":{"text":"hello deploy"}}"#
            .to_owned(),
        format!(
            r#"{{"seq":11,"at":101,"dir":"in","kind":"tool_call_update","msg":{{"output":"{big}"}}}}"#
        ),
        r#"{"seq":12,"at":102,"dir":"mux","kind":"turn_started","msg":{"promptLine":"second"}}"#
            .to_owned(),
        r#"{"seq":13,"at":103,"dir":"mux","kind":"steer_read","msg":{"text":"Deploy now"}}"#
            .to_owned(),
        r#"{"seq":14,"at":104,"dir":"mux","kind":"turn_end","msg":{"reason":"done"}}"#.to_owned(),
    ];
    let file = dir.path().join("history.ndjson");
    std::fs::write(&file, lines.join("\n") + "\n").unwrap();
    let store = pack::Store::new(dir.path().join("store"));
    let (manifest, _) =
        pack::pack(&store, "chat", &[file], &pack::Params::default(), false).unwrap();
    let p = pack::Pack::with_manifest(&store, manifest);

    // 1. Slice by seq range
    let mut got = Vec::new();
    p.scan_seqs(11, 13, None, None, &mut |seq, _| {
        got.push(seq);
        true
    })
    .unwrap();
    assert_eq!(got, vec![11, 12, 13]);

    // 2. Explicit seqs + kinds filter
    let wanted: std::collections::BTreeSet<u64> = [10, 11, 13, 14].into_iter().collect();
    let mut got_filtered = Vec::new();
    p.scan_seqs(10, 14, Some(&wanted), Some(&["user_message", "steer_read"]), &mut |seq, line| {
        let s = String::from_utf8_lossy(line);
        assert!(contains_ignore_case(&s, "deploy"), "{s}");
        got_filtered.push(seq);
        true
    })
    .unwrap();
    assert_eq!(got_filtered, vec![10, 13]);

    // 3. Early stop when visitor returns false
    let mut early = Vec::new();
    p.scan_seqs(10, 14, None, None, &mut |seq, _| {
        early.push(seq);
        early.len() < 2
    })
    .unwrap();
    assert_eq!(early, vec![10, 11]);
}
