//! The table rows a SQLite database's write-ahead log says changed since the last look: the
//! rowids on the table leaf pages that the frames committed since then touched.
//!
//! SQLite writes every page a transaction changes to the WAL as one frame. An insert, a delete and
//! an update that changes a row's size rewrite the row's leaf page. An update to the same size
//! overwrites the row where it is, so a change kept only on its overflow pages (a column stored
//! after long text) leaves the leaf page as it was. Such a page is traced to its leaf through the
//! database's pointer map (`auto_vacuum`, which Codex's database has): with no pointer map, a
//! changed overflow page gives no answer. The rows sharing a page come too, never fewer. A deleted
//! row is on no page: the caller counts the table for it.
//!
//! A frame counts only when it is whole, carries the header's salts and its checksum continues the
//! one before it (SQLite's own rule), and only up to the last commit frame. A WAL that SQLite
//! restarted (new salts) or removed gives no answer: the caller reads every row.

use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

const HEADER: usize = 32;
const FRAME_HEADER: usize = 24;
/// A table b-tree leaf page's type byte.
const TABLE_LEAF: u8 = 0x0d;
/// Pointer-map entry types: the first page of an overflow chain, and a later one.
const OVERFLOW_FIRST: u8 = 3;
const OVERFLOW_NEXT: u8 = 4;
/// The page SQLite never uses (the lock bytes at 1 GiB), which a pointer map page skips.
const PENDING_BYTE: u64 = 0x4000_0000;

/// How far one WAL was read: the end of its last commit frame and the checksum there, and where
/// each page's newest committed frame is.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Mark {
    magic: u32,
    page_size: u32,
    salts: (u32, u32),
    offset: u64,
    sum: (u32, u32),
    pages: HashMap<u32, u64>,
}

fn wal_path(db: &Path) -> PathBuf {
    let mut wal = db.as_os_str().to_owned();
    wal.push("-wal");
    PathBuf::from(wal)
}

fn word(bytes: &[u8], at: usize) -> u32 {
    u32::from_be_bytes([bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3]])
}

/// SQLite's WAL checksum of `data` (a multiple of 8 bytes) continuing from `sum`: its words are
/// big-endian when the magic's low bit is set, else little-endian.
fn checksum(big: bool, sum: (u32, u32), data: &[u8]) -> (u32, u32) {
    let (mut s1, mut s2) = sum;
    for pair in data.chunks_exact(8) {
        let read = |b: &[u8]| {
            let b = [b[0], b[1], b[2], b[3]];
            if big { u32::from_be_bytes(b) } else { u32::from_le_bytes(b) }
        };
        s1 = s1.wrapping_add(read(&pair[..4])).wrapping_add(s2);
        s2 = s2.wrapping_add(read(&pair[4..])).wrapping_add(s1);
    }
    (s1, s2)
}

/// The header's mark at its first frame; None when it is not a valid WAL header.
fn start(header: &[u8; HEADER]) -> Option<Mark> {
    let magic = word(header, 0);
    if magic & !1 != 0x377f_0682 {
        return None;
    }
    let big = magic & 1 == 1;
    let page_size = word(header, 8);
    if !(512..=65536).contains(&page_size) || !page_size.is_power_of_two() {
        return None;
    }
    let sum = checksum(big, (0, 0), &header[..24]);
    if sum != (word(header, 24), word(header, 28)) {
        return None;
    }
    let salts = (word(header, 16), word(header, 20));
    Some(Mark { magic, page_size, salts, offset: HEADER as u64, sum, pages: HashMap::new() })
}

/// What the frames committed past `from` changed (None: `from` is not a mark of this WAL any
/// more, or a changed page could not be traced to its rows), and the mark at the end of the last
/// commit now (None: no valid WAL). With no `from`, every committed frame is read.
pub(super) fn changed_since(db: &Path, from: Option<Mark>) -> (Option<HashSet<i64>>, Option<Mark>) {
    let Ok(mut file) = File::open(wal_path(db)) else { return (None, None) };
    let mut header = [0u8; HEADER];
    if file.read_exact(&mut header).is_err() {
        return (None, None);
    }
    let Some(first) = start(&header) else { return (None, None) };
    let from = from.filter(|mark| {
        mark.magic == first.magic && mark.page_size == first.page_size && mark.salts == first.salts
    });
    let answers = from.is_some();
    let mut at = from.unwrap_or(first);
    if file.seek(SeekFrom::Start(at.offset)).is_err() {
        return (None, None);
    }
    let big = at.magic & 1 == 1;
    let size = at.page_size as usize;
    let mut frame = vec![0u8; FRAME_HEADER + size];
    // Pages changed by committed frames, and by the frames since the last commit.
    let (mut changed, mut pending) = (Vec::new(), Vec::new());
    let (mut offset, mut sum) = (at.offset, at.sum);
    while file.read_exact(&mut frame).is_ok() {
        if (word(&frame, 8), word(&frame, 12)) != at.salts {
            break;
        }
        let next = checksum(big, checksum(big, sum, &frame[..8]), &frame[FRAME_HEADER..]);
        if next != (word(&frame, 16), word(&frame, 20)) {
            break;
        }
        pending.push((word(&frame, 0), offset));
        sum = next;
        offset += frame.len() as u64;
        if word(&frame, 4) != 0 {
            // A commit frame: every frame up to it is in the database's next snapshot.
            for (page, frame_at) in pending.drain(..) {
                at.pages.insert(page, frame_at);
                changed.push(page);
            }
            at.offset = offset;
            at.sum = sum;
        }
    }
    if !answers {
        return (None, Some(at));
    }
    let mut reader = Pages { db, wal: file, mark: &at };
    let rowids = reader.rows_of(&changed);
    (rowids, Some(at))
}

/// Reads a page as the last committed WAL frame or, with none, the database file holds it.
struct Pages<'a> {
    db: &'a Path,
    wal: File,
    mark: &'a Mark,
}

impl Pages<'_> {
    fn page(&mut self, page: u32) -> Option<Vec<u8>> {
        let size = self.mark.page_size as usize;
        let mut bytes = vec![0u8; size];
        if let Some(&frame_at) = self.mark.pages.get(&page) {
            let mut head = [0u8; FRAME_HEADER];
            self.wal.seek(SeekFrom::Start(frame_at)).ok()?;
            self.wal.read_exact(&mut head).ok()?;
            // A WAL SQLite restarted since the scan holds other frames there.
            if word(&head, 0) != page || (word(&head, 8), word(&head, 12)) != self.mark.salts {
                return None;
            }
            self.wal.read_exact(&mut bytes).ok()?;
        } else {
            let mut file = File::open(self.db).ok()?;
            file.seek(SeekFrom::Start(u64::from(page - 1) * size as u64)).ok()?;
            file.read_exact(&mut bytes).ok()?;
        }
        Some(bytes)
    }

    /// The rowids on the table leaf pages among `changed`, and on the leaf page each changed
    /// overflow page belongs to. None when an overflow page cannot be traced.
    fn rows_of(&mut self, changed: &[u32]) -> Option<HashSet<i64>> {
        let mut rowids = HashSet::new();
        let mut map: Option<(u32, Vec<u8>)> = None;
        let mut leaves = HashSet::new();
        // Page 1: the page size's usable part and whether a pointer map is kept.
        let first = self.page(1)?;
        let usable = u64::from(self.mark.page_size) - u64::from(first[20]);
        let mapped = word(&first, 52) != 0;
        let per_map = usable / 5 + 1;
        let size = u64::from(self.mark.page_size);
        let map_page = |page: u32| -> u32 {
            let at = (u64::from(page) - 2) / per_map * per_map + 2;
            (if at == PENDING_BYTE / size + 1 { at + 1 } else { at }) as u32
        };
        let unique: HashSet<u32> = changed.iter().copied().collect();
        for page in unique {
            let bytes = self.page(page)?;
            if bytes[if page == 1 { 100 } else { 0 }] == TABLE_LEAF {
                leaves.insert(page);
                continue;
            }
            if page == 1 || (mapped && page == map_page(page)) {
                continue;
            }
            if !mapped {
                // No pointer map: an index or interior b-tree page holds no row; anything else may
                // be a row's overflow page, which cannot be traced.
                if matches!(bytes[0], 0x02 | 0x05 | 0x0a) {
                    continue;
                }
                return None;
            }
            // An overflow page (or an index, interior or free page, which holds no row): walk
            // the pointer map back to the leaf page whose cell starts its chain.
            let mut at = page;
            for _ in 0..1_000_000 {
                let map_at = map_page(at);
                if map.as_ref().is_none_or(|(held, _)| *held != map_at) {
                    map = Some((map_at, self.page(map_at)?));
                }
                let entry = 5 * (u64::from(at) - u64::from(map_at) - 1) as usize;
                let bytes = &map.as_ref()?.1;
                let (kind, parent) = (*bytes.get(entry)?, word(bytes.get(entry..entry + 5)?, 1));
                match kind {
                    OVERFLOW_NEXT => at = parent,
                    OVERFLOW_FIRST => {
                        leaves.insert(parent);
                        break;
                    }
                    _ => break,
                }
            }
        }
        for page in leaves {
            let bytes = self.page(page)?;
            leaf_rowids(&bytes, if page == 1 { 100 } else { 0 }, &mut rowids);
        }
        Some(rowids)
    }
}

/// Adds the rowids on `page` when it is a table leaf page (its b-tree header at `start`). Bytes
/// that only look like one (an overflow or freelist page) add rowids of nothing, never fewer.
fn leaf_rowids(page: &[u8], start: usize, out: &mut HashSet<i64>) {
    if page.get(start) != Some(&TABLE_LEAF) || page.len() < start + 8 {
        return;
    }
    let cells = usize::from(u16::from_be_bytes([page[start + 3], page[start + 4]]));
    for cell in 0..cells {
        let at = start + 8 + cell * 2;
        let Some(pointer) = page.get(at..at + 2) else { return };
        let cell_at = usize::from(u16::from_be_bytes([pointer[0], pointer[1]]));
        let Some((_, used)) = varint(page.get(cell_at..).unwrap_or_default()) else { continue };
        if let Some((rowid, _)) = varint(page.get(cell_at + used..).unwrap_or_default()) {
            out.insert(rowid as i64);
        }
    }
}

/// SQLite's variable-length integer at the start of `bytes`, and its length.
fn varint(bytes: &[u8]) -> Option<(u64, usize)> {
    let mut value = 0u64;
    for (index, byte) in bytes.iter().take(9).enumerate() {
        if index == 8 {
            return Some(((value << 8) | u64::from(*byte), 9));
        }
        value = (value << 7) | u64::from(byte & 0x7f);
        if byte & 0x80 == 0 {
            return Some((value, index + 1));
        }
    }
    None
}

#[cfg(test)]
#[path = "wal_tests.rs"]
mod tests;
