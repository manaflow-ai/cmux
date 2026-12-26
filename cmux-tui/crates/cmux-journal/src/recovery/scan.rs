//! Reading segments entry by entry, and the scans that find every LSN a damaged or quarantined
//! segment holds (steps 3 to 5 of `recovery.rs`).

use std::path::Path;

use super::{QUARANTINE_DIR, READ_CHUNK, io, len64, read_header, usize_of};
use crate::Lsn;
use crate::format::{
    self, Entry, MAX_PAYLOAD_LEN, RECORD_HEADER_LEN, RecordHeader, SEGMENT_HEADER_LEN,
};
use crate::journal::OpenError;
use crate::storage::{OpenMode, Storage, StorageFile};

/// One checked entry borrowing its contiguous `[header | payload]` bytes directly from `Reader`.
pub(super) struct CheckedRef<'a> {
    pub(super) kind: Entry,
    pub(super) lsn: Lsn,
    pub(super) record_kind: u16,
    pub(super) raw: &'a [u8],
}

/// Reads a segment in chunks, reusing its buffer without shrinking or re-zeroing.
pub(super) struct Reader<'a> {
    file: &'a dyn StorageFile,
    size: u64,
    buf: Vec<u8>,
    /// Number of valid bytes currently at the front of `buf`.
    valid: usize,
    /// The file offset of `buf`'s first byte.
    at: u64,
}

impl<'a> Reader<'a> {
    pub(super) fn new(file: &'a dyn StorageFile, size: u64) -> Self {
        Self { file, size, buf: Vec::new(), valid: 0, at: 0 }
    }

    /// `len` bytes at `offset`, or `None` when the file ends first.
    pub(super) fn bytes(&mut self, offset: u64, len: usize) -> Result<Option<&[u8]>, OpenError> {
        let Some(end) = offset.checked_add(len64(len)) else { return Ok(None) };
        if end > self.size {
            return Ok(None);
        }
        let buffered_end = self.at.saturating_add(len64(self.valid));
        if offset < self.at || end > buffered_end {
            let left = usize_of(self.size.saturating_sub(offset));
            let need = len.max(READ_CHUNK).min(left);
            if self.buf.len() < need {
                self.buf.resize(need, 0);
            }
            if let Some(dst) = self.buf.get_mut(..need) {
                self.file.read_at(offset, dst).map_err(io("read a segment"))?;
            }
            self.valid = need;
            self.at = offset;
        }
        let start = usize_of(offset.saturating_sub(self.at));
        Ok(self.buf.get(start..start.saturating_add(len)))
    }

    /// Decodes a header already residing in `self.buf` without touching `self.bytes`.
    fn peek_buffered_header(&self, offset: u64) -> Option<RecordHeader> {
        if offset < self.at {
            return None;
        }
        let start = usize_of(offset.saturating_sub(self.at));
        let slice = self.buf.get(start..self.valid)?.get(..RECORD_HEADER_LEN)?;
        let head: &[u8; RECORD_HEADER_LEN] = slice.try_into().ok()?;
        RecordHeader::decode_array(head)
    }

    /// The entry at `offset` when it checks out (checksum, flags and size), verified in a single
    /// contiguous CRC pass with zero header copy and a buffered fast path.
    pub(super) fn next_entry(&mut self, offset: u64) -> Result<Option<CheckedRef<'_>>, OpenError> {
        let header = match self.peek_buffered_header(offset) {
            Some(header) if header.len > MAX_PAYLOAD_LEN => return Ok(None),
            Some(header)
                if usize_of(offset.saturating_sub(self.at))
                    .saturating_add(RECORD_HEADER_LEN)
                    .saturating_add(header.len)
                    <= self.valid =>
            {
                header
            }
            _ => {
                let Some(head) = self.bytes(offset, RECORD_HEADER_LEN)? else { return Ok(None) };
                let Ok(head): Result<&[u8; RECORD_HEADER_LEN], _> = head.try_into() else {
                    return Ok(None);
                };
                let Some(header) = RecordHeader::decode_array(head) else { return Ok(None) };
                if header.len > MAX_PAYLOAD_LEN {
                    return Ok(None);
                }
                let total = RECORD_HEADER_LEN.saturating_add(header.len);
                if self.bytes(offset, total)?.is_none() {
                    return Ok(None);
                }
                header
            }
        };
        let start = usize_of(offset.saturating_sub(self.at));
        let total = RECORD_HEADER_LEN.saturating_add(header.len);
        let Some(raw) = self.buf.get(start..start.saturating_add(total)) else { return Ok(None) };
        let Ok(kind) = header.check_raw(raw) else { return Ok(None) };
        Ok(Some(CheckedRef { kind, lsn: header.lsn, record_kind: header.kind, raw }))
    }
}

/// What the bytes after a bad entry hold.
pub(super) struct Beyond {
    /// The highest LSN of an entry that checks out there (the base when none does).
    pub(super) max_lsn: Lsn,
    /// A sync marker checks out there: the bad entry was synced.
    pub(super) marker: bool,
}

/// Finds the first offset `>= start` in `chunk` (up to `chunk.len() - RECORD_HEADER_LEN`) whose
/// `(class_code, flags)` bytes at `offset + 18..offset + 20` could start a valid `Record` or
/// `Marker` header, skipping runs of 8 zero bytes 7 bytes at a time.
fn next_candidate_offset(chunk: &[u8], start: usize) -> Option<usize> {
    let mut rem = chunk.get(18..)?.get(start..)?;
    let mut offset = start;
    while let [class_code, flags, ..] = rem {
        let valid_pair = (*flags == 0 && (*class_code == 1 || *class_code == 2))
            || (*flags == format::MARKER && *class_code == 0);
        if valid_pair {
            return Some(offset);
        }
        if *flags == 0 && *class_code == 0 && matches!(rem, [0, 0, 0, 0, 0, 0, 0, 0, ..]) {
            rem = rem.get(7..).unwrap_or_default();
            offset = offset.saturating_add(7);
        } else {
            rem = rem.get(1..).unwrap_or_default();
            offset = offset.saturating_add(1);
        }
    }
    None
}

/// Scans from `start` to the end, one byte at a time, for entries that check out and continue
/// past `base`: a record with an LSN above the last one found, or a marker at or above it. Such
/// LSNs are bounded by the number of entries the bytes can hold, so random bytes almost never
/// pass the LSN test, and their checksum is never computed.
pub(super) fn scan_beyond(
    reader: &mut Reader<'_>,
    start: u64,
    base: Lsn,
) -> Result<Beyond, OpenError> {
    let span = reader.size.saturating_sub(start).checked_div(len64(RECORD_HEADER_LEN)).unwrap_or(0);
    let high = base.saturating_add(span).saturating_add(1);
    let mut beyond = Beyond { max_lsn: base, marker: false };
    let mut pos = start;
    while pos.saturating_add(len64(RECORD_HEADER_LEN)) <= reader.size {
        // Refill up to `READ_CHUNK` only when `pos..pos + RECORD_HEADER_LEN` is not buffered.
        if reader.bytes(pos, RECORD_HEADER_LEN)?.is_none() {
            break;
        }
        let buf_start = usize_of(pos.saturating_sub(reader.at));
        let valid_slice = reader.buf.get(buf_start..reader.valid).unwrap_or_default();
        let low = beyond.max_lsn;
        let mut matched = None;
        let mut rel = 0usize;
        while let Some(found) = next_candidate_offset(valid_slice, rel) {
            if let Some(header) = valid_slice
                .get(found..found.saturating_add(RECORD_HEADER_LEN))
                .and_then(RecordHeader::decode)
            {
                let fits = header.len <= MAX_PAYLOAD_LEN
                    && match header.flags {
                        0 => {
                            (header.class_code == 1 || header.class_code == 2)
                                && header.lsn > low
                                && header.lsn <= high
                        }
                        format::MARKER => {
                            header.len == 0
                                && header.kind == 0
                                && header.class_code == 0
                                && header.lsn >= low
                                && header.lsn <= high
                        }
                        _ => false,
                    };
                if fits {
                    matched = Some((pos.saturating_add(len64(found)), header));
                    break;
                }
            }
            rel = found.saturating_add(1);
        }
        if let Some((cand_pos, header)) = matched {
            let total = RECORD_HEADER_LEN.saturating_add(header.len);
            if let Some(raw) = reader.bytes(cand_pos, total)?
                && let Ok(kind) = header.check_raw(raw)
            {
                beyond.max_lsn = beyond.max_lsn.max(header.lsn);
                beyond.marker |= kind == Entry::Marker;
                pos = cand_pos.saturating_add(len64(total));
                continue;
            }
            pos = cand_pos.saturating_add(1);
        } else {
            let advance = valid_slice.len().saturating_sub(RECORD_HEADER_LEN.saturating_sub(1));
            if advance == 0 {
                break;
            }
            pos = pos.saturating_add(len64(advance));
        }
    }
    Ok(beyond)
}

/// The highest LSN a segment file holds. Its records are read in order from its first LSN, then
/// the bytes after the first bad entry are scanned. The first LSN comes from the header or, when
/// the header is damaged, from the record right after it (each record's checksum covers its
/// LSN). When neither reads, the scan takes records above `base`.
pub(super) fn highest_lsn(storage: &dyn Storage, path: &Path, base: Lsn) -> Result<Lsn, OpenError> {
    let file = storage.open(path, OpenMode::Read).map_err(io("open a quarantined segment"))?;
    let size = file.size().map_err(io("read a segment's size"))?;
    let header = read_header(file.as_ref(), size)?.ok();
    let mut reader = Reader::new(file.as_ref(), size);
    let start = len64(SEGMENT_HEADER_LEN);
    let before = match header {
        Some(header) => Some(header.first_lsn.saturating_sub(1)),
        None => match reader.next_entry(start)? {
            Some(CheckedRef { kind: Entry::Record(_), lsn, .. }) => Some(lsn.saturating_sub(1)),
            _ => None,
        },
    };
    let (offset, from_lsn) = match before {
        Some(before) => {
            let mut end = before;
            let mut offset = start;
            while let Some(entry) = reader.next_entry(offset)? {
                let entry_bytes = len64(entry.raw.len());
                match entry.kind {
                    Entry::Record(_) if entry.lsn == end.saturating_add(1) => end = entry.lsn,
                    Entry::Marker if entry.lsn == end => {}
                    _ => break,
                }
                offset = offset.saturating_add(entry_bytes);
            }
            (offset, end.max(header.map_or(0, |header| header.prev_last)))
        }
        None => (start, base),
    };
    Ok(scan_beyond(&mut reader, offset, from_lsn)?.max_lsn.max(from_lsn))
}

/// The journal id of a quarantined segment whose header reads, when no live one is left.
pub(super) fn quarantined_journal_id(
    storage: &dyn Storage,
    dir: &Path,
    quarantined: &[Quarantined],
) -> Result<Option<u64>, OpenError> {
    for entry in quarantined {
        let file = storage
            .open(&dir.join(QUARANTINE_DIR).join(&entry.name), OpenMode::Read)
            .map_err(io("open a quarantined segment"))?;
        let size = file.size().map_err(io("read a segment's size"))?;
        if let Ok(header) = read_header(file.as_ref(), size)? {
            return Ok(Some(header.journal_id));
        }
    }
    Ok(None)
}

/// A segment file in `quarantine/`, named `<segment>.<attempt>.<floor>`: no LSN at or below
/// `floor` is ever used again (it is the highest LSN this segment and every one moved with it
/// before it hold, or the floor of the open that moved them). The floor is in the name, so an
/// open counts it without reading the file, whatever happened to any header (review G8).
pub(super) struct Quarantined {
    pub(super) seq: u64,
    pub(super) attempt: u32,
    pub(super) floor: Lsn,
    pub(super) name: String,
}

impl Quarantined {
    /// The name's parts; `None` for a name this crate did not make.
    pub(super) fn parse(name: String) -> Option<Self> {
        let (digits, rest) = name.split_once(".seg.")?;
        let seq = format::parse_segment_digits(digits)?;
        let (attempt, floor) = rest.split_once('.')?;
        let (attempt, floor) = (attempt.parse().ok()?, floor.parse().ok()?);
        Some(Self { seq, attempt, floor, name })
    }
}

/// The segments to move into `quarantine/` (step 5), measured before anything moves: each one's
/// new name, and the highest LSN of them all.
pub(super) struct Plan {
    moves: Vec<(String, String)>,
    pub(super) names: Vec<String>,
    pub(super) highest: Lsn,
}

/// Measures every listed segment from number `from_seq` on and names it for `quarantine/`. Each
/// file is scanned from the floor counted so far (`base`, then the files before it), so a file
/// with no readable header is read for the LSNs above what is counted, and its name carries the
/// floor after it. Nothing moves yet: the caller records the loss durably first (review N4).
pub(super) fn plan_quarantine(
    storage: &dyn Storage,
    dir: &Path,
    listed: &[(u64, String)],
    quarantined: &[Quarantined],
    from_seq: u64,
    base: Lsn,
) -> Result<Plan, OpenError> {
    let mut used: std::collections::BTreeSet<(u64, u32)> =
        quarantined.iter().map(|entry| (entry.seq, entry.attempt)).collect();
    let mut plan = Plan { moves: Vec::new(), names: Vec::new(), highest: base };
    for (seq, name) in listed.iter().filter(|(seq, _)| *seq >= from_seq) {
        plan.highest = plan.highest.max(highest_lsn(storage, &dir.join(name), plan.highest)?);
        let attempt =
            (0u32..).find(|attempt| !used.contains(&(*seq, *attempt))).unwrap_or(u32::MAX);
        used.insert((*seq, attempt));
        let new_name = format!("{name}.{attempt}.{}", plan.highest);
        plan.moves.push((name.clone(), new_name.clone()));
        plan.names.push(new_name);
    }
    Ok(plan)
}

/// Moves the planned segments into `quarantine/`, then syncs both folders. A crash in between is
/// safe: each moved file's name carries its floor, and a segment not moved yet is found damaged
/// again and planned the same way.
pub(super) fn move_quarantined(
    storage: &dyn Storage,
    dir: &Path,
    plan: &Plan,
) -> Result<(), OpenError> {
    let target = dir.join(QUARANTINE_DIR);
    storage.create_dir_all(&target).map_err(io("make the quarantine folder"))?;
    for (from, to) in &plan.moves {
        storage.rename(&dir.join(from), &target.join(to)).map_err(io("move a segment"))?;
    }
    storage.sync_dir(&target).map_err(io("sync the quarantine folder"))?;
    storage.sync_dir(dir).map_err(io("sync the folder"))
}
