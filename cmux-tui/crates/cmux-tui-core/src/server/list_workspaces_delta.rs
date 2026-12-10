//! `list-workspaces {since: {epoch, seq}}` (`workspace-list-delta-v1`): the request side. The
//! ring of changed ids and the last tree it read live in `crate::workspace_delta`, which `Mux`
//! holds without depending on `server`; this module hands it the server's tree read.

pub(crate) use crate::workspace_delta::DeltaCursor;
pub use crate::workspace_delta::WORKSPACE_LIST_DELTA_CAPABILITY;
#[cfg(test)]
pub(crate) use crate::workspace_delta::{Delta, WorkspaceDeltaRing};

use serde_json::Value;
use serde_json::json;
#[cfg(test)]
use std::sync::Arc;

use crate::Mux;

/// `list-workspaces {since}` for a client that sees every workspace. A client that holds
/// nothing sends a cursor no ring knows (`{"epoch": "", "seq": 0}`) and gets the whole tree with
/// its first cursor.
///
/// With `limit` (the catch-up after a snapshot's pages, `list-workspaces-snapshot-v1`): a cursor
/// the ring cannot answer gets `{"since_stale": true}`, never the whole tree, and the changed
/// rows come in the connection's row shape (`shape`: without their empty fields, or slim). Without it, the
/// reply is byte for byte what it was.
///
/// With `limit` and `after` (a phone that kept its list and asks only for what changed since,
/// instead of reading the pages again): the changed rows come in pages, as the list's own do.
/// They are sorted by id, the page holds those past the id `after` (0 for the first) up to
/// [`LIST_WORKSPACES_PAGE_BYTES`] of rows (at least one), and `next` is the id to send as
/// `after` for the rest. Each page is cut from the tree as it is then. `removed`, `order` and
/// `groups` come with the first page (the client applies that `order` again after the last
/// page, over the rows the later pages brought). The client asks `since` again from the first page's
/// cursor once the pages are in: a row that changed while they were read is in that answer.
/// Without `after` the reply is one line, as before: a client that does not read `next` never
/// gets part of a delta.
///
/// `sidebar` (with `limit`) is the daemon's tree revision and then the digest of the sidebar
/// order (the order the pages have), read in that order just before. True comes back when that
/// order is not the one the cursor holds. The revision is read before the order and the tree:
/// both are at least that new, so a client that holds the catch-up's result at this revision
/// reads the list again on the next `known`, never misses a change.
pub(super) fn list_workspaces_reply_delta(
    mux: &Mux,
    since: &DeltaCursor,
    limit: bool,
    after: Option<u64>,
    shape: crate::tree_wire::tree_json::RowShape,
    sidebar: Option<(String, u64)>,
) -> anyhow::Result<(Value, bool)> {
    // As with `known`: a branch switch reaches the tree through the background refresh.
    mux.revalidate_git_heads();
    let (revision, sidebar) = match sidebar {
        Some((revision, digest)) => (Some(revision), Some(digest)),
        None => (limit.then(|| mux.tree_revision()), None),
    };
    let (mut reply, order) = mux.workspace_delta.reply_or_stale(
        || mux.tree_revision(),
        || super::list_workspaces_reply(mux),
        since,
        limit,
        sidebar,
    )?;
    if limit {
        let paged = match after {
            Some(after) => page_changed(&mut reply, after, shape),
            None => {
                let rows = reply.get_mut("changed").and_then(Value::as_array_mut);
                for row in rows.into_iter().flatten() {
                    shape.apply(row);
                }
                false
            }
        };
        // The catch-up after a snapshot's pages: the joined tree with this delta is the tree at
        // `tree_revision`, so the client holds a revision and its next list is `unchanged`
        // instead of the whole tree again. A delta read as several pages is not that tree: its
        // pages were cut from the tree as it was at each, and the client asks again.
        if let (Some(revision), Some(fields)) = (revision, reply.as_object_mut())
            && fields.get("delta") == Some(&json!(true))
            && !paged
            && after.unwrap_or(0) == 0
        {
            fields.insert("tree_revision".into(), json!(revision));
        }
    }
    Ok((reply, order))
}

/// Cuts a delta's `changed` rows to the page past the id `after`: sorted by id, shaped, up to
/// [`super::LIST_WORKSPACES_PAGE_BYTES`] of rows (at least one), with `next` (the last id of
/// the page) when more are left. A page after the first carries no `removed`, `groups` or
/// `order`: the first did. True when more are left.
fn page_changed(
    reply: &mut Value,
    after: u64,
    shape: crate::tree_wire::tree_json::RowShape,
) -> bool {
    let Some(fields) =
        reply.as_object_mut().filter(|fields| fields.get("delta") == Some(&json!(true)))
    else {
        return false;
    };
    let id = |row: &Value| row.get("id").and_then(Value::as_u64).unwrap_or(0);
    let mut rows = match fields.remove("changed") {
        Some(Value::Array(rows)) => rows,
        _ => Vec::new(),
    };
    rows.retain(|row| id(row) > after);
    rows.sort_by_key(id);
    let mut page = Vec::new();
    let mut bytes = 0usize;
    let mut more = false;
    for mut row in rows {
        shape.apply(&mut row);
        let size = serde_json::to_vec(&row).map_or(0, |line| line.len()) + 1;
        if !page.is_empty() && bytes + size > super::LIST_WORKSPACES_PAGE_BYTES {
            more = true;
            break;
        }
        bytes += size;
        page.push(row);
    }
    if more && let Some(last) = page.last().map(id) {
        fields.insert("next".into(), json!(last));
    }
    if after > 0 {
        fields.insert("removed".into(), json!([]));
        fields.remove("groups");
    }
    fields.insert("changed".into(), Value::Array(page));
    more
}

#[cfg(test)]
#[path = "list_workspaces_delta_tests.rs"]
mod list_workspaces_delta_tests;
