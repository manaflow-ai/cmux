//! Bounded weak interning of `session_patch::Shape` object key tuples and key strings.
//!
//! Every `SessionSummary` row carries ~65-120 sorted object keys (`"id"`, `"status"`,
//! `"updatedAt"`, `"usageStats"`, ...). Interning the sorted key tuple `Arc<[Arc<str>]>` per
//! distinct object schema eliminates ~110-140 `Box<str>` heap allocations on every `shape_of`
//! call, shrinks per-entry `Shape::Object` storage from 40 bytes to 16 bytes (paired with the
//! thin-pointer `ArrayShape` wrapper), and enables an O(1) `Arc::ptr_eq` schema-match fast path
//! during merge-patch diffing.
//!
//! Both pools store only `Weak` references and cap bookkeeping at fixed bounds, so arbitrary
//! dynamic keys (such as user `tags`) are freed as soon as their rows leave `SentRows`.

use super::ArrayShape;
use parking_lot::{Mutex, RwLock};
use serde_json::{Map, Value};
use std::collections::HashMap;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::sync::{Arc, LazyLock, Weak};

/// Bounded bookkeeping for distinct object key schemas (a fleet typically has ~20-60 shapes).
pub(super) const MAX_KEY_TUPLES: usize = 1024;
/// Bounded bookkeeping for distinct key names (summary schema fields + active tag keys).
pub(super) const MAX_KEY_STRINGS: usize = 2048;

// test-hook-allow: immutable empty key slice sentinel, never a test hook
static EMPTY_KEYS: LazyLock<Arc<[Arc<str>]>> = LazyLock::new(|| Arc::from([]));
// test-hook-allow: immutable empty array shape sentinel, never a test hook
static EMPTY_ARRAY: LazyLock<Arc<ArrayShape>> =
    LazyLock::new(|| Arc::new(ArrayShape(Box::from([]))));
// test-hook-allow: bounded weak interner storing only Arc<[Arc<str>]> key schemas, never a hook
static KEY_TUPLES: LazyLock<RwLock<HashMap<u64, Weak<[Arc<str>]>>>> =
    LazyLock::new(RwLock::default);
// test-hook-allow: bounded weak interner storing only Arc<str> JSON key strings, never a hook
static KEY_STRINGS: LazyLock<Mutex<HashMap<u64, Weak<str>>>> = LazyLock::new(Mutex::default);

/// Shared empty `Arc<ArrayShape>` for empty JSON arrays (`queue: []`, `usageWarnings: []`, ...).
pub(super) fn empty_array() -> Arc<ArrayShape> {
    Arc::clone(&EMPTY_ARRAY)
}

fn hash_str(s: &str) -> u64 {
    let mut h = DefaultHasher::new();
    s.hash(&mut h);
    h.finish()
}

fn hash_map_keys(map: &Map<String, Value>) -> u64 {
    let mut h = DefaultHasher::new();
    map.len().hash(&mut h);
    for key in map.keys() {
        key.hash(&mut h);
    }
    h.finish()
}

fn tuple_matches_map(tuple: &[Arc<str>], map: &Map<String, Value>) -> bool {
    tuple.len() == map.len()
        && tuple.iter().zip(map.keys()).all(|(existing, key)| existing.as_ref() == key.as_str())
}

fn insert_bounded<T: ?Sized>(
    pool: &mut HashMap<u64, Weak<T>>,
    limit: usize,
    hash: u64,
    v: &Arc<T>,
) {
    if pool.len() >= limit && !pool.contains_key(&hash) {
        pool.retain(|_, weak| weak.strong_count() != 0);
        if pool.len() >= limit
            && let Some(evict) = pool.keys().next().copied()
        {
            pool.remove(&evict);
        }
    }
    pool.insert(hash, Arc::downgrade(v));
}

/// Returns a shared sorted key tuple for `map`, taking only a shared read lock and allocating
/// nothing on cache hit.
pub(super) fn intern_keys(map: &Map<String, Value>) -> Arc<[Arc<str>]> {
    if map.is_empty() {
        return Arc::clone(&EMPTY_KEYS);
    }
    let hash = hash_map_keys(map);
    {
        let pool = KEY_TUPLES.read();
        if let Some(existing) = pool
            .get(&hash)
            .and_then(Weak::upgrade)
            .filter(|existing| tuple_matches_map(existing, map))
        {
            return existing;
        }
    }
    // Cold path (unseen key schema): batch-intern missing key names under a single lock of
    // `KEY_STRINGS` with zero nested locking against `KEY_TUPLES`.
    let keys: Vec<Arc<str>> = {
        let mut strings = KEY_STRINGS.lock();
        map.keys()
            .map(|k| {
                let kh = hash_str(k);
                if let Some(existing) = strings
                    .get(&kh)
                    .and_then(Weak::upgrade)
                    .filter(|existing| existing.as_ref() == k.as_str())
                {
                    return existing;
                }
                let arc: Arc<str> = Arc::from(k.as_str());
                insert_bounded(&mut strings, MAX_KEY_STRINGS, kh, &arc);
                arc
            })
            .collect()
    };
    let tuple: Arc<[Arc<str>]> = Arc::from(keys);
    let mut pool = KEY_TUPLES.write();
    if let Some(existing) =
        pool.get(&hash).and_then(Weak::upgrade).filter(|existing| tuple_matches_map(existing, map))
    {
        return existing;
    }
    insert_bounded(&mut pool, MAX_KEY_TUPLES, hash, &tuple);
    tuple
}

#[cfg(test)]
pub(super) fn pool_counts() -> (usize, usize) {
    (KEY_TUPLES.read().len(), KEY_STRINGS.lock().len())
}
