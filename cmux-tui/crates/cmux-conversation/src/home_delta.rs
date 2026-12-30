//! `home-inbox` deltas (`since`): a revisioned change log of one caller's
//! Home rows, so a view that already holds the list reads only the rows that
//! changed and the ids that left, never the whole list for one event
//! (plans/feat-ios-instant-list slice 4).
//!
//! The log keeps a fingerprint of each row it last saw and a bounded ring of
//! the last [`HOME_CHANGE_LOG_CAPACITY`] row changes, one revision each. A
//! row change is one O(1) record. A `since` the ring no longer covers (or one
//! from another daemon run) answers [`HomeDelta::Full`].
//!
//! Revisions start at the log's creation time in milliseconds and go up by
//! one per row change, so a revision a view kept from an earlier daemon run is
//! below the new run's first revision and gets a full reply. `since: 0` means
//! "I hold nothing": always a full reply with the current revision.

use std::collections::{HashMap, VecDeque};

use crate::{ChiefState, HomeKind, HomeRow};

/// The row changes one log remembers. A view further behind reads the list
/// again (`full`).
pub const HOME_CHANGE_LOG_CAPACITY: usize = 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ChangeKind {
    Changed,
    Removed,
}

#[derive(Debug)]
struct RowEntry {
    id: String,
    print: u128,
    seen_epoch: u64,
}

/// One caller's Home rows over time.
#[derive(Debug)]
pub struct HomeChangeLog {
    /// The revision of the newest change (the base when there is none).
    revision: u64,
    /// `(revision, id, kind)`, oldest first; revisions are consecutive.
    ring: VecDeque<(u64, String, ChangeKind)>,
    capacity: usize,
    /// Last observed row fingerprints in dense positional order so steady-state
    /// refreshes hit directly by index without hashing `row.id`.
    entries: Vec<RowEntry>,
    /// Fallback map from row id to index in `entries`.
    index: HashMap<String, usize>,
    /// Monotonic observation generation counter (avoids allocating a `seen` set).
    epoch: u64,
    /// Whether the fingerprints hold a first observation.
    seeded: bool,
}

/// What a `since` read answers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HomeDelta {
    /// The gap is not covered: send the whole list (and `revision`).
    Full,
    /// The ids of rows that changed or came, and the ids that left, since the
    /// asked revision. Each id once, by its latest change.
    Since { changed: Vec<String>, removed: Vec<String> },
}

impl HomeChangeLog {
    /// A log whose first revision is `base` (the creation time in ms).
    pub fn new(base: u64) -> Self {
        Self::with_capacity(base, HOME_CHANGE_LOG_CAPACITY)
    }

    pub fn with_capacity(base: u64, capacity: usize) -> Self {
        Self {
            revision: base.max(1),
            ring: VecDeque::with_capacity(capacity.min(HOME_CHANGE_LOG_CAPACITY)),
            capacity: capacity.max(1),
            entries: Vec::new(),
            index: HashMap::new(),
            epoch: 0,
            seeded: false,
        }
    }

    /// The revision of the newest change.
    pub fn revision(&self) -> u64 {
        self.revision
    }

    /// One row changed or came: one O(1) record.
    pub fn record_changed(&mut self, id: &str) {
        self.push(id, ChangeKind::Changed);
    }

    /// One row left the list: one O(1) record.
    pub fn record_removed(&mut self, id: &str) {
        self.remove_entry(id);
        self.push(id, ChangeKind::Removed);
    }

    fn remove_entry(&mut self, id: &str) {
        let Some(idx) = self.index.remove(id) else {
            return;
        };
        let _ = self.entries.swap_remove(idx);
        if let Some(moved) = self.entries.get(idx)
            && let Some(slot) = self.index.get_mut(&moved.id)
        {
            *slot = idx;
        }
    }

    fn push(&mut self, id: &str, kind: ChangeKind) {
        self.revision = self.revision.saturating_add(1);
        if self.ring.len() == self.capacity {
            self.ring.pop_front();
        }
        self.ring.push_back((self.revision, id.to_owned(), kind));
    }

    /// Records every row of `rows` whose content differs from the last
    /// observation (or is new), and every last-seen id that is gone. Rows
    /// that did not change record nothing.
    /// The first observation only seeds the fingerprints: no view holds a
    /// revision of this log yet, so it records nothing.
    pub fn observe(&mut self, rows: &[HomeRow]) {
        self.epoch = self.epoch.wrapping_add(1);
        if self.epoch == 0 {
            self.epoch = 1;
            for entry in &mut self.entries {
                entry.seen_epoch = 0;
            }
        }
        let epoch = self.epoch;

        if !self.seeded {
            self.seeded = true;
            self.entries.reserve(rows.len());
            self.index.reserve(rows.len());
            for row in rows {
                let print = fingerprint(row);
                if let Some(&idx) = self.index.get(&row.id) {
                    if let Some(entry) = self.entries.get_mut(idx) {
                        entry.print = print;
                        entry.seen_epoch = epoch;
                    }
                } else {
                    let idx = self.entries.len();
                    self.entries.push(RowEntry { id: row.id.clone(), print, seen_epoch: epoch });
                    self.index.insert(row.id.clone(), idx);
                }
            }
            return;
        }

        let prev_len = self.entries.len();
        let mut matched = 0usize;

        for (pos, row) in rows.iter().enumerate() {
            let print = fingerprint(row);
            // Positional fast path: steady-state refreshes arrive in list order,
            // hitting `entries[pos]` directly with zero id hashing or HashMap probes.
            if let Some(entry) = self.entries.get_mut(pos)
                && entry.id == row.id
            {
                if entry.seen_epoch != epoch {
                    entry.seen_epoch = epoch;
                    matched = matched.saturating_add(1);
                }
                if entry.print != print {
                    entry.print = print;
                    self.push(&row.id, ChangeKind::Changed);
                }
                continue;
            }

            if let Some(&idx) = self.index.get(&row.id) {
                let mut changed = false;
                if let Some(entry) = self.entries.get_mut(idx) {
                    if entry.seen_epoch != epoch {
                        entry.seen_epoch = epoch;
                        matched = matched.saturating_add(1);
                    }
                    if entry.print != print {
                        entry.print = print;
                        changed = true;
                    }
                }
                if changed {
                    self.push(&row.id, ChangeKind::Changed);
                }
            } else {
                let idx = self.entries.len();
                self.entries.push(RowEntry { id: row.id.clone(), print, seen_epoch: epoch });
                self.index.insert(row.id.clone(), idx);
                self.push(&row.id, ChangeKind::Changed);
            }
        }

        if matched < prev_len {
            let mut idx = 0usize;
            while idx < self.entries.len() {
                if self.entries.get(idx).is_some_and(|e| e.seen_epoch != epoch) {
                    let removed = self.entries.swap_remove(idx);
                    self.index.remove(&removed.id);
                    if let Some(moved) = self.entries.get(idx)
                        && let Some(slot) = self.index.get_mut(&moved.id)
                    {
                        *slot = idx;
                    }
                    self.push(&removed.id, ChangeKind::Removed);
                } else {
                    idx = idx.saturating_add(1);
                }
            }
        }
    }

    /// The changes after revision `since`: [`HomeDelta::Full`] when the
    /// ring does not reach back to it, `since` is 0, or `since` is newer than
    /// this log (another daemon run). Reads only the ring entries after
    /// `since` (found in O(1): revisions are consecutive).
    pub fn since(&self, since: u64) -> HomeDelta {
        if since == 0 || since > self.revision {
            return HomeDelta::Full;
        }
        if since == self.revision {
            return HomeDelta::Since { changed: Vec::new(), removed: Vec::new() };
        }
        let oldest = self.ring.front().map_or(self.revision.saturating_add(1), |entry| entry.0);
        // The ring holds every change after `oldest - 1`.
        let next_rev = since.saturating_add(1);
        if next_rev < oldest {
            return HomeDelta::Full;
        }
        let start = usize::try_from(next_rev.saturating_sub(oldest)).unwrap_or(usize::MAX);
        let count = self.ring.len().saturating_sub(start);
        if count == 0 {
            return HomeDelta::Since { changed: Vec::new(), removed: Vec::new() };
        }
        if count == 1
            && let Some((_, id, kind)) = self.ring.get(start)
        {
            return match kind {
                ChangeKind::Changed => {
                    HomeDelta::Since { changed: vec![id.clone()], removed: Vec::new() }
                }
                ChangeKind::Removed => {
                    HomeDelta::Since { changed: Vec::new(), removed: vec![id.clone()] }
                }
            };
        }
        let mut latest: HashMap<&str, ChangeKind> = HashMap::with_capacity(count);
        let mut order: Vec<&str> = Vec::with_capacity(count);
        for (_, id, kind) in self.ring.iter().skip(start) {
            if latest.insert(id.as_str(), *kind).is_none() {
                order.push(id.as_str());
            }
        }
        let mut changed = Vec::new();
        let mut removed = Vec::new();
        for id in order {
            match latest.get(id) {
                Some(ChangeKind::Changed) => changed.push(id.to_owned()),
                Some(ChangeKind::Removed) => removed.push(id.to_owned()),
                None => {}
            }
        }
        HomeDelta::Since { changed, removed }
    }
}

/// Fast zero-allocation 128-bit 16-byte dual-lane mixer over all fields of `HomeRow`.
/// Uses explicit length prefixes and option tags so distinct field layouts cannot collide.
struct RowHasher {
    h1: u64,
    h2: u64,
}

impl RowHasher {
    const K1: u64 = 0x9e37_79b9_7f4a_7c15;
    const K2: u64 = 0xbf58_476d_1ce4_e5b9;
    const K3: u64 = 0x94d0_49bb_1331_11eb;

    #[inline(always)]
    fn new() -> Self {
        Self { h1: 0x243f_6a88_85a3_08d3, h2: 0x1319_8a2e_0370_7344 }
    }

    #[inline(always)]
    fn write_u64_pair(&mut self, a: u64, b: u64) {
        self.h1 = (self.h1 ^ a).wrapping_mul(Self::K1).rotate_left(27);
        self.h2 = (self.h2 ^ b).wrapping_mul(Self::K2).rotate_left(31);
    }

    #[inline(always)]
    fn write_u64(&mut self, v: u64) {
        self.h1 = (self.h1 ^ v).wrapping_mul(Self::K1).rotate_left(27);
        self.h2 = self.h2.wrapping_add(v ^ Self::K3);
    }

    #[inline(always)]
    fn write_str(&mut self, s: &str) {
        let bytes = s.as_bytes();
        self.write_u64(bytes.len() as u64);
        let (chunks8, rem8) = bytes.as_chunks::<8>();
        let (pairs, tail8) = chunks8.as_chunks::<2>();
        for [c0, c1] in pairs {
            self.write_u64_pair(u64::from_le_bytes(*c0), u64::from_le_bytes(*c1));
        }
        for chunk in tail8 {
            self.write_u64(u64::from_le_bytes(*chunk));
        }
        if !rem8.is_empty() {
            let mut tail = [0u8; 8];
            if let Some(dst) = tail.get_mut(..rem8.len()) {
                dst.copy_from_slice(rem8);
            }
            self.write_u64(u64::from_le_bytes(tail));
        }
    }

    #[inline(always)]
    fn write_opt_str(&mut self, opt: Option<&str>) {
        match opt {
            None => self.write_u64(0),
            Some(s) => {
                self.write_u64(1);
                self.write_str(s);
            }
        }
    }

    #[inline(always)]
    fn finish(self) -> u128 {
        let a = (self.h1 ^ (self.h2 >> 30)).wrapping_mul(Self::K2);
        let a = (a ^ (a >> 27)).wrapping_mul(Self::K3);
        let b = (self.h2 ^ (self.h1 >> 30)).wrapping_mul(Self::K3);
        let b = (b ^ (b >> 27)).wrapping_mul(Self::K1);
        (u128::from(a ^ (a >> 31)) << 64) | u128::from(b ^ (b >> 31))
    }
}

/// A row's 128-bit content fingerprint computed directly over every field with zero allocation.
#[inline]
fn fingerprint(row: &HomeRow) -> u128 {
    let mut hasher = RowHasher::new();
    let kind_tag: u64 = match row.kind {
        HomeKind::Chief => 1,
        HomeKind::Direct => 2,
        HomeKind::Channel => 3,
        HomeKind::Group => 4,
    };
    let chief_state_tag: u64 = match row.chief_state {
        None => 0,
        Some(ChiefState::Working) => 1,
        Some(ChiefState::Waiting) => 2,
        Some(ChiefState::Idle) => 3,
    };
    let flags = kind_tag
        | (chief_state_tag << 4)
        | (u64::from(row.pinned) << 8)
        | (u64::from(row.marked_unread) << 9)
        | (u64::from(row.muted) << 10)
        | (u64::from(row.pin_position.is_some()) << 11);
    hasher.write_u64_pair(flags, row.unread);
    hasher.write_u64(row.pin_position.unwrap_or(0));
    hasher.write_str(&row.id);
    hasher.write_str(row.owner);
    hasher.write_str(&row.name);
    hasher.write_str(&row.activity_at);
    hasher.write_opt_str(row.preview.as_deref());
    hasher.write_opt_str(row.last_author.as_deref());
    hasher.write_opt_str(row.chief.as_deref());
    hasher.finish()
}

#[cfg(test)]
#[path = "home_delta_tests.rs"]
mod tests;
