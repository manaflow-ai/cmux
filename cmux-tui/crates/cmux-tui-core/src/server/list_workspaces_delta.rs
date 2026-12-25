//! `list-workspaces {since: {epoch, seq}}` (`workspace-list-delta-v1`): the request side. The
//! ring of changed ids and the last tree it read live in `crate::workspace_delta`, which `Mux`
//! holds without depending on `server`; this module hands it the server's tree read.

pub(crate) use crate::workspace_delta::DeltaCursor;
pub use crate::workspace_delta::WORKSPACE_LIST_DELTA_CAPABILITY;
#[cfg(test)]
pub(crate) use crate::workspace_delta::{Delta, WorkspaceDeltaRing};

/// `list-workspaces {have}`: the catch-up for a client whose cursor cannot be answered.
#[path = "list_workspaces_have.rs"]
pub(crate) mod have;

use serde_json::Value;
use serde_json::json;
#[cfg(test)]
use std::sync::Arc;

use crate::Mux;

/// The largest catch-up after a snapshot's pages (`since` with `limit`) sent as one reply: half
/// the 4 MiB frame cap. A larger one (thousands of rows changed while the pages were read: the
/// ring keeps them all for a held snapshot, workspace_delta.rs) answers `since_stale`, and the
/// phone reads the list again as pages, which it resumes after a drop and never as one reply
/// near the cap. A reply of the ring's unpinned 256 rows is far below it.
pub(crate) const CATCH_UP_REPLY_BYTES: usize = 2 * 1024 * 1024;

/// Whether `reply` is longer than `maximum` bytes as JSON.
pub(super) fn longer_than(reply: &Value, maximum: usize) -> bool {
    struct Count(usize);
    impl std::io::Write for Count {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            self.0 += bytes.len();
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    let mut count = Count(0);
    serde_json::to_writer(&mut count, reply).is_ok() && count.0 > maximum
}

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
    // Read before the tree: the tree the delta is cut from is at least this new, so a client
    // that holds the catch-up's result at this revision reads the list again on the next
    // `known`, never misses a change.
    let revision = limit.then(|| mux.tree_revision());
    list_workspaces_reply_delta_within(mux, since, limit, shape, revision, CATCH_UP_REPLY_BYTES)
}

/// [`list_workspaces_reply_delta`] with the catch-up's byte bound given (a test's small one).
pub(super) fn list_workspaces_reply_delta_within(
    mux: &Mux,
    since: &DeltaCursor,
    limit: bool,
    shape: crate::tree_wire::tree_json::RowShape,
    revision: Option<String>,
    catch_up_bytes: usize,
) -> anyhow::Result<Value> {
    let mut reply = mux.workspace_delta.reply_or_stale(
        || mux.tree_revision(),
        || super::list_workspaces_reply(mux),
        since,
        limit,
        if limit { shape } else { crate::tree_wire::tree_json::RowShape::Full },
    )?;
    if limit {
        for row in reply.get_mut("changed").and_then(Value::as_array_mut).into_iter().flatten() {
            shape.apply(row);
        }
        if reply.get("delta") == Some(&json!(true)) && longer_than(&reply, catch_up_bytes) {
            let epoch = reply.get("epoch").and_then(Value::as_str).unwrap_or_default();
            let seq = reply.get("seq").and_then(Value::as_u64).unwrap_or_default();
            return Ok(crate::workspace_delta::stale_reply(epoch, seq));
        }
        // The catch-up after a snapshot's pages: the joined tree with this delta is the tree at
        // `tree_revision`, so the client holds a revision and its next list is `unchanged`
        // instead of the whole tree again.
        if let (Some(revision), Some(fields)) = (revision, reply.as_object_mut())
            && fields.get("delta") == Some(&json!(true))
        {
            fields.insert("tree_revision".into(), json!(revision));
        }
    }
    Ok(reply)
}

#[cfg(test)]
#[path = "list_workspaces_delta_tests.rs"]
mod list_workspaces_delta_tests;
