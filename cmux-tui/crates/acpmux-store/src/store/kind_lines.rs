//! Where each line of a segment's kind copy (`store/kind_index.rs`) is, and its kind, held in
//! memory, so a scan for a few kinds reads those lines of the copy only.
//!
//! A scan for indexed kinds read each segment's whole copy into one buffer and split it, for the
//! few lines it wanted: every `turn_result` lookup, withdrawn prompt check, auto-session inbox page
//! and held prompt read every `user_message` and `process_update` line a chat ever wrote, and held
//! them all at once. On a 7.5M-event chat that is hundreds of MB read, and held, per call, many
//! calls a minute: the daemon ran at 78-111% of a core with 1.5 GB resident (Leo's Mac,
//! 2026-11-30: "i am just beachballing so insanely hard right now"), `scan_segment` among its busiest frames.
//!
//! A copy is only appended to in place, or written whole under a new inode
//! ([`LocalStore::append_kind_index`], `write_kind_index`), so the lines a read placed stay where
//! they were while the copy is the very file the last check saw ([`Check`]). A scan that finds the
//! copy so (`kind_index_window`) and its lines placed here seeks to the lines of its kinds and reads
//! them alone, then the segment past the copy as before; an addition places its new lines too. Any
//! other copy is read whole once, as before, and placed then.
//!
//! Bounded: [`BUDGET`] bytes in all, 16 bytes a line. Past it, other chats' least recently read
//! segments go first; a chat larger than the budget keeps the segments it fit, and reads the rest
//! whole as before, so one chat's scan never evicts the segment it reads next (the thrash
//! `store/kind_heads.rs` describes).

use super::kind_index::{Check, INDEXED_KINDS, Scan, names_subagent};
use super::*;
use rustc_hash::FxHashMap;
use std::sync::{Arc, LazyLock};

const _: () = assert!(INDEXED_KINDS.len() <= 128);

/// O(1) byte-slice lookup for `INDEXED_KINDS`, replacing per-line linear scans during `place`.
static KIND_IDS: LazyLock<FxHashMap<&'static [u8], u16>> = LazyLock::new(|| {
    let mut map = FxHashMap::with_capacity_and_hasher(INDEXED_KINDS.len(), Default::default());
    for (i, kind) in INDEXED_KINDS.iter().enumerate() {
        if let Ok(id) = u16::try_from(i) {
            map.insert(kind.as_bytes(), id);
        }
    }
    map
});

/// Bytes of line places held in all.
const BUDGET: usize = 48 << 20;

/// A line whose head names no kind: parsed where it is read, as the copy's line would be.
const UNNAMED: u16 = u16::MAX;
/// A line of a kind not indexed (a tool call that names a subagent): seen by an adoption's scan only.
const UNINDEXED: u16 = u16::MAX - 1;

/// One line of a copy: where its bytes start past the header, how long, and its kind.
#[derive(Clone, Copy, Debug)]
pub(super) struct Line {
    at: u64,
    len: u32,
    kind: u16,
    call: bool,
}

/// A copy's lines as placed when the copy file was `check`.
#[derive(Clone)]
pub(super) struct Placed {
    pub(super) check: Check,
    lines: Vec<Line>,
}

impl Placed {
    fn bytes(&self) -> usize {
        std::mem::size_of::<Self>()
            .saturating_add(self.lines.capacity().saturating_mul(std::mem::size_of::<Line>()))
    }

    /// The lines `scan` reads, in order; `scan.line` still decides each one.
    pub(super) fn wanted<'a>(
        &'a self,
        scan: &'a Scan<'_>,
    ) -> impl Iterator<Item = (u64, usize)> + 'a {
        let mut mask = 0u128;
        for (i, kind) in INDEXED_KINDS.iter().enumerate() {
            if scan.kinds.contains(kind) {
                mask |= 1u128 << i;
            }
        }
        self.lines
            .iter()
            .filter(move |l| {
                l.kind == UNNAMED
                    || (scan.calls && l.call)
                    || (usize::from(l.kind) < INDEXED_KINDS.len() && ((mask >> l.kind) & 1) != 0)
            })
            .map(|l| (l.at, l.len as usize))
    }
}

/// Places `lines`, a copy's lines that start `at` bytes past its header, onto `into`; false when
/// one is too long to place (the copy is then not held).
fn place(into: &mut Vec<Line>, mut at: u64, lines: &[u8]) -> bool {
    let kind_ids = &*KIND_IDS;
    let mut push_line = |line: &[u8], at: &mut u64| -> bool {
        let len = line.len() as u64;
        if !line.iter().all(u8::is_ascii_whitespace) {
            let Ok(len) = u32::try_from(len) else { return false };
            let kind = match record_kind(line) {
                None => UNNAMED,
                Some(kind) => kind_ids.get(kind).copied().unwrap_or(UNINDEXED),
            };
            into.push(Line { at: *at, len, kind, call: names_subagent(line) });
        }
        *at = at.saturating_add(len);
        true
    };
    let mut start = 0usize;
    for nl in memchr::memchr_iter(b'\n', lines) {
        let end = nl.saturating_add(1);
        if let Some(line) = lines.get(start..end)
            && !push_line(line, &mut at)
        {
            return false;
        }
        start = end;
    }
    if start < lines.len()
        && let Some(tail) = lines.get(start..)
        && !push_line(tail, &mut at)
    {
        return false;
    }
    true
}

#[derive(Default)]
struct Map {
    map: HashMap<(String, u32), (Arc<Placed>, u64)>,
    bytes: usize,
    tick: u64,
}

/// The placed copies a store's scans read, by chat and segment.
#[derive(Default)]
pub(super) struct KindLines {
    map: Mutex<Map>,
}

impl KindLines {
    fn lock(&self) -> std::sync::MutexGuard<'_, Map> {
        self.map.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Segment `index` of chat `id`'s copy, placed, when it was placed as the copy file is `now`.
    pub(super) fn get(&self, id: &str, index: u32, now: &Check) -> Option<Arc<Placed>> {
        let mut map = self.lock();
        map.tick = map.tick.wrapping_add(1);
        let tick = map.tick;
        let (placed, used) = map.map.get_mut(&(id.to_owned(), index))?;
        if placed.check != *now {
            return None;
        }
        *used = tick;
        Some(Arc::clone(placed))
    }

    /// Places `lines`, the whole of a copy whose file is `check`.
    pub(super) fn put_whole(&self, id: &str, index: u32, check: Check, lines: &[u8]) {
        let mut placed = Vec::new();
        if !place(&mut placed, 0, lines) {
            self.forget_segment(id, index);
            return;
        }
        self.put(id, index, Placed { check, lines: placed });
    }

    /// Places `added`, written past the lines of `held` in place, the copy file now `check`.
    pub(super) fn put_added(
        &self,
        id: &str,
        index: u32,
        held: Arc<Placed>,
        check: Check,
        added: &[u8],
    ) {
        let from = held.check.lines_len;
        // The map's own reference goes first, so the lines are added to, not copied.
        self.forget_segment(id, index);
        let mut held = Arc::unwrap_or_clone(held);
        if !place(&mut held.lines, from, added) {
            return;
        }
        held.check = check;
        self.put(id, index, held);
    }

    fn put(&self, id: &str, index: u32, placed: Placed) {
        let bytes = placed.bytes();
        let mut map = self.lock();
        map.tick = map.tick.wrapping_add(1);
        let tick = map.tick;
        let key = (id.to_owned(), index);
        if let Some((old, _)) = map.map.remove(&key) {
            map.bytes = map.bytes.saturating_sub(old.bytes());
        }
        // Other chats' least recently read first; never this chat's own.
        while map.bytes.saturating_add(bytes) > BUDGET {
            let oldest = map
                .map
                .iter()
                .filter(|((chat, _), _)| chat != id)
                .min_by_key(|(_, (_, used))| *used)
                .map(|(k, _)| k.clone());
            let Some(oldest) = oldest else { return };
            if let Some((gone, _)) = map.map.remove(&oldest) {
                map.bytes = map.bytes.saturating_sub(gone.bytes());
            }
        }
        map.bytes = map.bytes.saturating_add(bytes);
        map.map.insert(key, (Arc::new(placed), tick));
    }

    pub(super) fn forget_segment(&self, id: &str, index: u32) {
        let mut map = self.lock();
        if let Some((gone, _)) = map.map.remove(&(id.to_owned(), index)) {
            map.bytes = map.bytes.saturating_sub(gone.bytes());
        }
    }

    /// Forgets chat `id`'s copies (its folder is gone).
    pub(super) fn forget(&self, id: &str) {
        let mut map = self.lock();
        let gone: usize =
            map.map.iter().filter(|((chat, _), _)| chat == id).map(|(_, (p, _))| p.bytes()).sum();
        map.map.retain(|(chat, _), _| chat != id);
        map.bytes = map.bytes.saturating_sub(gone);
    }

    #[cfg(test)]
    pub(super) fn held_bytes(&self) -> usize {
        self.lock().bytes
    }
}
