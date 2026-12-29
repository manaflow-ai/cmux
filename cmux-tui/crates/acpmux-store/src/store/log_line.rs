//! Reading the event log's lines: a record's head fields without a parse ([`RecordHead`]), the
//! offset of a seq in a segment, and a segment's lines newest first.

use super::*;
use std::sync::LazyLock;

/// A byte string to look for in log lines, its searcher built once. `memchr::memmem::find`
/// builds a searcher on every call; once per line of a long log that cost more than the search
/// (a subagent's newest page of a 41,731-line chat: a fifth of its time in searcher builds).
pub struct Needle(memchr::memmem::Finder<'static>);

impl Needle {
    pub fn new(bytes: &[u8]) -> Self {
        Self(memchr::memmem::Finder::new(bytes).into_owned())
    }

    /// Whether `line` holds it.
    pub fn in_line(&self, line: &[u8]) -> bool {
        self.0.find(line).is_some()
    }
}

/// The needles every scan looks for, each built once.
pub static MSG_KEY: LazyLock<Needle> = LazyLock::new(|| Needle::new(b"\"msg\":"));
pub static DIR_KEY: LazyLock<Needle> = LazyLock::new(|| Needle::new(b"\"dir\":\""));
pub static KIND_KEY: LazyLock<Needle> = LazyLock::new(|| Needle::new(b"\"kind\":\""));
pub static HOST_SEQ_KEY: LazyLock<Needle> = LazyLock::new(|| Needle::new(b"\"hostSeq\""));
pub static SPAWN_AGENT: LazyLock<Needle> = LazyLock::new(|| Needle::new(b"\"spawnAgent\""));
pub static SUBAGENT_OBJECT: LazyLock<Needle> = LazyLock::new(|| Needle::new(b"\"subagent\":{"));
pub static SUBAGENTS_ARRAY: LazyLock<Needle> = LazyLock::new(|| Needle::new(b"\"subagents\":["));

/// Whether a tool-call log line may name a subagent (`kind_index::names_subagent`).
pub fn line_names_subagent(line: &[u8]) -> bool {
    SPAWN_AGENT.in_line(line) || SUBAGENT_OBJECT.in_line(line) || SUBAGENTS_ARRAY.in_line(line)
}

/// One record as [`Store::scan_heads`] passes it: the fields a log line holds before its `msg`,
/// and the whole record on demand.
pub struct RecordHead<'a> {
    pub seq: u64,
    pub at: u64,
    pub dir: &'a str,
    pub kind: &'a str,
    pub host_seq: Option<u64>,
    body: HeadBody<'a>,
}

enum HeadBody<'a> {
    /// A log line, not parsed yet, with its session folder for lazy blob hydration.
    Line(&'a [u8], Option<&'a Path>),
    /// A record the store holds parsed, or a line whose head did not read.
    Parsed(&'a EventRecord),
}

impl<'a> RecordHead<'a> {
    pub fn parsed(rec: &'a EventRecord) -> Self {
        Self {
            seq: rec.seq,
            at: rec.at,
            dir: &rec.dir,
            kind: &rec.kind,
            host_seq: rec.host_seq,
            body: HeadBody::Parsed(rec),
        }
    }

    /// The head of a line the daemon wrote (`{"seq":N,"at":N,"dir":"..","kind":"..","msg":..}`,
    /// then `"hostSeq":N` when it has one); None for any other shape, which the caller parses.
    #[cfg(any(test, feature = "test-support"))]
    pub fn read(line: &'a [u8]) -> Option<Self> {
        Self::read_in(line, None)
    }

    pub fn read_in(line: &'a [u8], session_dir: Option<&'a Path>) -> Option<Self> {
        let body = line.trim_ascii_end();
        if body.last() != Some(&b'}') {
            return None;
        }
        let text = |field: &'a [u8]| {
            std::str::from_utf8(field).ok().filter(|s| !s.contains('\\') && !s.is_empty())
        };
        let host_seq = record_host_seq(body);
        if let Some((seq, at, dir, kind)) = parse_canonical_prefix(body) {
            return Some(Self {
                seq,
                at,
                dir: text(dir)?,
                kind: text(kind)?,
                host_seq,
                body: HeadBody::Line(body, session_dir),
            });
        }
        // A `hostSeq` anywhere but last is not the daemon's field order.
        let head = body.get(..160).unwrap_or(body);
        let head = head.get(..MSG_KEY.0.find(head)?).unwrap_or_default();
        if host_seq.is_none() && HOST_SEQ_KEY.in_line(head) {
            return None;
        }
        Some(Self {
            seq: record_seq(body)?,
            at: record_at(body)?,
            dir: text(record_dir(body)?)?,
            kind: text(record_kind(body)?)?,
            host_seq,
            body: HeadBody::Line(body, session_dir),
        })
    }

    /// The whole record (None for a line that does not parse, which `scan` passes too).
    pub fn record(&self) -> Option<EventRecord> {
        match self.body {
            HeadBody::Line(line, Some(session_dir)) => {
                match blob_offload::parse_record_hydrated(session_dir, line, None) {
                    blob_offload::ParsedLine::Ok(rec) => Some(rec),
                    _ => None,
                }
            }
            HeadBody::Line(line, None) => parse_record(line).ok(),
            HeadBody::Parsed(rec) => Some(rec.clone()),
        }
    }

    /// Whether the record's line may hold `needle`: true for a record held parsed, so a reader
    /// uses it only to pass a record it surely does not need.
    pub fn may_contain(&self, needle: &Needle) -> bool {
        match self.body {
            HeadBody::Line(line, _) => needle.in_line(line),
            HeadBody::Parsed(_) => true,
        }
    }
}

#[cfg(any(test, feature = "test-support"))]
thread_local! {
    /// Log lines parsed on this thread by `scan`, `scan_heads` and `scan_back` (tests count them).
    pub static PARSED_LINES: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    /// Those lines' bytes.
    pub static PARSED_BYTES: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    /// Log lines whose head [`line_head`] read on this thread (tests count them).
    pub static HEADS_READ: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

/// Parses one log line into its record.
pub fn parse_record(line: &[u8]) -> serde_json::Result<EventRecord> {
    #[cfg(any(test, feature = "test-support"))]
    {
        PARSED_LINES.with(|n| n.set(n.get().saturating_add(1)));
        PARSED_BYTES
            .with(|n| n.set(n.get().saturating_add(u64::try_from(line.len()).unwrap_or(u64::MAX))));
    }
    serde_json::from_slice(line)
}

/// Whether `line` reads as a record, as [`parse_record`] reads it, without building it: a copy's
/// scan (`store/kind_index.rs` `scan_segment`) checks every line of every segment it copies, and
/// each check built the line's whole `msg` tree only to drop it. At 1 GB of chat that was 3.3 GB
/// of transient blocks per scan (dhat, `chat_size_sweep`), churn glibc kept as free heap it could
/// not trim: 42-59 MB of it against 6-21 MB at 1 MB, peakRss 1.21x (`ACPMUX_CHAT_SIZE_MALLOC=1`).
/// The same fields, the same types: `msg` is any JSON value either way, skipped here.
pub fn record_reads(line: &[u8]) -> serde_json::Result<()> {
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    #[allow(dead_code)]
    struct Shape<'a> {
        seq: u64,
        at: u64,
        #[serde(borrow)]
        dir: std::borrow::Cow<'a, str>,
        #[serde(borrow)]
        kind: std::borrow::Cow<'a, str>,
        msg: serde::de::IgnoredAny,
        #[serde(default)]
        host_seq: Option<u64>,
    }
    #[cfg(any(test, feature = "test-support"))]
    PARSED_LINES.with(|n| n.set(n.get().saturating_add(1)));
    serde_json::from_slice::<Shape<'_>>(line).map(|_| ())
}

/// The seq of a segment's first readable record.
/// The `kind` of one serialized record, read without parsing it: records are written
/// `{"seq":..,"at":..,"dir":"..","kind":"..","msg":..}`, so the first `"kind":"` is the
/// record's own (its fields before `msg` hold numbers and a fixed word). None for a line
/// that does not start that way; the caller then parses it.
pub fn record_kind(line: &[u8]) -> Option<&[u8]> {
    if let Some((_, _, dir, kind)) = parse_canonical_prefix(line) {
        // Canonical prefix has `"kind":"` within the first 160 bytes whenever `dir` is short.
        let kind_start = (kind.as_ptr() as usize).saturating_sub(line.as_ptr() as usize);
        if kind_start <= 160 && !MSG_KEY.in_line(dir) {
            return Some(kind);
        }
    }
    record_head_field_needle(line, &KIND_KEY, 8)
}

/// The string value after `needle` (`"name":"`, of length `key_len`) in the first 160 bytes of a
/// record, before its `"msg":`; None when it is not there.
#[inline]
fn record_head_field_needle<'a>(
    line: &'a [u8],
    needle: &Needle,
    key_len: usize,
) -> Option<&'a [u8]> {
    let head = line.get(..160).unwrap_or(line);
    let msg = MSG_KEY.0.find(head).unwrap_or(head.len());
    let start = needle.0.find(head.get(..msg)?)?.saturating_add(key_len);
    let rest = line.get(start..)?;
    let len = memchr::memchr(b'"', rest)?;
    rest.get(..len)
}

/// Parses 1..=19 ASCII digits followed by `,` directly into a `u64`, returning the value and
/// the slice starting at the comma. 19 decimal digits cannot overflow `u64`.
#[inline]
fn parse_u64_before_comma(bytes: &[u8]) -> Option<(u64, &[u8])> {
    let mut val = 0u64;
    let mut digits = 0usize;
    for &b in bytes {
        if b.is_ascii_digit() {
            if digits == 19 {
                return None;
            }
            val = val.wrapping_mul(10).wrapping_add(u64::from(b.wrapping_sub(b'0')));
            digits = digits.wrapping_add(1);
        } else if b == b',' && digits > 0 {
            return Some((val, bytes.get(digits..)?));
        } else {
            return None;
        }
    }
    None
}

/// Single-pass parser for the canonical daemon line prefix
/// `{"seq":N,"at":N,"dir":"...","kind":"...","msg":...}`.
/// Returns `None` for any other field order or escaped quotes so callers fall back safely.
#[inline]
pub(super) fn parse_canonical_prefix(line: &[u8]) -> Option<(u64, u64, &[u8], &[u8])> {
    let rest = line.strip_prefix(b"{\"seq\":")?;
    let (seq, rest) = parse_u64_before_comma(rest)?;
    let rest = rest.strip_prefix(b",\"at\":")?;
    let (at, rest) = parse_u64_before_comma(rest)?;
    let rest = rest.strip_prefix(b",\"dir\":\"")?;
    let dir_end = memchr::memchr(b'"', rest)?;
    let dir = rest.get(..dir_end)?;
    let rest = rest.get(dir_end.saturating_add(1)..)?.strip_prefix(b",\"kind\":\"")?;
    let kind_end = memchr::memchr(b'"', rest)?;
    let kind = rest.get(..kind_end)?;
    rest.get(kind_end.saturating_add(1)..)?.strip_prefix(b",\"msg\":")?;
    Some((seq, at, dir, kind))
}

/// The `seq` of one serialized record, read without parsing it: records are written
/// `{"seq":N,...}`. None for a line that does not start that way; the caller parses it.
pub fn record_seq(line: &[u8]) -> Option<u64> {
    let rest = line.strip_prefix(b"{\"seq\":")?;
    Some(parse_u64_before_comma(rest)?.0)
}

/// The `at` of one serialized record, read without parsing it: `{"seq":N,"at":N,...`.
fn record_at(line: &[u8]) -> Option<u64> {
    let rest = line.strip_prefix(b"{\"seq\":")?;
    let (_, rest) = parse_u64_before_comma(rest)?;
    let rest = rest.strip_prefix(b",\"at\":")?;
    Some(parse_u64_before_comma(rest)?.0)
}

/// The `hostSeq` of one serialized record, read without parsing it: the daemon writes it last
/// (`...,"hostSeq":N}`), so a nested one is followed by more than the record's closing brace.
fn record_host_seq(line: &[u8]) -> Option<u64> {
    let rest = line.strip_suffix(b"}")?;
    let digits = rest.iter().rev().take_while(|b| b.is_ascii_digit()).count();
    if digits == 0 || digits > 19 {
        return None;
    }
    let (rest, number) = rest.split_at(rest.len().saturating_sub(digits));
    rest.strip_suffix(b",\"hostSeq\":")?;
    let mut val = 0u64;
    for &b in number {
        val = val.wrapping_mul(10).wrapping_add(u64::from(b.wrapping_sub(b'0')));
    }
    Some(val)
}

/// Internal single-pass `(seq, dir, kind)` head parser without incrementing `HEADS_READ`.
#[inline]
pub fn parse_line_head(line: &[u8]) -> Option<(u64, &[u8], &[u8])> {
    if let Some((seq, _, dir, kind)) = parse_canonical_prefix(line) {
        return Some((seq, dir, kind));
    }
    Some((record_seq(line)?, record_dir(line)?, record_kind(line)?))
}

/// Extracts `(seq, dir, kind)` in one pass for canonical daemon lines, falling back per field
/// only on non-canonical shapes so reverse scans never re-scan the prefix multiple times.
#[inline]
pub fn line_head_parts(line: &[u8]) -> (Option<u64>, Option<&[u8]>, Option<&[u8]>) {
    if let Some((seq, _, dir, kind)) = parse_canonical_prefix(line) {
        return (Some(seq), Some(dir), Some(kind));
    }
    (record_seq(line), record_dir(line), record_kind(line))
}

/// The `seq`, `dir` and `kind` of one serialized record, read without parsing it; None for a
/// line that does not start the daemon's way, which the caller parses. A forward page passes a
/// line its filter surely skips on these (`Hub::events_page`).
pub fn line_head(line: &[u8]) -> Option<(u64, &[u8], &[u8])> {
    #[cfg(any(test, feature = "test-support"))]
    HEADS_READ.with(|n| n.set(n.get().saturating_add(1)));
    parse_line_head(line)
}

/// The `dir` of one serialized record, read without parsing it, as `record_kind` reads its kind.
pub fn record_dir(line: &[u8]) -> Option<&[u8]> {
    if let Some((_, _, dir, _)) = parse_canonical_prefix(line) {
        let dir_start = (dir.as_ptr() as usize).saturating_sub(line.as_ptr() as usize);
        if dir_start <= 160 {
            return Some(dir);
        }
    }
    record_head_field_needle(line, &DIR_KEY, 7)
}

/// Random-access reader that uses `pread64` (`FileExt::read_at`) on Unix `File`/`SegmentFile`
/// to avoid `lseek` syscalls during binary-search probes and reverse block scans.
pub(super) trait LogReadAt {
    fn byte_len(&mut self) -> std::io::Result<u64>;
    fn read_at_buf(&mut self, offset: u64, out: &mut [u8]) -> std::io::Result<usize>;
}

impl LogReadAt for File {
    fn byte_len(&mut self) -> std::io::Result<u64> {
        Ok(self.metadata()?.len())
    }
    fn read_at_buf(&mut self, offset: u64, out: &mut [u8]) -> std::io::Result<usize> {
        super::cold_segments::read_file_at(self, offset, out)
    }
}

impl LogReadAt for super::cold_segments::SegmentFile {
    fn byte_len(&mut self) -> std::io::Result<u64> {
        self.len()
    }
    fn read_at_buf(&mut self, offset: u64, out: &mut [u8]) -> std::io::Result<usize> {
        self.read_at(offset, out)
    }
}

struct SeekReadAt<'a, F: Read + std::io::Seek + ?Sized>(&'a mut F);

impl<F: Read + std::io::Seek + ?Sized> LogReadAt for SeekReadAt<'_, F> {
    fn byte_len(&mut self) -> std::io::Result<u64> {
        self.0.seek(std::io::SeekFrom::End(0))
    }
    fn read_at_buf(&mut self, offset: u64, out: &mut [u8]) -> std::io::Result<usize> {
        self.0.seek(std::io::SeekFrom::Start(offset))?;
        let mut filled = 0usize;
        while let Some(rest) = out.get_mut(filled..).filter(|r| !r.is_empty()) {
            let n = self.0.read(rest)?;
            if n == 0 {
                break;
            }
            filled = filled.saturating_add(n);
        }
        Ok(filled)
    }
}

/// The byte offset in segment `path` where its first record with `seq >= before` starts (the
/// file's length when it has none), found by a binary search on line headers: the records of a
/// segment are appended in `seq` order. A line whose header does not read (an older field
/// order) ends the search at the file's length, which reads the segment from its end as before.
/// The caller reads back from the offset through the same `file`: log retention may rename a
/// compacted segment over the path meanwhile (`store/compact.rs`).
pub fn offset_of_seq<F: Read + std::io::Seek + ?Sized>(file: &mut F, before: u64) -> Result<u64> {
    offset_of_seq_between(file, before, 0, u64::MAX)
}

/// [`offset_of_seq`] restricted to `[range_lo, range_hi]` (e.g., narrowed by the turn-offset index).
pub fn offset_of_seq_between<F: Read + std::io::Seek + ?Sized>(
    file: &mut F,
    before: u64,
    range_lo: u64,
    range_hi: u64,
) -> Result<u64> {
    offset_of_seq_between_at(&mut SeekReadAt(file), before, range_lo, range_hi)
}

pub(super) fn offset_of_seq_at<F: LogReadAt + ?Sized>(file: &mut F, before: u64) -> Result<u64> {
    offset_of_seq_between_at(file, before, 0, u64::MAX)
}

pub(super) fn offset_of_seq_between_at<F: LogReadAt + ?Sized>(
    file: &mut F,
    before: u64,
    range_lo: u64,
    range_hi: u64,
) -> Result<u64> {
    // The search narrows to a 64 KiB window, but a probe needs only one line's header: it reads
    // [`HEAD`] bytes first, and the whole window only when no line starts in them (a line over
    // 8 KiB). Every probe read 64 KiB before: a segment of 8 MiB (every chat past one segment)
    // took 7 of them where a 1 MB chat's took 4, 190 KiB more per older page whatever the page
    // held, and a deep scroll at 1 GB cost 1.30-1.34x the 1 MB chat's (goal infinite-chats).
    const PROBE: usize = 64 * 1024;
    const HEAD: usize = 8 * 1024;
    let len = file.byte_len()?;
    let hi0 = range_hi.min(len);
    let lo0 = range_lo.min(hi0);
    if hi0.saturating_sub(lo0) <= PROBE as u64 {
        return Ok(hi0);
    }
    let mut buf = vec![0u8; PROBE];
    // A segment whose last record is before `before` (every older segment of a page) needs no
    // search: its end is the offset. Its last line is read from the last `HEAD` bytes, or the last
    // 64 KiB when it is longer.
    if hi0 == len && len > PROBE as u64 {
        for want in [HEAD, PROBE] {
            let from = len.saturating_sub(want as u64);
            let dst = buf.get_mut(..want).unwrap_or_default();
            let filled = file.read_at_buf(from, dst)?;
            let data = buf.get(..filled).unwrap_or_default();
            let body = data.strip_suffix(b"\n").unwrap_or(data);
            if let Some(nl) = memchr::memrchr(b'\n', body) {
                if body
                    .get(nl.saturating_add(1)..)
                    .and_then(record_seq)
                    .is_some_and(|seq| seq < before)
                {
                    return Ok(len);
                }
                break;
            }
        }
    }
    // The first line starting at or after `pos`: its offset and seq; None past the end, or when
    // no line starts in the probe (a line over 64 KiB) or its header does not read.
    let mut line_at = |pos: u64| -> Result<Option<(u64, Option<u64>)>> {
        let mut found = None;
        for want in [HEAD, PROBE] {
            let dst = buf.get_mut(..want).unwrap_or_default();
            let filled = file.read_at_buf(pos, dst)?;
            let data = buf.get(..filled).unwrap_or_default();
            let start = if pos == 0 {
                Some(0)
            } else {
                memchr::memchr(b'\n', data).map(|nl| nl.saturating_add(1))
            };
            // A line that starts in the head but whose header runs past it reads again whole.
            let seq = start.and_then(|start| data.get(start..)).and_then(record_seq);
            found = start.map(|start| (start, seq, data.len()));
            if seq.is_some() || filled < want {
                break;
            }
        }
        let Some((start, seq, filled)) = found else { return Ok(None) };
        if start >= filled {
            return Ok(None);
        }
        Ok(Some((pos.saturating_add(u64::try_from(start).unwrap_or(u64::MAX)), seq)))
    };
    let (mut lo, mut hi, mut end) = (lo0, hi0, hi0);
    while hi.saturating_sub(lo) > PROBE as u64 {
        let mid = lo.saturating_add(hi.saturating_sub(lo) >> 1);
        match line_at(mid)? {
            Some((_, None)) | None => return Ok(len),
            Some((start, Some(seq))) if seq >= before => {
                hi = mid;
                end = start;
            }
            Some(_) => lo = mid,
        }
    }
    Ok(end)
}

/// Segments no longer than this are read forward from their start: the search's probes would
/// cost about as much as the bytes they pass.
pub const FORWARD_SEEK_BYTES: u64 = 256 * 1024;

/// A line start in segment `file` at or before its first record with `seq >= from`, so a read
/// forward from it passes no wanted record and few others: [`offset_of_seq`] for a forward read,
/// which rounds down where that one, for a read back, rounds up. A binary search on line heads,
/// 16 KiB a probe (a probe inside a longer line reads on to its end, up to 1 MiB); 0 for a short
/// segment. Where a probe finds no line head that reads (a longer line, an older field order),
/// the search stops at the last line it knows is before `from`. A settled attach reads the log
/// forward from its view's `lastSeq`, near the log's end: from the start of the segment that
/// holds it, that read cost the whole segment being written, up to 8 MiB, on every open (the
/// size ladder's 100 MB chat attached in 5.5 ms where its 1 MB and 1 GB ones took 3 ms).
#[cfg(any(test, feature = "test-support"))]
pub fn start_of_seq<F: Read + std::io::Seek + ?Sized>(file: &mut F, from: u64) -> Result<u64> {
    start_of_seq_between(file, from, 0, u64::MAX)
}

/// [`start_of_seq`] restricted to `[range_lo, range_hi]` (e.g., narrowed by the turn-offset index).
#[cfg(any(test, feature = "test-support"))]
pub fn start_of_seq_between<F: Read + std::io::Seek + ?Sized>(
    file: &mut F,
    from: u64,
    range_lo: u64,
    range_hi: u64,
) -> Result<u64> {
    start_of_seq_between_at(&mut SeekReadAt(file), from, range_lo, range_hi)
}

pub(super) fn start_of_seq_at<F: LogReadAt + ?Sized>(file: &mut F, from: u64) -> Result<u64> {
    start_of_seq_between_at(file, from, 0, u64::MAX)
}

pub(super) fn start_of_seq_between_at<F: LogReadAt + ?Sized>(
    file: &mut F,
    from: u64,
    range_lo: u64,
    range_hi: u64,
) -> Result<u64> {
    const PROBE: usize = 16 * 1024;
    const LONGEST: usize = 1 << 20;
    // `{"seq":` and 19 digits and a comma.
    const HEAD: usize = 32;
    let len = file.byte_len()?;
    if from <= 1 {
        return Ok(0);
    }
    if range_lo == 0 && range_hi >= len && len <= FORWARD_SEEK_BYTES {
        return Ok(0);
    }
    let mut buf = Vec::with_capacity(PROBE);
    // The first line starting after `pos`: its offset and seq, None when none starts in
    // `LONGEST` bytes or the file ends first.
    let mut line_after = |pos: u64| -> Result<Option<(u64, Option<u64>)>> {
        buf.clear();
        let mut newline = None;
        while buf.len() < LONGEST {
            let at = buf.len();
            if newline.is_some_and(|nl: usize| at > nl.saturating_add(HEAD)) {
                break;
            }
            buf.resize(at.saturating_add(PROBE), 0);
            let read_off = pos.saturating_add(u64::try_from(at).unwrap_or(u64::MAX));
            let n = file.read_at_buf(read_off, buf.get_mut(at..).unwrap_or_default())?;
            buf.truncate(at.saturating_add(n));
            if n == 0 {
                break;
            }
            if newline.is_none() {
                newline = buf
                    .get(at..)
                    .and_then(|b| memchr::memchr(b'\n', b))
                    .map(|i| at.saturating_add(i));
            }
        }
        let Some(start) = newline.map(|nl| nl.saturating_add(1)).filter(|start| *start < buf.len())
        else {
            return Ok(None);
        };
        Ok(Some((
            pos.saturating_add(u64::try_from(start).unwrap_or(u64::MAX)),
            buf.get(start..).and_then(record_seq),
        )))
    };
    // `lo`: a line start whose record is before `from` (or the file's start); `hi`: an offset
    // past which the first line holds `from` or later.
    let hi0 = range_hi.min(len);
    let lo0 = range_lo.min(hi0);
    let (mut lo, mut hi) = (lo0, hi0);
    while hi.saturating_sub(lo) > PROBE as u64 {
        let mid = lo.saturating_add(hi.saturating_sub(lo) >> 1);
        match line_after(mid)? {
            Some((start, Some(seq))) if seq < from && start < hi => lo = start,
            Some((_, Some(_))) => hi = mid,
            _ => break,
        }
    }
    Ok(lo)
}

/// Visits `path`'s lines newest first, reading 64 KiB blocks from the end, until `visit`
/// returns false: a tail costs its own bytes, not the segment's.
pub fn for_each_line_rev(path: &Path, visit: &mut dyn FnMut(&[u8]) -> bool) -> Result<()> {
    // A cold segment reads back through its archive (`store/cold_segments.rs`).
    for_each_line_rev_from_at(&mut super::cold_segments::open_segment(path)?, u64::MAX, visit)
}

/// `for_each_line_rev` over the bytes of `file` from offset `start` (a line start) to `end`.
pub fn for_each_line_rev_between<F: Read + std::io::Seek + ?Sized>(
    file: &mut F,
    start: u64,
    end: u64,
    visit: &mut dyn FnMut(&[u8]) -> bool,
) -> Result<()> {
    for_each_line_rev_between_at(&mut SeekReadAt(file), start, end, visit)
}

pub(super) fn for_each_line_rev_from_at<F: LogReadAt + ?Sized>(
    file: &mut F,
    end: u64,
    visit: &mut dyn FnMut(&[u8]) -> bool,
) -> Result<()> {
    for_each_line_rev_between_at(file, 0, end, visit)
}

pub(super) fn for_each_line_rev_between_at<F: LogReadAt + ?Sized>(
    file: &mut F,
    start: u64,
    end: u64,
    visit: &mut dyn FnMut(&[u8]) -> bool,
) -> Result<()> {
    const BLOCK: u64 = 64 * 1024;
    let floor = start;
    let mut end = file.byte_len()?.min(end);
    if end <= floor {
        return Ok(());
    }
    // Reuse one block buffer, one flat carry buffer (segments stored newest-first with lengths),
    // and one assembled-line buffer so scanning multi-megabyte logs makes zero per-block or
    // per-straddling-line allocations while staying O(line_len) for multi-block lines.
    let block_cap = usize::try_from(end.saturating_sub(floor).min(BLOCK)).unwrap_or(64 * 1024);
    let mut block = vec![0u8; block_cap];
    let mut carry_buf: Vec<u8> = Vec::new();
    let mut carry_lens: Vec<usize> = Vec::new();
    let mut line_buf: Vec<u8> = Vec::new();
    let join_into =
        |head: &[u8], carry_buf: &mut Vec<u8>, carry_lens: &mut Vec<usize>, out: &mut Vec<u8>| {
            out.clear();
            out.reserve(head.len().saturating_add(carry_buf.len()));
            out.extend_from_slice(head);
            let mut pos = carry_buf.len();
            for &piece_len in carry_lens.iter().rev() {
                let end_pos = pos;
                pos = pos.saturating_sub(piece_len);
                if let Some(piece) = carry_buf.get(pos..end_pos) {
                    out.extend_from_slice(piece);
                }
            }
            carry_buf.clear();
            carry_lens.clear();
        };
    while end > floor {
        let start = end.saturating_sub(BLOCK).max(floor);
        let chunk_len = usize::try_from(end.saturating_sub(start)).unwrap_or(0);
        let Some(slice) = block.get_mut(..chunk_len) else {
            break;
        };
        let n = file.read_at_buf(start, slice)?;
        if n < chunk_len {
            return Err(std::io::Error::new(
                std::io::ErrorKind::UnexpectedEof,
                "failed to fill whole buffer",
            )
            .into());
        }
        let mut cut = chunk_len;
        while let Some(newline) = slice.get(..cut).and_then(|prefix| memchr::memrchr(b'\n', prefix))
        {
            let head = slice.get(newline.saturating_add(1)..cut).unwrap_or_default();
            let line = if carry_lens.is_empty() {
                head
            } else {
                join_into(head, &mut carry_buf, &mut carry_lens, &mut line_buf);
                line_buf.as_slice()
            };
            if !line.iter().all(u8::is_ascii_whitespace) && !visit(line) {
                return Ok(());
            }
            cut = newline;
        }
        if cut > 0
            && let Some(prefix) = slice.get(..cut)
        {
            carry_buf.extend_from_slice(prefix);
            carry_lens.push(cut);
        }
        end = start;
    }
    if !carry_lens.is_empty() {
        join_into(&[], &mut carry_buf, &mut carry_lens, &mut line_buf);
        if !line_buf.iter().all(u8::is_ascii_whitespace) {
            visit(&line_buf);
        }
    }
    Ok(())
}

pub fn first_seq(path: &Path) -> Result<Option<u64>> {
    let mut file = super::cold_segments::open_segment(path)?;
    // A cold segment's index names it, nothing decoded (unless its first line had none).
    if let super::cold_segments::SegmentFile::Cold(cold) = &file
        && let Some(seq) = cold.first_seq()
    {
        return Ok(Some(seq));
    }
    // Fast path: 99.9%+ of segments start with a canonical `{"seq":N,...}` line; avoid an 8 KiB
    // `BufReader` + `Vec` allocation by reading the first 64 bytes onto the stack.
    let mut head = [0u8; 64];
    let n = file.read(&mut head)?;
    if n == 0 {
        return Ok(None);
    }
    if let Some(seq) = head.get(..n).and_then(record_seq) {
        return Ok(Some(seq));
    }
    std::io::Seek::seek(&mut file, std::io::SeekFrom::Start(0))?;
    let mut reader = BufReader::new(file);
    let mut line = Vec::new();
    loop {
        line.clear();
        if reader.read_until(b'\n', &mut line)? == 0 {
            return Ok(None);
        }
        // The header alone when the line has the daemon's field order; else a parse.
        if let Some(seq) = record_seq(&line) {
            return Ok(Some(seq));
        }
        if let Ok(rec) = serde_json::from_slice::<EventRecord>(&line) {
            return Ok(Some(rec.seq));
        }
    }
}

#[cfg(test)]
#[path = "log_line_tests.rs"]
mod tests;
