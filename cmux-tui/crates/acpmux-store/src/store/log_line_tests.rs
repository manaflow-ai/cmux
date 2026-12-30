use super::*;
use std::io::{Cursor, Read, Seek, SeekFrom};

/// A reader that counts the bytes read from it.
struct Counted {
    inner: Cursor<Vec<u8>>,
    read: usize,
}

impl Read for Counted {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let n = self.inner.read(buf)?;
        self.read += n;
        Ok(n)
    }
}

impl Seek for Counted {
    fn seek(&mut self, pos: SeekFrom) -> std::io::Result<u64> {
        self.inner.seek(pos)
    }
}

/// A segment of `n` records, line `i` padded to `pad(i)` bytes: its bytes and each line's start.
fn segment(n: u64, pad: impl Fn(u64) -> usize) -> (Vec<u8>, Vec<u64>) {
    let (mut bytes, mut starts) = (Vec::new(), Vec::new());
    for seq in 1..=n {
        starts.push(bytes.len() as u64);
        let line = format!("{{\"seq\":{seq},\"at\":1,\"text\":\"{}\"}}\n", "x".repeat(pad(seq)));
        bytes.extend_from_slice(line.as_bytes());
    }
    (bytes, starts)
}

/// Every record before `before` ends at or before the offset, and the offset is a line start
/// (or the end): the read back from it misses none and starts on a line.
fn check(bytes: &[u8], starts: &[u64], before: u64) -> usize {
    let mut file = Counted { inner: Cursor::new(bytes.to_vec()), read: 0 };
    let at = offset_of_seq(&mut file, before).unwrap();
    let len = bytes.len() as u64;
    assert!(at == len || starts.contains(&at), "before {before}: {at} is no line start");
    let first_at_or_past = starts.get(before.saturating_sub(1) as usize).copied().unwrap_or(len);
    assert!(at >= first_at_or_past, "before {before}: {at} cuts a record before it");
    assert!(at - first_at_or_past <= 64 * 1024, "before {before}: {at} is past the window");
    file.read
}

#[test]
fn offset_of_seq_is_exact_with_short_long_and_mixed_lines() {
    let pads: [(&str, Box<dyn Fn(u64) -> usize>); 3] = [
        ("short", Box::new(|_| 300_usize)),
        ("over the head", Box::new(|_| 12_usize * 1024)),
        (
            "mixed",
            Box::new(
                |seq| if seq % 7 == 0 { 20_usize * 1024 } else { 1500 + (seq as usize % 900) },
            ),
        ),
    ];
    for (name, pad) in pads {
        let (bytes, starts) = segment(4000, pad);
        let n = starts.len() as u64;
        for before in [1, 2, 3, n / 20, n / 2, n * 9 / 10, n - 1, n, n + 1, u64::MAX] {
            check(&bytes, &starts, before);
        }
        let _ = name;
    }
}

/// A probe reads a line's header, not the 64 KiB window: a deep page's search in an 8 MiB
/// segment reads about what a 1 MB chat's does (goal infinite-chats, scrollDeepUs at 1 GB).
#[test]
fn offset_of_seq_probes_read_heads_not_windows() {
    let small = segment(500, |seq| 1500 + (seq as usize % 900));
    let big = segment(4000, |seq| 1500 + (seq as usize % 900));
    assert!(big.0.len() > 7 << 20, "{}", big.0.len());
    let small_read = check(&small.0, &small.1, 500 / 20);
    let big_read = check(&big.0, &big.1, 4000 / 20);
    // 7 probes and the tail's look at 8 KiB each, not 64 KiB.
    assert!(big_read <= 10 * 8 * 1024, "big segment read {big_read} bytes");
    assert!(big_read <= small_read + 4 * 8 * 1024, "{big_read} vs {small_read}");
}

#[test]
fn parse_line_head_matches_legacy_on_canonical_and_non_canonical_lines() {
    let cases: &[&[u8]] = &[
        br#"{"seq":1,"at":1700000000000,"dir":"in","kind":"session/update","msg":{"x":1}}"#,
        br#"{"seq":9999999999999999999,"at":0,"dir":"mux","kind":"user_message","msg":{}}"#,
        br#"{"seq":42,"at":123,"dir":"out","kind":"_acpmux/message","msg":{},"hostSeq":7}"#,
        // Non-canonical order (missing "at" or reordered fields) falls back cleanly:
        br#"{"seq":5,"dir":"in","kind":"turn_result","msg":{}}"#,
        br#"{"seq":6,"at":1,"kind":"mode","dir":"mux","msg":{}}"#,
        // Escaped quote inside kind forces fallback:
        br#"{"seq":7,"at":1,"dir":"in","kind":"a\"b","msg":{}}"#,
        // Malformed / missing seq:
        br#"{"at":1,"dir":"in","kind":"x","msg":{}}"#,
    ];
    for &line in cases {
        let legacy =
            record_seq(line).and_then(|s| Some((s, record_dir(line)?, record_kind(line)?)));
        assert_eq!(
            parse_line_head(line),
            legacy,
            "mismatch on {:?}",
            String::from_utf8_lossy(line)
        );
    }
}

#[test]
fn for_each_line_rev_between_handles_multi_block_lines_and_boundaries() {
    // Build a synthetic log containing short lines, a >150 KiB single line spanning 3x 64 KiB
    // blocks, exact 64 KiB boundary newlines, and blank lines.
    let mut raw = Vec::new();
    let mut expected: Vec<Vec<u8>> = Vec::new();
    let push_line = |raw: &mut Vec<u8>,
                     expected: &mut Vec<Vec<u8>>,
                     seq: u64,
                     payload_len: usize| {
        let line = format!(
            "{{\"seq\":{seq},\"at\":1000,\"dir\":\"in\",\"kind\":\"session/update\",\"msg\":{{\"t\":\"{}\"}}}}",
            "a".repeat(payload_len)
        );
        expected.push(line.as_bytes().to_vec());
        raw.extend_from_slice(line.as_bytes());
        raw.push(b'\n');
    };
    push_line(&mut raw, &mut expected, 1, 32);
    raw.extend_from_slice(b"   \n");
    push_line(&mut raw, &mut expected, 2, 160 * 1024);
    push_line(&mut raw, &mut expected, 3, 64 * 1024 - 100);
    push_line(&mut raw, &mut expected, 4, 17);
    push_line(&mut raw, &mut expected, 5, 70 * 1024);
    push_line(&mut raw, &mut expected, 6, 5);

    let mut cursor = Cursor::new(raw);
    let mut got: Vec<Vec<u8>> = Vec::new();
    for_each_line_rev_between(&mut cursor, 0, u64::MAX, &mut |line| {
        got.push(line.to_vec());
        true
    })
    .unwrap();
    expected.reverse();
    assert_eq!(got.len(), expected.len());
    for (i, (g, e)) in got.iter().zip(expected.iter()).enumerate() {
        assert_eq!(g.len(), e.len(), "line {i} len mismatch");
        assert_eq!(g, e, "line {i} content mismatch");
    }

    // Also verify early stop visits only the newest 2 lines.
    let mut early = Vec::new();
    for_each_line_rev_between(&mut cursor, 0, u64::MAX, &mut |line| {
        early.push(parse_line_head(line).unwrap().0);
        early.len() < 2
    })
    .unwrap();
    assert_eq!(early, vec![6, 5]);
}

#[test]
fn record_kind_and_dir_fast_path_match_canonical_and_fallback_shapes() {
    let canon =
        br#"{"seq":42,"at":1770000000000,"dir":"mux","kind":"user_message","msg":{"text":"hi"}}"#;
    assert_eq!(record_dir(canon), Some(&b"mux"[..]));
    assert_eq!(record_kind(canon), Some(&b"user_message"[..]));

    // Non-canonical field order falls back to needle search before `"msg":`.
    let reordered =
        br#"{"kind":"tool_call","dir":"in","seq":7,"at":1,"msg":{"kind":"inner","dir":"out"}}"#;
    assert_eq!(record_dir(reordered), Some(&b"in"[..]));
    assert_eq!(record_kind(reordered), Some(&b"tool_call"[..]));

    // Long `dir` pushing `"kind":"` past byte 160 must match original 160-byte head bound.
    let long_dir = "d".repeat(165);
    let past_head = format!(r#"{{"seq":1,"at":2,"dir":"{long_dir}","kind":"late","msg":{{}}}}"#);
    assert_eq!(record_dir(past_head.as_bytes()), Some(long_dir.as_bytes()));
    assert_eq!(record_kind(past_head.as_bytes()), None);
}
