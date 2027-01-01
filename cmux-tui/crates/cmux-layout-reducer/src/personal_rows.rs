//! The personal workspace rows of `list-personal` as a change set: what a `personal-changed` event
//! carries for a subscriber that follows them (`personal-deltas-v1`), and how a client that holds
//! the reply applies it. The daemon writes the change set ([`changes`]) and a phone reads it
//! ([`apply`]); both are here so they cannot disagree.
//!
//! Before, a phone read `list-personal` whole after every `personal-changed`: 65 to 73 KB on the
//! wire each on a Mac with 1,200 to 1,400 workspaces, 100 times while the Mac added 100 workspaces
//! (3.48 MB, 2026-12-14), where one added row is under 300 bytes. Slimming the rows does not help:
//! what survives deflate is their random keys (3% saved).
//!
//! The shape:
//!
//! ```text
//! {"removed": [{"session_id", "workspace_key"}, ...],
//!  "placed":  [{"after": {"session_id", "workspace_key"} | null, "row": {...}}, ...],
//!  "count": N, "order": "<16 hex>"}
//! ```
//!
//! - `removed`: rows that are gone.
//! - `placed`: rows that are new or moved, in the order they have after the change. Each names the
//!   row before it (`after`, `null` for the first row), never an index: with an index, one insert
//!   would change every row after it. `row` is the row as `list-personal` has it, without `index`.
//! - `count` and `order`: how many rows there are after the change and a digest of their keys in
//!   order ([`order_digest`]). A client whose result differs holds something else and reads
//!   `list-personal` again.
//!
//! A row is known by `(session_id, workspace_key)`. Its `index` is its place in the list, so it is
//! never sent: the client numbers the rows again.
//!
//! [`changes`] answers `None` when a row that stays changed anything but its place (its group, its
//! theme): that is not a change of the order, and the client reads the reply whole, as it did.

use serde_json::{Map, Value, json};
use std::collections::{HashMap, HashSet};

/// A row's key: `(session_id, workspace_key)`.
fn key(row: &Value) -> Option<(&str, &str)> {
    Some((row.get("session_id")?.as_str()?, row.get("workspace_key")?.as_str()?))
}

/// A key as the change set writes it.
fn key_json(key: (&str, &str)) -> Value {
    json!({"session_id": key.0, "workspace_key": key.1})
}

/// `row` without its `index`: what is compared and what is sent.
fn body(row: &Value) -> Option<Map<String, Value>> {
    let mut body = row.as_object()?.clone();
    body.remove("index");
    Some(body)
}

/// A digest of the rows' keys in order: FNV-1a (64 bit) over each key's two parts, each ended by a
/// byte no id holds, as 16 hex digits. It tells two lists apart; it is no proof against a forger
/// (the client already trusts its Mac).
pub fn order_digest<'a>(keys: impl Iterator<Item = (&'a str, &'a str)>) -> String {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    let mut take = |bytes: &[u8], end: u8| {
        for byte in bytes.iter().copied().chain(std::iter::once(end)) {
            hash ^= u64::from(byte);
            hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
        }
    };
    for (session, workspace) in keys {
        take(session.as_bytes(), 0x1f);
        take(workspace.as_bytes(), 0x1e);
    }
    format!("{hash:016x}")
}

/// The digest of `rows`' order, or `None` when a row has no key.
pub fn rows_digest(rows: &[Value]) -> Option<String> {
    let keys = rows.iter().map(key).collect::<Option<Vec<_>>>()?;
    Some(order_digest(keys.into_iter()))
}

/// Each row's place by its key; `None` when a row has no key or two rows share one.
fn places(rows: &[Value]) -> Option<HashMap<(&str, &str), usize>> {
    let mut out = HashMap::with_capacity(rows.len());
    for (index, row) in rows.iter().enumerate() {
        if out.insert(key(row)?, index).is_some() {
            return None;
        }
    }
    Some(out)
}

/// The places (in `sequence`) of one longest strictly increasing run of its values.
fn longest_increasing(sequence: &[usize]) -> HashSet<usize> {
    // `tails[n]`: the place in `sequence` of the smallest value that ends a run of length n + 1.
    let mut tails: Vec<usize> = Vec::new();
    let mut previous: Vec<Option<usize>> = vec![None; sequence.len()];
    for (at, value) in sequence.iter().enumerate() {
        let length =
            tails.partition_point(|tail| sequence.get(*tail).is_some_and(|tail| tail < value));
        if let Some(slot) = previous.get_mut(at) {
            *slot = length.checked_sub(1).and_then(|before| tails.get(before).copied());
        }
        match tails.get_mut(length) {
            Some(tail) => *tail = at,
            None => tails.push(at),
        }
    }
    let mut kept = HashSet::with_capacity(tails.len());
    let mut next = tails.last().copied();
    while let Some(at) = next {
        kept.insert(at);
        next = previous.get(at).copied().flatten();
    }
    kept
}

/// The change set that turns `before` into `after` (two `workspaces` lists of `list-personal`), or
/// `None` when it is not a change of the order alone: a row without a key, two rows with one key,
/// or a row that stays and changed anything but its place.
pub fn changes(before: &[Value], after: &[Value]) -> Option<Value> {
    let was = places(before)?;
    let now = places(after)?;
    let removed: Vec<Value> =
        before.iter().filter_map(key).filter(|key| !now.contains_key(key)).map(key_json).collect();
    // The rows that stay, in their new order, by their old place: the longest run still in its
    // old order stays where it is, and every other row is placed again.
    let mut stayed_at = Vec::new();
    let mut old_places = Vec::new();
    for (index, row) in after.iter().enumerate() {
        let Some(old) = was.get(&key(row)?) else { continue };
        if body(before.get(*old)?)? != body(row)? {
            return None;
        }
        stayed_at.push(index);
        old_places.push(*old);
    }
    let in_place: HashSet<usize> = longest_increasing(&old_places)
        .into_iter()
        .filter_map(|at| stayed_at.get(at).copied())
        .collect();
    let mut placed = Vec::new();
    for (index, row) in after.iter().enumerate() {
        if in_place.contains(&index) {
            continue;
        }
        let before_it = match index.checked_sub(1) {
            Some(previous) => key_json(key(after.get(previous)?)?),
            None => Value::Null,
        };
        placed.push(json!({"after": before_it, "row": Value::Object(body(row)?)}));
    }
    Some(json!({
        "removed": removed,
        "placed": placed,
        "count": after.len(),
        "order": rows_digest(after)?,
    }))
}

/// A key the change set wrote: an object of exactly the two parts.
fn read_key(value: &Value) -> Option<(String, String)> {
    let object = value.as_object()?;
    (object.len() == 2).then_some(())?;
    let part = |name: &str| Some(object.get(name)?.as_str()?.to_string());
    Some((part("session_id")?, part("workspace_key")?))
}

/// `rows` after `changes`, each numbered by its place, or `None` when the result may not be the
/// sender's: a part this build does not know, a row named that is not held, or a result whose
/// count or order is not the one the change set says. The caller then reads the reply whole.
pub fn apply(rows: &[Value], changes: &Value) -> Option<Vec<Value>> {
    let changes = changes.as_object()?;
    // A part a newer sender added is not skipped: the rows without it might not be the sender's.
    if changes.keys().any(|key| !matches!(key.as_str(), "removed" | "placed" | "count" | "order")) {
        return None;
    }
    let count = usize::try_from(changes.get("count")?.as_u64()?).ok()?;
    let order = changes.get("order")?.as_str()?;
    let removed =
        changes.get("removed")?.as_array()?.iter().map(read_key).collect::<Option<Vec<_>>>()?;
    let mut placed = Vec::new();
    for entry in changes.get("placed")?.as_array()? {
        let entry = entry.as_object()?;
        if entry.len() != 2 {
            return None;
        }
        let after = match entry.get("after")? {
            Value::Null => None,
            named => Some(read_key(named)?),
        };
        let row = entry.get("row")?;
        let (session, workspace) = key(row)?;
        if row.get("index").is_some() {
            return None;
        }
        placed.push((after, (session.to_string(), workspace.to_string()), row.clone()));
    }

    let held = places(rows)?;
    // Every row said gone is held, and none is named twice.
    let mut leaving: HashSet<(&str, &str)> =
        HashSet::with_capacity(removed.len().saturating_add(placed.len()));
    for (session, workspace) in &removed {
        let named = (session.as_str(), workspace.as_str());
        if !held.contains_key(&named) || !leaving.insert(named) {
            return None;
        }
    }
    // No row is placed twice, and none is both gone and placed.
    let mut arriving: HashSet<(&str, &str)> = HashSet::with_capacity(placed.len());
    for (_, (session, workspace), _) in &placed {
        let named = (session.as_str(), workspace.as_str());
        if leaving.contains(&named) || !arriving.insert(named) {
            return None;
        }
    }
    // The rows that stay in place, then each placed row right after the row it names.
    let mut next: Vec<Value> = rows
        .iter()
        .filter(|row| {
            key(row).is_some_and(|key| !leaving.contains(&key) && !arriving.contains(&key))
        })
        .cloned()
        .collect();
    for (after, _, row) in placed {
        let at = match after {
            None => 0,
            Some((session, workspace)) => {
                let named = (session.as_str(), workspace.as_str());
                next.iter().position(|row| key(row) == Some(named))?.saturating_add(1)
            }
        };
        next.insert(at, row);
    }
    for (index, row) in next.iter_mut().enumerate() {
        row.as_object_mut()?.insert("index".to_string(), json!(index));
    }
    (next.len() == count && rows_digest(&next)?.as_str() == order).then_some(next)
}

#[cfg(test)]
#[path = "personal_rows_tests.rs"]
mod tests;
