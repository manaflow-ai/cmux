//! The log line readers as they were before #83976 (`perf(acpmux): reuse buffers, SIMD memrchr,
//! and single-pass header parsing in reverse log scan`), kept as the oracle its fast path is
//! checked against, and the checks themselves. The in-crate property tests and regression replay
//! (below), the fuzz target `log_line_reverse_scan` (`fuzz/fuzz_targets/`) and the worst-case
//! bench (`benches/fastpath_worst_case.rs`) all call [`check_rev_scan_input`].
//!
//! The property: the reverse scan visits the same lines in the same order as the old scan and as
//! a plain split of the bytes on `\n` (newest first, blank lines left out, stopping where `visit`
//! says), for any bytes, range and block size; and a line's head reads as the old readers read
//! it. The one change on purpose: a line in the daemon's own field order whose `"msg":` lies past
//! the old readers' 160-byte window now reads where they gave up (the caller parsed it); there
//! the fast head must equal the record serde reads from the line.

use super::*;
use std::io::{Cursor, Seek, SeekFrom};

/// [`record_seq`] before #83976.
fn record_seq_old(line: &[u8]) -> Option<u64> {
    let rest = line.strip_prefix(b"{\"seq\":")?;
    let digits = rest.iter().take_while(|b| b.is_ascii_digit()).count();
    if digits == 0 || digits > 19 || rest.get(digits) != Some(&b',') {
        return None;
    }
    std::str::from_utf8(rest.get(..digits)?).ok()?.parse().ok()
}

/// `record_at` before #83976.
fn record_at_old(line: &[u8]) -> Option<u64> {
    let rest = line.strip_prefix(b"{\"seq\":")?;
    let rest = rest.get(rest.iter().take_while(|b| b.is_ascii_digit()).count()..)?;
    let rest = rest.strip_prefix(b",\"at\":")?;
    let digits = rest.iter().take_while(|b| b.is_ascii_digit()).count();
    if digits == 0 || digits > 19 || rest.get(digits) != Some(&b',') {
        return None;
    }
    std::str::from_utf8(rest.get(..digits)?).ok()?.parse().ok()
}

/// `record_host_seq` before #83976.
fn record_host_seq_old(line: &[u8]) -> Option<u64> {
    let rest = line.strip_suffix(b"}")?;
    let digits = rest.iter().rev().take_while(|b| b.is_ascii_digit()).count();
    if digits == 0 || digits > 19 {
        return None;
    }
    let (rest, number) = rest.split_at(rest.len() - digits);
    rest.strip_suffix(b",\"hostSeq\":")?;
    std::str::from_utf8(number).ok()?.parse().ok()
}

/// [`line_head`] before #83976.
fn line_head_old(line: &[u8]) -> Option<(u64, &[u8], &[u8])> {
    Some((record_seq_old(line)?, record_dir(line)?, record_kind(line)?))
}

/// A head's fields, to compare.
type Fields<'a> = (u64, u64, &'a str, &'a str, Option<u64>);

/// A head's text field as `RecordHead::read` takes it: UTF-8, no escapes, not empty.
fn text(field: &[u8]) -> Option<&str> {
    std::str::from_utf8(field).ok().filter(|s| !s.contains('\\') && !s.is_empty())
}

/// [`RecordHead::read`] before #83976, as its fields.
fn record_head_read_old(line: &[u8]) -> Option<Fields<'_>> {
    let body = line.trim_ascii_end();
    if body.last() != Some(&b'}') {
        return None;
    }
    let host_seq = record_host_seq_old(body);
    let head = body.get(..160).unwrap_or(body);
    let head = head.get(..MSG_KEY.0.find(head)?).unwrap_or_default();
    if host_seq.is_none() && HOST_SEQ_KEY.in_line(head) {
        return None;
    }
    Some((
        record_seq_old(body)?,
        record_at_old(body)?,
        text(record_dir(body)?)?,
        text(record_kind(body)?)?,
        host_seq,
    ))
}

fn fields<'a>(head: &RecordHead<'a>) -> Fields<'a> {
    (head.seq, head.at, head.dir, head.kind, head.host_seq)
}

/// `for_each_line_rev_between` before #83976, reading `block` bytes at a time (64 KiB there).
fn for_each_line_rev_old<F: Read + Seek + ?Sized>(
    file: &mut F,
    start: u64,
    end: u64,
    block: u64,
    visit: &mut dyn FnMut(&[u8]) -> bool,
) -> Result<()> {
    let block = block.max(1);
    let floor = start;
    let mut end = file.seek(SeekFrom::End(0))?.min(end);
    if end <= floor {
        return Ok(());
    }
    let mut carry: Vec<Vec<u8>> = Vec::new();
    let joined = |head: &[u8], carry: &mut Vec<Vec<u8>>| {
        let mut line = head.to_vec();
        for piece in carry.drain(..).rev() {
            line.extend_from_slice(&piece);
        }
        line
    };
    while end > floor {
        let start = end.saturating_sub(block).max(floor);
        let mut buf = vec![0u8; (end - start) as usize];
        file.seek(SeekFrom::Start(start))?;
        file.read_exact(&mut buf)?;
        let mut cut = buf.len();
        while let Some(newline) =
            buf.get(..cut).unwrap_or_default().iter().rposition(|&b| b == b'\n')
        {
            let head = buf.get(newline + 1..cut).unwrap_or_default();
            let whole;
            let line = if carry.is_empty() {
                head
            } else {
                whole = joined(head, &mut carry);
                whole.as_slice()
            };
            if !line.iter().all(u8::is_ascii_whitespace) && !visit(line) {
                return Ok(());
            }
            cut = newline;
        }
        buf.truncate(cut);
        carry.push(buf);
        end = start;
    }
    let line = joined(&[], &mut carry);
    if !line.iter().all(u8::is_ascii_whitespace) {
        visit(&line);
    }
    Ok(())
}

/// The lines of `data[floor..end]` newest first, blank ones left out: what both scans must visit.
fn split_oracle(data: &[u8], floor: u64, end: u64) -> Vec<Vec<u8>> {
    let end = (data.len() as u64).min(end);
    if end <= floor {
        return Vec::new();
    }
    let range = &data[floor as usize..end as usize];
    range
        .split(|&b| b == b'\n')
        .rev()
        .filter(|line| !line.iter().all(u8::is_ascii_whitespace))
        .map(<[u8]>::to_vec)
        .collect()
}

/// Lines a scan visits, stopping after `stop` of them (0: never).
fn collect(
    stop: usize,
    scan: impl FnOnce(&mut dyn FnMut(&[u8]) -> bool) -> Result<()>,
) -> Vec<Vec<u8>> {
    let mut seen = Vec::new();
    let read = scan(&mut |line: &[u8]| {
        seen.push(line.to_vec());
        stop == 0 || seen.len() < stop
    });
    assert!(read.is_ok(), "a scan of bytes in memory failed: {read:?}");
    seen
}

/// The scan's property on `data` read back from `end` to `floor`, `block` bytes at a time,
/// stopping after `stop` lines (0: never).
pub fn check_rev_scan(data: &[u8], floor: u64, end: u64, block: u64, stop: usize) {
    let fast = collect(stop, |visit| {
        for_each_line_rev_blocks(&mut Cursor::new(data), floor, end, block, visit)
    });
    let old = collect(stop, |visit| {
        for_each_line_rev_old(&mut Cursor::new(data), floor, end, block, visit)
    });
    let mut want = split_oracle(data, floor, end);
    if stop > 0 {
        want.truncate(stop);
    }
    assert!(
        fast == old,
        "fast reverse scan != pre-#83976 scan (floor {floor}, end {end}, block {block}, stop {stop}): \
         {fast:?} vs {old:?}"
    );
    assert!(fast == want, "reverse scan != split oracle: {fast:?} vs {want:?}");
    // The 64 KiB production block size, through the public entry point.
    let real =
        collect(stop, |visit| for_each_line_rev_between(&mut Cursor::new(data), floor, end, visit));
    assert!(real == want, "64 KiB reverse scan != split oracle: {real:?} vs {want:?}");
    for line in &fast {
        check_line_head(line);
    }
}

/// The head readers' property on one line.
pub fn check_line_head(line: &[u8]) {
    let canonical = parse_canonical_prefix(line).is_some();
    // seq alone: the same everywhere.
    assert_eq!(record_seq(line), record_seq_old(line), "record_seq on {line:?}");
    if record_seq_old(line).is_some() {
        assert_eq!(record_at(line), record_at_old(line), "record_at on {line:?}");
    }
    assert_eq!(record_host_seq(line), record_host_seq_old(line), "record_host_seq on {line:?}");
    // line_head: the old answer wherever there was one; a new one only on the daemon's order.
    let fast = parse_line_head(line);
    match line_head_old(line) {
        Some(old) => assert_eq!(fast, Some(old), "line_head on {line:?}"),
        None => assert!(fast.is_none() || canonical, "line_head read a non-canonical {line:?}"),
    }
    // The kind index's per-field reads (`store/kind_index.rs`).
    let (seq, dir, kind) = line_head_parts(line);
    assert_eq!(seq, record_seq_old(line), "line_head_parts seq on {line:?}");
    for (got, old) in [(dir, record_dir(line)), (kind, record_kind(line))] {
        match old {
            Some(old) => assert_eq!(got, Some(old), "line_head_parts on {line:?}"),
            None => assert!(got.is_none() || canonical, "line_head_parts on {line:?}"),
        }
    }
    // RecordHead::read.
    let head = RecordHead::read(line);
    let got = head.as_ref().map(fields);
    match record_head_read_old(line) {
        Some(old) => assert_eq!(got, Some(old), "RecordHead::read on {line:?}"),
        None => assert!(
            got.is_none() || parse_canonical_prefix(line.trim_ascii_end()).is_some(),
            "RecordHead::read read a non-canonical {line:?}"
        ),
    }
    // Where the fast path reads a line serde also reads, it reads the same record.
    if let Ok(rec) = serde_json::from_slice::<EventRecord>(line) {
        if let Some(got) = got
            && parse_canonical_prefix(line.trim_ascii_end()).is_some()
        {
            let want = (rec.seq, rec.at, rec.dir.as_str(), rec.kind.as_str(), rec.host_seq);
            assert_eq!(got, want, "RecordHead::read != serde on {line:?}");
        }
        if let Some((seq, dir, kind)) = fast
            && canonical
            && !dir.contains(&b'\\')
            && !kind.contains(&b'\\')
        {
            assert_eq!(
                (seq, dir, kind),
                (rec.seq, rec.dir.as_bytes(), rec.kind.as_bytes()),
                "line_head != serde on {line:?}"
            );
        }
    }
}

/// Bytes the decoder maps data through in its dense mode: newlines, CR, blanks, JSON punctuation,
/// the canonical head's words, and the bytes of multi-byte UTF-8.
const ALPHABET: &[&[u8]] = &[
    b"\n",
    b"\n",
    b"\r\n",
    b" ",
    b"\t",
    b"a",
    b"{\"seq\":",
    b",\"at\":",
    b",\"dir\":\"",
    b",\"kind\":\"",
    b"\",\"msg\":",
    b",\"hostSeq\":",
    b"\"",
    b"}",
    b"{",
    b"\\",
    b"7",
    b"12",
    b"9999999999999999999",
    b"18446744073709551616",
    "\u{e9}".as_bytes(),
    "\u{1f600}".as_bytes(),
    &[0xF0, 0x9F],
    b"\0",
];

const BLOCKS: [u64; 14] = [1, 2, 3, 4, 5, 7, 8, 13, 16, 31, 64, 100, 4096, 64 * 1024];

/// The fuzz target's and the property tests' decoder: 5 header bytes (data mode, block size,
/// stop, floor, end), the rest the data. Every input decodes; none is rejected.
pub fn check_rev_scan_input(input: &[u8]) {
    let (header, rest) = input.split_at(input.len().min(5));
    let byte = |i: usize| header.get(i).copied().unwrap_or(0);
    let data: Vec<u8> = if byte(0) & 1 == 1 {
        rest.iter().flat_map(|&b| ALPHABET[b as usize % ALPHABET.len()].iter().copied()).collect()
    } else {
        rest.to_vec()
    };
    let len = data.len() as u64;
    let block = BLOCKS[byte(1) as usize % BLOCKS.len()];
    let stop = usize::from(byte(2) % 8);
    let floor = if byte(3) < 128 { 0 } else { u64::from(byte(3) - 128) * len / 128 };
    let end = if byte(4) < 128 {
        u64::MAX
    } else {
        floor + u64::from(byte(4) - 128) * (len - floor) / 128
    };
    check_rev_scan(&data, floor, end, block, stop);
    // The whole input as one line, and each of its lines, through the head readers.
    check_line_head(&data);
    for line in data.split(|&b| b == b'\n') {
        check_line_head(line);
    }
}

/// The worst-case bench's timed body: the lines of `data` newest first, by the fast scan or the
/// pre-#83976 one, at the production block size.
pub fn bench_rev_scan(data: &[u8], fast: bool) -> usize {
    let mut lines = 0usize;
    let mut visit = |line: &[u8]| {
        lines += line.len().min(1);
        true
    };
    let mut file = Cursor::new(data);
    let read = if fast {
        for_each_line_rev_between(&mut file, 0, u64::MAX, &mut visit)
    } else {
        for_each_line_rev_old(&mut file, 0, u64::MAX, 64 * 1024, &mut visit)
    };
    read.map_or(usize::MAX, |()| lines)
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;
    use proptest::prelude::*;

    /// Every crash the fuzz target or the scheduled fleet job found, replayed through the property.
    #[test]
    fn fuzz_regressions_log_line_reverse_scan_replay() {
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fuzz_regressions/log_line_reverse_scan");
        let Ok(entries) = std::fs::read_dir(&dir) else { return };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_file() && !path.file_name().unwrap().to_string_lossy().starts_with('.') {
                let input = std::fs::read(&path).unwrap();
                let run = std::panic::catch_unwind(|| check_rev_scan_input(&input));
                assert!(run.is_ok(), "fuzz regression {} fails again", path.display());
            }
        }
    }

    /// The edge cases by hand: chunk boundaries, lines spanning blocks, no trailing newline, CRLF,
    /// blank lines, all newlines, malformed heads, UTF-8 split across blocks.
    #[test]
    fn reverse_scan_edge_cases_match_the_old_scan_and_the_split_oracle() {
        let canonical = br#"{"seq":12,"at":34,"dir":"in","kind":"session/update","msg":{"t":"x"}}"#;
        let mut long_head = b"{\"seq\":1,\"at\":2,\"dir\":\"".to_vec();
        long_head.extend(std::iter::repeat_n(b'd', 300));
        long_head.extend_from_slice(b"\",\"kind\":\"k\",\"msg\":{}}");
        let cases: Vec<Vec<u8>> = vec![
            Vec::new(),
            b"\n".to_vec(),
            b"\n\n\n\n\n\n\n\n".to_vec(),
            b"   \n\t\n \r\n".to_vec(),
            b"no newline at all".to_vec(),
            b"a\nb\nc".to_vec(),
            b"a\r\nb\r\nc\r\n".to_vec(),
            b"\na\n\nb\n\n".to_vec(),
            "\u{e9}\u{1f600}\n\u{1f600}\u{e9}\n\u{1f600}".as_bytes().to_vec(),
            [canonical.as_slice(), b"\n", canonical, b"\r\n", canonical].concat(),
            long_head.clone(),
            [&long_head[..], b"\n", &long_head[..], b"\n"].concat(),
            br#"{"seq":,"at":1,"dir":"in","kind":"k","msg":{}}"#.to_vec(),
            br#"{"seq":99999999999999999999,"at":1,"dir":"in","kind":"k","msg":{}}"#.to_vec(),
            br#"{"seq":1,"at":1,"dir":"in","kind":"k","msg":{},"hostSeq":18446744073709551615}"#
                .to_vec(),
            br#"{"seq":1,"at":1,"dir":"","kind":"k","msg":{}}"#.to_vec(),
            br#"{"seq":1,"at":1,"dir":"a\"b","kind":"k","msg":{}}"#.to_vec(),
            br#"{"seq":1,"at":1,"dir":"a\\","kind":"k","msg":{}}"#.to_vec(),
            [b"x".repeat(200_000), b"\n".to_vec(), b"y".repeat(65_536), b"\nz".to_vec()].concat(),
        ];
        for data in &cases {
            let len = data.len() as u64;
            for block in BLOCKS {
                for stop in [0, 1, 2, 3] {
                    for (floor, end) in
                        [(0, u64::MAX), (0, len / 2), (len / 3, len), (len / 2, len / 2)]
                    {
                        check_rev_scan(data, floor, end, block, stop);
                    }
                }
            }
            check_line_head(data);
        }
    }

    proptest! {
        /// Arbitrary bytes, in either decoder mode.
        #[test]
        fn reverse_scan_matches_old_scan_on_any_bytes(input in proptest::collection::vec(any::<u8>(), 0..2048)) {
            check_rev_scan_input(&input);
        }

        /// Logs of canonical, reordered and broken lines.
        #[test]
        fn reverse_scan_matches_old_scan_on_log_shaped_lines(
            lines in proptest::collection::vec(
                (any::<u32>(), any::<u32>(), "[a-z/\\\\\"_]{0,12}", "[a-z/\\\\\"_.]{0,200}", 0u8..8, "[ -~]{0,40}"),
                0..24,
            ),
            block in 0usize..BLOCKS.len(),
            stop in 0usize..4,
            crlf in any::<bool>(),
            trailing in any::<bool>(),
        ) {
            let mut data = Vec::new();
            for (i, (seq, at, dir, kind, shape, msg)) in lines.iter().enumerate() {
                let line = match shape {
                    0 | 1 | 2 => format!(r#"{{"seq":{seq},"at":{at},"dir":"{dir}","kind":"{kind}","msg":{{"t":"{msg}"}}}}"#),
                    3 => format!(r#"{{"seq":{seq},"at":{at},"dir":"{dir}","kind":"{kind}","msg":{{}},"hostSeq":{at}}}"#),
                    4 => format!(r#"{{"seq":{seq},"at":{at},"kind":"{kind}","dir":"{dir}","msg":{{}}}}"#),
                    5 => format!(r#"{{"seq":{seq},"dir":"{dir}","kind":"{kind}","msg":{{}}}}"#),
                    6 => msg.clone(),
                    _ => String::new(),
                };
                data.extend_from_slice(line.as_bytes());
                if i + 1 < lines.len() || trailing {
                    data.extend_from_slice(if crlf { b"\r\n" } else { b"\n" });
                }
            }
            check_rev_scan(&data, 0, u64::MAX, BLOCKS[block], stop);
        }
    }
}
