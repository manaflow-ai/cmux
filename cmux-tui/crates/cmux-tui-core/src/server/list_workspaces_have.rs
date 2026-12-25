//! `list-workspaces {have, limit}` (`list-workspaces-have-v1`): the catch-up for a client whose
//! cursor this daemon cannot answer. The client says which rows it holds, as their ids and the
//! digests the daemon gave with them (`h`, tree_wire/row_digest.rs), and is sent the rows that
//! differ, the ids that are gone, the slot numbers of the rows a restart only numbered again,
//! and a cursor of this run.
//!
//! Before, a cursor of another daemon run was `since_stale` and the client read every page
//! again: after a daemon restart a phone on a 1.5 Mbit/s link read 1,004 rows, 651 to 656 KB in
//! 13 pages, to learn that none of them had changed but for their slot numbers (2026-12-14).
//!
//! Nothing here trusts what the daemon remembers: a row is left out only when the digest the
//! client sent is the digest of the row as this connection would be sent it now.

use std::collections::{HashMap, HashSet};

use serde_json::{Map, Value, json};

use crate::Mux;
use crate::tree_wire::row_digest::{self, Held, ROW_DIGEST_CHARS, ROW_DIGEST_FIELD, STABLE_CHARS};
use crate::tree_wire::tree_json::RowShape;

/// `have`: the ids of the rows a client holds and their digests, [`ROW_DIGEST_CHARS`] characters
/// each, in the ids' order. A field this build does not know is a newer client's, and ignored.
#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize)]
pub(crate) struct Have {
    pub(crate) ids: Vec<u64>,
    pub(crate) digests: String,
}

impl Have {
    /// Each id's digest, or why the two do not pair up.
    fn held(&self) -> anyhow::Result<HashMap<u64, &str>> {
        anyhow::ensure!(
            self.digests.is_ascii() && self.digests.len() == self.ids.len() * ROW_DIGEST_CHARS,
            "bad request: have.digests is not {ROW_DIGEST_CHARS} characters for each of have.ids"
        );
        Ok(self
            .ids
            .iter()
            .enumerate()
            .map(|(index, id)| {
                let at = index * ROW_DIGEST_CHARS;
                // The length is checked above; an empty digest would read as a changed row.
                (*id, self.digests.get(at..at + ROW_DIGEST_CHARS).unwrap_or_default())
            })
            .collect())
    }
}

/// The reply for a client that holds `have`, cut from `tree` (a whole `list-workspaces` reply)
/// read at the cursor `{epoch, seq}`: a `delta` whose `changed` are the rows, in `shape`, that
/// the client does not hold as they are now, `removed` the ids it holds that are gone, and
/// `renumbered` one `[id, slot, ...]` for each row it holds that differs only in its slot
/// numbers (`row_digest::visit_slots` gives their places and order). `renumbered_h` is the end
/// of each of those rows' digests now, the part of its numbers, in `renumbered`'s order: the
/// client holds the row with the numbers set, so it holds that digest. `groups` always: the
/// daemon cannot tell which the client holds.
pub(crate) fn held_reply(
    tree: &Value,
    have: &Have,
    shape: RowShape,
    epoch: &str,
    seq: u64,
) -> anyhow::Result<Value> {
    let held = have.held()?;
    let mut reply = Map::new();
    if let Some(fields) = tree.as_object() {
        for (key, value) in fields {
            if !matches!(key.as_str(), "workspaces" | "groups" | "epoch" | "seq") {
                reply.insert(key.clone(), value.clone());
            }
        }
    }
    let mut present = HashSet::new();
    let mut changed = Vec::new();
    let mut renumbered = Vec::new();
    let mut renumbered_h = String::new();
    for entry in tree.get("workspaces").and_then(Value::as_array).into_iter().flatten() {
        let Some(id) = entry.get("id").and_then(Value::as_u64) else { continue };
        present.insert(id);
        let mut row = entry.clone();
        shape.apply(&mut row);
        let now = row.get(ROW_DIGEST_FIELD).and_then(Value::as_str).unwrap_or_default();
        match held.get(&id).map_or(Held::Changed, |held| row_digest::compare(held, now)) {
            Held::Renumbered => {
                let mut numbers = vec![id];
                numbers.extend(row_digest::slots(&row));
                renumbered.push(json!(numbers));
                renumbered_h.push_str(now.get(STABLE_CHARS..).unwrap_or_default());
            }
            Held::Changed => changed.push(row),
        }
    }
    let mut removed =
        have.ids.iter().filter(|id| !present.contains(id)).copied().collect::<Vec<_>>();
    removed.sort_unstable();
    removed.dedup();
    reply.insert("groups".into(), tree.get("groups").cloned().unwrap_or(json!([])));
    reply.insert("delta".into(), json!(true));
    reply.insert("held".into(), json!(true));
    reply.insert("epoch".into(), json!(epoch));
    reply.insert("seq".into(), json!(seq));
    reply.insert("changed".into(), Value::Array(changed));
    reply.insert("removed".into(), json!(removed));
    reply.insert("renumbered".into(), Value::Array(renumbered));
    reply.insert("renumbered_h".into(), json!(renumbered_h));
    // Empty, so a typed SDK still decodes the reply as the `Tree` it declares.
    reply.insert("workspaces".into(), json!([]));
    Ok(Value::Object(reply))
}

/// Off, a `have` is answered as a cursor of another run was before it: `since_stale`.
const ANSWERS_HAVE: bool = true;

/// `list-workspaces {have, limit}` for a client that sees every workspace and reads rows with
/// their digests (`shape`). Any other connection, and a reply past the catch-up's byte bound,
/// is answered `since_stale`: the client reads the list as pages, as before.
pub(crate) fn list_workspaces_reply_have(
    mux: &Mux,
    have: &Have,
    shape: RowShape,
) -> anyhow::Result<Value> {
    // Refused before the tree is read.
    have.held()?;
    if !ANSWERS_HAVE || shape != RowShape::Slim2Stamped {
        return Ok(crate::workspace_delta::stale_reply("", 0));
    }
    // As with `known` and `since`: a branch switch reaches the tree through the background
    // refresh.
    mux.revalidate_git_heads();
    // Read before the tree, as the catch-up's is (list_workspaces_delta.rs).
    let revision = mux.tree_revision();
    let (tree, epoch, seq) = mux
        .workspace_delta
        .tree_at_cursor(|| mux.tree_revision(), || crate::server::list_workspaces_reply(mux))?;
    let mut reply = held_reply(&tree, have, shape, &epoch, seq)?;
    if super::longer_than(&reply, super::CATCH_UP_REPLY_BYTES) {
        return Ok(crate::workspace_delta::stale_reply(&epoch, seq));
    }
    if let Some(fields) = reply.as_object_mut() {
        fields.insert("tree_revision".into(), json!(revision));
    }
    Ok(reply)
}

#[cfg(test)]
#[path = "list_workspaces_have_tests.rs"]
mod list_workspaces_have_tests;
