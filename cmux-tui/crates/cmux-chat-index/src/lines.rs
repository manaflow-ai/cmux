//! Bounded readers for append-only JSONL stores. Nothing here keeps line
//! content beyond the call; callers fold what they need into metadata.

use std::borrow::Cow;
use std::fs::File;
use std::io::{self, BufRead, BufReader, Read, Seek, SeekFrom};
use std::ops::ControlFlow;
use std::path::Path;

use serde_json::Value;

use crate::stamp::{FileStamp, FileState, Tally};

/// Head and tail window size, as Claude Code's own session picker reads.
pub(crate) const WINDOW: u64 = 64 * 1024;
/// Initial prefix read size for incremental appends: one `BufReader` buffer, covering both
/// `HeadPrint::MAX` (4 KiB) and typical JSONL header lines without over-reading large files.
const INCREMENTAL_PREFIX: u64 = 8 * 1024;
/// Buffer size for streaming JSONL line folds (8x fewer read syscalls than std's 8 KiB default,
/// and holds typical lines whole for the zero-copy fast path).
const READ_BUF_CAPACITY: usize = 64 * 1024;
/// Upper bound for a whole-file JSON parse (Gemini legacy, Amp threads).
pub(crate) const WHOLE_FILE_MAX: u64 = 8 * 1024 * 1024;
/// Upper bound for one first line (Codex `session_meta` carries instructions).
pub(crate) const FIRST_LINE_MAX: u64 = 4 * 1024 * 1024;

/// Complete lines of the first and last `WINDOW` bytes, parsed as JSON.
/// A small file is all head. Partial lines at the cut points are dropped.
#[cfg(test)]
pub(crate) struct HeadTail {
    pub head: Vec<Value>,
    pub tail: Vec<Value>,
}

#[cfg(test)]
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
/// raw head/tail window scanning, and line folding so a session read opens the file once
/// without eagerly materializing `serde_json::Value` DOM trees for every line.
pub(crate) struct OpenedSession {
    file: File,
    raw_head: Vec<u8>,
    raw_tail: Option<Vec<u8>>,
    whole_file: bool,
    has_window: bool,
}

impl OpenedSession {
    /// Opens `path` once and loads its raw head and tail windows (`WINDOW` bytes each, or the
    /// whole file when at most `2 * WINDOW` bytes).
    pub(crate) fn open_head_tail(path: &Path) -> io::Result<Self> {
        let mut file = File::open(path)?;
        let len = file.metadata()?.len();
        if len <= 2 * WINDOW {
            let cap = usize::try_from(len).unwrap_or(0);
            let mut raw_head = Vec::with_capacity(cap);
            // Read one byte past `2 * WINDOW` only to detect EOF without racing concurrent appends.
            (&mut file).take(2 * WINDOW + 1).read_to_end(&mut raw_head)?;
            let whole_file = (raw_head.len() as u64) <= 2 * WINDOW;
            return Ok(Self { file, raw_head, raw_tail: None, whole_file, has_window: true });
        }
        let win_len = usize::try_from(WINDOW).unwrap_or(65_536);
        let mut raw_head = vec![0; win_len];
        file.read_exact(&mut raw_head)?;
        file.seek(SeekFrom::Start(len.saturating_sub(WINDOW)))?;
        let mut tail = vec![0; win_len];
        file.read_exact(&mut tail)?;
        Ok(Self { file, raw_head, raw_tail: Some(tail), whole_file: false, has_window: true })
    }

    /// Opens `path` once and loads a bounded prefix (`WINDOW` bytes for a cold read, or
    /// `INCREMENTAL_PREFIX` when `incremental` is true so appended large files read minimal bytes).
    pub(crate) fn open_prefix(path: &Path, incremental: bool) -> io::Result<Self> {
        let mut file = File::open(path)?;
        let limit = if incremental { INCREMENTAL_PREFIX } else { WINDOW };
        let len = file.metadata()?.len();
        let cap = usize::try_from(len.min(limit)).unwrap_or(0);
        let mut raw_head = Vec::with_capacity(cap);
        (&mut file).take(limit.saturating_add(1)).read_to_end(&mut raw_head)?;
        let whole_file = (raw_head.len() as u64) <= limit;
        Ok(Self { file, raw_head, raw_tail: None, whole_file, has_window: false })
    }

    #[inline]
    pub(crate) fn is_whole_file(&self) -> bool {
        self.whole_file
    }

    #[inline]
    pub(crate) fn raw_head(&self) -> &[u8] {
        &self.raw_head
    }

    fn head_window_slice(&self) -> &[u8] {
        if self.raw_tail.is_some() {
            memchr::memrchr(b'\n', &self.raw_head)
                .and_then(|at| self.raw_head.get(..at))
                .unwrap_or_default()
        } else if self.whole_file {
            self.raw_head.as_slice()
        } else {
            let max_head = usize::try_from(2 * WINDOW).unwrap_or(usize::MAX);
            self.raw_head.get(..max_head).unwrap_or(self.raw_head.as_slice())
        }
    }

    fn tail_window_slice(&self) -> Option<&[u8]> {
        let tail = self.raw_tail.as_deref()?;
        Some(
            memchr::memchr(b'\n', tail)
                .and_then(|at| tail.get(at.saturating_add(1)..))
                .unwrap_or_default(),
        )
    }

    #[cfg(test)]
    pub(crate) fn window(&self) -> Option<HeadTail> {
        if !self.has_window {
            return None;
        }
        let head = parse_lines(self.head_window_slice(), false, false);
        let tail = self
            .tail_window_slice()
            .map(|slice| parse_lines(slice, false, false))
            .unwrap_or_default();
        Some(HeadTail { head, tail })
    }

    /// Calls `f` for each non-blank trimmed raw line in the head window until `Break`.
    pub(crate) fn for_each_head_line(&self, mut f: impl FnMut(&[u8]) -> ControlFlow<()>) {
        if !self.has_window {
            return;
        }
        let _ = for_each_raw_line(self.head_window_slice(), &mut f);
    }

    /// Calls `f` for each non-blank trimmed raw line in the head and tail windows.
    pub(crate) fn for_each_window_line(&self, mut f: impl FnMut(&[u8])) {
        if !self.has_window {
            return;
        }
        let _ = for_each_raw_line(self.head_window_slice(), |line| {
            f(line);
            ControlFlow::Continue(())
        });
        if let Some(tail) = self.tail_window_slice() {
            let _ = for_each_raw_line(tail, |line| {
                f(line);
                ControlFlow::Continue(())
            });
        }
    }

    /// Returns the first line's trimmed bytes without reopening `self.file` or building a DOM.
    pub(crate) fn first_line_bytes(&mut self) -> io::Result<Cow<'_, [u8]>> {
        if let Some(nl) = memchr::memchr(b'\n', &self.raw_head) {
            let line = self.raw_head.get(..nl).unwrap_or_default();
            return Ok(Cow::Borrowed(trim_padding(line)));
        }
        if self.whole_file {
            return Ok(Cow::Borrowed(trim_padding(&self.raw_head)));
        }
        self.file.seek(SeekFrom::Start(0))?;
        let mut line = Vec::new();
        BufReader::with_capacity(READ_BUF_CAPACITY, &mut self.file)
            .take(FIRST_LINE_MAX)
            .read_until(b'\n', &mut line)?;
        let trimmed = trim_padding(&line);
        if trimmed.len() == line.len() {
            Ok(Cow::Owned(line))
        } else {
            Ok(Cow::Owned(trimmed.to_vec()))
        }
    }

    /// Parses the first line as a `serde_json::Value` without reopening `self.file`.
    #[cfg(test)]
    pub(crate) fn first_record(&mut self) -> io::Result<Option<Value>> {
        let line = self.first_line_bytes()?;
        Ok(serde_json::from_slice(&line).ok())
    }

    pub(crate) fn resume_point(&self, prev: Option<&FileState>, stamp: &FileStamp) -> (u64, Tally) {
        FileState::resume_point_with_prefix(prev, stamp, &self.raw_head)
    }

    pub(crate) fn fold_from(&mut self, from: u64, mut fold: impl FnMut(&[u8])) -> io::Result<u64> {
        if self.whole_file {
            return Ok(fold_slice(&self.raw_head, from, fold));
        }
        let next = if usize::try_from(from).is_ok_and(|f| f < self.raw_head.len()) {
            fold_slice(&self.raw_head, from, &mut fold)
        } else {
            from
        };
        self.file.seek(SeekFrom::Start(next))?;
        fold_reader(BufReader::with_capacity(READ_BUF_CAPACITY, &mut self.file), next, fold)
    }

    pub(crate) fn folded_state(&self, stamp: FileStamp, offset: u64, tally: Tally) -> FileState {
        FileState::folded_with_prefix(&self.raw_head, stamp, offset, tally)
    }
}

fn for_each_raw_line(
    mut slice: &[u8],
    mut f: impl FnMut(&[u8]) -> ControlFlow<()>,
) -> ControlFlow<()> {
    loop {
        let (line, rest) = match memchr::memchr(b'\n', slice) {
            Some(at) => (
                slice.get(..at).unwrap_or_default(),
                Some(slice.get(at.saturating_add(1)..).unwrap_or_default()),
            ),
            None => (slice, None),
        };
        let trimmed = trim_padding(line);
        if !trimmed.is_empty() && !trimmed.iter().all(u8::is_ascii_whitespace) {
            f(trimmed)?;
        }
        match rest {
            Some(r) => slice = r,
            None => return ControlFlow::Continue(()),
        }
    }
}

pub(crate) fn fold_slice(bytes: &[u8], from: u64, mut fold: impl FnMut(&[u8])) -> u64 {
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

#[cfg(test)]
fn parse_lines(bytes: &[u8], drop_first: bool, drop_last: bool) -> Vec<Value> {
    let mut slice = bytes;
    if drop_first {
        slice = memchr::memchr(b'\n', slice).and_then(|at| slice.get(at + 1..)).unwrap_or_default();
    }
    if drop_last {
        slice = memchr::memrchr(b'\n', slice).and_then(|at| slice.get(..at)).unwrap_or_default();
    }
    let mut out = Vec::new();
    let _ = for_each_raw_line(slice, |line| {
        if let Ok(val) = serde_json::from_slice(line) {
            out.push(val);
        }
        ControlFlow::Continue(())
    });
    out
}

/// Claude Code can leave NUL padding before a line (a crash during a
/// preallocated write); its own reader strips it, and so does this one.
#[inline]
pub(crate) fn trim_padding(line: &[u8]) -> &[u8] {
    if line.first().is_none_or(|&byte| byte != 0) {
        return line;
    }
    let mut start = 0usize;
    let (chunks, _) = line.as_chunks::<8>();
    for &chunk in chunks {
        if u64::from_ne_bytes(chunk) != 0 {
            break;
        }
        start = start.saturating_add(8);
    }
    while let Some(&0) = line.get(start) {
        start = start.saturating_add(1);
    }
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
    fold_reader(BufReader::with_capacity(READ_BUF_CAPACITY, file), from, fold)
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
    let mut reader =
        BufReader::with_capacity(READ_BUF_CAPACITY, file.take(len.saturating_sub(from)));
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
        let buf = reader.fill_buf()?;
        if buf.is_empty() {
            return Ok(offset);
        }
        // Fast zero-copy path: the entire line sits inside the reader buffer.
        if let Some(at) = memchr::memchr(b'\n', buf) {
            let used = at.saturating_add(1);
            if let Some(slice) = buf.get(..at)
                && (slice.len() as u64) <= FIRST_LINE_MAX
            {
                fold(trim_padding(slice));
            }
            reader.consume(used);
            offset = offset.saturating_add(used as u64);
            continue;
        }

        // Slow path: line spans multiple buffer fills.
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
            if !oversized && (line.len().saturating_add(take) as u64) <= FIRST_LINE_MAX {
                line.extend_from_slice(buf.get(..take).unwrap_or_default());
            } else {
                oversized = true;
                line.clear();
            }
            let used = take.saturating_add(usize::from(ends));
            reader.consume(used);
            consumed = consumed.saturating_add(used as u64);
            if ends {
                break;
            }
        }
        offset = offset.saturating_add(consumed);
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
    rest = rest.get(skip_ws(rest)..).unwrap_or_default();
    let Some(after) = rest.strip_prefix(b"[") else { return Ok(Vec::new()) };
    rest = after;
    let mut out = Vec::new();
    while out.len() < max_items {
        rest = rest.get(skip_ws(rest)..).unwrap_or_default();
        let mut stream = serde_json::Deserializer::from_slice(rest).into_iter::<Value>();
        let Some(Ok(value)) = stream.next() else { break };
        let used = stream.byte_offset();
        out.push(value);
        rest = rest.get(used..).unwrap_or_default();
        rest = rest.get(skip_ws(rest)..).unwrap_or_default();
        match rest.first() {
            Some(b',') => rest = rest.get(1..).unwrap_or_default(),
            _ => break,
        }
    }
    Ok(out)
}

/// True when `haystack` contains `needle` (byte search, no JSON parse).
#[cfg(test)]
pub(crate) fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    // One SIMD scan. The old `windows(n).any(==)` ran a memcmp at every byte offset: a whole core
    // on a startup rescan of big transcript lines (a coordinator Mac, 2026-12-07).
    memchr::memmem::find(haystack, needle).is_some()
}

#[cfg(test)]
#[path = "lines_tests.rs"]
mod tests;
