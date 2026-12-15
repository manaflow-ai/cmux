//! Indexed LRU, due-write queue, running disk byte total, and zero-allocation head sizing for
//! `peer_snapshot::Store`.
//!
//! Keeps every eviction tier (`trim_memory`, `trim_kept`, `evict_disk`), `disk_with`, and idle
//! `write_due` ticks off full `O(N)` scans and `O(N)` `Key` clones per operation while keeping
//! strict `O(N)` memory with zero tombstones.

use super::{Key, Store};
use std::collections::{BTreeSet, HashMap};
use std::io;
use std::sync::Arc;
use std::time::Instant;

/// `io::Write` sink that counts serialized JSON bytes without allocating a buffer.
pub(super) struct ByteCounter(u64);

impl ByteCounter {
    pub(super) fn json_len<T: serde::Serialize>(value: &T) -> u64 {
        let mut counter = Self(0);
        match serde_json::to_writer(&mut counter, value) {
            Ok(()) => counter.0,
            Err(_) => u64::MAX,
        }
    }
}

impl io::Write for ByteCounter {
    #[inline]
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.0 = self.0.saturating_add(buf.len() as u64);
        Ok(buf.len())
    }

    #[inline]
    fn write_all(&mut self, buf: &[u8]) -> io::Result<()> {
        self.0 = self.0.saturating_add(buf.len() as u64);
        Ok(())
    }

    #[inline]
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// The fields of `Kept` that govern its membership and ordering in [`SnapshotIndex`].
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) struct IndexedCopy {
    used: u64,
    loaded: bool,
    disk: u64,
    due: Option<Instant>,
}

impl IndexedCopy {
    pub(super) fn of(used: u64, loaded: bool, disk: u64, due: Option<Instant>) -> Self {
        Self { used, loaded, disk, due }
    }

    fn is_written(self) -> bool {
        self.disk > 0 && self.due.is_none()
    }

    fn is_disk_unwritten(self) -> bool {
        self.disk > 0 && self.due.is_some()
    }
}

/// Ordered secondary indexes over `Store::copies`. Every entry in `Store::copies` has at most one
/// shared `Arc<Key>` handle in `keys`, so all ordered sets share the same key allocation and never
/// accumulate tombstones.
#[derive(Default)]
pub(super) struct SnapshotIndex {
    keys: HashMap<Key, Arc<Key>>,
    /// Loaded and clean-written (`loaded && disk > 0 && due.is_none()`).
    mem_written: BTreeSet<(u64, Arc<Key>)>,
    /// Loaded and not clean-written (`loaded && !(disk > 0 && due.is_none())`).
    mem_unwritten: BTreeSet<(u64, Arc<Key>)>,
    /// Clean-written (`disk > 0 && due.is_none()`), shared by `trim_kept` and `evict_disk`.
    written: BTreeSet<(u64, Arc<Key>)>,
    /// Not clean-written (`!(disk > 0 && due.is_none())`), fallback tier for `trim_kept`.
    unwritten: BTreeSet<(u64, Arc<Key>)>,
    /// On-disk with a pending write (`disk > 0 && due.is_some()`), fallback tier for `evict_disk`.
    disk_unwritten: BTreeSet<(u64, Arc<Key>)>,
    /// Copies with a scheduled write (`due.is_some()`), ordered earliest-first.
    due: BTreeSet<(Instant, Arc<Key>)>,
    /// Running sum of `c.disk` across every copy in `Store::copies`.
    disk_total: u64,
}

fn first_other(set: &BTreeSet<(u64, Arc<Key>)>, skip: Option<&Key>) -> Option<Arc<Key>> {
    for (_, k) in set {
        if skip != Some(k.as_ref()) {
            return Some(Arc::clone(k));
        }
    }
    None
}

impl SnapshotIndex {
    pub(super) fn disk_total(&self) -> u64 {
        self.disk_total
    }

    /// Reconciles `key` from `prev` to `next` in `O(log N)`. A `None` `next` removes `key` from
    /// every set and drops its shared `Arc<Key>` handle.
    pub(super) fn sync(&mut self, key: &Key, prev: Option<IndexedCopy>, next: Option<IndexedCopy>) {
        if prev == next {
            return;
        }
        let shared = match next {
            Some(_) => match self.keys.get(key) {
                Some(k) => Arc::clone(k),
                None => {
                    let k = Arc::new(key.clone());
                    self.keys.insert(key.clone(), Arc::clone(&k));
                    k
                }
            },
            None => match self.keys.remove(key) {
                Some(k) => k,
                None => return,
            },
        };
        if let Some(old) = prev {
            self.disk_total = self.disk_total.saturating_sub(old.disk);
            let old_key = (old.used, Arc::clone(&shared));
            if old.loaded {
                if old.is_written() {
                    self.mem_written.remove(&old_key);
                } else {
                    self.mem_unwritten.remove(&old_key);
                }
            }
            if old.is_written() {
                self.written.remove(&old_key);
            } else {
                self.unwritten.remove(&old_key);
            }
            if old.is_disk_unwritten() {
                self.disk_unwritten.remove(&old_key);
            }
            if let Some(at) = old.due {
                self.due.remove(&(at, Arc::clone(&shared)));
            }
        }
        if let Some(cur) = next {
            self.disk_total = self.disk_total.saturating_add(cur.disk);
            let cur_key = (cur.used, Arc::clone(&shared));
            if cur.loaded {
                if cur.is_written() {
                    self.mem_written.insert(cur_key.clone());
                } else {
                    self.mem_unwritten.insert(cur_key.clone());
                }
            }
            if cur.is_written() {
                self.written.insert(cur_key.clone());
            } else {
                self.unwritten.insert(cur_key.clone());
            }
            if cur.is_disk_unwritten() {
                self.disk_unwritten.insert(cur_key);
            }
            if let Some(at) = cur.due {
                self.due.insert((at, shared));
            }
        }
    }

    /// Next victim for `trim_memory`: `(key, unload_only)`. Written loaded copies unload first;
    /// unwritten loaded copies are removed only when no written loaded copy remains.
    pub(super) fn next_mem_victim(&self, keep: Option<&Key>) -> Option<(Arc<Key>, bool)> {
        if let Some(k) = first_other(&self.mem_written, keep) {
            return Some((k, true));
        }
        first_other(&self.mem_unwritten, keep).map(|k| (k, false))
    }

    /// Next victim for `trim_kept`: `(key, unwritten)`. Written copies (including `keep` if
    /// written) go first; unwritten copies other than `keep` go only when no written copy remains.
    pub(super) fn next_kept_victim(&self, keep: &Key) -> Option<(Arc<Key>, bool)> {
        if let Some((_, k)) = self.written.first() {
            return Some((Arc::clone(k), false));
        }
        first_other(&self.unwritten, Some(keep)).map(|k| (k, true))
    }

    /// Next victim for `evict_disk`: `(key, unwritten)`. Clean on-disk copies other than `keep` go
    /// first; on-disk copies with a pending write go only when none remain.
    pub(super) fn next_disk_victim(&self, keep: Option<&Key>) -> Option<(Arc<Key>, bool)> {
        if let Some(k) = first_other(&self.written, keep) {
            return Some((k, false));
        }
        first_other(&self.disk_unwritten, keep).map(|k| (k, true))
    }

    /// Copies whose scheduled write is due at or before `now` (stopping at the first future entry).
    pub(super) fn due_by(&self, now: Instant, peer: Option<&str>) -> Vec<Key> {
        let mut out = Vec::new();
        for (at, k) in &self.due {
            if *at > now {
                break;
            }
            if peer.is_none_or(|p| k.0 == p) {
                out.push((**k).clone());
            }
        }
        out
    }

    /// Copies in the due queue matching `peer` and either `at <= now` or `include_early(k)`.
    pub(super) fn due_matching(
        &self,
        now: Instant,
        peer: Option<&str>,
        include_early: impl Fn(&Key) -> bool,
    ) -> Vec<Key> {
        let mut out = Vec::new();
        for (at, k) in &self.due {
            if peer.is_none_or(|p| k.0 == p) && (*at <= now || include_early(k)) {
                out.push((**k).clone());
            }
        }
        out
    }

    /// Earliest scheduled write across all copies in `O(1)`.
    pub(super) fn next_due(&self) -> Option<Instant> {
        self.due.first().map(|(at, _)| *at)
    }
}

impl Store {
    /// Synchronizes the copy entry in [`SnapshotIndex`] after mutating `used`, `records`, `disk`,
    /// or `due`.
    pub(super) fn sync_copy(&mut self, key: &Key) {
        let Some(c) = self.copies.get_mut(key) else { return };
        let next = IndexedCopy::of(c.used, c.records.is_some(), c.disk, c.due);
        let prev = c.indexed.replace(next);
        self.index.sync(key, prev, Some(next));
    }
}

#[cfg(test)]
impl Store {
    pub(super) fn set_copy_used(&mut self, key: &Key, used: u64) {
        if let Some(c) = self.copies.get_mut(key) {
            c.used = used;
        }
        self.sync_copy(key);
    }

    pub(super) fn set_copy_due(&mut self, key: &Key, due: Option<Instant>) {
        if let Some(c) = self.copies.get_mut(key) {
            c.due = due;
        }
        self.sync_copy(key);
    }

    pub(super) fn set_copy_state(
        &mut self,
        key: &Key,
        used: u64,
        failures: u64,
        due: Option<Instant>,
    ) {
        if let Some(c) = self.copies.get_mut(key) {
            (c.used, c.failures, c.due) = (used, failures, due);
        }
        self.sync_copy(key);
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "lru_tests.rs"]
mod tests;
