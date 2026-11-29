//! `list-workspaces {since: {epoch, seq}}` (`workspace-list-delta-v1`): the request side. The
//! ring of changed ids and the last tree it read live in `crate::workspace_delta`, which `Mux`
//! holds without depending on `server`; this module hands it the server's tree read.

pub(crate) use crate::workspace_delta::DeltaCursor;
pub use crate::workspace_delta::WORKSPACE_LIST_DELTA_CAPABILITY;
#[cfg(test)]
pub(crate) use crate::workspace_delta::{Delta, WorkspaceDeltaRing};

#[cfg(test)]
use serde_json::{Value, json};
#[cfg(test)]
use std::sync::Arc;

use crate::Mux;

/// `list-workspaces {since}` for a client that sees every workspace. A client that holds
/// nothing sends a cursor no ring knows (`{"epoch": "", "seq": 0}`) and gets the whole tree with
/// its first cursor.
pub(super) fn list_workspaces_reply_delta(
    mux: &Mux,
    since: &DeltaCursor,
) -> anyhow::Result<serde_json::Value> {
    // As with `known`: a branch switch reaches the tree through the background refresh.
    mux.revalidate_git_heads();
    mux.workspace_delta.reply(|| mux.tree_revision(), || super::list_workspaces_reply(mux), since)
}

#[cfg(test)]
#[path = "list_workspaces_delta_tests.rs"]
mod list_workspaces_delta_tests;
