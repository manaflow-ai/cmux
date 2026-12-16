//! The room pins of `list-personal` as a change set: what a `personal-changed` event carries
//! beside the workspace rows' (`personal_rows`) for a subscriber that follows them
//! (`personal-deltas-v1`), and how a client that holds the reply applies it. The daemon writes the
//! change set ([`changes`]) and a phone reads it ([`apply`]); both are here so they cannot
//! disagree.
//!
//! Why the pins: the Mac app pins a new workspace to its window's room before it creates it
//! (`pin-workspace`, then the create), so every workspace added from the Mac changes `pins` as
//! well as `workspaces`. With the rows' change set alone, that pin made the event carry no change
//! set, and a phone read `list-personal` whole for it: 31 and 30 whole reads (1.74 and 1.89 MB)
//! for two bursts of 50 adds on a Mac with about 1,100 workspaces (pair, 2026-12-14).
//!
//! The shape:
//!
//! ```text
//! {"removed": [{"session_id", "workspace_key"}, ...],
//!  "put":     [{"session_id", "workspace_key", "profile"}, ...],
//!  "count": N, "digest": "<16 hex>"}
//! ```
//!
//! - `removed`: pins that are gone.
//! - `put`: pins that are new or name another room now, as `list-personal` has them.
//! - `count` and `digest`: how many pins there are after the change and a digest of them in
//!   order ([`pins_digest`]). A client whose result differs holds something else and reads
//!   `list-personal` again.
//!
//! A pin is known by `(session_id, workspace_key)`, and `list-personal` lists the pins in the
//! order of those two (bytewise), which is the order [`apply`] leaves them in.

use std::collections::{BTreeMap, HashSet};

use serde_json::{Value, json};

/// A pin's key: its session and its workspace.
fn key(pin: &Value) -> Option<(&str, &str)> {
    Some((pin.get("session_id")?.as_str()?, pin.get("workspace_key")?.as_str()?))
}

/// A pin as `list-personal` has it: exactly its key and its room.
fn parts(pin: &Value) -> Option<(&str, &str, &str)> {
    let object = pin.as_object()?;
    (object.len() == 3).then_some(())?;
    let (session, workspace) = key(pin)?;
    Some((session, workspace, object.get("profile")?.as_str()?))
}

/// The pins by their key, or `None` when one is not a pin as `list-personal` has it, a key is
/// there twice, or they are not in the order of their keys.
fn by_key(pins: &[Value]) -> Option<BTreeMap<(&str, &str), &str>> {
    let mut map = BTreeMap::new();
    let mut last: Option<(&str, &str)> = None;
    for pin in pins {
        let (session, workspace, profile) = parts(pin)?;
        if last.is_some_and(|last| last >= (session, workspace)) {
            return None;
        }
        last = Some((session, workspace));
        map.insert((session, workspace), profile);
    }
    Some(map)
}

/// A digest of pins in order: FNV-1a (64 bit) over each pin's session, workspace and room, each
/// ended by a byte no id holds, as 16 hex digits. It tells two lists apart; it is no proof
/// against a forger (the client already trusts its Mac).
fn digest<'a>(pins: impl Iterator<Item = (&'a str, &'a str, &'a str)>) -> String {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    let mut take = |bytes: &[u8], end: u8| {
        for byte in bytes.iter().copied().chain(std::iter::once(end)) {
            hash ^= u64::from(byte);
            hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
        }
    };
    for (session, workspace, profile) in pins {
        take(session.as_bytes(), 0x1f);
        take(workspace.as_bytes(), 0x1e);
        take(profile.as_bytes(), 0x1d);
    }
    format!("{hash:016x}")
}

/// The digest of `pins`, or `None` when one is not a pin as `list-personal` has it.
pub fn pins_digest(pins: &[Value]) -> Option<String> {
    let all = pins.iter().map(parts).collect::<Option<Vec<_>>>()?;
    Some(digest(all.into_iter()))
}

/// The change set that turns `before` into `after` (two `pins` lists of `list-personal`), or
/// `None` when either is not a list a change set can say: a pin with another shape, a key twice,
/// or pins out of the order of their keys.
pub fn changes(before: &[Value], after: &[Value]) -> Option<Value> {
    let was = by_key(before)?;
    let now = by_key(after)?;
    let removed: Vec<Value> = was
        .keys()
        .filter(|key| !now.contains_key(*key))
        .map(|(session, workspace)| json!({"session_id": session, "workspace_key": workspace}))
        .collect();
    let put: Vec<Value> = now
        .iter()
        .filter(|(key, profile)| was.get(*key) != Some(*profile))
        .map(|((session, workspace), profile)| {
            json!({"session_id": session, "workspace_key": workspace, "profile": profile})
        })
        .collect();
    Some(json!({
        "removed": removed,
        "put": put,
        "count": after.len(),
        "digest": pins_digest(after)?,
    }))
}

/// `pins` after `changes`, in the order of their keys, or `None` when the result may not be the
/// sender's: a part this build does not know, a pin said gone that is not held, a pin named
/// twice, or a result whose count or digest is not the one the change set says. The caller then
/// reads the reply whole.
pub fn apply(pins: &[Value], changes: &Value) -> Option<Vec<Value>> {
    let changes = changes.as_object()?;
    // A part a newer sender added is not skipped: the pins without it might not be the sender's.
    if changes.keys().any(|key| !matches!(key.as_str(), "removed" | "put" | "count" | "digest")) {
        return None;
    }
    let count = usize::try_from(changes.get("count")?.as_u64()?).ok()?;
    let said = changes.get("digest")?.as_str()?;
    let mut held: BTreeMap<(String, String), String> = by_key(pins)?
        .into_iter()
        .map(|((session, workspace), profile)| {
            ((session.to_string(), workspace.to_string()), profile.to_string())
        })
        .collect();
    let mut named: HashSet<(String, String)> = HashSet::new();
    for gone in changes.get("removed")?.as_array()? {
        let object = gone.as_object()?;
        (object.len() == 2).then_some(())?;
        let (session, workspace) = key(gone)?;
        let key = (session.to_string(), workspace.to_string());
        // Every pin said gone is held, and none is named twice.
        held.remove(&key)?;
        named.insert(key).then_some(())?;
    }
    for pin in changes.get("put")?.as_array()? {
        let (session, workspace, profile) = parts(pin)?;
        let key = (session.to_string(), workspace.to_string());
        // No pin is put twice, and none is both gone and put.
        named.insert(key.clone()).then_some(())?;
        held.insert(key, profile.to_string());
    }
    let next: Vec<Value> = held
        .iter()
        .map(|((session, workspace), profile)| {
            json!({"session_id": session, "workspace_key": workspace, "profile": profile})
        })
        .collect();
    (next.len() == count && pins_digest(&next)?.as_str() == said).then_some(next)
}

#[cfg(test)]
#[path = "personal_pins_tests.rs"]
mod tests;
