//! A chat's log as bytes, by seq: what v2's raw source reads (`hub/v1_source.rs`; the design
//! doc's "Files, per chat"). A line's place is its `seq`, and a read gives whole lines as they
//! were written, never parsed, at most [`CHUNK_BYTES`] of them (or one line when a line is
//! larger), with whether no whole line was left after them.
//!
//! - **A read that follows the one before costs its chunk.** The reader keeps [`LogMarks`]: where
//!   its last chunk ended and where the first line of its last read began, each a seq, a segment
//!   and a byte offset. A read at a mark's seq starts at its offset; a read at a later seq in the
//!   mark's segment goes on from it, lines skipped unparsed. The bytes of a line the last chunk
//!   had no room for wait with its end mark, so the next read takes them from memory, not the
//!   file. Any other read (the first after a
//!   start, a body read back) finds the segment that holds the seq by halves, reading the first
//!   bytes of a segment at each step, and scans that one from its start, its lines skipped
//!   unparsed: at most one segment, 8 MiB. So a catch-up reads each byte of the log about once,
//!   never a segment per chunk.
//! - **The directory is listed once**, and the listing kept with the marks ([`LogMarks`]): a
//!   read lists again only when the count moved, a file of the listing is gone, or the next
//!   segment's name is there at the end of a full last one.
//! - **The stamp is a count**, one `u64` per chat in [`STAMP`] beside its `events/` (absent reads
//!   0). Every change that makes a line already written read differently, or gives its seq to
//!   another line, bumps it, under the writers' lock, once before its first rename and once
//!   after its last: a compaction, the cut a journal restore makes, and the finish of a cut a
//!   crash left halfway (`store/compact.rs`), and a fork's history written into its own log
//!   (`store/fork_view.rs`). A cold archive and its rehydrate keep every byte and do not bump it.
//!   The write is not synced: a power loss is another boot, which the book takes as a changed
//!   stamp by itself. The store keeps each count it read in memory, so reading one is a lookup
//!   under the writers' lock, never a file read, and a count is never read inside a change.
//! - **A mark is good for the count it was taken under** and the segment file it was taken in:
//!   another count, or another file at the segment's name (a compaction's rename, a rehydrated
//!   cold archive), drops it.
//! - **No lock is held while a chunk is read.** A line being appended has no newline yet and is
//!   not there; a segment replaced meanwhile is read whole from the file that was opened. The
//!   reader reads the count before and after the chunk (`hub/v1_source.rs`): two equal counts
//!   mean no line of it changed.

use super::*;
use acpmux_core::chat::source::CHUNK_BYTES;

/// The chat's count of changes to lines already written, beside `events/` (so a cold archive,
/// which moves `events/`, leaves it as it is).
pub const STAMP: &str = "log-stamp";

/// How many first bytes of a segment are read to learn its first seq: `{"seq":N,` fits.
const HEAD: usize = 32;

/// Where a read of a chat's log was: every line before `offset` in segment `segment` of chat
/// `log`'s events has a seq under `seq` or is one a read drops, as the segment was under count
/// `stamp` and in file `file`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LogMark {
    log: String,
    seq: u64,
    segment: u32,
    offset: u64,
    file: u64,
    stamp: u64,
}

/// A reader's marks ([module docs](self)): where its last chunk ended, with the bytes read
/// there that no whole line held yet, and where the first line of its last read began.
#[derive(Clone, Debug, Default)]
pub struct LogMarks {
    pub end: Option<LogMark>,
    pub found: Option<LogMark>,
    /// Bytes at `end`'s offset, read and not yet a whole line: less than one chunk.
    carry: Vec<u8>,
    /// The events directory as a read last listed it ([`Listing`]).
    listing: Option<Listing>,
    /// Segment heads opened to learn a segment's first seq, over this reader's life.
    pub heads: u64,
    /// Listings of the events directory, over this reader's life.
    pub lists: u64,
}

/// A chat's segments as one listing found them, under count `stamp`. The next read uses it
/// again. It lists again when the count moved, when a file of it is gone (a cold archive
/// moved `events/`), and when a read reaches the end of its last segment once that one is
/// full: the store starts a new segment only after one is full (`LocalStore::append`), so a
/// read at the end of a segment that is not full has no segment after it to find.
#[derive(Clone, Debug)]
struct Listing {
    log: String,
    stamp: u64,
    segments: SegmentList,
}

impl LogMarks {
    pub fn clear(&mut self) {
        self.end = None;
        self.found = None;
        self.carry = Vec::new();
        self.listing = None;
    }

    /// The end mark with its waiting bytes, taken out (a read away from it leaves them for the
    /// read after); [`Self::put_end`] puts them back.
    pub fn take_end(&mut self) -> (Option<LogMark>, Vec<u8>) {
        (self.end.take(), std::mem::take(&mut self.carry))
    }

    pub fn put_end(&mut self, (end, carry): (Option<LogMark>, Vec<u8>)) {
        self.end = end;
        self.carry = carry;
    }

    /// The seq the last chunk ended at.
    pub fn end_seq(&self) -> Option<u64> {
        self.end.as_ref().map(|mark| mark.seq)
    }

    /// How many bytes wait with the end mark.
    pub fn waiting(&self) -> usize {
        self.carry.len()
    }

    /// How many marks are held, for tests.
    pub fn held(&self) -> usize {
        usize::from(self.end.is_some()).saturating_add(usize::from(self.found.is_some()))
    }

    /// The marks taken under `stamp`; the rest are dropped.
    fn keep_stamp(&mut self, stamp: u64) {
        for mark in [&mut self.end, &mut self.found] {
            if mark.as_ref().is_some_and(|m| m.stamp != stamp) {
                *mark = None;
            }
        }
        if self.end.is_none() {
            self.carry = Vec::new();
        }
    }
}

/// Which lines of the log a read gives: those with `seq <= through` (a fork's view of its chat
/// ends at the seq it was forked through), of `kinds` when named.
#[derive(Clone, Copy)]
pub struct LogFilter<'a> {
    pub through: u64,
    pub kinds: Option<&'a [&'a str]>,
}

impl LogFilter<'_> {
    pub const ALL: LogFilter<'static> = LogFilter { through: u64::MAX, kinds: None };

    fn keeps_with_kind(&self, line: &[u8], pre_kind: Option<&[u8]>) -> bool {
        self.kinds.is_none_or(|kinds| {
            pre_kind.or_else(|| record_kind(line)).map_or_else(
                || {
                    super::log_line::parse_record(line)
                        .ok()
                        .is_some_and(|record| kinds.iter().any(|kind| kind == &record.kind))
                },
                |kind| kinds.iter().any(|k| k.as_bytes() == kind),
            )
        })
    }
}

/// What a read gave besides its lines.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct LogChunk {
    /// The place after its last line: that line's seq + 1, or the seq read from when it holds
    /// none.
    pub next: u64,
    /// No whole line was left after it at this read (a line still being written is not there).
    pub at_end: bool,
    /// Bytes this read took from the log's files.
    pub read: u64,
}

/// What a read of part of one line gave besides its bytes ([`Store::read_log_part`]).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct LogPart {
    /// The line ends where the bytes end.
    pub ends: bool,
    /// Bytes this read took from the log's files.
    pub read: u64,
}

/// A segment file opened for a read, with the bytes taken from it counted.
struct Segment {
    index: u32,
    file: super::cold_segments::SegmentFile,
    id: u64,
    read: u64,
}

impl Segment {
    fn open(index: u32, path: &Path) -> Result<Self> {
        let file = super::cold_segments::open_segment(path)?;
        let id = file_id(&file.metadata()?);
        Ok(Self { index, file, id, read: 0 })
    }

    fn read_at(&mut self, offset: u64, out: &mut [u8]) -> Result<usize> {
        let filled = self.file.read_at(offset, out)?;
        self.read = self.read.saturating_add(u64::try_from(filled).unwrap_or(u64::MAX));
        Ok(filled)
    }

    /// The seq of the segment's first line, from its first bytes alone (or a cold segment's
    /// chunk index without decoding); None when they do not say.
    fn first_seq(&mut self) -> Result<Option<u64>> {
        if let super::cold_segments::SegmentFile::Cold(cold) = &self.file
            && let Some(seq) = cold.first_seq()
        {
            return Ok(Some(seq));
        }
        let mut head = [0u8; HEAD];
        let n = self.read_at(0, &mut head)?;
        Ok(head.get(..n).and_then(record_seq))
    }
}

#[cfg(unix)]
fn file_id(meta: &std::fs::Metadata) -> u64 {
    use std::os::unix::fs::MetadataExt;
    meta.ino() ^ meta.dev().rotate_left(32)
}

#[cfg(not(unix))]
fn file_id(_meta: &std::fs::Metadata) -> u64 {
    0
}

/// A log line's seq, read from its canonical prefix or by parsing an older layout; None for a
/// blank line or one whose seq does not read (no read gives such a line).
pub fn line_seq(line: &[u8]) -> Option<u64> {
    if line.iter().all(u8::is_ascii_whitespace) {
        None
    } else {
        record_seq(line)
            .or_else(|| super::log_line::parse_record(line).ok().map(|record| record.seq))
    }
}

/// Most chat log stamps kept in `Writers::stamps` (matching `segment_table::MAX_CHATS`).
const MAX_STAMPS: usize = 16_384;

fn cache_stamp(writers: &mut Writers, id: &str, count: u64) {
    if !writers.stamps.contains_key(id) && writers.stamps.len() >= MAX_STAMPS {
        let open = &writers.open;
        writers.stamps.retain(|chat, _| open.contains_key(chat));
    }
    writers.stamps.insert(id.to_owned(), count);
}

impl LocalStore {
    /// Drops chat `id`'s cached log stamp when evicted or deleted.
    pub fn forget_stamp(&self, id: &str) {
        self.lock_writers().stamps.remove(id);
    }

    /// Drops chat `id`'s read-through log/segment caches when evicted or deleted.
    pub fn forget_log_caches(&self, id: &str) {
        self.kind_heads.forget(id);
        self.kind_index_checks.forget(id);
        self.kind_lines.forget(id);
        self.turn_index.forget(id);
        self.segment_starts.forget(id);
        self.segment_kinds.forget(id);
        self.segment_table.forget(id);
        write_if_changed::forget_session_dir(&self.dir(id));
    }

    /// `Store::log_stamp`.
    pub fn read_stamp(&self, id: &str) -> Result<u64> {
        let mut writers = self.lock_writers();
        self.stamp_locked(id, &mut writers)
    }

    /// The count of chat `id`, under the writers' lock: from memory once read.
    pub(super) fn stamp_locked(&self, id: &str, writers: &mut Writers) -> Result<u64> {
        if let Some(count) = writers.stamps.get(id) {
            return Ok(*count);
        }
        let count = match std::fs::read(self.dir(id).join(STAMP)) {
            Ok(text) => std::str::from_utf8(&text)
                .ok()
                .and_then(|text| text.trim().parse::<u64>().ok())
                .with_context(|| format!("chat {id}: its log's count does not read"))?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => 0,
            Err(e) => return Err(e).with_context(|| format!("read chat {id}'s log count")),
        };
        cache_stamp(writers, id, count);
        Ok(count)
    }

    /// Adds `by` to chat `id`'s count, under the writers' lock. Synced atomically so
    /// `log-stamp` stays durable across system reboots and checkpoints keyed on it do not
    /// invalidate on every boot.
    pub(super) fn bump_stamp_locked(&self, id: &str, writers: &mut Writers, by: u64) -> Result<()> {
        let count = self.stamp_locked(id, writers)?.saturating_add(by);
        crate::config::private_state_dir(&self.dir(id))?;
        crate::config::write_atomic(&self.dir(id).join(STAMP), count.to_string().as_bytes())?;
        cache_stamp(writers, id, count);
        Ok(())
    }

    /// `StoreOps::bump_log_stamp`.
    pub fn bump_stamp(&self, id: &str, by: u64) -> Result<()> {
        let mut writers = self.lock_writers();
        self.bump_stamp_locked(id, &mut writers, by)
    }

    /// `Store::read_log`: the lines of chat `id` from seq `from` that `filter` keeps, into
    /// `out`, read under count `stamp` with `marks`. No lock is held.
    pub fn read_log_bytes(
        &self,
        id: &str,
        from: u64,
        filter: LogFilter<'_>,
        stamp: u64,
        marks: &mut LogMarks,
        out: &mut Vec<u8>,
    ) -> Result<LogChunk> {
        let kept = marks.listing.as_ref().is_some_and(|l| l.log == id && l.stamp == stamp);
        match self.read_listed(id, from, filter, stamp, marks, out) {
            // A kept listing names a file a cold archive moved away: list again, read again.
            Err(error) if kept && is_not_found(&error) => {
                marks.clear();
                self.read_listed(id, from, filter, stamp, marks, out)
            }
            result => result,
        }
    }

    /// `Store::read_log_part`: at most `max` bytes of chat `id`'s line at seq `seq`, from `offset`
    /// in it, into `out`; and whether the line ends there. The line is found as a read at `seq`
    /// finds it (a mark, else the segments' first seqs and a scan of one), and only the part is
    /// read: none of it is held but `max` bytes. The found mark is left at the line, so the next
    /// part of it starts there.
    #[allow(clippy::too_many_arguments)]
    pub fn read_log_part_bytes(
        &self,
        id: &str,
        seq: u64,
        offset: u64,
        max: usize,
        stamp: u64,
        marks: &mut LogMarks,
        out: &mut Vec<u8>,
    ) -> Result<LogPart> {
        out.clear();
        marks.keep_stamp(stamp);
        let mut part = LogPart::default();
        let mut found = None;
        // A kept listing may predate the line's segment, or name a file a cold archive moved:
        // list again, once.
        for fresh in [false, true] {
            if fresh {
                marks.listing = None;
            }
            let listing = self.listing(id, stamp, marks)?;
            let at = self.line_start(id, seq, stamp, &listing.segments, marks, &mut part.read);
            marks.listing = Some(listing);
            match at {
                Ok(Some(at)) => {
                    found = Some(at);
                    break;
                }
                Ok(None) => {}
                Err(error) if !fresh && is_not_found(&error) => {}
                Err(error) => return Err(error),
            }
        }
        let Some((mut segment, start)) = found else {
            anyhow::bail!("chat {id} holds no line at seq {seq}");
        };
        if self.session_has_blobs(id) {
            let mut raw = Vec::new();
            let mut pos = start;
            let mut chunk_buf = [0u8; 4096];
            loop {
                let n = segment.read_at(pos, &mut chunk_buf)?;
                if n == 0 {
                    break;
                }
                let slice = chunk_buf.get(..n).unwrap_or_default();
                if let Some(nl) = memchr::memchr(b'\n', slice) {
                    raw.extend_from_slice(slice.get(..nl).unwrap_or_default());
                    break;
                }
                raw.extend_from_slice(slice);
                pos = pos.saturating_add(n as u64);
                // If no blob marker appears within the first 64 KiB and no newline yet, fall back
                // to the direct range read below.
                if raw.len() >= 64 * 1024 && !blob_offload::BLOB_MARKER.in_line(&raw) {
                    raw.clear();
                    break;
                }
            }
            if !raw.is_empty()
                && let Some(hydrated) = blob_offload::hydrate_line_bytes(&self.dir(id), &raw, None)?
            {
                let line_len = hydrated.len();
                let slice_start = usize::try_from(offset).unwrap_or(usize::MAX).min(line_len);
                let slice_end = slice_start.saturating_add(max).min(line_len);
                out.extend_from_slice(hydrated.get(slice_start..slice_end).unwrap_or_default());
                part.ends = slice_end == line_len;
                part.read = part.read.saturating_add(segment.read);
                marks.found = Some(LogMark {
                    log: id.to_owned(),
                    seq,
                    segment: segment.index,
                    offset: start,
                    file: segment.id,
                    stamp,
                });
                return Ok(part);
            }
        }
        let at = start.checked_add(offset).context("a part of a line past the log")?;
        out.reserve_exact(max);
        out.resize(max, 0);
        let n = segment.read_at(at, out)?;
        out.truncate(n);
        if let Some(newline) = memchr::memchr(b'\n', out) {
            out.truncate(newline);
            part.ends = true;
        }
        part.read = part.read.saturating_add(segment.read);
        marks.found = Some(LogMark {
            log: id.to_owned(),
            seq,
            segment: segment.index,
            offset: start,
            file: segment.id,
            stamp,
        });
        Ok(part)
    }

    /// The segment of chat `id`'s line at seq `seq` and the offset it starts at; None when the
    /// listing holds no such line. A read at a mark's seq starts at its offset, a later seq in
    /// its segment goes on from it, and any other is found by halves and a scan.
    fn line_start(
        &self,
        id: &str,
        seq: u64,
        stamp: u64,
        segments: &[(u32, PathBuf)],
        marks: &mut LogMarks,
        read: &mut u64,
    ) -> Result<Option<(Segment, u64)>> {
        let mut chunk = LogChunk::default();
        let mut heads = 0;
        let started = self.start(id, seq, stamp, segments, marks, &mut chunk, &mut heads);
        marks.heads = marks.heads.saturating_add(heads);
        *read = read.saturating_add(chunk.read);
        let Some((mut segment, mut offset, _)) = started? else { return Ok(None) };
        let mut scanned = false;
        loop {
            let mut head = [0u8; HEAD];
            let n = segment.read_at(offset, &mut head)?;
            match head.get(..n).and_then(record_seq) {
                Some(found) if found == seq => return Ok(Some((segment, offset))),
                // A mark before `seq` leaves the lines between: passed over by their first
                // bytes, once.
                Some(found) if found < seq && !scanned => {}
                None if n > 0 && !scanned => {}
                _ => {
                    *read = read.saturating_add(segment.read);
                    return Ok(None);
                }
            }
            offset = scan_to(&mut segment, offset, seq)?;
            scanned = true;
        }
    }

    /// The listing a read at `stamp` uses: the one kept with `marks` when it is this log's under
    /// this count, else a new one.
    fn listing(&self, id: &str, stamp: u64, marks: &mut LogMarks) -> Result<Listing> {
        match marks.listing.take() {
            Some(listing) if listing.log == id && listing.stamp == stamp => Ok(listing),
            _ => {
                marks.lists = marks.lists.saturating_add(1);
                Ok(Listing { log: id.to_owned(), stamp, segments: self.segments(id)? })
            }
        }
    }

    fn read_listed(
        &self,
        id: &str,
        from: u64,
        filter: LogFilter<'_>,
        stamp: u64,
        marks: &mut LogMarks,
        out: &mut Vec<u8>,
    ) -> Result<LogChunk> {
        out.clear();
        marks.keep_stamp(stamp);
        let carry = std::mem::take(&mut marks.carry);
        let mut listing = self.listing(id, stamp, marks)?;
        let mut chunk = LogChunk { next: from, at_end: true, read: 0 };
        let mut heads = 0;
        let started = self.start(id, from, stamp, &listing.segments, marks, &mut chunk, &mut heads);
        marks.heads = marks.heads.saturating_add(heads);
        // No log: the listing is not kept, so the read after the first append finds its segment.
        let Some((mut segment, mut offset, at_end_mark)) = started? else { return Ok(chunk) };
        if at_end_mark {
            // The bytes the last chunk read at its end wait in the buffer, as if just read.
            out.reserve_exact(CHUNK_BYTES.max(carry.len()));
            out.extend_from_slice(&carry);
        }
        drop(carry);
        let mut position =
            listing.segments.binary_search_by_key(&segment.index, |(i, _)| *i).unwrap_or(0);
        // Listed again at most once a read, at the end of a full last segment.
        let mut relisted = false;
        let mut last: Option<u64> = None;
        // The read mark advances over every readable line, including lines the filter drops. A
        // filtered chunk can otherwise return its input `from` and make a scanner stop while the
        // mark has already moved past skipped payloads. `LogChunk::next` remains the place after
        // the last emitted line for consumers that use it as an output receipt.
        let mut read_last: Option<u64> = None;
        // The first kept line: its segment, offset and segment file.
        let mut first: Option<(u32, u64, u64)> = None;
        // Whole kept lines are `out[..kept]`; bytes read after them and not yet split wait in
        // `out[kept..]`, and start at `offset` in the segment.
        let mut kept = 0usize;
        // The bytes after the last line passed, at `offset`, when the read stops with them in
        // the buffer: they wait with the end mark.
        let mut tail = 0..0;
        let session_dir = self.dir(id);
        let mut blob_cache = blob_offload::BlobReadCache::default();
        'read: loop {
            let waiting = out.len().saturating_sub(kept);
            // The chunk's room, or a chunk more while no line is kept (one line may be larger
            // than a chunk, and lines before `from` are passed over).
            let want = match (kept, waiting) {
                // A line larger than a chunk: the buffer doubles, never past what is left of
                // the segment, so a line of n chunks costs O(n) copying and not O(n²).
                (0, waiting) if waiting >= CHUNK_BYTES => {
                    let read_end =
                        offset.saturating_add(u64::try_from(waiting).unwrap_or(u64::MAX));
                    let left = segment.file.len()?.saturating_sub(read_end);
                    waiting.min(usize::try_from(left).unwrap_or(usize::MAX)).max(1)
                }
                (kept, waiting) => CHUNK_BYTES.saturating_sub(kept.saturating_add(waiting)),
            };
            if want == 0 {
                chunk.at_end = false;
                tail = kept..out.len();
                break;
            }
            let start = out.len();
            // Exactly: the buffer is one chunk, or one line when a line is larger.
            out.reserve_exact(want);
            out.resize(start.saturating_add(want), 0);
            let read_off = offset.saturating_add(u64::try_from(waiting).unwrap_or(u64::MAX));
            let n = segment.read_at(read_off, out.get_mut(start..).unwrap_or_default())?;
            out.truncate(start.saturating_add(n));
            let mut at = kept;
            while let Some(newline) = out.get(at..).and_then(|rest| memchr::memchr(b'\n', rest)) {
                let end = at.saturating_add(newline).saturating_add(1);
                let line = out.get(at..end).unwrap_or_default();
                let (seq, canonical_kind) = match super::log_line::parse_canonical_prefix(line) {
                    Some((seq, _, _, kind)) => (Some(seq), Some(kind)),
                    None => (line_seq(line), None),
                };
                if seq.is_some_and(|seq| seq > filter.through) {
                    // The view ends here: nothing after it is this reader's.
                    chunk.at_end = true;
                    break 'read;
                }
                let keep = seq.is_some_and(|seq| {
                    seq >= from
                        && last.is_none_or(|last| seq > last)
                        && filter.keeps_with_kind(line, canonical_kind)
                });
                let length = end.saturating_sub(at);
                let hydrated = if keep && blob_offload::BLOB_MARKER.in_line(line) {
                    blob_offload::hydrate_line_bytes(&session_dir, line, Some(&mut blob_cache))?
                        .map(|mut bytes| {
                            bytes.push(b'\n');
                            bytes
                        })
                } else {
                    None
                };
                let emit_len = hydrated.as_ref().map_or(length, Vec::len);
                if keep && kept > 0 && kept.saturating_add(emit_len) > CHUNK_BYTES {
                    chunk.at_end = false;
                    tail = at..out.len();
                    break 'read;
                }
                if let Some(seq) = seq {
                    read_last = Some(seq);
                }
                if keep {
                    first.get_or_insert((segment.index, offset, segment.id));
                    if let Some(hydrated_bytes) = hydrated {
                        let rem_len = out.len().saturating_sub(end);
                        let new_end = kept.saturating_add(hydrated_bytes.len());
                        let total = new_end.saturating_add(rem_len);
                        if total > out.len() {
                            out.resize(total, 0);
                        }
                        out.copy_within(end..end.saturating_add(rem_len), new_end);
                        if let Some(dst) = out.get_mut(kept..new_end) {
                            dst.copy_from_slice(&hydrated_bytes);
                        }
                        out.truncate(total);
                        kept = new_end;
                        last = seq;
                        offset = offset.saturating_add(u64::try_from(length).unwrap_or(u64::MAX));
                        at = new_end;
                        continue;
                    }
                    if at != kept {
                        out.copy_within(at..end, kept);
                    }
                    kept = kept.saturating_add(length);
                    last = seq;
                }
                offset = offset.saturating_add(u64::try_from(length).unwrap_or(u64::MAX));
                at = end;
            }
            // What follows the last newline is part of a line.
            let rem = out.len().saturating_sub(at);
            if at != kept {
                out.copy_within(at.., kept);
            }
            out.truncate(kept.saturating_add(rem));
            if n == want {
                if kept > 0 && out.len() > kept {
                    // A line the chunk has no room left for: it starts the next read.
                    chunk.at_end = false;
                    tail = kept..out.len();
                    break;
                }
                continue;
            }
            // The segment's end. A line with no newline there is being written (the last
            // segment) or was torn (a closed one, whose writer has moved on): no line either way.
            chunk.read = chunk.read.saturating_add(std::mem::take(&mut segment.read));
            let length = offset
                .saturating_add(u64::try_from(out.len().saturating_sub(kept)).unwrap_or(u64::MAX));
            out.truncate(kept);
            let is_last = position.saturating_add(1) == listing.segments.len();
            // A full last segment, or a fork's history (`000000`, never appended to): the store
            // may have started the next one since the listing. The next one's name is its
            // index + 1, so one look at that name says, and the directory is listed only when
            // it is there.
            let full = length >= self.segment_bytes || segment.index == 0;
            if is_last
                && !relisted
                && full
                && crate::home_fs::try_exists_nofollow(
                    self.dir(id)
                        .join("events")
                        .join(format!("{:06}.ndjson", segment.index.saturating_add(1))),
                )?
            {
                relisted = true;
                marks.lists = marks.lists.saturating_add(1);
                listing.segments = self.segments(id)?;
                position = listing
                    .segments
                    .binary_search_by_key(&segment.index, |(i, _)| *i)
                    .unwrap_or(listing.segments.len());
            }
            let Some((index, path)) = listing.segments.get(position.saturating_add(1)) else {
                chunk.at_end = true;
                break;
            };
            position = position.saturating_add(1);
            segment = Segment::open(*index, path)?;
            offset = 0;
        }
        marks.listing = Some(listing);
        marks.carry = out.get(tail).map(<[u8]>::to_vec).unwrap_or_default();
        out.truncate(kept);
        if !marks.carry.is_empty() || out.capacity() > CHUNK_BYTES.max(kept) {
            // The chunk and the bytes waiting are one chunk's read between them, and a line
            // larger than a chunk keeps no more than its own length.
            out.shrink_to(kept);
        }
        chunk.read = chunk.read.saturating_add(segment.read);
        if let Some(last) = last.as_ref() {
            chunk.next = last.saturating_add(1);
        }
        let scan_next =
            read_last.or(last).map(|seq| seq.saturating_add(1)).unwrap_or(from).max(from);
        let mark = |seq: u64, index: u32, offset: u64, file: u64| LogMark {
            log: id.to_owned(),
            seq,
            segment: index,
            offset,
            file,
            stamp,
        };
        marks.end = Some(mark(scan_next, segment.index, offset, segment.id));
        if let (Some((index, offset, file)), Some(seq)) = (first, record_seq(out)) {
            marks.found = Some(mark(seq, index, offset, file));
        }
        Ok(chunk)
    }

    /// The segment and offset a read at `from` starts at, from a mark when one serves, else
    /// found by the segments' first seqs and a scan of the one that holds it, and whether that is
    /// the end mark's offset (where its waiting bytes start). None: no log.
    fn start(
        &self,
        id: &str,
        from: u64,
        stamp: u64,
        segments: &[(u32, PathBuf)],
        marks: &LogMarks,
        chunk: &mut LogChunk,
        heads: &mut u64,
    ) -> Result<Option<(Segment, u64, bool)>> {
        if segments.is_empty() {
            return Ok(None);
        }
        let usable = [&marks.end, &marks.found]
            .into_iter()
            .flatten()
            .filter(|m| m.log == id && m.stamp == stamp && m.seq <= from)
            .max_by_key(|m| m.seq);
        if let Some(mark) = usable
            && let Ok(position) = segments.binary_search_by_key(&mark.segment, |(i, _)| *i)
            && let Some((index, path)) = segments.get(position)
        {
            let segment = Segment::open(*index, path)?;
            if segment.id == mark.file {
                // A later seq goes on from the mark only while it is in the mark's segment: the
                // next segment's first seq says.
                let here = mark.seq == from
                    || match segments.get(position.saturating_add(1)) {
                        None => true,
                        Some((next, path)) => {
                            let mut next = Segment::open(*next, path)?;
                            let first = next.first_seq()?;
                            chunk.read = chunk.read.saturating_add(next.read);
                            *heads = heads.saturating_add(1);
                            first.is_none_or(|first| first > from)
                        }
                    };
                if here {
                    let at_end_mark = marks.end.as_ref() == Some(mark);
                    return Ok(Some((segment, mark.offset, at_end_mark)));
                }
            }
            chunk.read = chunk.read.saturating_add(segment.read);
        }
        // The last segment whose first seq is at or before `from` holds it (the first one holds
        // what comes before the second's), found by halves: a read at a checkpoint near the end
        // of a long log opens as few segment heads as one at the end of a short one. A head that
        // does not say its seq is passed over for the next that does, and holds nothing.
        let (mut low, mut high) = (0usize, segments.len());
        let mut cached_low: Option<(usize, Segment)> = None;
        while high.saturating_sub(low) > 1 {
            let middle = low.saturating_add(high.saturating_sub(low) >> 1);
            let mut probe = middle;
            let mut first = None;
            let mut opened: Option<Segment> = None;
            while probe < high {
                let Some((index, path)) = segments.get(probe) else { break };
                let mut segment = Segment::open(*index, path)?;
                first = segment.first_seq()?;
                chunk.read = chunk.read.saturating_add(std::mem::take(&mut segment.read));
                *heads = heads.saturating_add(1);
                if first.is_some() {
                    opened = Some(segment);
                    break;
                }
                probe = probe.saturating_add(1);
            }
            match first {
                Some(first) if first <= from => {
                    low = probe;
                    if let Some(seg) = opened {
                        cached_low = Some((probe, seg));
                    }
                }
                _ => high = middle,
            }
        }
        let mut segment = match cached_low {
            Some((pos, seg)) if pos == low => seg,
            _ => {
                let Some((index, path)) = segments.get(low) else { return Ok(None) };
                Segment::open(*index, path)?
            }
        };
        let offset = scan_to(&mut segment, 0, from)?;
        Ok(Some((segment, offset, false)))
    }
}

/// The offset of the first line in `segment` at or after `start` (a line's start) whose seq is
/// `from` or more, read from `start` with every line before it skipped unparsed (only its first
/// bytes are looked at; the line found is read no further than them): the segment's end when it
/// has none. A line with no seq is passed over.
fn scan_to(segment: &mut Segment, start: u64, from: u64) -> Result<u64> {
    let start = if start == 0
        && let super::cold_segments::SegmentFile::Cold(cold) = &segment.file
    {
        cold.chunk_start_for_seq(from)
    } else {
        start
    };
    // Read 64 KiB blocks directly via `segment.read_at` (`pread64` on Unix) so scanning uses
    // zero `lseek` syscalls and accounts read bytes in `segment.read` automatically.
    let mut raw_buf = vec![0u8; 64 * 1024];
    let mut read_pos = start;
    let mut offset = start;
    let mut head = Vec::with_capacity(HEAD);
    let mut slow: Option<Vec<u8>> = None;
    let mut length = 0u64;
    let mut buf_start = 0usize;
    let mut buf_end = 0usize;
    let found = 'outer: loop {
        if buf_start >= buf_end {
            let n = segment.read_at(read_pos, &mut raw_buf)?;
            if n == 0 {
                // A last line with no newline is not a line: the read goes on from its start.
                break offset;
            }
            read_pos = read_pos.saturating_add(u64::try_from(n).unwrap_or(u64::MAX));
            buf_start = 0;
            buf_end = n;
        }
        let buffer = raw_buf.get(buf_start..buf_end).unwrap_or_default();
        // Fast path: scan complete lines directly inside the 64 KiB block via SIMD `memchr`
        // with zero per-line copies into `head`.
        if head.is_empty() {
            let mut consumed = 0usize;
            while let Some(rest) = buffer.get(consumed..).filter(|s| !s.is_empty()) {
                if let Some(nl) = memchr::memchr(b'\n', rest) {
                    let line_len = nl.saturating_add(1);
                    let line = rest.get(..line_len).unwrap_or_default();
                    let seq = record_seq(line).or_else(|| line_seq(line));
                    if seq.is_some_and(|seq| seq >= from) {
                        break 'outer offset;
                    }
                    offset = offset.saturating_add(u64::try_from(line_len).unwrap_or(u64::MAX));
                    consumed = consumed.saturating_add(line_len);
                } else {
                    let head_take = rest.len().min(HEAD);
                    let partial_head = rest.get(..head_take).unwrap_or_default();
                    if record_seq(partial_head).is_some_and(|seq| seq >= from) {
                        break 'outer offset;
                    }
                    head.extend_from_slice(partial_head);
                    if head.len() == HEAD && record_seq(&head).is_none() {
                        slow = Some(rest.to_vec());
                    }
                    length = u64::try_from(rest.len()).unwrap_or(u64::MAX);
                    consumed = buffer.len();
                    break;
                }
            }
            buf_start = buf_start.saturating_add(consumed);
            continue;
        }

        // Boundary continuation: finish the single line that straddled the previous block.
        let newline = memchr::memchr(b'\n', buffer);
        let upto = newline.map_or(buffer.len(), |at| at.saturating_add(1));
        let head_before = head.len();
        let had_slow = slow.is_some();
        if head.len() < HEAD {
            let room = HEAD.saturating_sub(head.len());
            head.extend_from_slice(buffer.get(..upto.min(room)).unwrap_or_default());
            if head.len() == HEAD && record_seq(&head).is_none() {
                slow = Some(head.clone());
            }
        }
        if let Some(slow) = slow.as_mut() {
            let slice_start = if had_slow {
                0
            } else {
                let already = head_before.min(upto);
                let copied = (HEAD.saturating_sub(head_before)).min(upto.saturating_sub(already));
                already.saturating_add(copied)
            };
            slow.extend_from_slice(buffer.get(slice_start..upto).unwrap_or_default());
        }
        if record_seq(&head).is_some_and(|seq| seq >= from) {
            break offset;
        }
        let seq = if newline.is_some() {
            slow.as_deref().and_then(line_seq).or_else(|| line_seq(&head))
        } else {
            None
        };
        if seq.is_some_and(|seq| seq >= from) {
            break offset;
        }
        length = length.saturating_add(u64::try_from(upto).unwrap_or(u64::MAX));
        buf_start = buf_start.saturating_add(upto);
        if newline.is_some() {
            offset = offset.saturating_add(length);
            length = 0;
            head.clear();
            slow = None;
        }
    };
    Ok(found)
}

#[cfg(test)]
#[path = "log_bytes_tests.rs"]
pub mod tests;
