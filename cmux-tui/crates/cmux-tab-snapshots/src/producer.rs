//! The Mac side's tab state. The host feeds it what each tab shows now
//! ([`Observation`]) and which tabs closed. The producer bumps `rev` only
//! when a row's content changed, keeps blobs in its [`BlobStore`], and keeps
//! a bounded history so a reconnecting phone gets one delta from its rev.
//!
//! The host passes an `epoch` at construction: a fresh random value for every
//! start of the host process. Every manifest and delta carries it, and a
//! `resume` from another epoch (or none) gets a manifest, so a phone's rev
//! from an earlier run is never read as a rev of this one. `rev` starts at
//! the value the host passes. When the tab ids stop meaning what they did
//! (the host is on a new run of the daemon that numbers them),
//! [`Producer::new_epoch`] starts over under a new epoch.

use crate::hash::{BlobHash, Mime};
use crate::row::{Kind, Row, RowPatch, reorder};
use crate::store::BlobStore;
use crate::wire::{Delta, Manifest};
use std::collections::{HashMap, VecDeque};

/// A favicon's bytes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FaviconInput {
    pub mime: Mime,
    pub bytes: Vec<u8>,
}

/// An image (a card thumbnail or a full frame).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ImageInput {
    pub mime: Mime,
    pub bytes: Vec<u8>,
    pub width: u32,
    pub height: u32,
}

/// A terminal's screen as text.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ScreenInput {
    pub text: String,
    pub cols: u32,
    pub rows: u32,
}

/// What one tab shows now. A `None` part means the tab has none.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Observation {
    pub tab_id: String,
    /// The tab's durable id ([`Row::tab_key`]); empty when unknown.
    pub tab_key: String,
    pub title: String,
    pub kind: Kind,
    pub favicon: Option<FaviconInput>,
    pub thumb: Option<ImageInput>,
    pub screen: Option<ScreenInput>,
    pub frame: Option<ImageInput>,
    pub captured_at_ms: i64,
}

#[derive(Debug)]
struct Change {
    rev: u64,
    changed: Vec<RowPatch>,
    removed: Vec<String>,
    /// True when this change moved tabs.
    reordered: bool,
}

#[derive(Debug)]
pub struct Producer {
    epoch: String,
    rows: Vec<Row>,
    rev: u64,
    /// The oldest rev a delta can start from.
    oldest_base: u64,
    history: VecDeque<Change>,
    history_cap: usize,
    store: BlobStore,
    /// Each row's index by `tab_id` (RFD 0189: an observation finds its row
    /// in one lookup, not a scan). Rebuilt on the next lookup after a close
    /// or a reorder moved rows (`by_id_stale`); a new row adds itself.
    by_id: HashMap<String, usize>,
    by_id_stale: bool,
}

impl Producer {
    /// `epoch`: this run's identity, fresh per host start (the crate does not
    /// generate it). `first_rev`: the rev of the empty state. `history_cap`: how many revs
    /// a resume can reach back. `recent_blob_cap`: see [`BlobStore::new`].
    pub fn new(
        epoch: impl Into<String>,
        first_rev: u64,
        history_cap: usize,
        recent_blob_cap: usize,
    ) -> Self {
        Self {
            epoch: epoch.into(),
            rows: Vec::new(),
            rev: first_rev,
            oldest_base: first_rev,
            history: VecDeque::new(),
            history_cap,
            store: BlobStore::new(recent_blob_cap),
            by_id: HashMap::new(),
            by_id_stale: false,
        }
    }

    /// The index of `tab_id`'s row, as `rows.iter().position` finds it.
    fn index_of(&mut self, tab_id: &str) -> Option<usize> {
        if self.by_id_stale {
            self.by_id.clear();
            for (i, row) in self.rows.iter().enumerate() {
                self.by_id.entry(row.tab_id.clone()).or_insert(i);
            }
            self.by_id_stale = false;
            #[cfg(test)]
            tests_index::ROWS_VISITED.with(|c| c.set(c.get() + self.rows.len()));
        }
        self.by_id.get(tab_id).copied()
    }

    pub fn epoch(&self) -> &str {
        &self.epoch
    }

    pub fn rev(&self) -> u64 {
        self.rev
    }

    pub fn rows(&self) -> &[Row] {
        &self.rows
    }

    pub fn store(&self) -> &BlobStore {
        &self.store
    }

    pub fn manifest(&self) -> Manifest {
        Manifest { epoch: self.epoch.clone(), rev: self.rev, rows: self.rows.clone() }
    }

    /// Records what a tab shows. Returns true when that is a change (a new
    /// rev). The same content again changes nothing, even with a newer
    /// `capturedAtMs`.
    pub fn observe(&mut self, obs: Observation) -> bool {
        let index = self.index_of(&obs.tab_id);
        let favicon_hash = obs.favicon.as_ref().map(|f| BlobHash::of(&f.bytes));
        let thumb_hash = obs.thumb.as_ref().map(|t| BlobHash::of(&t.bytes));
        let screen_hash = obs.screen.as_ref().map(|s| BlobHash::of(s.text.as_bytes()));
        let frame_hash = obs.frame.as_ref().map(|f| BlobHash::of(&f.bytes));

        let thumb_w = obs.thumb.as_ref().map_or(0, |t| t.width);
        let thumb_h = obs.thumb.as_ref().map_or(0, |t| t.height);
        let thumb_mime = obs.thumb.as_ref().map_or(Mime::OctetStream, |t| t.mime);
        let screen_cols = obs.screen.as_ref().map_or(0, |s| s.cols);
        let screen_rows = obs.screen.as_ref().map_or(0, |s| s.rows);

        let new_row = Row {
            tab_id: obs.tab_id,
            tab_key: obs.tab_key,
            title: obs.title,
            kind: obs.kind,
            favicon_hash,
            thumb_hash,
            thumb_w,
            thumb_h,
            thumb_mime,
            screen_hash,
            screen_cols,
            screen_rows,
            frame_hash,
            captured_at_ms: obs.captured_at_ms,
        };

        let (patch, (old_fav, old_thumb, old_screen, old_frame)) =
            match index.and_then(|i| self.rows.get(i)) {
                Some(old) => {
                    // Fast path: identical content changes nothing — skip cloning
                    // `old` and skip redundant `store.acquire` + `store.release`.
                    let Some(patch) = RowPatch::diff(old, &new_row) else {
                        return false;
                    };
                    (patch, (old.favicon_hash, old.thumb_hash, old.screen_hash, old.frame_hash))
                }
                None => (RowPatch::full(&new_row), (None, None, None, None)),
            };

        // Insert newly referenced blobs before releasing old ones so a blob
        // moving between slots stays live and registers a dedupe hit.
        let store = &mut self.store;
        if let Some((hash, f)) = favicon_hash.zip(obs.favicon.as_ref())
            && old_fav != Some(hash)
        {
            store.insert_hashed(hash, f.mime, &f.bytes);
        }
        if let Some((hash, t)) = thumb_hash.zip(obs.thumb.as_ref())
            && old_thumb != Some(hash)
        {
            store.insert_hashed(hash, t.mime, &t.bytes);
        }
        if let Some((hash, s)) = screen_hash.zip(obs.screen.as_ref())
            && old_screen != Some(hash)
        {
            store.insert_hashed(hash, Mime::ScreenText, s.text.as_bytes());
        }
        if let Some((hash, f)) = frame_hash.zip(obs.frame.as_ref())
            && old_frame != Some(hash)
        {
            store.insert_hashed(hash, f.mime, &f.bytes);
        }

        let old_slots = [old_fav, old_thumb, old_screen, old_frame];
        let new_slots = [favicon_hash, thumb_hash, screen_hash, frame_hash];
        for (old_h, new_h) in old_slots.into_iter().zip(new_slots) {
            if let Some(hash) = old_h
                && Some(hash) != new_h
            {
                store.release(hash);
            }
        }

        match index.and_then(|i| self.rows.get_mut(i)) {
            Some(slot) => *slot = new_row,
            None => {
                self.by_id.insert(new_row.tab_id.clone(), self.rows.len());
                self.rows.push(new_row);
            }
        }
        self.record(vec![patch], Vec::new(), false);
        true
    }

    /// Starts over under `epoch`: every row goes, and no delta reaches back
    /// past this point, so a phone on the old epoch (resuming, or open
    /// now) gets a manifest of the new rows only. `rev` keeps counting up,
    /// so no rev of the old epoch is a rev of the new one either.
    pub fn new_epoch(&mut self, epoch: impl Into<String>) {
        for row in std::mem::take(&mut self.rows) {
            for hash in row.hashes() {
                self.store.release(hash);
            }
        }
        self.by_id.clear();
        self.by_id_stale = false;
        self.epoch = epoch.into();
        self.rev = self.rev.saturating_add(1);
        self.oldest_base = self.rev;
        self.history.clear();
    }

    /// Closes a tab. Returns false when no such tab is known.
    pub fn remove(&mut self, tab_id: &str) -> bool {
        let Some(index) = self.index_of(tab_id) else {
            return false;
        };
        let row = self.rows.remove(index);
        self.by_id_stale = true;
        for hash in row.hashes() {
            self.store.release(hash);
        }
        self.record(Vec::new(), vec![row.tab_id], false);
        true
    }

    /// Sets the tab order: the listed tabs first, in the listed order, then
    /// every unlisted tab in its old relative order. Unknown ids are
    /// ignored. Returns true when that is a change (a new rev).
    pub fn set_order<S: AsRef<str>>(&mut self, order: &[S]) -> bool {
        if !reorder(&mut self.rows, order) {
            return false;
        }
        self.by_id_stale = true;
        self.record(Vec::new(), Vec::new(), true);
        true
    }

    /// One delta from `base_rev` to now, or `None` when `base_rev` is older
    /// than the history reaches or is not a rev this producer handed out.
    /// At the current rev it is an empty delta.
    pub fn delta_since(&self, base_rev: u64) -> Option<Delta> {
        if base_rev < self.oldest_base || base_rev > self.rev {
            return None;
        }
        let start = self.history.partition_point(|c| c.rev <= base_rev);
        let mut changed: Vec<RowPatch> = Vec::new();
        let mut at: HashMap<&str, usize> = HashMap::new();
        let mut removed_slots: Vec<Option<&str>> = Vec::new();
        let mut removed_at: HashMap<&str, usize> = HashMap::new();
        let mut reordered = false;
        for change in self.history.iter().skip(start) {
            reordered |= change.reordered;
            for id in &change.removed {
                let id_str = id.as_str();
                if let Some(i) = at.remove(id_str)
                    && let Some(p) = changed.get_mut(i)
                {
                    p.tab_id.clear();
                }
                if !removed_at.contains_key(id_str) {
                    removed_at.insert(id_str, removed_slots.len());
                    removed_slots.push(Some(id_str));
                }
            }
            for patch in &change.changed {
                let id_str = patch.tab_id.as_str();
                if let Some(ri) = removed_at.remove(id_str)
                    && let Some(slot) = removed_slots.get_mut(ri)
                {
                    *slot = None;
                }
                match at.get(id_str).and_then(|&i| changed.get_mut(i)) {
                    Some(existing) => existing.merge(patch.clone()),
                    None => {
                        at.insert(id_str, changed.len());
                        changed.push(patch.clone());
                    }
                }
            }
        }
        changed.retain(|p| !p.tab_id.is_empty());
        let removed: Vec<String> = removed_slots.into_iter().flatten().map(str::to_owned).collect();
        // The order is the current one: later appends and removals are
        // already reflected in it.
        let order = reordered.then(|| self.rows.iter().map(|r| r.tab_id.clone()).collect());
        Some(Delta { epoch: self.epoch.clone(), rev: self.rev, base_rev, changed, removed, order })
    }

    fn record(&mut self, changed: Vec<RowPatch>, removed: Vec<String>, reordered: bool) {
        self.rev = self.rev.saturating_add(1);
        self.history.push_back(Change { rev: self.rev, changed, removed, reordered });
        while self.history.len() > self.history_cap {
            match self.history.pop_front() {
                Some(dropped) => self.oldest_base = dropped.rev,
                None => break,
            }
        }
        if self.history_cap == 0 {
            self.oldest_base = self.rev;
        }
    }
}

#[cfg(test)]
#[path = "producer_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "producer_index_tests.rs"]
mod tests_index;
