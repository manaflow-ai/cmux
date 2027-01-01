//! Workspace command handlers: create, close, rename, move, select, pin,
//! metadata, provider-managed workspaces, and workspace groups. Each
//! function is one `Command` arm of `handle_command_with_cancellation`.

use super::workspace_group_json;
use super::workspace_groups_json;
use crate::panic_free::JsonFields;
use cmux_json::JsonSet as _;

use super::MutationRequest;
use super::frontend_browser_history;
use super::list_workspaces_reply;
use super::list_workspaces_reply_first;
use super::list_workspaces_reply_since;
use super::optional_surface_size;
use super::origin_gate;
use super::personal;
use super::workspace_mutation;
use super::zeroize_string;
use crate::Actor;
use crate::Mux;
use crate::WorkspaceId;
use serde_json::Value;
use serde_json::json;
use std::sync::Arc;

/// What a client holds of the tree (`list-workspaces` `known`): the fields it read from its last
/// reply. Any field missing or different gets the whole tree.
#[derive(Debug, Default, PartialEq, Eq, serde::Deserialize)]
pub(super) struct KnownTree {
    #[serde(default)]
    pub(super) registry_id: Option<String>,
    #[serde(default)]
    pub(super) generation: Option<String>,
    #[serde(default)]
    pub(super) workspace_revision: Option<u64>,
    #[serde(default)]
    pub(super) pane_revision: Option<u64>,
    #[serde(default)]
    pub(super) terminal_revision: Option<u64>,
    #[serde(default)]
    pub(super) tree_revision: Option<String>,
}

/// The tree, and the lines its connection had written when it was read (`lines_written_before_read`,
/// read first): a line past that count may carry a change the tree lacks. The connection writes its
/// events on another thread than this reply, so such an event can reach the client before the reply
/// (#32408).
///
/// With `known` (`list-workspaces-known-v1`), `{"unchanged": true, ...}` when the client's tree is
/// current. With `limit` (`list-workspaces-limit-v1`), the first `limit` workspaces in sidebar
/// order and `total`, up to a byte budget, from `after` with `next` (`list-workspaces-page-v1`).
/// Without either, the reply is the same as before they existed, byte for byte.
#[allow(clippy::too_many_arguments)] // one argument per field of the list-workspaces request
pub(super) fn list_workspaces(
    mux: &Arc<Mux>,
    client: u64,
    lines_written: Option<u64>,
    known: Option<&KnownTree>,
    limit: Option<usize>,
    after: Option<usize>,
    shape: super::tree_json::RowShape,
    snapshot: Option<super::ListSnapshotAsk<'_>>,
) -> anyhow::Result<Value> {
    // `after` pages only with `limit` (`list-workspaces-page-v1`); so does `snapshot`.
    let after = if limit.is_some() { after.unwrap_or(0) } else { 0 };
    // Each form of the request draws the git HEADs from the cache, stale or not, and never waits on
    // a read of one: the watch of the HEAD files keeps them current (git_heads.rs).
    // A remote device that must not see some workspaces (#31210) is answered
    // from the ones it may see: its page, `total` and revision say nothing of
    // the others, all read with one view of them.
    let mut reply = match (known, limit) {
        (Some(known), limit) => super::incognito_remote::list_with_one_view(mux, client, |view| {
            list_workspaces_reply_since(mux, known, limit, after, view, shape, snapshot)
        })?,
        (None, Some(limit)) => super::incognito_remote::list_with_one_view(mux, client, |view| {
            Ok(match (view, snapshot) {
                // A remote device that must not see some workspaces reads the live tree, as
                // before: its view is read per page.
                (None, Some((snapshot, held))) => {
                    super::list_workspaces_snapshot::list_workspaces_snapshot_page(
                        mux, held, snapshot, limit, after, shape,
                    )?
                    .0
                }
                _ => list_workspaces_reply_first(mux, limit, after, view, shape)?.0,
            })
        })?,
        (None, None) => {
            let mut reply = list_workspaces_reply(mux)?;
            super::shape_rows(&mut reply, shape);
            reply
        }
    };
    if let Some(lines) = lines_written {
        reply.set("lines_written_before_read", json!(lines));
    }
    Ok(reply)
}

/// The largest whole-tree `list-workspaces` reply a connection that reads snapshot pages
/// (`list-workspaces-snapshot-v1`) is sent: under the 4 MiB frame cap with room for the response
/// envelope (handbook: whole-list-reply-near-frame-cap).
pub(super) const LIST_WORKSPACES_WHOLE_REPLY_BYTES: usize = 4 * 1024 * 1024 - 64 * 1024;

/// A whole-tree reply (`list-workspaces` without `limit`) for a connection that reads snapshot
/// pages: as it is when it fits [`LIST_WORKSPACES_WHOLE_REPLY_BYTES`], else
/// `{"too_large": true, "workspaces": [], "total"}` (as `snapshot_expired` and `since_stale` answer),
/// and the client reads the list as snapshot pages. A client that did not declare the capability (the Mac app, the CLI, an older
/// phone) is never capped: it has no other way to read the tree.
pub(super) fn cap_whole_list_reply(reply: Value) -> Value {
    cap_whole_list_reply_at(reply, LIST_WORKSPACES_WHOLE_REPLY_BYTES)
}

/// [`cap_whole_list_reply`] at `maximum` bytes.
pub(super) fn cap_whole_list_reply_at(reply: Value, maximum: usize) -> Value {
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
    if serde_json::to_writer(&mut count, &reply).is_err() || count.0 <= maximum {
        return reply;
    }
    let total = reply.get("workspaces").and_then(Value::as_array).map_or(0, Vec::len);
    json!({"too_large": true, "workspaces": [], "total": total})
}

/// `list-workspaces {since}` (`workspace-list-delta-v1`, list_workspaces_delta.rs): the
/// entries that changed past the client's cursor, or the whole tree with a fresh cursor. A
/// remote device that must not see some workspaces gets its whole pruned tree with no cursor
/// (the ring is the daemon's whole tree), so it never holds one to send.
fn list_workspaces_delta(
    mux: &Arc<Mux>,
    client: u64,
    lines_written: Option<u64>,
    since: &super::list_workspaces_delta::DeltaCursor,
    limit: bool,
    shape: super::tree_json::RowShape,
    snapshots: &super::list_workspaces_snapshot::ListSnapshots,
) -> anyhow::Result<Value> {
    let mut reply = super::incognito_remote::list_with_one_view(mux, client, |view| match view {
        Some(_) => list_workspaces_reply(mux),
        None => {
            let mut reply = super::list_workspaces_delta::list_workspaces_reply_delta(
                mux, since, limit, shape,
            )?;
            if limit {
                // The catch-up after a snapshot's pages: its order is the pages' (sidebar) order.
                super::list_workspaces_snapshot::catch_up_order(mux, snapshots, since, &mut reply)?;
            }
            Ok(reply)
        }
    })?;
    if let Some(lines) = lines_written {
        reply.set("lines_written_before_read", json!(lines));
    }
    Ok(reply)
}

/// What a `list-workspaces` catch-up is asked from: a cursor (`since`), or the rows the client
/// holds (`have` with `limit`, which takes precedence).
pub(super) enum CatchUp<'a> {
    Since(&'a super::list_workspaces_delta::DeltaCursor),
    Have(&'a super::list_workspaces_delta::have::Have),
}

impl<'a> CatchUp<'a> {
    pub(super) fn of(
        since: &'a Option<super::list_workspaces_delta::DeltaCursor>,
        have: &'a Option<super::list_workspaces_delta::have::Have>,
        limit: Option<usize>,
    ) -> Option<Self> {
        match (have, limit) {
            (Some(have), Some(_)) => Some(Self::Have(have)),
            _ => since.as_ref().map(Self::Since),
        }
    }
}

/// A catch-up, by what it is asked from. `limit`: the request is a paged one.
pub(super) fn list_workspaces_catch_up(
    mux: &Arc<Mux>,
    client: u64,
    lines_written: Option<u64>,
    asked: CatchUp<'_>,
    limit: bool,
    shape: super::tree_json::RowShape,
    snapshots: &super::list_workspaces_snapshot::ListSnapshots,
) -> anyhow::Result<Value> {
    match asked {
        CatchUp::Since(since) => {
            list_workspaces_delta(mux, client, lines_written, since, limit, shape, snapshots)
        }
        CatchUp::Have(have) => {
            list_workspaces_have(mux, client, lines_written, have, shape, snapshots)
        }
    }
}

/// `list-workspaces {have, limit}` (`list-workspaces-have-v1`, list_workspaces_have.rs): the
/// rows that differ from the ones the client holds, with the sidebar order and a cursor. A remote
/// device that must not see some workspaces is answered `since_stale` and reads its pages.
fn list_workspaces_have(
    mux: &Arc<Mux>,
    client: u64,
    lines_written: Option<u64>,
    have: &super::list_workspaces_delta::have::Have,
    shape: super::tree_json::RowShape,
    snapshots: &super::list_workspaces_snapshot::ListSnapshots,
) -> anyhow::Result<Value> {
    let mut reply = super::incognito_remote::list_with_one_view(mux, client, |view| match view {
        Some(_) => Ok(crate::workspace_delta::stale_reply("", 0)),
        None => {
            let mut reply =
                super::list_workspaces_delta::have::list_workspaces_reply_have(mux, have, shape)?;
            // The sidebar order, always: no snapshot gave these rows their order.
            let none = super::list_workspaces_delta::DeltaCursor { epoch: String::new(), seq: 0 };
            super::list_workspaces_snapshot::catch_up_order(mux, snapshots, &none, &mut reply)?;
            Ok(reply)
        }
    })?;
    if let Some(lines) = lines_written {
        reply.set("lines_written_before_read", json!(lines));
    }
    Ok(reply)
}

/// [`list_workspaces`] for a reply that the socket writes from its build's shared tree text
/// (tree_reply_text.rs): the same reply, with no copy of the tree.
pub(super) fn list_workspaces_text(
    mux: &Arc<Mux>,
    writer: &super::MessageWriter,
) -> anyhow::Result<super::tree_reply_text::TreeReply> {
    let lines_written_before_read = writer.lines_written();
    let text = super::tree_reply_text::list_workspaces_reply_text(
        mux,
        &writer.render_service,
        writer.tab_projection(),
    )?;
    Ok(super::tree_reply_text::TreeReply { text, lines_written_before_read })
}

pub(super) fn new_workspace(
    mux: &Arc<Mux>,
    actor: Actor,
    name: Option<String>,
    cols: Option<u16>,
    rows: Option<u16>,
) -> anyhow::Result<Value> {
    // Its plain shell may wait for its first need (mux/terminal_respawn/lazy.rs).
    let _lazy = crate::mux::terminal_respawn::lazy::lazy_create_scope(
        mux,
        !crate::mux::terminal_respawn::lazy::actor_shows_what_it_creates(&actor),
    );
    let surface = mux.new_workspace_as(&actor, name, optional_surface_size(cols, rows))?;
    Ok(json!({ "surface": surface.id }))
}

pub(super) fn create_workspace(
    mux: &Arc<Mux>,
    client: u64,
    name: Option<String>,
    key: Option<String>,
    first_tab: Option<frontend_browser_history::FirstTabParams>,
    explicit_name: bool,
    kind: Option<String>,
    mutation: MutationRequest,
) -> anyhow::Result<Value> {
    if let Some(key) = key.as_deref()
        && !crate::workspace_registry::is_canonical_workspace_key(key)
    {
        anyhow::bail!("workspace key must be a lowercase UUID");
    }
    // `workspace-kind-dock-v1`: the kind row is written in the creation commit.
    let mark = match kind.as_deref() {
        None | Some("normal") => crate::state::home_store::EmptyWorkspaceMark::None,
        Some(crate::state::home_store::DOCK_KIND) => {
            crate::state::home_store::EmptyWorkspaceMark::Dock
        }
        Some(other) => anyhow::bail!("bad request: kind must be normal or dock, not {other}"),
    };
    if let Some(first_tab) = &first_tab {
        first_tab.validate()?;
    }
    let workspace_mutation = workspace_mutation(mux, client, &mutation)?;
    let placement = mux.create_empty_workspace_with_mutation_marked(
        name,
        key,
        mutation.expected_generation.as_deref(),
        mutation.expected_revision,
        &workspace_mutation,
        explicit_name,
        mark,
    )?;
    // `workspace-first-tab-v1`: the first tab in the same request. A replayed
    // create replays a keyed tab and makes no second unkeyed one; a tab that
    // cannot be made takes the workspace this request made back.
    let first_tab = match first_tab {
        Some(tab) if !placement.replayed || tab.is_keyed() => {
            match tab.create(mux, client, placement.workspace) {
                Ok(created) => Some(created),
                Err(error) => {
                    if !placement.replayed {
                        let actor = origin_gate::connection_actor(mux, client);
                        mux.close_workspace_as(&actor, placement.workspace);
                    }
                    return Err(error);
                }
            }
        }
        _ => None,
    };
    let (registry_id, generation) = mux.registry_identity();
    let mut reply = json!({
        "workspace": placement.workspace,
        "key": placement.key,
        "index": placement.index,
        "workspace_revision": placement.revision,
        "replayed": placement.replayed,
        "registry_id": registry_id,
        "generation": generation,
    });
    if let Some(first_tab) = first_tab {
        reply.set("first_tab", first_tab);
    }
    Ok(reply)
}

pub(super) fn move_workspace(
    mux: &Arc<Mux>,
    client: u64,
    workspace: Option<WorkspaceId>,
    key: Option<String>,
    index: usize,
    mutation: MutationRequest,
) -> anyhow::Result<Value> {
    let workspace_mutation = workspace_mutation(mux, client, &mutation)?;
    let result = mux.move_workspace_with_mutation(
        workspace,
        key.as_deref(),
        index,
        mutation.expected_generation.as_deref(),
        mutation.expected_revision,
        &workspace_mutation,
    )?;
    let (registry_id, generation) = mux.registry_identity();
    Ok(json!({
        "workspace": result.workspace,
        "key": result.key,
        "index": result.index,
        "workspace_revision": result.revision,
        "changed": result.changed,
        "replayed": result.replayed,
        "registry_id": registry_id,
        "generation": generation,
    }))
}

/// `set-workspace-label`: the sidebar row's name of one workspace
/// (`workspace-label-v1`, [`Mux::set_workspace_label`]).
pub(super) fn set_workspace_label(
    mux: &Arc<Mux>,
    client: u64,
    workspace: Option<WorkspaceId>,
    key: Option<String>,
    label: Option<String>,
) -> anyhow::Result<Value> {
    let (key, changed) =
        mux.set_workspace_label(client, workspace, key.as_deref(), label.as_deref())?;
    Ok(json!({ "key": key, "label": mux.workspace_label(&key), "changed": changed }))
}

#[allow(clippy::too_many_arguments)]
pub(super) fn set_workspace_metadata(
    mux: &Arc<Mux>,
    client: u64,
    workspace: Option<WorkspaceId>,
    key: Option<String>,
    color: Option<Option<String>>,
    icon: Option<Option<String>>,
    title: Option<Option<String>>,
    pinned: Option<bool>,
    marked_unread: Option<bool>,
    keep_awake: Option<bool>,
    mutation: MutationRequest,
) -> anyhow::Result<Value> {
    let workspace_mutation = workspace_mutation(mux, client, &mutation)?;
    let update = crate::workspace_registry::WorkspacePresentationUpdate {
        group: None,
        color,
        icon,
        title,
        pinned,
        marked_unread,
        keep_awake,
        ..Default::default()
    };
    let result = mux.set_workspace_metadata(
        workspace,
        key.as_deref(),
        update,
        mutation.expected_generation.as_deref(),
        mutation.expected_revision,
        &workspace_mutation,
    )?;
    let presentation = mux.presentation_snapshot();
    let record = presentation.workspace(&result.key).cloned().unwrap_or_default();
    let (registry_id, generation) = mux.registry_identity();
    Ok(json!({
        "workspace": result.workspace,
        "key": result.key,
        "color": record.color,
        "icon": record.icon,
        "title": record.title,
        "pinned": record.pinned,
        "marked_unread": record.marked_unread,
        "keep_awake": record.keep_awake,
        "workspace_revision": result.revision,
        "changed": result.changed,
        "replayed": result.replayed,
        "registry_id": registry_id,
        "generation": generation,
    }))
}

pub(super) fn pin_workspace(
    mux: &Arc<Mux>,
    session_id: String,
    workspace_key: String,
    profile: String,
) -> anyhow::Result<Value> {
    personal::pin_workspace(mux, &session_id, &workspace_key, &profile)
}

pub(super) fn unpin_workspace(
    mux: &Arc<Mux>,
    session_id: String,
    workspace_key: String,
) -> anyhow::Result<Value> {
    personal::unpin_workspace(mux, &session_id, &workspace_key)
}

pub(super) fn list_workspace_groups(mux: &Arc<Mux>) -> anyhow::Result<Value> {
    Ok(json!({ "groups": workspace_groups_json(&mux.presentation_snapshot()) }))
}

pub(super) fn create_workspace_group(
    mux: &Arc<Mux>,
    name: String,
    group: Option<String>,
    color: Option<String>,
    collapsed: bool,
    index: Option<usize>,
) -> anyhow::Result<Value> {
    let change = mux.create_workspace_group(group, name, color, collapsed, index)?;
    Ok(json!({
        "group": workspace_group_json(&change.group, change.index),
        "changed": change.changed,
    }))
}

pub(super) fn update_workspace_group(
    mux: &Arc<Mux>,
    group: String,
    name: Option<String>,
    color: Option<Option<String>>,
    collapsed: Option<bool>,
) -> anyhow::Result<Value> {
    let change = mux.update_workspace_group(&group, name, color, collapsed)?;
    Ok(json!({
        "group": workspace_group_json(&change.group, change.index),
        "changed": change.changed,
    }))
}

pub(super) fn delete_workspace_group(mux: &Arc<Mux>, group: String) -> anyhow::Result<Value> {
    let ungrouped = mux.delete_workspace_group(&group)?;
    Ok(json!({ "group": group, "ungrouped_keys": ungrouped }))
}

pub(super) fn move_workspace_group(
    mux: &Arc<Mux>,
    group: String,
    index: usize,
) -> anyhow::Result<Value> {
    let change = mux.move_workspace_group(&group, index)?;
    Ok(json!({
        "group": workspace_group_json(&change.group, change.index),
        "changed": change.changed,
    }))
}

pub(super) fn move_workspace_to_group(
    mux: &Arc<Mux>,
    client: u64,
    workspace: Option<WorkspaceId>,
    key: Option<String>,
    group: Option<String>,
    index: Option<usize>,
    mutation: MutationRequest,
) -> anyhow::Result<Value> {
    let workspace_mutation = workspace_mutation(mux, client, &mutation)?;
    let result = mux.move_workspace_to_group(
        workspace,
        key.as_deref(),
        group.clone(),
        index,
        mutation.expected_generation.as_deref(),
        mutation.expected_revision,
        &workspace_mutation,
    )?;
    let (registry_id, generation) = mux.registry_identity();
    Ok(json!({
        "workspace": result.workspace,
        "key": result.key,
        "index": result.index,
        "group": group,
        "workspace_revision": result.revision,
        "changed": result.changed,
        "replayed": result.replayed,
        "registry_id": registry_id,
        "generation": generation,
    }))
}

/// How `close-workspace` ends: `terminals` also ends its terminals (`batch-close-v1`), and a
/// `reason` (`close-reason-v1`, only with `terminals`) keeps the close out of closed history.
/// `if_empty` (`close-workspace-if-empty-v1`) closes only a workspace with no tab.
pub(super) struct Ending {
    pub terminals: bool,
    pub reason: Option<crate::mux::CloseReason>,
    pub if_empty: bool,
    /// With `terminals`: answer `closed_ids` (opt-in, version skew).
    pub report_closed_ids: bool,
}

pub(super) fn close_workspace(
    mux: &Arc<Mux>,
    client: u64,
    workspace: Option<WorkspaceId>,
    key: Option<String>,
    ending: Ending,
    mutation: MutationRequest,
) -> anyhow::Result<Value> {
    if ending.reason.is_some() && !ending.terminals {
        anyhow::bail!("bad request: close-workspace takes a reason only with end_terminals");
    }
    let workspace_mutation = workspace_mutation(mux, client, &mutation)?;
    let (result, closed_ids) = if ending.terminals {
        let (result, outcome) = mux.close_workspace_ending_terminals_for(
            workspace,
            key.as_deref(),
            mutation.expected_generation.as_deref(),
            mutation.expected_revision,
            &workspace_mutation,
            ending.reason,
            ending.if_empty,
        )?;
        let ids = outcome.result.get("closed_ids").filter(|_| ending.report_closed_ids);
        (result, ids.cloned())
    } else {
        let result = mux.close_workspace_with_mutation_guarded(
            workspace,
            key.as_deref(),
            mutation.expected_generation.as_deref(),
            mutation.expected_revision,
            &workspace_mutation,
            ending.if_empty,
        )?;
        (result, None)
    };
    let (registry_id, generation) = mux.registry_identity();
    let mut reply = json!({
        "workspace": result.workspace,
        "key": result.key,
        "index": result.index,
        "workspace_revision": result.revision,
        "changed": result.changed,
        "replayed": result.replayed,
        "registry_id": registry_id,
        "generation": generation,
    });
    // With `end_terminals` and `report_closed_ids`: the closed groups this
    // close stored, oldest first.
    if let Some(ids) = closed_ids {
        reply.insert("closed_ids", ids);
    }
    Ok(reply)
}

pub(super) fn mark_workspaces_provider_managed(
    mux: &Arc<Mux>,
    authority: String,
) -> anyhow::Result<Value> {
    authorize_provider_workspace_command(mux, authority)?;
    Ok(json!({}))
}

pub(super) fn close_provider_managed_workspace(
    mux: &Arc<Mux>,
    actor: Actor,
    workspace: WorkspaceId,
    key: String,
    authority: String,
) -> anyhow::Result<Value> {
    let Some(revision) = with_provider_workspace_authority(authority, |authority| {
        mux.close_provider_managed_workspace_authorized(&actor, workspace, &key, authority)
    })?
    else {
        anyhow::bail!("unknown provider-managed workspace selector");
    };
    Ok(json!({"workspace": workspace, "key": key, "workspace_revision": revision}))
}

/// Workspace name provenance (hq#1957): `source`, `expected_generation` and
/// `expected_name_revision` on `rename-workspace` and `workspace.rename`, and
/// `name_source`/`name_revision` on every workspace (`extra` in resource
/// snapshots). An automatic rename never replaces a user name.
pub const WORKSPACE_NAME_SOURCE_CAPABILITY: &str = "workspace-name-source-v1";

/// The `rename-workspace` fields besides the mutation envelope.
#[derive(serde::Deserialize)]
pub(super) struct WorkspaceRenameRequest {
    #[serde(default)]
    pub(super) workspace: Option<WorkspaceId>,
    #[serde(default)]
    pub(super) key: Option<String>,
    pub(super) name: String,
    /// `workspace-name-source-v1`: who chose the name (absent = `user`).
    #[serde(default)]
    pub(super) source: Option<crate::resource_name::NameSource>,
    /// `workspace-name-source-v1`: the decimal name revision an automatic
    /// rename read; required with `source: auto`.
    #[serde(default)]
    pub(super) expected_name_revision: Option<String>,
    /// `workspace-name-source-v1`: with `source: auto`, hand the current name
    /// (`name` must equal it) back to the automatic namer.
    #[serde(default)]
    pub(super) release: bool,
}

pub(super) fn rename_workspace(
    mux: &Arc<Mux>,
    client: u64,
    request: WorkspaceRenameRequest,
    mutation: MutationRequest,
) -> anyhow::Result<Value> {
    let WorkspaceRenameRequest { workspace, key, name, source, expected_name_revision, release } =
        request;
    let name_revision = expected_name_revision
        .as_deref()
        .map(crate::resource_name::parse_name_revision)
        .transpose()
        .map_err(|error| anyhow::anyhow!("bad request: expected_name_revision: {error}"))?;
    let name_authority = crate::resource_name::WorkspaceNameUpdate::from_request(
        source,
        mutation.expected_generation.clone(),
        name_revision,
        release,
    )?;
    let workspace_mutation = workspace_mutation(mux, client, &mutation)?;
    let result = mux.rename_workspace_with_name_authority(
        workspace,
        key.as_deref(),
        name,
        &name_authority,
        mutation.expected_generation.as_deref(),
        mutation.expected_revision,
        &workspace_mutation,
    )?;
    let (registry_id, generation) = mux.registry_identity();
    Ok(json!({
        "workspace": result.workspace,
        "key": result.key,
        "index": result.index,
        "workspace_revision": result.revision,
        "changed": result.changed,
        "replayed": result.replayed,
        "registry_id": registry_id,
        "generation": generation,
    }))
}

/// `release-workspace-names`: every user-owned workspace name goes back to the
/// automatic namer in one call. Idempotent: a second call releases nothing.
pub(super) fn release_workspace_names(mux: &Arc<Mux>, actor: Actor) -> anyhow::Result<Value> {
    let (released, still_pinned) = mux.release_workspace_names(&actor)?;
    Ok(json!({"released": released, "still_pinned": still_pinned}))
}

pub(super) fn rename_provider_managed_workspace(
    mux: &Arc<Mux>,
    actor: Actor,
    workspace: WorkspaceId,
    key: String,
    name: String,
    authority: String,
) -> anyhow::Result<Value> {
    let Some(revision) = with_provider_workspace_authority(authority, |authority| {
        mux.rename_provider_managed_workspace_authorized(&actor, workspace, &key, name, authority)
    })?
    else {
        anyhow::bail!("unknown provider-managed workspace selector");
    };
    Ok(json!({"workspace": workspace, "key": key, "workspace_revision": revision}))
}

pub(super) fn select_workspace(
    mux: &Arc<Mux>,
    actor: Actor,
    index: Option<usize>,
    delta: Option<isize>,
) -> anyhow::Result<Value> {
    mux.select_workspace_as(&actor, index, delta);
    // Showing a workspace starts its parked tabs, as the app does
    // (`wakeParkedTabs`; mux/terminal_respawn/lazy.rs).
    mux.wake_parked_tabs_of_active_workspace();
    Ok(json!({}))
}

fn authorize_provider_workspace_command(mux: &Mux, mut authority: String) -> anyhow::Result<()> {
    let result = mux.authorize_provider_workspace_authority(&authority);
    zeroize_string(&mut authority);
    result
}

fn with_provider_workspace_authority<T>(
    mut authority: String,
    operation: impl FnOnce(&str) -> anyhow::Result<T>,
) -> anyhow::Result<T> {
    let result = operation(&authority);
    zeroize_string(&mut authority);
    result
}

#[cfg(test)]
#[path = "create_workspace_dock_kind_tests.rs"]
mod create_workspace_dock_kind_tests;
