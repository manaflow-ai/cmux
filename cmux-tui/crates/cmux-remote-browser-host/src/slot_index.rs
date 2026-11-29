//! Which slot a CEF callback is for, in one hash lookup (RFD 0189 step 4).
//!
//! A shared host's CEF callbacks name a browser (`on_frame`, `on_title`,
//! `on_surface`, ...) or a popup surface (`on_surface_frame`). The host used
//! to find the slot with a linear scan of every slot per callback, so a
//! frame cost grew with the tab count. [`SlotIndex`] remembers the slot key
//! of each browser and surface it has answered for.
//!
//! The index is a cache, never the truth: the slot's own state
//! (`HostTab::browser`, `HostTab::has_surface`) decides. A hit is checked
//! against the slot; a miss or a stale entry falls back to the scan (the old
//! code, kept as the oracle) and repairs the entry. So the index can never
//! answer a slot the scan would not, however the tab's browser or surfaces
//! changed underneath it.

use std::collections::{BTreeMap, HashMap};
use std::hash::Hash;

#[cfg(test)]
use std::cell::Cell;

#[cfg(test)]
thread_local! {
    /// Slots examined (test only): a hit examines one.
    pub(crate) static EXAMINED: Cell<usize> = const { Cell::new(0) };
}

#[inline]
fn examined() {
    #[cfg(test)]
    EXAMINED.with(|c| c.set(c.get() + 1));
}

/// One id space's cache (browser ids or surface ids) -> slot key.
#[derive(Debug)]
pub struct SlotIndex<K> {
    keys: HashMap<K, u32>,
}

impl<K> Default for SlotIndex<K> {
    fn default() -> Self {
        Self { keys: HashMap::new() }
    }
}

impl<K: Copy + Eq + Hash> SlotIndex<K> {
    /// The key of the slot `matches` holds for `id`, as the linear scan of
    /// `slots` (in key order) would find it.
    pub fn find<S>(
        &mut self,
        slots: &BTreeMap<u32, S>,
        id: K,
        matches: impl Fn(&S, K) -> bool,
    ) -> Option<u32> {
        if let Some(&key) = self.keys.get(&id) {
            // The cached slot must still hold `id`. CEF browser and surface
            // ids are unique per host, so at most one slot holds it and the
            // scan would answer this one too.
            examined();
            if slots.get(&key).is_some_and(|s| matches(s, id)) {
                return Some(key);
            }
            self.keys.remove(&id);
        }
        let key = slots.iter().find(|(_, s)| {
            examined();
            matches(s, id)
        });
        let key = key.map(|(k, _)| *k)?;
        self.keys.insert(id, key);
        Some(key)
    }

    /// Drops every entry for slot `key` (its tab closed).
    pub fn forget_slot(&mut self, key: u32) {
        self.keys.retain(|_, k| *k != key);
    }

    /// Entries held (bounded by the ids answered since the last close).
    pub fn len(&self) -> usize {
        self.keys.len()
    }

    pub fn is_empty(&self) -> bool {
        self.keys.is_empty()
    }
}

#[cfg(test)]
#[path = "slot_index_tests.rs"]
mod tests;
