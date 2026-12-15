//! The rows a `personal-changed` event carries (its `delta`), so a frontend
//! that holds the state the previous event stated applies the change in
//! place instead of refetching all of `list-personal` (about 1.2 MB in a
//! session of a few thousand workspaces, once per Cmd-N).
//!
//! The delta is taken from state, not from the writes: the rows the previous
//! event stated against the rows now. So every path that moves
//! `personal_revision` is covered, including ones that write no journal fact
//! (a created workspace's row, the sidebar document's write-back).
//!
//! Each list of `list-personal` that changed gets one splice:
//! `{"at": i, "remove": n, "insert": [rows]}` replaces `n` rows from position
//! `i` with `insert`, the rows in `list-personal`'s own shape. A workspace's
//! `index` is its position in the list, so it is left out of the comparison
//! (a row placed at the top moves every other row's index, and nothing else);
//! a frontend sets it again from the position. `base_revision` names the
//! state the delta applies to: a frontend that holds another one refetches,
//! as it does for an event without a delta (an older daemon, a change bigger
//! than [`MAX_SPLICE_ROWS`] rows in one list, the first event of a run).

use std::sync::Arc;

use serde::Serialize;
use serde_json::{Map, Value, json};

use super::*;

/// The most rows one list's splice may remove plus insert; past it the event
/// carries no delta and frontends refetch.
pub(crate) const MAX_SPLICE_ROWS: usize = 256;

/// The lists of `list-personal`, by wire name, in its order.
const LISTS: [&str; 7] =
    ["sessions", "profiles", "pins", "groups", "workspaces", "terminals", "browser_profiles"];

/// The personal rows a `personal-changed` event stated: per list, each row's
/// compared text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct StatedPersonal {
    revision: u64,
    lists: Vec<Vec<String>>,
}

/// One list's rows now: each row in its wire shape, and its compared text.
struct Rows {
    values: Vec<Value>,
    texts: Vec<String>,
}

fn rows<T: Serialize>(list: &str, rows: &[T]) -> anyhow::Result<Rows> {
    let mut values = Vec::with_capacity(rows.len());
    let mut texts = Vec::with_capacity(rows.len());
    for row in rows {
        let value = serde_json::to_value(row)?;
        texts.push(compared(list, &value));
        values.push(value);
    }
    Ok(Rows { values, texts })
}

/// A row's text as compared: a workspace's without its `index`.
fn compared(list: &str, value: &Value) -> String {
    match (list, value) {
        ("workspaces", Value::Object(object)) if object.contains_key("index") => {
            let mut object = object.clone();
            object.remove("index");
            Value::Object(object).to_string()
        }
        _ => value.to_string(),
    }
}

fn lists(snapshot: &PersonalSnapshot) -> anyhow::Result<Vec<Rows>> {
    Ok(vec![
        rows(LISTS[0], &snapshot.sessions)?,
        rows(LISTS[1], &snapshot.profiles)?,
        rows(LISTS[2], &snapshot.pins)?,
        rows(LISTS[3], &snapshot.groups)?,
        rows(LISTS[4], &snapshot.workspaces)?,
        rows(LISTS[5], &snapshot.terminals)?,
        rows(LISTS[6], &snapshot.browser_profiles)?,
    ])
}

/// The splice that turns `old` into `new`: from the first row that differs
/// to the last, both ends kept. `(at, remove, insert range in new)`.
pub(crate) fn splice(old: &[String], new: &[String]) -> (usize, usize, std::ops::Range<usize>) {
    let prefix = old.iter().zip(new).take_while(|(a, b)| a == b).count();
    let room = old.len().min(new.len()) - prefix;
    let suffix =
        old.iter().rev().zip(new.iter().rev()).take(room).take_while(|(a, b)| a == b).count();
    (prefix, old.len() - prefix - suffix, prefix..new.len() - suffix)
}

/// The delta from `stated` to `now` (none without a stated state, or when a
/// list changed by more than [`MAX_SPLICE_ROWS`] rows), and what `now` states.
pub(crate) fn step(
    stated: Option<&StatedPersonal>,
    now: &PersonalSnapshot,
) -> anyhow::Result<(Option<Value>, StatedPersonal)> {
    let lists = lists(now)?;
    let delta = stated.and_then(|stated| {
        let mut delta = Map::new();
        delta.insert("base_revision".into(), json!(stated.revision));
        for ((name, old), rows) in LISTS.iter().zip(&stated.lists).zip(&lists) {
            let (at, remove, insert) = splice(old, &rows.texts);
            if remove == 0 && insert.is_empty() {
                continue;
            }
            if remove + insert.len() > MAX_SPLICE_ROWS {
                return None;
            }
            delta.insert(
                (*name).into(),
                json!({"at": at, "remove": remove, "insert": &rows.values[insert]}),
            );
        }
        Some(Value::Object(delta))
    });
    let stated = StatedPersonal {
        revision: now.personal_revision,
        lists: lists.into_iter().map(|rows| rows.texts).collect(),
    };
    Ok((delta, stated))
}

/// `delta` applied to a `list-personal` reply `base`, as a frontend applies
/// it: each list's splice, then each workspace's `index` from its position.
/// None when it does not apply (another base, a splice out of range).
/// The daemon only builds deltas; its tests apply them.
#[cfg(test)]
pub(crate) fn apply(base: &Value, revision: u64, delta: &Value) -> Option<Value> {
    if delta.get("base_revision")? != base.get("personal_revision")? {
        return None;
    }
    let mut next = base.clone();
    for name in LISTS {
        let Some(change) = delta.get(name) else { continue };
        let at = usize::try_from(change.get("at")?.as_u64()?).ok()?;
        let remove = usize::try_from(change.get("remove")?.as_u64()?).ok()?;
        let insert = change.get("insert")?.as_array()?.clone();
        let list = next.get_mut(name)?.as_array_mut()?;
        if at.checked_add(remove)? > list.len() {
            return None;
        }
        list.splice(at..at + remove, insert);
    }
    for (index, workspace) in next.get_mut("workspaces")?.as_array_mut()?.iter_mut().enumerate() {
        workspace.as_object_mut()?.insert("index".into(), json!(index));
    }
    next["personal_revision"] = json!(revision);
    Some(next)
}

impl Mux {
    /// [`Self::emit_personal_changed`] when `personal_revision` moved past the state the last event stated: for
    /// a commit that writes personal rows inside another fact and emits nothing itself (a created workspace's row,
    /// `personal_order::place_created_rows`). One meta row read when nothing moved. Before the first event of a run
    /// there is nothing stated, so nothing to compare: that run's first personal change states it.
    pub(crate) fn emit_personal_changed_if_moved(&self) {
        let stated = self
            .personal_stated
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .as_ref()
            .map(|stated| stated.revision);
        let Some(stated) = stated else { return };
        match self.read_registry_state(crate::workspace_registry::personal_store::personal_revision)
        {
            Ok(now) if now > stated => self.emit_personal_changed(now),
            Ok(_) => {}
            Err(error) => eprintln!("cmux-tui: personal revision unread after a commit: {error:#}"),
        }
    }

    /// Emit `personal-changed` for the personal state now, with the rows that
    /// changed since the state the previous one stated. Callers hold no
    /// registry lock. The stated state is held across the read and the emit,
    /// so events leave in the order of the states they state.
    pub(crate) fn emit_personal_changed(&self, personal_revision: u64) {
        let mut stated = self.personal_stated.lock().unwrap_or_else(PoisonError::into_inner);
        let stepped = self.personal_snapshot().and_then(|now| step(stated.as_ref(), &now));
        let (personal_revision, delta) = match stepped {
            // The state the last event stated, again (a commit that also passed `emit_personal_changed_if_moved`):
            // nothing to tell.
            Ok((_, ref now)) if stated.as_ref() == Some(now) => return,
            Ok((delta, now)) => {
                let revision = now.revision;
                *stated = Some(now);
                (revision.max(personal_revision), delta.map(Arc::new))
            }
            Err(error) => {
                eprintln!("cmux-tui: personal-changed carries no rows: {error:#}");
                *stated = None;
                (personal_revision, None)
            }
        };
        self.emit(MuxEvent::PersonalChanged { personal_revision, delta });
    }
}

#[cfg(test)]
#[path = "delta_tests.rs"]
mod tests;
