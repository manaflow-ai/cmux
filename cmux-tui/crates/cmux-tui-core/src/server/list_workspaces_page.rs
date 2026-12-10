//! `list-workspaces` with `known` (`list-workspaces-known-v1`) and `limit`
//! (`list-workspaces-limit-v1`): an O(1) `unchanged` for a client that holds
//! the current tree, and the first screen of a god session in sidebar order.
//! A remote device is answered from what it may see (incognito_remote.rs).

use super::*;

/// Pages from one copy of the tree (`list-workspaces-snapshot-v1`).
#[path = "list_workspaces_snapshot.rs"]
pub(super) mod list_workspaces_snapshot;
pub use list_workspaces_snapshot::LIST_WORKSPACES_SNAPSHOT_CAPABILITY;

/// A `list-workspaces` request's `snapshot` and the connection's held snapshot.
pub(super) type ListSnapshotAsk<'a> =
    (&'a list_workspaces_snapshot::SnapshotParam, &'a Arc<list_workspaces_snapshot::ListSnapshots>);

/// The nodes of the whole tree, built from a copy of the state.
#[path = "tree_reply_nodes.rs"]
pub(super) mod tree_reply_nodes;

/// `known` on `list-workspaces`: `{"unchanged": true}` in O(1) when the
/// client's tree is current, and `tree_revision` on the whole reply.
pub const LIST_WORKSPACES_KNOWN_CAPABILITY: &str = "list-workspaces-known-v1";
/// `limit` on `list-workspaces`: the first N workspaces in sidebar order and
/// `total`, so a client draws its first screen before it reads the rest.
pub const LIST_WORKSPACES_LIMIT_CAPABILITY: &str = "list-workspaces-limit-v1";
/// `after` on `list-workspaces` with `limit`: the page that starts at that position in
/// sidebar order, and `next`, the position of the page after it, on every page that is not the
/// last. A `limit` page also stops at [`LIST_WORKSPACES_PAGE_BYTES`] of rows, so the phone's
/// first window costs the same at 10, 100 and 1,000 workspaces.
pub const LIST_WORKSPACES_PAGE_CAPABILITY: &str = "list-workspaces-page-v1";
/// The rows one `limit` page carries at most, in bytes (at least one row): well under the
/// 4 MiB frame cap (handbook: whole-list-reply-near-frame-cap).
pub const LIST_WORKSPACES_PAGE_BYTES: usize = 64 * 1024;
/// A client capability (`set-client-info`): this connection's `limit` pages after the first
/// (the first stays small: the first rows a round trip after the ask) stop at
/// [`LIST_WORKSPACES_LARGE_PAGE_BYTES`] of rows instead of [`LIST_WORKSPACES_PAGE_BYTES`]. A
/// phone reads its list one page per round trip; over a relay (about 150-300 ms) a 3,500-row
/// Mac's 78 slim pages were about 12 s of waiting. A phone whose channel deflates its lines
/// asks for it: a large page of slim rows still crosses as about a quarter of its bytes.
pub const LIST_WORKSPACES_LARGE_PAGES_CAPABILITY: &str = "list-workspaces-large-pages-v1";
/// The rows one `limit` page carries at most for a connection that declared
/// [`LIST_WORKSPACES_LARGE_PAGES_CAPABILITY`]: still well under the 4 MiB frame cap.
pub const LIST_WORKSPACES_LARGE_PAGE_BYTES: usize = 1024 * 1024;

/// The daemon's capability for `page_bytes` on a `limit` page of `list-workspaces`: the client
/// names each page's budget of row bytes, so a phone sizes pages to its link (a large page on a
/// fast link, a small one on a slow relay, where a long reply holds every other request behind it).
pub const LIST_WORKSPACES_PAGE_BYTES_CAPABILITY: &str = "list-workspaces-page-bytes-v1";

/// A client's `page_bytes`, kept within [`LIST_WORKSPACES_PAGE_BYTES`] and
/// [`LIST_WORKSPACES_LARGE_PAGE_BYTES`] (the reply stays well under the 4 MiB frame).
pub(super) fn clamp_page_bytes(bytes: usize) -> usize {
    bytes.clamp(LIST_WORKSPACES_PAGE_BYTES, LIST_WORKSPACES_LARGE_PAGE_BYTES)
}
/// A client capability (`set-client-info`): this connection's `list-workspaces` rows leave out
/// their empty fields (`tree_json::omit_empty_fields`): on a real Mac a tab's 40 fields are
/// mostly null or false, about half its bytes. A connection that does not declare it, and every
/// tree delta, gets the whole shape.
pub const LIST_WORKSPACES_OMIT_EMPTY_CAPABILITY: &str = "list-workspaces-omit-empty-v1";

/// A client capability (`set-client-info`): this connection's `list-workspaces` rows are slim
/// (`tree_json::slim_fields`, then without their empty fields): every workspace, screen, pane
/// and tab, with only the fields the phone's list row, its actions, opening a workspace and
/// switching its tabs read. It implies `list-workspaces-omit-empty-v1`.
pub const LIST_WORKSPACES_SLIM_CAPABILITY: &str = "list-workspaces-slim-v1";

/// The rows of `reply` in `shape` (the connection's, `MessageWriter::row_shape`).
pub(super) fn shape_rows(reply: &mut Value, shape: tree_json::RowShape) {
    if shape == tree_json::RowShape::Full {
        return;
    }
    for row in reply.get_mut("workspaces").and_then(Value::as_array_mut).into_iter().flatten() {
        shape.apply(row);
    }
}

/// The `list-workspaces` reply: the tree plus the registry identity it
/// belongs to. The launch snapshot stores the same value.
pub(super) fn list_workspaces_reply(mux: &Mux) -> anyhow::Result<Value> {
    // Concurrent readers share one build that starts after each arrived.
    mux.tree_reply_flight.read(|| list_workspaces_tree(mux))
}

pub(super) fn list_workspaces_tree(mux: &Mux) -> anyhow::Result<Value> {
    // One hold of the state lock, for a copy of the state. The nodes of the whole tree are
    // built from the copy with no lock held: a request that needs the state does not wait for
    // the build, which is the long part of this reply in a large session.
    let (state, notifications) = mux.tree_state_and_decorations();
    let mut workspaces = tree_reply_nodes::tree_nodes(&state, &notifications);
    let (registry_id, generation) = mux.registry_identity();
    workspaces.set("registry_id", json!(registry_id));
    workspaces.set("generation", json!(generation));
    workspaces.set("terminal_revision", json!(mux.terminal_registry_revision()?));
    Ok(workspaces)
}

/// `list-workspaces` for a client that holds a tree (`known`): an O(1)
/// `{"unchanged": true, "workspaces": []}` with the identity and revisions when nothing it
/// shows changed, else the whole reply with its `tree_revision`. The tree
/// revision is read first, so a change that lands while the tree is read
/// makes the next request read it again.
pub(super) fn list_workspaces_reply_since(
    mux: &Mux,
    known: &cmd_workspaces::KnownTree,
    limit: Option<usize>,
    after: usize,
    remote_view: Option<&incognito_remote::Hidden>,
    shape: tree_json::RowShape,
    snapshot: Option<ListSnapshotAsk<'_>>,
    page_bytes: usize,
) -> anyhow::Result<Value> {
    if let Some(hidden) = remote_view {
        return list_workspaces_reply_seen(mux, known, limit, after, hidden, shape, page_bytes);
    }
    // A branch switch reaches the cache from the watch of its HEAD file; a HEAD the watch can
    // miss goes to the background refresh past its lifetime (git_heads.rs), and one that moved
    // bumps the revision. This request can still answer `unchanged`; the request after the
    // refresh gets the tree (cmux#42895). Constant cost until a value is due.
    mux.revalidate_git_heads();
    let tree_revision = mux.tree_revision();
    let (registry_id, generation) = mux.registry_identity();
    let (workspace_revision, pane_revision) =
        mux.with_state(|state| (state.workspace_revision, state.pane_revision));
    let current = cmd_workspaces::KnownTree {
        registry_id: Some(registry_id),
        generation: Some(generation),
        workspace_revision: Some(workspace_revision),
        pane_revision: Some(pane_revision),
        terminal_revision: Some(mux.terminal_registry_revision()?),
        tree_revision: Some(tree_revision.clone()),
    };
    // The fields of `current` are read one after another; the revision read again after
    // them says no change landed between those reads.
    if *known == current && mux.tree_revision() == tree_revision {
        // `workspaces` stays (empty), so a typed SDK decodes this as the `Tree` it
        // declares; `unchanged` says to keep the tree the client holds.
        return Ok(json!({
            "unchanged": true,
            "workspaces": [],
            "registry_id": current.registry_id,
            "generation": current.generation,
            "workspace_revision": workspace_revision,
            "pane_revision": pane_revision,
            "terminal_revision": current.terminal_revision,
            "tree_revision": tree_revision,
        }));
    }
    if let Some(limit) = limit {
        let (mut reply, whole) = match snapshot {
            Some((snapshot, held)) => list_workspaces_snapshot::list_workspaces_snapshot_page(
                mux, held, snapshot, limit, after, shape, page_bytes,
            )?,
            None => list_workspaces_reply_first_within(mux, limit, after, None, shape, page_bytes)?,
        };
        // A part of the tree is not a tree to hold: only a whole one gets the revision
        // a later `known` sends back.
        if whole {
            reply.set("tree_revision", json!(tree_revision));
        }
        return Ok(reply);
    }
    let mut reply = list_workspaces_reply(mux)?;
    reply.set("tree_revision", json!(tree_revision));
    shape_rows(&mut reply, shape);
    Ok(reply)
}

/// `list-workspaces` with `limit` (`list-workspaces-limit-v1`): the first `limit`
/// workspaces in sidebar order (the sidebar document's order, else the personal order, then
/// the workspaces neither places, as `workspace.list {order: "personal"}` sorts them), with
/// `total`, the number of workspaces. Only those rows are serialized, up to
/// [`LIST_WORKSPACES_PAGE_BYTES`] of them (at least one). `after` (`list-workspaces-page-v1`)
/// skips that many first; a page that is not the last carries `next`, the `after` of the page
/// that follows. True with it when the reply holds every workspace. With `hidden` (a remote
/// device, #31210), the workspaces it must not see are left out before the page is taken and
/// before `total` counts.
pub(super) fn list_workspaces_reply_first(
    mux: &Mux,
    limit: usize,
    after: usize,
    hidden: Option<&incognito_remote::Hidden>,
    shape: tree_json::RowShape,
) -> anyhow::Result<(Value, bool)> {
    list_workspaces_reply_first_within(mux, limit, after, hidden, shape, LIST_WORKSPACES_PAGE_BYTES)
}

/// [`list_workspaces_reply_first`] with the connection's page budget
/// (`MessageWriter::list_page_bytes`).
pub(super) fn list_workspaces_reply_first_within(
    mux: &Mux,
    limit: usize,
    after: usize,
    hidden: Option<&incognito_remote::Hidden>,
    shape: tree_json::RowShape,
    page_bytes: usize,
) -> anyhow::Result<(Value, bool)> {
    let order = SidebarOrder::read(mux)?;
    let notifications = mux.tree_decorations();
    let (mut reply, whole) = mux.with_state(|state| {
        let (page, total) = order.page(state, after, limit, hidden);
        let (mut reply, taken) =
            tree_json::workspaces_json_at(state, &notifications, &page, total, page_bytes, shape);
        let next = after.saturating_add(taken);
        if next < total {
            reply.set("next", json!(next));
        }
        (reply, after == 0 && taken == total)
    });
    let (registry_id, generation) = mux.registry_identity();
    reply.set("registry_id", json!(registry_id));
    reply.set("generation", json!(generation));
    reply.set("terminal_revision", json!(mux.terminal_registry_revision()?));
    Ok((reply, whole))
}

/// The sidebar order `limit` reads (`list_workspaces_reply_first`).
enum SidebarOrder {
    Document(crate::state::sidebar_doc_order::DocumentOrder),
    Personal(Vec<String>),
}

impl SidebarOrder {
    /// The committed sidebar order: the sidebar document's, else the personal order.
    fn read(mux: &Mux) -> anyhow::Result<Self> {
        crate::resource_api::read_committed_registry(mux, |connection, _| {
            Ok(match crate::state::sidebar_doc_order::document_order(connection)? {
                Some(order) => Self::Document(order),
                None => {
                    Self::Personal(crate::state::sidebar_doc_legacy::workspace_order(connection)?)
                }
            })
        })
    }

    /// The indices in `state.workspaces` of the first `limit` workspaces in this order that
    /// `hidden` keeps, and how many it keeps.
    fn first(
        &self,
        state: &State,
        limit: usize,
        hidden: Option<&incognito_remote::Hidden>,
    ) -> (Vec<usize>, usize) {
        self.page(state, 0, limit, hidden)
    }

    /// [`Self::first`] past the first `after` of them.
    fn page(
        &self,
        state: &State,
        after: usize,
        limit: usize,
        hidden: Option<&incognito_remote::Hidden>,
    ) -> (Vec<usize>, usize) {
        let mut rows = state
            .workspaces
            .iter()
            .enumerate()
            .filter(|(_, workspace)| {
                hidden.is_none_or(|hidden| !hidden.hides_workspace(workspace.public_id.as_str()))
            })
            .map(|(index, workspace)| {
                json!({"id": workspace.public_id, "active": index == state.active_workspace,
                       "index": index})
            })
            .collect::<Vec<_>>();
        match self {
            Self::Document(order) => crate::state::sidebar_doc_order::sort_workspaces(
                &mut rows,
                "id",
                order,
                crate::user_settings::NewWorkspacePlacement::current(),
            ),
            Self::Personal(order) => {
                let rank = order
                    .iter()
                    .enumerate()
                    .map(|(rank, id)| (id.as_str(), rank))
                    .collect::<HashMap<_, _>>();
                rows.sort_by_key(|row| {
                    row.get("id")
                        .and_then(Value::as_str)
                        .and_then(|id| rank.get(id).copied())
                        .unwrap_or(usize::MAX)
                });
            }
        }
        let first = rows
            .iter()
            .skip(after)
            .take(limit)
            .filter_map(|row| row.get("index").and_then(Value::as_u64))
            .map(|i| i as usize)
            .collect();
        (first, rows.len())
    }
}

/// `list-workspaces` with `known` for a remote device that must not see
/// some workspaces (incognito_remote.rs `list_view`): its tree revision is a
/// digest of the rows it is answered and of their sidebar order (the order a
/// `limit` page takes), so an incognito workspace's changes, which the
/// daemon's revision counts, never move it. Its `unchanged` answer carries
/// back the counters the device holds, never the daemon's, which an
/// incognito edit alone moves. It costs the whole tree's rows, as the reply
/// without `known` does; only the line it sends is small. A change that lands
/// while the digest is read (the daemon's revision moved) answers the whole
/// reply, never `unchanged`, and with `limit` the page read after the digest
/// carries no revision to hold, so the next request reads again.
fn list_workspaces_reply_seen(
    mux: &Mux,
    known: &cmd_workspaces::KnownTree,
    limit: Option<usize>,
    after: usize,
    hidden: &incognito_remote::Hidden,
    shape: tree_json::RowShape,
    page_bytes: usize,
) -> anyhow::Result<Value> {
    use std::hash::{Hash, Hasher};
    let daemon_revision = mux.tree_revision();
    let order = SidebarOrder::read(mux)?;
    let mut reply = list_workspaces_reply(mux)?;
    hidden.prune_reply(&mut reply);
    let sidebar_ids = mux.with_state(|state| {
        let (seen, _) = order.first(state, usize::MAX, Some(hidden));
        seen.iter()
            .filter_map(|index| state.workspaces.get(*index))
            .map(|workspace| workspace.public_id.to_string())
            .collect::<Vec<_>>()
    });
    let mut digest = std::collections::hash_map::DefaultHasher::new();
    let field = |key: &str| reply.get(key).unwrap_or(&Value::Null);
    field("workspaces").to_string().hash(&mut digest);
    field("groups").to_string().hash(&mut digest);
    sidebar_ids.hash(&mut digest);
    let boot = daemon_revision.split_once('.').map_or(daemon_revision.as_str(), |(boot, _)| boot);
    let tree_revision = format!("{boot}.v{:016x}", digest.finish());
    let settled = mux.tree_revision() == daemon_revision;
    if settled
        && known.registry_id.as_deref() == field("registry_id").as_str()
        && known.tree_revision.as_deref() == Some(tree_revision.as_str())
    {
        let mut reply = json!({
            "unchanged": true,
            "workspaces": [],
            "registry_id": field("registry_id"),
            "generation": field("generation"),
            "tree_revision": tree_revision,
        });
        // The counters the device holds; one it did not send is left out,
        // never null (`Tree` declares them optional, not nullable).
        for (key, value) in [
            ("workspace_revision", known.workspace_revision),
            ("pane_revision", known.pane_revision),
            ("terminal_revision", known.terminal_revision),
        ] {
            if let Some(value) = value {
                reply.set(key, json!(value));
            }
        }
        return Ok(reply);
    }
    if let Some(limit) = limit {
        let (mut page, whole) =
            list_workspaces_reply_first_within(mux, limit, after, Some(hidden), shape, page_bytes)?;
        if whole && mux.tree_revision() == daemon_revision {
            page.set("tree_revision", json!(tree_revision));
        }
        return Ok(page);
    }
    if settled {
        reply.set("tree_revision", json!(tree_revision));
    }
    shape_rows(&mut reply, shape);
    Ok(reply)
}

impl Command {
    /// `list-workspaces` with `known` or `limit` prunes its reply with the view
    /// its `total` and revision were read with (`incognito_remote::list_with_one_view`),
    /// so the dispatcher leaves it as it is.
    pub(super) fn prunes_its_own_reply(&self) -> bool {
        matches!(self, Self::ListWorkspaces { known, limit, since, .. }
            if known.is_some() || limit.is_some() || since.is_some())
    }
}

#[cfg(test)]
#[path = "list_workspaces_known_tests.rs"]
mod list_workspaces_known_tests;

#[cfg(test)]
#[path = "list_workspaces_limit_tests.rs"]
mod list_workspaces_limit_tests;

#[cfg(test)]
#[path = "list_workspaces_bench_tests.rs"]
mod list_workspaces_bench_tests;

#[cfg(test)]
#[path = "list_workspaces_deflate_bench_tests.rs"]
mod list_workspaces_deflate_bench_tests;

#[cfg(test)]
#[path = "list_workspaces_omit_empty_tests.rs"]
mod list_workspaces_omit_empty_tests;
