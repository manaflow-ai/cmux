//! DBSP-style incremental materialized views (`ΔInput -> ΔView`) over evicted chats (`evict.rs`).
//!
//! At 11,000+ chats (mostly closed/idle chats evicted into [`super::evict::Tier`]), naive
//! `HashMap::values()` scans turned `live_len()`, `excludeStatus: [closed]` paging
//! (`page_first.rs`), name/prefix resolution (`rehydrate_named`), and `session/new` collision checks
//! (`lifecycle.rs`, `create_key.rs`, `soft_delete.rs`) into `O(N)` full-table walks and 11,000-row
//! clones on every request.
//!
//! [`EvictedIndex`] maintains nine secondary materialized views incrementally via algebraic `-1`
//! (retract old) and `+1` (insert new) deltas under the single tier mutex:
//! - `open_by_order`: non-closed evicted rows ordered newest-first (`O(1)` `live_len()`,
//!   `O(log K + most)` `open_rows_from()`, `O(K)` `open_rows()`).
//! - `by_id`, `by_name`, `by_alias`, `by_handle`, `by_former_name`: ordered prefix views
//!   (`O(log N + matches)` prefix scans, `O(log N)` exact `has_name()`).
//! - `by_tail_segment`: trailing `/`-segment exact view for `bare && ends_with_segments` (`O(1)`).
//! - `by_create_key`, `by_agent_session_id`: exact lookup views for `session/new` (`O(1)`).
//!
//! Single-element buckets stay inline ([`IdSet::One`]) and share one `Arc<str>` per session id
//! across all views; empty buckets are pruned on every `-1` retraction so space stays strictly
//! `O(N)` with zero leaks on rehydrate/delete.

use super::{Evicted, EvictedKeys};
use crate::store::SessionStatus;
use std::cmp::Reverse;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::ops::Bound;
use std::sync::Arc;

/// Compact set of session ids: avoids a `BTreeSet` heap allocation for the 99.9% unique-key case.
enum IdSet {
    One(Arc<str>),
    Many(BTreeSet<Arc<str>>),
}

impl IdSet {
    fn insert(&mut self, id: Arc<str>) {
        match self {
            Self::One(existing) => {
                if *existing != id {
                    let prev = existing.clone();
                    let mut set = BTreeSet::new();
                    set.insert(prev);
                    set.insert(id);
                    *self = Self::Many(set);
                }
            }
            Self::Many(set) => {
                set.insert(id);
            }
        }
    }

    /// Removes `id`; returns `true` when the bucket becomes empty and must be pruned.
    fn remove(&mut self, id: &str) -> bool {
        match self {
            Self::One(existing) => existing.as_ref() == id,
            Self::Many(set) => {
                set.remove(id);
                if set.is_empty() {
                    true
                } else {
                    if set.len() == 1
                        && let Some(only) = set.iter().next().cloned()
                    {
                        *self = Self::One(only);
                    }
                    false
                }
            }
        }
    }

    fn extend_strings(&self, out: &mut BTreeSet<String>) {
        match self {
            Self::One(id) => {
                out.insert(id.as_ref().to_owned());
            }
            Self::Many(set) => {
                for id in set {
                    out.insert(id.as_ref().to_owned());
                }
            }
        }
    }
}

fn btree_add(map: &mut BTreeMap<String, IdSet>, key: &str, id: &Arc<str>) {
    if let Some(bucket) = map.get_mut(key) {
        bucket.insert(id.clone());
    } else {
        map.insert(key.to_owned(), IdSet::One(id.clone()));
    }
}

fn btree_remove(map: &mut BTreeMap<String, IdSet>, key: &str, id: &str) {
    let empty = map.get_mut(key).is_some_and(|bucket| bucket.remove(id));
    if empty {
        map.remove(key);
    }
}

fn hash_add(map: &mut HashMap<String, IdSet>, key: &str, id: &Arc<str>) {
    if let Some(bucket) = map.get_mut(key) {
        bucket.insert(id.clone());
    } else {
        map.insert(key.to_owned(), IdSet::One(id.clone()));
    }
}

fn hash_remove(map: &mut HashMap<String, IdSet>, key: &str, id: &str) {
    let empty = map.get_mut(key).is_some_and(|bucket| bucket.remove(id));
    if empty {
        map.remove(key);
    }
}

/// Trailing `/`-separated segment of `name`, when non-empty:
/// for any non-empty `key` containing no `'/'`, `ends_with_segments(name, key)` holds iff
/// `tail_segment(name) == Some(key)`.
fn tail_segment(name: &str) -> Option<&str> {
    name.rsplit_once('/').map(|(_, tail)| tail).filter(|tail| !tail.is_empty())
}

fn collect_prefix(map: &BTreeMap<String, IdSet>, prefix: &str, out: &mut BTreeSet<String>) {
    for (k, bucket) in map.range::<str, _>((Bound::Included(prefix), Bound::Unbounded)) {
        if !k.starts_with(prefix) {
            break;
        }
        bucket.extend_strings(out);
    }
}

/// Primary evicted-row store plus all incrementally maintained materialized views.
#[derive(Default)]
pub(super) struct EvictedIndex {
    rows: HashMap<String, Arc<Evicted>>,
    open_by_order: BTreeMap<(Reverse<u64>, Arc<str>), Arc<Evicted>>,
    by_id: BTreeSet<Arc<str>>,
    by_name: BTreeMap<String, IdSet>,
    by_alias: BTreeMap<String, IdSet>,
    by_handle: BTreeMap<String, IdSet>,
    by_former_name: BTreeMap<String, IdSet>,
    by_tail_segment: HashMap<String, IdSet>,
    by_create_key: HashMap<String, IdSet>,
    by_agent_session_id: HashMap<String, IdSet>,
}

impl EvictedIndex {
    pub(super) fn len(&self) -> usize {
        self.rows.len()
    }

    pub(super) fn live_len(&self) -> usize {
        self.open_by_order.len()
    }

    pub(super) fn contains_key(&self, id: &str) -> bool {
        self.rows.contains_key(id)
    }

    pub(super) fn get(&self, id: &str) -> Option<&Arc<Evicted>> {
        self.rows.get(id)
    }

    pub(super) fn has_name(&self, name: &str) -> bool {
        self.by_name.contains_key(name)
    }

    pub(super) fn rows(&self) -> Vec<Arc<Evicted>> {
        self.rows.values().cloned().collect()
    }

    pub(super) fn names(&self) -> Vec<String> {
        self.rows.values().map(|row| row.keys.name.clone()).collect()
    }

    /// Every non-closed evicted row, newest first.
    pub(super) fn open_rows(&self) -> Vec<Arc<Evicted>> {
        self.open_by_order.values().cloned().collect()
    }

    /// Up to `most` non-closed evicted rows with `updated_at <= from` (or all when `from` is
    /// `None`), in exact `(Reverse(updated_at), id)` list order.
    pub(super) fn open_rows_from(&self, from: Option<u64>, most: usize) -> Vec<Arc<Evicted>> {
        if most == 0 || self.open_by_order.is_empty() {
            return Vec::new();
        }
        match from {
            None => self.open_by_order.values().take(most).cloned().collect(),
            Some(at) => {
                let start: (Reverse<u64>, Arc<str>) = (Reverse(at), Arc::from(""));
                self.open_by_order.range(start..).take(most).map(|(_, row)| row.clone()).collect()
            }
        }
    }

    /// Inserts or replaces `id -> row`, applying `-1` retraction to any replaced row and `+1`
    /// insertion to all nine materialized views.
    pub(super) fn insert(&mut self, id: String, row: Arc<Evicted>) -> Option<Arc<Evicted>> {
        let old = self.rows.remove(&id);
        if let Some(ref prev) = old {
            self.retract_views(&prev.keys);
        }
        self.apply_insert_views(&row);
        self.rows.insert(id, row);
        old
    }

    /// Replaces the packed payload of an existing evicted row whose [`EvictedKeys`] are unchanged
    /// (`set_evicted_usage`), updating only `rows` and (if open) `open_by_order`.
    pub(super) fn replace_same_keys(&mut self, id: &str, row: Arc<Evicted>) {
        if row.keys.status != SessionStatus::Closed {
            let order_key = (Reverse(row.keys.updated_at), Arc::<str>::from(row.keys.id.as_str()));
            self.open_by_order.insert(order_key, row.clone());
        }
        self.rows.insert(id.to_owned(), row);
    }

    /// Removes `id`, applying `-1` retraction across all nine views and pruning empty buckets.
    pub(super) fn remove(&mut self, id: &str) -> Option<Arc<Evicted>> {
        let old = self.rows.remove(id)?;
        self.retract_views(&old.keys);
        Some(old)
    }

    fn apply_insert_views(&mut self, row: &Arc<Evicted>) {
        let k = &row.keys;
        let id: Arc<str> = Arc::from(k.id.as_str());
        if k.status != SessionStatus::Closed {
            self.open_by_order.insert((Reverse(k.updated_at), id.clone()), row.clone());
        }
        self.by_id.insert(id.clone());
        btree_add(&mut self.by_name, &k.name, &id);
        if let Some(ref alias) = k.alias {
            btree_add(&mut self.by_alias, alias, &id);
        }
        if let Some(ref handle) = k.handle {
            btree_add(&mut self.by_handle, handle, &id);
        }
        for former in &k.former_names {
            btree_add(&mut self.by_former_name, former, &id);
        }
        if let Some(tail) = tail_segment(&k.name) {
            hash_add(&mut self.by_tail_segment, tail, &id);
        }
        if let Some(ref ck) = k.create_key {
            hash_add(&mut self.by_create_key, ck, &id);
        }
        if let Some(ref asid) = k.agent_session_id {
            hash_add(&mut self.by_agent_session_id, asid, &id);
        }
    }

    fn retract_views(&mut self, k: &EvictedKeys) {
        if k.status != SessionStatus::Closed {
            self.open_by_order.remove(&(Reverse(k.updated_at), Arc::from(k.id.as_str())));
        }
        self.by_id.remove(k.id.as_str());
        btree_remove(&mut self.by_name, &k.name, &k.id);
        if let Some(ref alias) = k.alias {
            btree_remove(&mut self.by_alias, alias, &k.id);
        }
        if let Some(ref handle) = k.handle {
            btree_remove(&mut self.by_handle, handle, &k.id);
        }
        for former in &k.former_names {
            btree_remove(&mut self.by_former_name, former, &k.id);
        }
        if let Some(tail) = tail_segment(&k.name) {
            hash_remove(&mut self.by_tail_segment, tail, &k.id);
        }
        if let Some(ref ck) = k.create_key {
            hash_remove(&mut self.by_create_key, ck, &k.id);
        }
        if let Some(ref asid) = k.agent_session_id {
            hash_remove(&mut self.by_agent_session_id, asid, &k.id);
        }
    }

    /// Exact set of evicted ids matching `rehydrate_named(key)`:
    /// `qualified == Some(id) || id.starts_with(key) || name.starts_with(key) || alias.starts_with(key)
    /// || handle.starts_with(key) || former_names.any(|n| n.starts_with(key))
    /// || (!key.contains('/') && ends_with_segments(&name, key))`.
    pub(super) fn ids_matching_named(&self, key: &str, qualified_id: Option<&str>) -> Vec<String> {
        if key.is_empty() || self.rows.is_empty() {
            return Vec::new();
        }
        let mut out = BTreeSet::new();
        if let Some(qid) = qualified_id
            && self.rows.contains_key(qid)
        {
            out.insert(qid.to_owned());
        }
        for id in self.by_id.range::<str, _>((Bound::Included(key), Bound::Unbounded)) {
            if !id.starts_with(key) {
                break;
            }
            out.insert(id.as_ref().to_owned());
        }
        collect_prefix(&self.by_name, key, &mut out);
        collect_prefix(&self.by_alias, key, &mut out);
        collect_prefix(&self.by_handle, key, &mut out);
        collect_prefix(&self.by_former_name, key, &mut out);
        if !key.contains('/')
            && let Some(bucket) = self.by_tail_segment.get(key)
        {
            bucket.extend_strings(&mut out);
        }
        out.into_iter().collect()
    }

    /// Evicted ids matching an exact `create_key` (`O(1)`).
    pub(super) fn ids_by_create_key(&self, key: &str) -> Vec<String> {
        let mut out = BTreeSet::new();
        if let Some(bucket) = self.by_create_key.get(key) {
            bucket.extend_strings(&mut out);
        }
        out.into_iter().collect()
    }

    /// Evicted ids matching any of `session/new`'s exact collision keys (`id`, `create_key`,
    /// `name`, `agent_session_id`) in `O(1)` / `O(log N)` instead of an `O(N)` full-table scan.
    pub(super) fn ids_for_create(
        &self,
        id: &str,
        create_key: Option<&str>,
        name: Option<&str>,
        agent_session_id: Option<&str>,
    ) -> Vec<String> {
        if self.rows.is_empty() {
            return Vec::new();
        }
        let mut out = BTreeSet::new();
        if self.rows.contains_key(id) {
            out.insert(id.to_owned());
        }
        if let Some(ck) = create_key
            && let Some(bucket) = self.by_create_key.get(ck)
        {
            bucket.extend_strings(&mut out);
        }
        if let Some(n) = name
            && let Some(bucket) = self.by_name.get(n)
        {
            bucket.extend_strings(&mut out);
        }
        if let Some(asid) = agent_session_id
            && let Some(bucket) = self.by_agent_session_id.get(asid)
        {
            bucket.extend_strings(&mut out);
        }
        out.into_iter().collect()
    }

    /// First unused `agent` or `agent-N` (N >= 1) not in `resident` or `self.by_name`.
    pub(super) fn first_free_agent_name(&self, resident: &HashSet<String>, agent: &str) -> String {
        let mut n = 0usize;
        loop {
            let candidate = if n == 0 { agent.to_owned() } else { format!("{agent}-{n}") };
            if !resident.contains(&candidate) && !self.by_name.contains_key(&candidate) {
                return candidate;
            }
            n = n.saturating_add(1);
        }
    }

    /// `name` if free in `resident` and `self.by_name`, else first free `name-N` (N >= 2).
    pub(super) fn first_free_suffixed_name(
        &self,
        resident: &HashSet<String>,
        name: &str,
    ) -> String {
        if !resident.contains(name) && !self.by_name.contains_key(name) {
            return name.to_owned();
        }
        let mut n = 2usize;
        loop {
            let candidate = format!("{name}-{n}");
            if !resident.contains(&candidate) && !self.by_name.contains_key(&candidate) {
                return candidate;
            }
            n = n.saturating_add(1);
        }
    }

    #[cfg(test)]
    pub(super) fn view_lengths(&self) -> [usize; 10] {
        [
            self.rows.len(),
            self.open_by_order.len(),
            self.by_id.len(),
            self.by_name.len(),
            self.by_alias.len(),
            self.by_handle.len(),
            self.by_former_name.len(),
            self.by_tail_segment.len(),
            self.by_create_key.len(),
            self.by_agent_session_id.len(),
        ]
    }
}
