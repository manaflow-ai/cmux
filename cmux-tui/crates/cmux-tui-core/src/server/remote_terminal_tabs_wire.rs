//! Raw protocol handlers for remote-terminal tabs (`remote-terminal-tabs-v1`,
//! plans/cmux-next/data-model.md 1.2b): `new-remote-terminal-tab`,
//! `update-remote-terminal-tab`, `remote-terminal-snapshot`, and the
//! `kind:"remote-terminal"` tab with its `remote` object in the tree. The
//! daemon stores the reference and never attaches, spawns or bootstraps the
//! terminal; the app attaches on the terminal's own session.

use super::conversation_tabs_wire::ConversationTabSplitParams;
use super::*;
use crate::state::remote_terminal_tabs_store::{RemoteTerminalRecord, RemoteTerminalUpdate};

/// `new-remote-terminal-tab {pane, split}`: the tab is created in a new pane
/// split from `pane`, in one `pane.split` commit whose one `pane-added` delta
/// holds the pane with the tab; `pane` never lists it. A Cloud machine's
/// terminal split (Cmd-D on a remote-terminal tab) used to be two requests
/// (the tab in `pane`, then `move-tab-to-split`), so every client saw the tab
/// join the source pane's strip, leave it, and then the split.
pub(crate) const REMOTE_TERMINAL_TAB_SPLIT_CAPABILITY: &str = "remote-terminal-tab-split-v1";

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
    /// pane split from it (`{direction, pane_id?, split_id?, around?}`, the
    /// object `new-frontend-browser-tab {split}` takes).
    #[serde(default)]
    split: Option<ConversationTabSplitParams>,
}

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

pub(super) fn create(
    mux: &Arc<Mux>,
    actor: &crate::Actor,
    params: NewParams,
) -> anyhow::Result<Value> {
    let NewParams { session_id, terminal_id, session_name, pane, title, cols, rows, split } =
        params;
    let split = split.map(|split| split.tab_split(pane)).transpose()?;
    let record = RemoteTerminalRecord { session_id, terminal_id, session_name, title };
    let size = paired_surface_size("new-remote-terminal-tab", cols, rows)?;
    let surface = mux.new_remote_terminal_tab_placed_as(actor, pane, record, size, split)?;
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
#[path = "remote_terminal_tab_split_tests.rs"]
mod split_tests;
