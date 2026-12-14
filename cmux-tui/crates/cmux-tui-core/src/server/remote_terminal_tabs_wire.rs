//! Raw protocol handlers for remote-terminal tabs (`remote-terminal-tabs-v1`,
//! plans/cmux-next/data-model.md 1.2b): `new-remote-terminal-tab`,
//! `update-remote-terminal-tab`, `remote-terminal-snapshot`, and the
//! `kind:"remote-terminal"` tab with its `remote` object in the tree. The
//! daemon stores the reference and never attaches, spawns or bootstraps the
//! terminal; the app attaches on the terminal's own session.
//! `new-remote-tab` (`remote-object-tabs-v1`) makes the same reference to a
//! terminal or to a detached conversation of the other session
//! (`kind:"conversation"` with a `remote` object and no `conversation`
//! record in the tree); update and snapshot serve
//! both kinds. With `split`
//! (`remote-terminal-tab-split-v1`) the tab is made in a new pane split from
//! `pane`, as `new-frontend-browser-tab {pane, split}` does, so a client can
//! show that pane before the terminal's own session answers.

use super::conversation_tabs_wire::ConversationTabSplitParams;
use super::*;
use crate::state::remote_terminal_tabs_store::{
    RemoteObject, RemoteObjectRecord, RemoteTerminalUpdate,
};

#[derive(Deserialize)]
pub(super) struct NewParams {
    session_id: String,
    terminal_id: String,
    session_name: String,
    #[serde(default)]
    pane: Option<PaneId>,
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    cols: Option<u16>,
    #[serde(default)]
    rows: Option<u16>,
    /// `remote-terminal-tab-split-v1`: with `pane`, the tab goes in a new
    /// pane split from it (`{direction, pane_id?, split_id?, around?, sizing?}`).
    #[serde(default)]
    split: Option<ConversationTabSplitParams>,
}

/// `new-remote-terminal-tab {pane, split}`: the tab is created in a new pane
/// on one side of `pane`, in one `pane.split` commit whose one `pane-added`
/// delta holds the pane with the tab; `pane` never lists it.
pub(crate) const REMOTE_TERMINAL_TAB_SPLIT_CAPABILITY: &str = "remote-terminal-tab-split-v1";

#[derive(Deserialize)]
pub(super) struct UpdateParams {
    surface: SurfaceId,
    #[serde(default, deserialize_with = "super::present_nullable")]
    title: Option<Option<String>>,
    #[serde(default)]
    session_name: Option<String>,
    #[serde(default, deserialize_with = "super::present_nullable")]
    snapshot: Option<Option<String>>,
}

#[derive(Deserialize)]
pub(super) struct SnapshotParams {
    surface: SurfaceId,
}

/// `new-remote-tab` (`remote-object-tabs-v1`): a tab in this session's
/// layout that references `kind` `id` (a terminal or a detached
/// conversation) on session `session_id`; otherwise as
/// `new-remote-terminal-tab`.
#[derive(Deserialize)]
pub(super) struct NewObjectParams {
    session_id: String,
    session_name: String,
    kind: String,
    id: String,
    #[serde(default)]
    pane: Option<PaneId>,
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    cols: Option<u16>,
    #[serde(default)]
    rows: Option<u16>,
    #[serde(default)]
    split: Option<ConversationTabSplitParams>,
}

pub(super) fn create(
    mux: &Arc<Mux>,
    actor: &crate::Actor,
    params: NewParams,
) -> anyhow::Result<Value> {
    let NewParams { session_id, terminal_id, session_name, pane, title, cols, rows, split } =
        params;
    let object = RemoteObject::Terminal(terminal_id);
    let record = RemoteObjectRecord { session_id, object, session_name, title };
    let size = paired_surface_size("new-remote-terminal-tab", cols, rows)?;
    place(mux, actor, record, pane, size, split)
}

pub(super) fn create_object(
    mux: &Arc<Mux>,
    actor: &crate::Actor,
    params: NewObjectParams,
) -> anyhow::Result<Value> {
    let NewObjectParams { session_id, session_name, kind, id, pane, title, cols, rows, split } =
        params;
    let object = RemoteObject::from_parts(&kind, id)?;
    let record = RemoteObjectRecord { session_id, object, session_name, title };
    let size = paired_surface_size("new-remote-tab", cols, rows)?;
    place(mux, actor, record, pane, size, split)
}

/// Make the tab of `record` in `pane`, or with `split` in a new pane split
/// from it, and answer where it went.
fn place(
    mux: &Arc<Mux>,
    actor: &crate::Actor,
    record: RemoteObjectRecord,
    pane: Option<PaneId>,
    size: Option<(u16, u16)>,
    split: Option<ConversationTabSplitParams>,
) -> anyhow::Result<Value> {
    let split = split.map(|split| split.tab_split(pane)).transpose()?;
    let surface = mux.new_remote_terminal_tab_as(actor, pane, split, record, size)?;
    let identity = surface.resource_identity();
    let (workspace, pane) = cmd_tabs::surface_placement(mux, surface.id);
    Ok(json!({
        "surface": surface.id,
        "pane": pane,
        "workspace": workspace,
        "tab_resource_id": identity.map(|identity| identity.tab_id.as_str()),
        "content_resource_id": identity.map(|identity| identity.content_id.as_str()),
    }))
}

pub(super) fn update(mux: &Arc<Mux>, params: UpdateParams) -> anyhow::Result<Value> {
    let UpdateParams { surface, title, session_name, snapshot } = params;
    let change = mux.update_remote_terminal_tab(
        surface,
        RemoteTerminalUpdate { title, session_name, snapshot },
    )?;
    Ok(json!({"surface": surface, "changed": change.presentation || change.snapshot}))
}

pub(super) fn snapshot(mux: &Arc<Mux>, params: SnapshotParams) -> anyhow::Result<Value> {
    let snapshot = mux.remote_terminal_snapshot(params.surface)?;
    Ok(json!({"surface": params.surface, "snapshot": snapshot}))
}

#[cfg(test)]
#[path = "remote_object_tabs_tests.rs"]
mod object_tests;
#[cfg(test)]
#[path = "remote_terminal_split_tests.rs"]
mod split_tests;
