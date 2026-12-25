//! Bounded readers for append-only JSONL stores. Nothing here keeps line
//! content beyond the call; callers fold what they need into metadata.

use std::fs::File;
use std::io::{self, BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::Path;

use serde_json::Value;

use crate::stamp::{FileStamp, FileState, Tally};

/// Head and tail window size, as Claude Code's own session picker reads.
pub(crate) const WINDOW: u64 = 64 * 1024;
/// Initial prefix read size for incremental appends: one `BufReader` buffer, covering both
/// `HeadPrint::MAX` (4 KiB) and typical JSONL header lines without over-reading large files.
const INCREMENTAL_PREFIX: u64 = 8 * 1024;
/// Upper bound for a whole-file JSON parse (Gemini legacy, Amp threads).
pub(crate) const WHOLE_FILE_MAX: u64 = 8 * 1024 * 1024;
/// Upper bound for one first line (Codex `session_meta` carries instructions).
pub(crate) const FIRST_LINE_MAX: u64 = 4 * 1024 * 1024;

/// Complete lines of the first and last `WINDOW` bytes, parsed as JSON.
/// A small file is all head. Partial lines at the cut points are dropped.
pub(crate) struct HeadTail {
    pub head: Vec<Value>,
    pub tail: Vec<Value>,
}

impl HeadTail {
    /// Head records, then tail records.
    pub fn all(&self) -> impl Iterator<Item = &Value> {
        self.head.iter().chain(self.tail.iter())
    }
}

pub(crate) fn read_head_tail(path: &Path) -> io::Result<HeadTail> {
    let mut file = File::open(path)?;
    let len = file.metadata()?.len();
    if len <= 2 * WINDOW {
        let mut bytes = Vec::with_capacity(usize::try_from(len).unwrap_or(0));
        // The file can grow during the read: never past the window.
        (&mut file).take(2 * WINDOW).read_to_end(&mut bytes)?;
        return Ok(HeadTail { head: parse_lines(&bytes, false, false), tail: Vec::new() });
    }
    let mut head = vec![0; WINDOW as usize];
    file.read_exact(&mut head)?;
    file.seek(SeekFrom::Start(len - WINDOW))?;
    let mut tail = vec![0; WINDOW as usize];
    file.read_exact(&mut tail)?;
    Ok(HeadTail { head: parse_lines(&head, false, true), tail: parse_lines(&tail, true, false) })
}

/// One open JSONL session file shared across first-record parsing, head-print verification,
/// head/tail window extraction, and line folding so a session read opens the file once instead
/// of four or five times.
pub(crate) struct OpenedSession {
    file: File,
    raw_head: Vec<u8>,
    whole_file: bool,
    window: Option<HeadTail>,
}

impl OpenedSession {
    /// Opens `path` once and loads its head and tail windows (`WINDOW` bytes each, or the whole
    /// file when at most `2 * WINDOW` bytes).
    pub(crate) fn open_head_tail(path: &Path) -> io::Result<Self> {
        let mut file = File::open(path)?;
        let len = file.metadata()?.len();
        if len <= 2 * WINDOW {
            let cap = usize::try_from(len).unwrap_or(0);
            let mut raw_head = Vec::with_capacity(cap);
            // Read one byte past `2 * WINDOW` only to detect EOF without racing concurrent appends.
            (&mut file).take(2 * WINDOW + 1).read_to_end(&mut raw_head)?;
            let whole_file = (raw_head.len() as u64) <= 2 * WINDOW;
            let view = if whole_file {
                raw_head.as_slice()
            } else {
                raw_head.get(..(2 * WINDOW) as usize).unwrap_or(raw_head.as_slice())
            };
            let window = HeadTail { head: parse_lines(view, false, false), tail: Vec::new() };
            return Ok(Self { file, raw_head, whole_file, window: Some(window) });
        }
        let mut raw_head = vec![0; WINDOW as usize];
        file.read_exact(&mut raw_head)?;
        file.seek(SeekFrom::Start(len.saturating_sub(WINDOW)))?;
        let mut tail = vec![0; WINDOW as usize];
        file.read_exact(&mut tail)?;
        let window = HeadTail {
            head: parse_lines(&raw_head, false, true),
            tail: parse_lines(&tail, true, false),
        };
        Ok(Self { file, raw_head, whole_file: false, window: Some(window) })
    }

    /// Opens `path` once and loads a bounded prefix (`WINDOW` bytes for a cold read, or
    /// `INCREMENTAL_PREFIX` when `incremental` is true so appended large files read minimal bytes).
    pub(crate) fn open_prefix(path: &Path, incremental: bool) -> io::Result<Self> {
        let mut file = File::open(path)?;
        let limit = if incremental { INCREMENTAL_PREFIX } else { WINDOW };
        let len = file.metadata()?.len();
        let cap = usize::try_from(len.min(limit)).unwrap_or(0);
        let mut raw_head = Vec::with_capacity(cap);
        (&mut file).take(limit + 1).read_to_end(&mut raw_head)?;
        let whole_file = (raw_head.len() as u64) <= limit;
        Ok(Self { file, raw_head, whole_file, window: None })
    }

    pub(crate) fn window(&self) -> Option<&HeadTail> {
        self.window.as_ref()
    }

    /// Parses the first line without reopening `self.file`.
    pub(crate) fn first_record(&mut self) -> io::Result<Option<Value>> {
        if let Some(nl) = memchr::memchr(b'\n', &self.raw_head) {
            let line = self.raw_head.get(..nl).unwrap_or_default();
            return Ok(serde_json::from_slice(trim_padding(line)).ok());
        }
        if self.whole_file {
            return Ok(serde_json::from_slice(trim_padding(&self.raw_head)).ok());
        }
        self.file.seek(SeekFrom::Start(0))?;
        let mut line = Vec::new();
        BufReader::new(&mut self.file).take(FIRST_LINE_MAX).read_until(b'\n', &mut line)?;
        Ok(serde_json::from_slice(trim_padding(&line)).ok())
    }

    pub(crate) fn resume_point(&self, prev: Option<&FileState>, stamp: &FileStamp) -> (u64, Tally) {
        FileState::resume_point_with_prefix(prev, stamp, &self.raw_head)
    }

    pub(crate) fn fold_from(&mut self, from: u64, fold: impl FnMut(&[u8])) -> io::Result<u64> {
        if self.whole_file {
            return Ok(fold_slice(&self.raw_head, from, fold));
        }
        self.file.seek(SeekFrom::Start(from))?;
        fold_reader(BufReader::new(&mut self.file), from, fold)
    }

    pub(crate) fn folded_state(&self, stamp: FileStamp, offset: u64, tally: Tally) -> FileState {
        FileState::folded_with_prefix(&self.raw_head, stamp, offset, tally)
    }
}

fn fold_slice(bytes: &[u8], from: u64, mut fold: impl FnMut(&[u8])) -> u64 {
    let Ok(mut offset) = usize::try_from(from) else {
        return from;
    };
    if offset >= bytes.len() {
        return from;
    }
    while let Some(rest) = bytes.get(offset..) {
        let Some(nl) = memchr::memchr(b'\n', rest) else {
            break;
        };
        let line = rest.get(..nl).unwrap_or_default();
        offset = offset.saturating_add(nl).saturating_add(1);
        if (line.len() as u64) <= FIRST_LINE_MAX {
            fold(trim_padding(line));
        }
    }
    offset as u64
}

fn parse_lines(bytes: &[u8], drop_first: bool, drop_last: bool) -> Vec<Value> {
    let mut slice = bytes;
    if drop_first {
        slice = memchr::memchr(b'\n', slice).and_then(|at| slice.get(at + 1..)).unwrap_or_default();
    }
    if drop_last {
        slice = memchr::memrchr(b'\n', slice).and_then(|at| slice.get(..at)).unwrap_or_default();
    }
    slice
        .split(|byte| *byte == b'\n')
        .map(trim_padding)
        .filter(|line| !line.iter().all(u8::is_ascii_whitespace))
        .filter_map(|line| serde_json::from_slice(line).ok())
        .collect()
}

/// Claude Code can leave NUL padding before a line (a crash during a
/// preallocated write); its own reader strips it, and so does this one.
pub(crate) fn trim_padding(line: &[u8]) -> &[u8] {
    let start = line.iter().position(|byte| *byte != 0).unwrap_or(line.len());
    line.get(start..).unwrap_or_default()
}

/// The first line of a file, parsed, when it is at most `FIRST_LINE_MAX` bytes.
pub(crate) fn read_first_record(path: &Path) -> io::Result<Option<Value>> {
    let file = File::open(path)?;
    let mut line = Vec::new();
    BufReader::new(file).take(FIRST_LINE_MAX).read_until(b'\n', &mut line)?;
    Ok(serde_json::from_slice(trim_padding(&line)).ok())
}

/// Calls `fold` for each complete line from `from`, and returns the offset
/// after the last complete line. A trailing partial line is left for the
/// next read (the writer is still appending it). A line longer than
/// `FIRST_LINE_MAX` is skipped without being held in memory.
pub(crate) fn fold_lines(path: &Path, from: u64, fold: impl FnMut(&[u8])) -> io::Result<u64> {
    let mut file = File::open(path)?;
    file.seek(SeekFrom::Start(from))?;
    fold_reader(BufReader::new(file), from, fold)
}

/// Calls `fold` for each complete line of at most the newest `max` bytes the file holds when it
/// is opened: a bigger file is read from `max` bytes before its end, its first (partial) line
/// skipped, and what is appended while it is read is not read. So one read is bounded however
/// large the file is or however fast it grows. A whole read, not a resumable one: it gives no
/// offset to read on from (that is `fold_lines`).
pub(crate) fn fold_newest_lines(path: &Path, max: u64, fold: impl FnMut(&[u8])) -> io::Result<()> {
    let mut file = File::open(path)?;
    let len = file.metadata()?.len();
    // From the byte before the cut: when that byte ends a line, only it is skipped.
    let from = len.saturating_sub(max).saturating_sub(1);
    file.seek(SeekFrom::Start(from))?;
    let mut reader = BufReader::new(file.take(len.saturating_sub(from)));
    let mut offset = from;
    if from > 0 {
        // The line the cut falls in is not whole.
        let mut skipped = 0u64;
        loop {
            let buf = reader.fill_buf()?;
            if buf.is_empty() {
                return Ok(());
            }
            let (used, ends) = match memchr::memchr(b'\n', buf) {
                Some(at) => (at.saturating_add(1), true),
                None => (buf.len(), false),
            };
            reader.consume(used);
            skipped = skipped.saturating_add(used as u64);
            if ends {
                break;
            }
        }
        offset = offset.saturating_add(skipped);
    }
    fold_reader(reader, offset, fold).map(|_| ())
}

fn fold_reader(
    mut reader: impl BufRead,
    from: u64,
    mut fold: impl FnMut(&[u8]),
) -> io::Result<u64> {
    let mut offset = from;
    let mut line = Vec::new();
    loop {
        line.clear();
        let mut consumed = 0u64;
        let mut oversized = false;
        loop {
            let buf = reader.fill_buf()?;
            if buf.is_empty() {
                // End of file inside a line: leave it for the next read.
                return Ok(offset);
            }
            let (take, ends) = match memchr::memchr(b'\n', buf) {
                Some(at) => (at, true),
                None => (buf.len(), false),
            };
            if !oversized && (line.len() + take) as u64 <= FIRST_LINE_MAX {
                line.extend_from_slice(buf.get(..take).unwrap_or_default());
            } else {
                oversized = true;
                line.clear();
            }
            let used = take + usize::from(ends);
            reader.consume(used);
            consumed += used as u64;
            if ends {
                break;
            }
        }
        offset += consumed;
        if !oversized {
            fold(trim_padding(&line));
        }
    }
}

/// Whole file as JSON when it is at most `WHOLE_FILE_MAX` bytes.
pub(crate) fn read_whole_json(path: &Path) -> io::Result<Option<Value>> {
    let file = File::open(path)?;
    if file.metadata()?.len() > WHOLE_FILE_MAX {
        return Ok(None);
    }
    let mut bytes = Vec::new();
    BufReader::new(file).take(WHOLE_FILE_MAX + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > WHOLE_FILE_MAX {
        return Ok(None);
    }
    Ok(serde_json::from_slice(&bytes).ok())
}

/// The first `max_items` elements of a JSON array file, parsed from its
/// first `max_bytes` only (a large `[...]` file is never read whole).
pub(crate) fn read_array_head(
    path: &Path,
    max_bytes: u64,
    max_items: usize,
) -> io::Result<Vec<Value>> {
    let mut bytes = Vec::new();
    BufReader::new(File::open(path)?).take(max_bytes).read_to_end(&mut bytes)?;
    let mut rest = trim_padding(&bytes);
    let skip_ws =
        |slice: &[u8]| -> usize { slice.iter().take_while(|b| b.is_ascii_whitespace()).count() };
    rest = &rest[skip_ws(rest)..];
    let Some(after) = rest.strip_prefix(b"[") else { return Ok(Vec::new()) };
    rest = after;
    let mut out = Vec::new();
    while out.len() < max_items {
        rest = &rest[skip_ws(rest)..];
        let mut stream = serde_json::Deserializer::from_slice(rest).into_iter::<Value>();
        let Some(Ok(value)) = stream.next() else { break };
        let used = stream.byte_offset();
        out.push(value);
        rest = rest.get(used..).unwrap_or_default();
        rest = &rest[skip_ws(rest)..];
        match rest.first() {
            Some(b',') => rest = &rest[1..],
            _ => break,
        }
    }
    Ok(out)
}

/// True when `haystack` contains `needle` (byte search, no JSON parse).
pub(crate) fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    // One SIMD scan. The old `windows(n).any(==)` ran a memcmp at every byte offset: a whole core
    // on a startup rescan of big transcript lines (a coordinator Mac, 2026-12-07).
    memchr::memmem::find(haystack, needle).is_some()
}

#[cfg(test)]
#[path = "lines_tests.rs"]
mod tests;
