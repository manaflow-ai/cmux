//! Pane and layout command handlers: split and new panes or rows, close,
//! focus, neighbors, rename, zoom, swap, split ratios, viewport widths,
//! column docks, row heights, layout undo, and layout apply/export. Each
//! function is one `Command` arm of `handle_command_with_cancellation`.

use super::node_json;
use cmux_tui_core::model::State;
use cmux_tui_core::panic_free::JsonFields;

use super::Command;
use super::LayoutRequest;
use super::frontend_shell;
use super::layout_request_to_spec;
use super::optional_surface_size;
use super::parse_direction;
use super::parse_split_dir;
use super::parse_zoom_mode;
use super::placement_spawn_options;
use super::rows;
use super::split_kind;
use cmux_tui_core::Actor;
use cmux_tui_core::LayoutUndoResult;
use cmux_tui_core::Mux;
use cmux_tui_core::PaneId;
use cmux_tui_core::ScreenId;
use cmux_tui_core::SplitId;
use cmux_tui_core::WorkspaceId;
use serde_json::Value;
use serde_json::json;
use std::sync::Arc;

/// One value of `set-layout-sizes`: what `set-split-ratio` or `set-viewport-pane-width` sets. Exactly one of the two
/// objects: a value with both pairs, with any other field, or not an object (serde gives untagged struct variants no
/// sequence form) is refused, not half applied (#34928 review A, #35261 review).
#[derive(Debug, Clone, Copy, serde::Deserialize)]
#[serde(untagged, deny_unknown_fields)]
pub(super) enum LayoutSizeWire {
    SplitRatio { split: SplitId, ratio: f32 },
    PaneWidth { pane: PaneId, width: f32 },
}

impl From<LayoutSizeWire> for cmux_tui_core::mux::LayoutSizeValue {
    fn from(value: LayoutSizeWire) -> Self {
        match value {
            LayoutSizeWire::SplitRatio { split, ratio } => Self::SplitRatio { split, ratio },
            LayoutSizeWire::PaneWidth { pane, width } => Self::PaneWidth { pane, width },
        }
    }
}

pub(super) fn export_layout(mux: &Arc<Mux>, screen: Option<ScreenId>) -> anyhow::Result<Value> {
    mux.with_state(|state| export_layout_json(state, screen))
}

pub(super) fn apply_layout(
    mux: &Arc<Mux>,
    actor: Actor,
    workspace: Option<WorkspaceId>,
    name: Option<String>,
    layout: LayoutRequest,
    cols: Option<u16>,
    rows: Option<u16>,
) -> anyhow::Result<Value> {
    let layout = layout_request_to_spec(layout)?;
    let applied =
        mux.apply_layout_as(&actor, workspace, name, &layout, optional_surface_size(cols, rows))?;
    Ok(json!({
        "screen": applied.screen,
        "panes": applied.panes.iter().map(|pane| {
            json!({ "pane": pane.pane, "surface": pane.surface })
        }).collect::<Vec<_>>(),
    }))
}

/// `new-pane` (`command` is a [`Command::NewPane`]).
pub(super) fn new_pane(
    mux: &Arc<Mux>,
    client: u64,
    actor: Actor,
    command: Command,
) -> anyhow::Result<Value> {
    let Command::NewPane {
        pane,
        cols,
        rows,
        cwd,
        env,
        keep,
        terminal_id,
        shell_args,
        pane_id,
        tab_id,
    } = command
    else {
        anyhow::bail!("new-pane handler got another command");
    };
    let mut spawn = placement_spawn_options(
        cwd,
        env.as_ref(),
        terminal_id,
        shell_args,
        frontend_shell(mux, client),
    )?;
    split_kind::PaneClientIds { pane_id, tab_id }.apply(&mut spawn)?;
    let created =
        mux.new_pane_with_options_as(&actor, pane, spawn, optional_surface_size(cols, rows))?;
    split_kind::placed_pane_result(mux, &created, keep)
}

pub(super) fn new_pane_right(
    mux: &Arc<Mux>,
    client: u64,
    params: split_kind::NewPaneRightParams,
) -> anyhow::Result<Value> {
    split_kind::new_pane_right(mux, client, params)
}

pub(super) fn split(
    mux: &Arc<Mux>,
    client: u64,
    params: split_kind::SplitParams,
) -> anyhow::Result<Value> {
    split_kind::split(mux, client, params)
}

pub(super) fn set_ratio(
    mux: &Arc<Mux>,
    actor: Actor,
    pane: PaneId,
    dir: String,
    ratio: f32,
) -> anyhow::Result<Value> {
    let dir = parse_split_dir(&dir)?;
    mux.set_ratio_checked_as(&actor, pane, dir, ratio)?;
    Ok(json!({}))
}

#[allow(clippy::too_many_arguments)]
pub(super) fn set_split_ratio(
    mux: &Arc<Mux>,
    client: u64,
    actor: Actor,
    split: SplitId,
    ratio: f32,
    transaction: Option<u64>,
    expected_layout_revision: Option<u64>,
) -> anyhow::Result<Value> {
    transaction.map_or_else(
        || mux.set_split_ratio_checked_fenced_as(&actor, split, ratio, expected_layout_revision),
        |transaction| {
            mux.set_split_ratio_in_transaction_checked_fenced_as(
                &actor,
                split,
                ratio,
                client,
                transaction,
                expected_layout_revision,
            )
        },
    )?;
    Ok(json!({}))
}

/// `set-divider-visible` (`split-divider-visibility-v1`).
pub(super) fn set_divider_visible(
    mux: &Arc<Mux>,
    actor: Actor,
    split: SplitId,
    visible: bool,
    transaction: Option<u64>,
) -> anyhow::Result<Value> {
    mux.set_divider_visible_checked_as(&actor, split, visible, transaction)?;
    Ok(json!({}))
}

/// `set-layout-sizes`: every value as one change, or none (a refused value answers with its single command's error
/// code, and the message names its index).
pub(super) fn set_layout_sizes(
    mux: &Arc<Mux>,
    client: u64,
    actor: Actor,
    values: Vec<LayoutSizeWire>,
    transaction: u64,
    expected_layout_revision: Option<u64>,
) -> anyhow::Result<Value> {
    let values: Vec<cmux_tui_core::mux::LayoutSizeValue> = values.into_iter().map(Into::into).collect();
    mux.set_layout_sizes_in_transaction_checked_fenced_as(
        &actor,
        &values,
        client,
        transaction,
        expected_layout_revision,
    )?;
    Ok(json!({}))
}

#[allow(clippy::too_many_arguments)]
pub(super) fn set_viewport_pane_width(
    mux: &Arc<Mux>,
    client: u64,
    actor: Actor,
    pane: PaneId,
    width: f32,
    transaction: Option<u64>,
    expected_layout_revision: Option<u64>,
) -> anyhow::Result<Value> {
    transaction.map_or_else(
        || {
            mux.set_viewport_pane_width_checked_fenced_as(
                &actor,
                pane,
                width,
                expected_layout_revision,
            )
        },
        |transaction| {
            mux.set_viewport_pane_width_in_transaction_checked_fenced_as(
                &actor,
                pane,
                width,
                client,
                transaction,
                expected_layout_revision,
            )
        },
    )?;
    rows::viewport_width_result(mux, pane)
}

#[allow(clippy::too_many_arguments)]
pub(super) fn set_column_dock(
    mux: &Arc<Mux>,
    client: u64,
    actor: Actor,
    pane: PaneId,
    dock: bool,
    edge: Option<String>,
    mode: Option<String>,
    role: Option<String>,
    permanent: Option<bool>,
    pinned: Option<bool>,
    transaction: Option<u64>,
) -> anyhow::Result<Value> {
    let mut dock =
        cmux_tui_core::mux::parse_column_dock(dock, edge.as_deref(), mode.as_deref(), role.as_deref())?;
    // `permanent-dock-v1`: `permanent:true` marks the column; false or
    // omitted keeps the current value (a permanent column stays one).
    if let Some(flag) = dock.as_mut() {
        flag.permanent = permanent == Some(true);
        // `pinned-dock-v1`: the same for `pinned`; `allow_tabs` stays.
        flag.pinned = pinned == Some(true);
    }
    let outcome = mux.set_column_dock_as(
        &actor,
        pane,
        dock,
        transaction.map(|transaction| (client, transaction)),
    )?;
    let mut data = json!({"column": outcome.column, "dock": outcome.dock});
    if let Some(transaction) = transaction {
        data.insert("transaction", json!(transaction));
    }
    Ok(data)
}

pub(super) fn undo_layout(
    mux: &Arc<Mux>,
    actor: Actor,
    pane: PaneId,
    revision: Option<u64>,
    confirm_close: bool,
) -> anyhow::Result<Value> {
    match mux.undo_layout_as(&actor, pane, revision, confirm_close)? {
        LayoutUndoResult::Undone { screen, revision } => Ok(json!({
            "undone": true,
            "screen": screen,
            "revision": revision,
        })),
        LayoutUndoResult::ConfirmationRequired { screen, revision, closes_panes } => Ok(json!({
            "undone": false,
            "confirmation_required": true,
            "screen": screen,
            "revision": revision,
            "closes_panes": closes_panes,
        })),
    }
}

pub(super) fn pane_neighbor(mux: &Arc<Mux>, pane: PaneId, dir: String) -> anyhow::Result<Value> {
    let dir = parse_direction(&dir)?;
    let pane = mux.pane_neighbor(pane, dir)?;
    Ok(json!({ "pane": pane }))
}

pub(super) fn focus_direction(
    mux: &Arc<Mux>,
    actor: Actor,
    pane: Option<PaneId>,
    dir: String,
) -> anyhow::Result<Value> {
    let dir = parse_direction(&dir)?;
    let pane = mux.focus_direction_as(&actor, pane, dir)?;
    Ok(json!({ "pane": pane }))
}

pub(super) fn swap_pane(
    mux: &Arc<Mux>,
    actor: Actor,
    pane: PaneId,
    dir: Option<String>,
    target: Option<PaneId>,
) -> anyhow::Result<Value> {
    let target = match (dir, target) {
        (Some(_), Some(_)) => anyhow::bail!("use only one of dir or target"),
        (Some(dir), None) => {
            let dir = parse_direction(&dir)?;
            mux.pane_neighbor(pane, dir)?.ok_or_else(|| anyhow::anyhow!("no neighbor"))?
        }
        (None, Some(target)) => target,
        (None, None) => anyhow::bail!("one of dir or target is required"),
    };
    if !mux.swap_panes_as(&actor, pane, target) {
        anyhow::bail!("unknown pane/target");
    }
    Ok(json!({}))
}

pub(super) fn zoom_pane(
    mux: &Arc<Mux>,
    actor: Actor,
    pane: Option<PaneId>,
    mode: Option<String>,
) -> anyhow::Result<Value> {
    let mode = parse_zoom_mode(mode)?;
    let state = mux.zoom_pane_as(&actor, pane, mode)?;
    Ok(json!({
        "pane": state.pane,
        "zoomed": state.zoomed,
        "zoomed_pane": state.zoomed_pane,
    }))
}

pub(super) fn new_row(
    mux: &Arc<Mux>,
    client: u64,
    params: rows::NewRowParams,
) -> anyhow::Result<Value> {
    rows::new_row(mux, client, params)
}

pub(super) fn set_row_heights(
    mux: &Arc<Mux>,
    client: u64,
    params: rows::SetRowHeightsParams,
) -> anyhow::Result<Value> {
    rows::set_row_heights(mux, client, params)
}

pub(super) fn close_pane(
    mux: &Arc<Mux>,
    actor: Actor,
    pane: PaneId,
    end_terminals: bool,
    close_sizing: Option<cmux_tui_core::CloseSizingPolicy>,
) -> anyhow::Result<Value> {
    if end_terminals {
        mux.close_container_ending_terminals_with_sizing_as(
            &actor,
            cmux_tui_core::BatchCloseTarget::Pane(pane),
            close_sizing,
        )?;
    } else if !mux.close_pane_with_sizing_as(&actor, pane, close_sizing)? {
        anyhow::bail!("unknown pane {pane}");
    }
    Ok(json!({}))
}

pub(super) fn rename_pane(
    mux: &Arc<Mux>,
    actor: Actor,
    pane: PaneId,
    name: String,
) -> anyhow::Result<Value> {
    if !mux.rename_pane_as(&actor, pane, name) {
        anyhow::bail!("unknown pane {pane}");
    }
    Ok(json!({}))
}

pub(super) fn focus_pane(mux: &Arc<Mux>, actor: Actor, pane: PaneId) -> anyhow::Result<Value> {
    if !mux.focus_pane_as(&actor, pane) {
        anyhow::bail!("unknown pane {pane}");
    }
    Ok(json!({}))
}

fn export_layout_json(state: &State, screen_id: Option<ScreenId>) -> anyhow::Result<Value> {
    let screen = match screen_id {
        Some(id) => state
            .workspaces
            .iter()
            .flat_map(|ws| ws.screens.iter())
            .find(|screen| screen.id == id)
            .ok_or_else(|| anyhow::anyhow!("unknown screen {id}"))?,
        None => state
            .workspaces
            .get(state.active_workspace)
            .and_then(|ws| ws.active_screen_ref())
            .ok_or_else(|| anyhow::anyhow!("no active screen"))?,
    };
    let mut pane_ids = Vec::new();
    screen.root.pane_ids(&mut pane_ids);
    let mut value = json!({
        "layout": node_json(&screen.root, screen.active_pane, &state.resource_indexes.split_ids),
        "panes": pane_ids.iter().map(|pane_id| {
            let surfaces = state
                .panes
                .get(pane_id)
                .map(|pane| pane.tabs.clone())
                .unwrap_or_default();
            json!({ "pane": pane_id, "surfaces": surfaces })
        }).collect::<Vec<_>>(),
    });
    if !screen.viewport_splits.is_empty() {
        value.insert(
            "viewport_splits",
            json!(
                screen
                    .viewport_splits
                    .iter()
                    .map(|(split, width)| json!({"split": split, "width": width}))
                    .collect::<Vec<_>>()
            ),
        );
        if let Some(width) = screen.viewport_base_width {
            value.insert("viewport_base_width", json!(width));
        }
    }
    Ok(value)
}
