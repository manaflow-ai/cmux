//! `rows-v1` commands (plans/cmux-next/rows.md): `new-row` opens a row
//! below a pane's row, `set-row-heights` resizes every row of a column. The
//! read shape is `Screen.columns[].rows` (screen_json.rs).

use super::*;
use cmux_tui_core::panic_free::JsonFields;

/// `new-row`: one new terminal in a new pane, in a new row of
/// `height_permille` below the row of `pane`.
#[derive(Deserialize)]
pub(super) struct NewRowParams {
    pane: PaneId,
    height_permille: u64,
    #[serde(default)]
    cols: Option<u16>,
    #[serde(default)]
    rows: Option<u16>,
    #[serde(default)]
    cwd: Option<String>,
    #[serde(default)]
    env: Option<BTreeMap<String, String>>,
    #[serde(default)]
    keep: bool,
    #[serde(default)]
    terminal_id: Option<String>,
    #[serde(default)]
    shell_args: Option<Vec<String>>,
    /// Echoed in the result and in the `screen-changed` delta.
    #[serde(default)]
    transaction: Option<String>,
    /// `row-client-keys-v1`: caller-minted id of the new pane.
    #[serde(default)]
    pane_id: Option<String>,
    /// `row-client-keys-v1`: caller-minted id of the new pane's tab.
    #[serde(default)]
    tab_id: Option<String>,
}

/// `new-row` takes client-minted `pane_id` and `tab_id`, as `split` does
/// (`split-client-keys-v1`): the app shows the row before the reply.
pub(super) const ROW_CLIENT_KEYS_CAPABILITY: &str = "row-client-keys-v1";

pub(super) fn new_row(mux: &Arc<Mux>, client: u64, params: NewRowParams) -> anyhow::Result<Value> {
    let NewRowParams {
        pane,
        height_permille,
        cols,
        rows,
        cwd,
        env,
        keep,
        terminal_id,
        shell_args,
        transaction,
        pane_id,
        tab_id,
    } = params;
    validate_client_transaction(transaction.as_deref())?;
    let mut spawn = placement_spawn_options(
        cwd,
        env.as_ref(),
        terminal_id,
        shell_args,
        frontend_shell(mux, client),
    )?;
    split_kind::PaneClientIds { pane_id, tab_id }.apply(&mut spawn)?;
    let size = optional_surface_size(cols, rows);
    let surface = mux.new_row_with_options_as(
        &origin_gate::connection_actor(mux, client),
        pane,
        height_permille,
        spawn,
        size,
        transaction.clone(),
    )?;
    let mut result = placed_terminal_result(mux, &surface, keep)?;
    let pane = mux.with_state(|state| state.pane_of(surface.id));
    result.insert("pane", json!(pane));
    if let Some(pane_id) = mux.with_state(|state| {
        pane.and_then(|pane| state.panes.get(&pane)).map(|pane| pane.public_id.to_string())
    }) {
        result.insert("pane_id", json!(pane_id));
    }
    if let Some(identity) = surface.resource_identity() {
        result.insert("tab_id", json!(identity.tab_id.to_string()));
    }
    if let Some(transaction) = transaction {
        result.insert("transaction", json!(transaction));
    }
    Ok(result)
}

#[derive(Deserialize)]
pub(super) struct RowHeight {
    row: SplitId,
    height: u64,
}

/// `set-row-heights`: every row of `column` at once.
#[derive(Deserialize)]
pub(super) struct SetRowHeightsParams {
    column: SplitId,
    heights: Vec<RowHeight>,
    #[serde(default)]
    fit: bool,
    #[serde(default)]
    transaction: Option<u64>,
    #[serde(default)]
    expected_layout_revision: Option<u64>,
}

pub(super) fn set_row_heights(
    mux: &Arc<Mux>,
    client: u64,
    params: SetRowHeightsParams,
) -> anyhow::Result<Value> {
    let SetRowHeightsParams { column, heights, fit, transaction, expected_layout_revision } =
        params;
    let heights = heights.iter().map(|entry| (entry.row, entry.height)).collect::<Vec<_>>();
    let scoped = transaction.map(|transaction| (client, transaction));
    let actor = origin_gate::connection_actor(mux, client);
    let outcome = mux.set_row_heights_fenced_as(
        &actor,
        column,
        &heights,
        fit,
        scoped,
        expected_layout_revision,
    )?;
    let mut data =
        json!({"screen": outcome.screen, "column": outcome.column, "changed": outcome.changed});
    if let Some(transaction) = transaction {
        data.insert("transaction", json!(transaction));
    }
    Ok(data)
}

/// `set-viewport-pane-width` result: the width of the column of `pane` after
/// the commit. A lone column of rows always reports 1.0
/// (`project_layout_columns`), whatever width was asked for.
pub(super) fn viewport_width_result(mux: &Arc<Mux>, pane: PaneId) -> anyhow::Result<Value> {
    let width = mux.with_state(|state| {
        let (workspace, screen) = state.screen_of(pane)?;
        let screen = state.workspaces.get(workspace)?.screens.get(screen)?;
        let column = screen.layout_columns.iter().find(|column| column.root.contains(pane))?;
        Some(column.width)
    });
    let width = width.with_context(|| format!("pane {pane} left its viewport column"))?;
    Ok(json!({ "width": width }))
}

/// `error_code` of a rejected row command.
pub(super) fn error_code(error: &anyhow::Error) -> Option<String> {
    error.downcast_ref::<cmux_tui_core::mux::RowsError>().and_then(|error| error.code()).map(str::to_string)
}
