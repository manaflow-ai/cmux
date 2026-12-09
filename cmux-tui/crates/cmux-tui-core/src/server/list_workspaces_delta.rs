//! `list-workspaces {since: {epoch, seq}}` (`workspace-list-delta-v1`): the request side. The
//! ring of changed ids and the last tree it read live in `crate::workspace_delta`, which `Mux`
//! holds without depending on `server`; this module hands it the server's tree read.

pub(crate) use crate::workspace_delta::DeltaCursor;
pub use crate::workspace_delta::WORKSPACE_LIST_DELTA_CAPABILITY;
#[cfg(test)]
pub(crate) use crate::workspace_delta::{Delta, WorkspaceDeltaRing};

use serde_json::Value;
#[cfg(test)]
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
pub(super) fn list_workspaces_reply_delta(
    mux: &Mux,
    since: &DeltaCursor,
    limit: bool,
    shape: crate::tree_wire::tree_json::RowShape,
) -> anyhow::Result<Value> {
    // As with `known`: a branch switch reaches the tree through the background refresh.
    mux.revalidate_git_heads();
    let mut reply = mux.workspace_delta.reply_or_stale(
        || mux.tree_revision(),
        || super::list_workspaces_reply(mux),
        since,
        limit,
    )?;
    if limit {
        for row in reply.get_mut("changed").and_then(Value::as_array_mut).into_iter().flatten() {
            shape.apply(row);
        }
    }
    Ok(reply)
}

#[cfg(test)]
#[path = "list_workspaces_delta_tests.rs"]
mod list_workspaces_delta_tests;
