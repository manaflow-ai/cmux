//! `list-workspaces {since: {epoch, seq}}` (`workspace-list-delta-v1`): the request side. The
//! ring of changed ids and the last tree it read live in `crate::workspace_delta`, which `Mux`
//! holds without depending on `server`; this module hands it the server's tree read.

pub(crate) use crate::workspace_delta::DeltaCursor;
#[cfg(test)]
pub(crate) use crate::workspace_delta::{Delta, WorkspaceDeltaRing};
pub use crate::workspace_delta::{WORKSPACE_LIST_DELTA_CAPABILITY, WORKSPACE_LIST_SYNC_CAPABILITY};

use serde_json::Value;
#[cfg(test)]
use serde_json::json;
#[cfg(test)]
use std::sync::Arc;

use crate::Mux;

/// `list-workspaces {since}` for a client that sees every workspace. A client that holds
/// nothing sends a cursor no ring knows (`{"epoch": "", "seq": 0}`) and gets the whole tree with
/// its first cursor.
pub(super) fn list_workspaces_reply_delta(mux: &Mux, since: &DeltaCursor) -> anyhow::Result<Value> {
    // As with `known`: a branch switch reaches the tree through the background refresh.
    mux.revalidate_git_heads();
    if !since.whole {
        return list_workspaces_reply_sync(mux, since, None);
    }
    mux.workspace_delta.reply(|| mux.tree_revision(), || super::list_workspaces_reply(mux), since)
}

/// `list-workspaces {since: {.., whole: false}}` (`workspace-list-sync-v1`): bounded, with the
/// sidebar order, never the whole tree. With `hidden` (a remote device's view), the order leaves
/// out what it hides; the caller prunes the rows (`incognito_remote::list_with_one_view`).
pub(super) fn list_workspaces_reply_sync(
    mux: &Mux,
    since: &DeltaCursor,
    hidden: Option<&super::incognito_remote::Hidden>,
) -> anyhow::Result<Value> {
    mux.revalidate_git_heads();
    let mut reply = mux.workspace_delta.sync_reply(
        || mux.tree_revision(),
        || super::list_workspaces_reply(mux),
        || super::list_workspaces_page::sidebar_order_ids(mux, hidden),
        since,
        hidden.is_none(),
    )?;
    if let Some(hidden) = hidden {
        // The rows go in the caller's prune; the ids that only name a hidden workspace go here, so
        // the device never learns one exists.
        let hides = mux.with_state(|state| {
            state
                .workspaces
                .iter()
                .filter(|ws| hidden.hides_workspace(ws.public_id.as_str()))
                .map(|ws| ws.id)
                .collect::<std::collections::HashSet<u64>>()
        });
        if !hides.is_empty() {
            for key in ["stale", "rest", "removed", "closed"] {
                if let Some(Value::Array(ids)) = reply.get_mut(key) {
                    ids.retain(|id| id.as_u64().is_none_or(|id| !hides.contains(&id)));
                }
            }
        }
    }
    Ok(reply)
}

#[cfg(test)]
#[path = "list_workspaces_delta_tests.rs"]
mod list_workspaces_delta_tests;
