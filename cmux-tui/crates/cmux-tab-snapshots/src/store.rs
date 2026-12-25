//! The Mac's content-addressed blob store.
//!
//! A blob is stored once per distinct sha256, however many rows show it. A
//! blob stays while any row references it. When the last reference goes,
//! the blob moves to a bounded set of recently dropped blobs, so a tab that
//! flips back to an earlier image costs nothing; past the bound the oldest
//! dropped blob is freed.

use crate::hash::{BlobHash, Mime};
use std::collections::hash_map::Entry;
use std::collections::{HashMap, VecDeque};
use std::sync::Arc;

/// One stored blob.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StoredBlob {
    pub mime: Mime,
    pub bytes: Arc<[u8]>,
    refs: u32,
}

#[derive(Debug)]
struct BlobEntry {
    stored: StoredBlob,
    /// Non-zero generation while this blob is in the recent-eviction queue.
    recent_gen: u64,
}

/// Counters for reports and the bench.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct StoreStats {
    /// Distinct blobs held, live and recently dropped.
    pub blobs: usize,
    /// Bytes held across those blobs.
    pub stored_bytes: u64,
    /// Inserts whose bytes were already stored.
    pub dedupe_hits: u64,
    /// Bytes those inserts did not store again.
    pub dedupe_saved_bytes: u64,
    /// Blobs held only because they were dropped recently.
    pub recent: usize,
}

#[derive(Debug)]
pub struct BlobStore {
    blobs: HashMap<BlobHash, BlobEntry>,
    /// Generation-stamped FIFO queue of dropped blobs so re-acquire is O(1)
    /// without linearly scanning `VecDeque::retain`.
    recent: VecDeque<(BlobHash, u64)>,
    recent_len: usize,
    recent_seq: u64,
    recent_cap: usize,
    stats: StoreStats,
}

impl BlobStore {
    /// `recent_cap`: how many unreferenced blobs are kept, newest first.
    pub fn new(recent_cap: usize) -> Self {
        Self {
            blobs: HashMap::new(),
            recent: VecDeque::new(),
            recent_len: 0,
            recent_seq: 0,
            recent_cap,
            stats: StoreStats::default(),
        }
    }

    /// Stores `bytes` unless the same bytes are already held, takes one
    /// reference to them and returns their hash. Pair it with one
    /// [`BlobStore::release`] when the row stops showing the blob.
    pub fn insert(&mut self, mime: Mime, bytes: &[u8]) -> BlobHash {
        self.insert_hashed(BlobHash::of(bytes), mime, bytes)
    }

    /// [`BlobStore::insert`] for a caller that already hashed `bytes`.
    pub(crate) fn insert_hashed(&mut self, hash: BlobHash, mime: Mime, bytes: &[u8]) -> BlobHash {
        match self.blobs.entry(hash) {
            Entry::Occupied(mut slot) => {
                self.stats.dedupe_hits = self.stats.dedupe_hits.saturating_add(1);
                self.stats.dedupe_saved_bytes =
                    self.stats.dedupe_saved_bytes.saturating_add(bytes.len() as u64);
                let entry = slot.get_mut();
                entry.stored.refs = entry.stored.refs.saturating_add(1);
                if entry.recent_gen != 0 {
                    entry.recent_gen = 0;
                    self.recent_len = self.recent_len.saturating_sub(1);
                }
            }
            Entry::Vacant(slot) => {
                slot.insert(BlobEntry {
                    stored: StoredBlob { mime, bytes: Arc::from(bytes), refs: 1 },
                    recent_gen: 0,
                });
                self.stats.stored_bytes =
                    self.stats.stored_bytes.saturating_add(bytes.len() as u64);
            }
        }
        hash
    }

    pub fn get(&self, hash: &BlobHash) -> Option<&StoredBlob> {
        self.blobs.get(hash).map(|entry| &entry.stored)
    }

    pub fn contains(&self, hash: &BlobHash) -> bool {
        self.blobs.contains_key(hash)
    }

    /// One more row references `hash`. Returns false when it is not stored.
    pub fn acquire(&mut self, hash: BlobHash) -> bool {
        let Some(entry) = self.blobs.get_mut(&hash) else {
            return false;
        };
        entry.stored.refs = entry.stored.refs.saturating_add(1);
        if entry.recent_gen != 0 {
            entry.recent_gen = 0;
            self.recent_len = self.recent_len.saturating_sub(1);
        }
        true
    }

    /// One fewer row references `hash`. At zero it joins the recent set.
    pub fn release(&mut self, hash: BlobHash) {
        let Some(entry) = self.blobs.get_mut(&hash) else {
            return;
        };
        if entry.stored.refs == 0 {
            return;
        }
        entry.stored.refs -= 1;
        if entry.stored.refs == 0 {
            if self.recent_cap == 0 {
                if let Some(removed) = self.blobs.remove(&hash) {
                    self.stats.stored_bytes =
                        self.stats.stored_bytes.saturating_sub(removed.stored.bytes.len() as u64);
                }
                return;
            }
            self.recent_seq = self.recent_seq.wrapping_add(1);
            if self.recent_seq == 0 {
                self.recent_seq = 1;
            }
            entry.recent_gen = self.recent_seq;
            self.recent.push_back((hash, self.recent_seq));
            self.recent_len = self.recent_len.saturating_add(1);
            self.evict_recent();
        }
    }

    fn evict_recent(&mut self) {
        while self.recent_len > self.recent_cap {
            let Some((old, stamp)) = self.recent.pop_front() else {
                self.recent_len = 0;
                break;
            };
            let is_live_recent =
                self.blobs.get(&old).is_some_and(|e| e.stored.refs == 0 && e.recent_gen == stamp);
            if is_live_recent {
                if let Some(removed) = self.blobs.remove(&old) {
                    self.stats.stored_bytes =
                        self.stats.stored_bytes.saturating_sub(removed.stored.bytes.len() as u64);
                }
                self.recent_len = self.recent_len.saturating_sub(1);
            }
        }
        let max_queue = self.recent_cap.saturating_mul(2).saturating_add(64);
        if self.recent.len() > max_queue {
            let blobs = &self.blobs;
            self.recent.retain(|&(h, stamp)| {
                blobs.get(&h).is_some_and(|e| e.stored.refs == 0 && e.recent_gen == stamp)
            });
        }
    }

    pub fn stats(&self) -> StoreStats {
        StoreStats { blobs: self.blobs.len(), recent: self.recent_len, ..self.stats }
    }
}

#[cfg(test)]
#[path = "store_tests.rs"]
mod tests;
