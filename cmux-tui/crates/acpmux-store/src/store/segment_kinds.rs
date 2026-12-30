//! Which record kinds each log segment holds, once a read back walked it whole, so a page of kinds
//! a segment never holds passes that segment without reading it.
//!
//! A page of a few kinds read back from the log (`Hub::events_page` → `Store::scan_back`) walked
//! every line of every segment back to the chat's first record whenever the chat had fewer
//! records of those kinds than the page holds, the kinds' check reading each line's head. Each
//! open and refresh asks again: on a chat of millions of records one daemon thread sat in
//! `for_each_line_rev_between` under `scan_back_in` for a whole sample, a core of the daemon's
//! 78-111% (Leo's Mac, 2026-11-30: "i am just beachballing so insanely hard right now").
//!
//! A walk that read a segment whole notes the (direction, kind) pairs its lines name; the next
//! read back asks its `skip` of each pair, and passes a segment all of whose pairs it skips.
//! The note is kept while the segment is the very file it was taken of ([`Stamp`]: its inode,
//! birth time and length), so a segment appended to, compacted or cut is walked again, once.
//! A segment with a line whose head names no kind is never noted (that line is parsed where read).
//!
//! Bounded: pairs are interned once per store ([`MAX_PAIRS`]), and a segment's note is a bitset
//! of them, [`KEPT`] segments at most.

use super::kind_index::Stamp;
use super::*;

/// The most distinct (direction, kind) pairs a store tells apart. A segment naming more is not noted.
const MAX_PAIRS: usize = 256;
/// The most segments noted: about 80 bytes each with the key, a few MB at most.
const KEPT: usize = 65_536;

type Bits = [u64; MAX_PAIRS / 64];

#[derive(Default)]
struct Map {
    /// Every (direction, kind) pair noted, by bit.
    pairs: Vec<(Box<[u8]>, Box<[u8]>)>,
    segments: HashMap<(String, u32), (Stamp, Bits)>,
}

/// The kinds of the segments the read backs walked whole, by chat and segment.
#[derive(Default)]
pub(super) struct SegmentKinds {
    map: Mutex<Map>,
    /// Tests: segments a read back passed unread.
    #[cfg(any(test, feature = "test-support"))]
    pub(super) passed: std::sync::atomic::AtomicU64,
}

/// The pairs one walk saw, gathered line by line.
#[derive(Default)]
pub(super) struct Noting {
    pairs: Vec<(Box<[u8]>, Box<[u8]>)>,
    last: usize,
    /// A line named no kind, or the segment named too many: noted as nothing.
    spoiled: bool,
}

impl Noting {
    pub(super) fn line(&mut self, dir: Option<&[u8]>, kind: Option<&[u8]>) {
        if self.spoiled {
            return;
        }
        let (Some(dir), Some(kind)) = (dir, kind) else {
            self.spoiled = true;
            return;
        };
        let same = |p: &(Box<[u8]>, Box<[u8]>)| *p.0 == *dir && *p.1 == *kind;
        // Runs of one kind are the common case.
        if self.pairs.get(self.last).is_some_and(same) {
            return;
        }
        if let Some(at) = self.pairs.iter().position(same) {
            self.last = at;
            return;
        }
        if self.pairs.len() >= MAX_PAIRS {
            self.spoiled = true;
            return;
        }
        self.last = self.pairs.len();
        self.pairs.push((dir.into(), kind.into()));
    }
}

impl SegmentKinds {
    fn lock(&self) -> std::sync::MutexGuard<'_, Map> {
        self.map.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Whether segment `index` of chat `id`, now `stamp`, was noted holding only pairs `skip`
    /// passes: a read back with that `skip` reads nothing from it.
    pub(super) fn all_skipped(
        &self,
        id: &str,
        index: u32,
        stamp: &Stamp,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
    ) -> bool {
        let map = self.lock();
        let Some((kept, bits)) = map.segments.get(&(id.to_owned(), index)) else { return false };
        if kept != stamp {
            return false;
        }
        let passed = map.pairs.iter().enumerate().all(|(bit, (dir, kind))| {
            let held = bits.get(bit / 64).is_some_and(|word| word & (1u64 << (bit % 64)) != 0);
            !held || skip(dir, kind)
        });
        #[cfg(any(test, feature = "test-support"))]
        if passed {
            self.passed.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        }
        passed
    }

    /// Notes segment `index` of chat `id`, `stamp` when the walk began, as holding what `noting` saw.
    pub(super) fn put(&self, id: &str, index: u32, stamp: Stamp, noting: Noting) {
        if noting.spoiled {
            return;
        }
        let mut map = self.lock();
        let mut bits: Bits = [0; MAX_PAIRS / 64];
        for pair in noting.pairs {
            let bit = match map.pairs.iter().position(|p| *p == pair) {
                Some(bit) => bit,
                None if map.pairs.len() < MAX_PAIRS => {
                    let idx = map.pairs.len();
                    map.pairs.push(pair);
                    idx
                }
                None => return,
            };
            if let Some(word) = bits.get_mut(bit / 64) {
                *word |= 1u64 << (bit % 64);
            }
        }
        let key = (id.to_owned(), index);
        if map.segments.len() >= KEPT && !map.segments.contains_key(&key) {
            map.segments.clear();
        }
        map.segments.insert(key, (stamp, bits));
    }

    /// Forgets chat `id`'s segments (its folder is gone).
    pub(super) fn forget(&self, id: &str) {
        self.lock().segments.retain(|(chat, _), _| chat != id);
    }
}
