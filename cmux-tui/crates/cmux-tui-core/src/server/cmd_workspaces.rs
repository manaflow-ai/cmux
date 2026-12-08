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
pub(super) fn list_workspaces(
    mux: &Arc<Mux>,
    client: u64,
    lines_written: Option<u64>,
    known: Option<&KnownTree>,
    limit: Option<usize>,
    after: Option<usize>,
) -> anyhow::Result<Value> {
    // `after` pages only with `limit` (`list-workspaces-page-v1`).
    let after = if limit.is_some() { after.unwrap_or(0) } else { 0 };
    // Each form of the request draws the git HEADs from the cache, stale or not, and never waits on
    // a read of one: the watch of the HEAD files keeps them current (git_heads.rs).
    // A remote device that must not see some workspaces (#31210) is answered
    // from the ones it may see: its page, `total` and revision say nothing of
    // the others, all read with one view of them.
    let mut reply = match (known, limit) {
        (Some(known), limit) => super::incognito_remote::list_with_one_view(mux, client, |view| {
            list_workspaces_reply_since(mux, known, limit, after, view)
        })?,
        (None, Some(limit)) => super::incognito_remote::list_with_one_view(mux, client, |view| {
            Ok(list_workspaces_reply_first(mux, limit, after, view)?.0)
        })?,
        (None, None) => list_workspaces_reply(mux)?,
    };
    if let Some(lines) = lines_written {
        reply.set("lines_written_before_read", json!(lines));
    }
    Ok(reply)
}

/// `list-workspaces {since}` (`workspace-list-delta-v1`, list_workspaces_delta.rs): the
/// entries that changed past the client's cursor, or the whole tree with a fresh cursor. A
/// remote device that must not see some workspaces gets its whole pruned tree with no cursor
/// (the ring is the daemon's whole tree), so it never holds one to send.
pub(super) fn list_workspaces_delta(
    mux: &Arc<Mux>,
    client: u64,
    lines_written: Option<u64>,
    since: &super::list_workspaces_delta::DeltaCursor,
) -> anyhow::Result<Value> {
    let mut reply = super::incognito_remote::list_with_one_view(mux, client, |view| match view {
        Some(_) => list_workspaces_reply(mux),
        None => super::list_workspaces_delta::list_workspaces_reply_delta(mux, since),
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
    mutation: MutationRequest,
) -> anyhow::Result<Value> {
    if let Some(key) = key.as_deref()
        && !crate::workspace_registry::is_canonical_workspace_key(key)
    {
        anyhow::bail!("workspace key must be a lowercase UUID");
    }
    if let Some(first_tab) = &first_tab {
        first_tab.validate()?;
    }
    let workspace_mutation = workspace_mutation(mux, client, &mutation)?;
    if let Some(requested_key) = key.as_deref()
        && !crate::action_journal::is_user_mutation(&workspace_mutation)
        && mux.action_journal.was_workspace_closed_by_user(None, Some(requested_key))
    {
        anyhow::bail!(
            "refused: workspace {requested_key} was closed by the user; do not recreate it without an explicit user ask"
        );
    }
    let placement = mux.create_empty_workspace_with_mutation(
        name.clone(),
        key,
        mutation.expected_generation.as_deref(),
        mutation.expected_revision,
        &workspace_mutation,
        explicit_name,
    )?;
    if !placement.replayed {
        let ws_public_id = mux.with_state(|state| {
            state
                .workspaces
                .iter()
                .find(|ws| ws.id == placement.workspace)
                .map(|ws| ws.public_id.to_string())
        });
        mux.action_journal.record_mutation(
            crate::action_journal::ActionKind::Open,
            "workspace",
            "workspace.create",
            &workspace_mutation.actor,
            &workspace_mutation.origin,
            ws_public_id,
            Some(placement.key.clone()),
            None,
            None,
            None,
            name,
            None,
        );
    }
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
    if result.changed && !result.replayed {
        let ws_public_id = mux.with_state(|state| {
            state
                .workspaces
                .iter()
                .find(|ws| Some(ws.id) == result.workspace)
                .map(|ws| ws.public_id.to_string())
        });
        mux.action_journal.record_mutation(
            crate::action_journal::ActionKind::Move,
            "workspace",
            "workspace.move",
            &workspace_mutation.actor,
            &workspace_mutation.origin,
            ws_public_id,
            Some(result.key.clone()),
            None,
            None,
            None,
            None,
            result.index.map(|i| format!("index={i}")),
        );
    }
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
    if result.changed
        && !result.replayed
        && let Some(is_pinned) = pinned
    {
        let ws_public_id = mux.with_state(|state| {
            state
                .workspaces
                .iter()
                .find(|ws| Some(ws.id) == result.workspace)
                .map(|ws| ws.public_id.to_string())
        });
        mux.action_journal.record_mutation(
            if is_pinned {
                crate::action_journal::ActionKind::Pin
            } else {
                crate::action_journal::ActionKind::Unpin
            },
            "workspace",
            if is_pinned { "workspace.pin" } else { "workspace.unpin" },
            &workspace_mutation.actor,
            &workspace_mutation.origin,
            ws_public_id,
            Some(result.key.clone()),
            None,
            None,
            None,
            None,
            None,
        );
    }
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
    let snapshot_before = mux.with_state(|state| {
        let ws = workspace.and_then(|id| state.workspaces.iter().find(|w| w.id == id)).or_else(
            || key.as_deref().and_then(|k| state.workspaces.iter().find(|w| w.key == k)),
        )?;
        let mut tabs = Vec::new();
        for screen in &ws.screens {
            for pane_id in screen.root.pane_ids_vec() {
                if let Some(pane) = state.panes.get(&pane_id) {
                    for surface_id in &pane.tabs {
                        let tab_id =
                            state.resource_indexes.tab_ids.get(surface_id).map(ToString::to_string);
                        let term_id = state
                            .surfaces
                            .get(surface_id)
                            .and_then(|s| s.terminal_public_id())
                            .map(|t| t.as_str().to_owned());
                        tabs.push((tab_id, term_id));
                    }
                }
            }
        }
        Some((ws.public_id.to_string(), ws.key.clone(), ws.name.clone(), tabs))
    });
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
    if result.changed && !result.replayed {
        let (ws_id, ws_key, ws_title, member_tabs) = snapshot_before
            .unwrap_or_else(|| (String::new(), result.key.clone(), String::new(), Vec::new()));
        let ws_id_opt = (!ws_id.is_empty()).then_some(ws_id);
        let title_opt = (!ws_title.is_empty()).then_some(ws_title);
        mux.action_journal.record_mutation(
            crate::action_journal::ActionKind::Close,
            "workspace",
            "workspace.close",
            &workspace_mutation.actor,
            &workspace_mutation.origin,
            ws_id_opt.clone(),
            Some(ws_key.clone()),
            None,
            None,
            None,
            title_opt,
            None,
        );
        for (tab_id, term_id) in member_tabs {
            if tab_id.is_some() || term_id.is_some() {
                mux.action_journal.record_mutation(
                    crate::action_journal::ActionKind::Close,
                    "tab",
                    "workspace.close.member",
                    &workspace_mutation.actor,
                    &workspace_mutation.origin,
                    ws_id_opt.clone(),
                    Some(ws_key.clone()),
                    tab_id,
                    None,
                    term_id,
                    None,
                    None,
                );
            }
        }
    }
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
        name.clone(),
        &name_authority,
        mutation.expected_generation.as_deref(),
        mutation.expected_revision,
        &workspace_mutation,
    )?;
    if result.changed && !result.replayed {
        let ws_public_id = mux.with_state(|state| {
            state
                .workspaces
                .iter()
                .find(|ws| Some(ws.id) == result.workspace)
                .map(|ws| ws.public_id.to_string())
        });
        mux.action_journal.record_mutation(
            crate::action_journal::ActionKind::Rename,
            "workspace",
            "workspace.rename",
            &workspace_mutation.actor,
            &workspace_mutation.origin,
            ws_public_id,
            Some(result.key.clone()),
            None,
            None,
            None,
            Some(name),
            None,
        );
    }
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
