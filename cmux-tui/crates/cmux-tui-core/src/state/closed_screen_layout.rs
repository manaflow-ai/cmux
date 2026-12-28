//! Reopen a closed screen in the splits it had (Leo 2026-10-19: "reopening
//! tabs/workspaces doesn't restore their layouts"). A closed screen record
//! carries its split tree (`layout`, pane ids), each pane's tabs and
//! selected tab (`panes`), and its focused and zoomed pane. Reopen rebuilds
//! the tree with ordinary tab moves: a split is made by creating the first
//! tab of its second side in the pane and moving it to that edge of the
//! pane at the recorded share, then each side is built in its own pane. No
//! extra shell is spawned and closed (a close would record history), and
//! every tab is made from its full record. A pane with no tab left (a stash
//! kept them) drops out with its split. A stack comes back as one pane
//! with all its tabs. Records without a layout reopen as before.

use std::sync::Arc;

use anyhow::Context;
use rusqlite::{Connection, OptionalExtension};
use serde_json::{Value, json};

use crate::mux::*;
use crate::{Actor, PaneId, SurfaceId};

/// A closing screen record: its name and tab records (`tabs`, the flat list
/// older readers take), its split tree (`layout`), its active viewport columns
/// (`viewport`, with widths and dock flags when active), each pane's tabs and
/// selected tab (`panes`), and its focused and zoomed pane.
pub(super) fn screen_record(
    connection: &Connection,
    screen_id: &str,
    tabs: Vec<Value>,
    panes: serde_json::Map<String, Value>,
) -> anyhow::Result<Value> {
    let row = connection
        .query_row(
            "SELECT name, layout_json, active_pane_id, zoomed_pane_id, viewport_json
             FROM resource_screens WHERE public_id = ?1",
            [screen_id],
            |row| {
                Ok((
                    row.get::<_, Option<String>>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, Option<String>>(2)?,
                    row.get::<_, Option<String>>(3)?,
                    row.get::<_, String>(4)?,
                ))
            },
        )
        .optional()?;
    let Some((name, layout, active_pane, zoomed_pane, viewport_raw)) = row else {
        return Ok(json!({"name": null, "tabs": tabs}));
    };
    let layout = serde_json::from_str::<Value>(&layout).unwrap_or(Value::Null);
    let mut record = json!({
        "name": name,
        "tabs": tabs,
        "layout": layout,
        "panes": panes,
        "active_pane": active_pane,
        "zoomed_pane": zoomed_pane,
    });
    let viewport = match screen_viewport(connection, screen_id, &viewport_raw)? {
        Some(viewport) => Some(viewport),
        None => lone_dock_viewport(connection, screen_id, &record["layout"])?,
    };
    if let Some(viewport) = viewport {
        record["viewport"] = viewport;
    }
    Ok(record)
}

/// The active viewport columns of closing screen `screen_id`, with any top or
/// bottom band docks from `resource_column_docks` overlaid onto their columns.
/// None when the screen is a plain split tree (no viewport columns).
fn screen_viewport(
    connection: &Connection,
    screen_id: &str,
    raw: &str,
) -> anyhow::Result<Option<Value>> {
    let Ok(mut viewport) = serde_json::from_str::<Value>(raw) else {
        return Ok(None);
    };
    let Some(columns) = viewport.get_mut("columns").and_then(Value::as_array_mut) else {
        return Ok(None);
    };
    if columns.is_empty() {
        return Ok(None);
    }
    let mut statement = connection.prepare(
        "SELECT column_id, edge, mode FROM resource_column_docks
         WHERE screen_id = ?1 ORDER BY rowid",
    )?;
    let docks = statement
        .query_map([screen_id], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?, row.get::<_, String>(2)?))
        })?
        .collect::<Result<Vec<_>, _>>()?;
    for (column_id, edge, mode) in docks {
        if let Some(column) = columns.iter_mut().find(|candidate| {
            candidate.get("id").and_then(Value::as_str) == Some(column_id.as_str())
                && candidate.get("dock").is_none_or(Value::is_null)
        }) {
            column["dock"] = json!({"edge": edge, "mode": mode});
        }
    }
    Ok(Some(viewport))
}

/// The viewport of closing screen `screen_id` whose one column is pinned
/// (`pinned-dock-alone-v1`): the registry keeps that column in
/// `resource_lone_docks`, never in the screen's viewport. None for a screen
/// without one, and for a record an older build left behind (`layout`, the
/// screen's, is no longer the column's).
fn lone_dock_viewport(
    connection: &Connection,
    screen_id: &str,
    layout: &Value,
) -> anyhow::Result<Option<Value>> {
    let raw = connection
        .query_row(
            "SELECT column_json FROM resource_lone_docks WHERE screen_id = ?1",
            [screen_id],
            |row| row.get::<_, String>(0),
        )
        .optional()?;
    let column = raw.and_then(|raw| serde_json::from_str::<Value>(&raw).ok());
    Ok(column
        .filter(|column| column["layout"] == *layout && column["dock"]["pinned"] == true)
        .map(|column| json!({"columns": [column]})))
}

/// One viewport column of a closed screen (`viewport.columns[]`), with its
/// viewport width, optional dock flag, and inner split/leaf shape.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct ColumnShape {
    pub(super) width: f32,
    pub(super) dock: Option<crate::model::ColumnDock>,
    pub(super) shape: Shape,
}

/// The split tree (or viewport columns) of a closed screen, with its tabs
/// (indexes into the screen record's `tabs`).
#[derive(Debug, Clone, PartialEq)]
pub(super) enum Shape {
    Leaf {
        /// The closed pane ids this pane stands for (a stack's every pane).
        panes: Vec<String>,
        tabs: Vec<usize>,
        /// The selected tab's index in `tabs` (kept tabs only).
        active: usize,
    },
    Split {
        edge: TabDropEdge,
        /// The second side's share.
        share: f32,
        first: Box<Shape>,
        second: Box<Shape>,
    },
    /// Viewport columns (`viewport.columns`): restored as viewport columns with
    /// their recorded widths and dock flags instead of the compatibility split
    /// tree projection.
    Columns(Vec<ColumnShape>),
}

impl Shape {
    /// The shape of closed screen record `screen`; None when it has no
    /// layout (an older record) or no tab in it.
    pub(super) fn of(screen: &Value) -> Option<Self> {
        let panes = screen.get("panes").and_then(Value::as_object)?;
        let count = screen.get("tabs").and_then(Value::as_array)?.len();
        let mut shape = Self::columns(screen.get("viewport"), panes, count)
            .or_else(|| Self::node(&screen["layout"], panes, count))?;
        // A tab of a pane the tree does not name joins the first pane.
        let mut placed = vec![false; count];
        shape.each_tab(&mut |tab| {
            if let Some(slot) = placed.get_mut(tab) {
                *slot = true;
            }
        });
        let mut rest =
            (0..count).filter(|tab| !placed.get(*tab).copied().unwrap_or(false)).peekable();
        if rest.peek().is_some()
            && let Self::Leaf { tabs, .. } = shape.first_leaf_mut()
        {
            tabs.extend(rest);
        }
        Some(shape)
    }

    fn columns(
        viewport: Option<&Value>,
        panes: &serde_json::Map<String, Value>,
        count: usize,
    ) -> Option<Self> {
        let raw_columns = viewport?.get("columns")?.as_array()?;
        let mut columns = Vec::with_capacity(raw_columns.len());
        for column in raw_columns {
            let Some(layout) = column.get("layout") else {
                continue;
            };
            let Some(shape) = Self::node(layout, panes, count) else {
                continue;
            };
            let raw_width = column.get("width").and_then(Value::as_f64).unwrap_or(1.0) as f32;
            let width = if raw_width.is_finite() {
                raw_width.clamp(crate::MIN_VIEWPORT_PANE_WIDTH, crate::MAX_VIEWPORT_PANE_WIDTH)
            } else {
                1.0
            };
            let dock = column.get("dock").filter(|value| value.is_object()).and_then(|value| {
                serde_json::from_value::<crate::model::ColumnDock>(value.clone()).ok()
            });
            columns.push(ColumnShape { width, dock, shape });
        }
        match columns.len() {
            0 => None,
            // A pinned column alone is still a column (Home's dock, a full-window helper).
            1 if columns[0].dock.is_some_and(|dock| dock.pinned) => Some(Self::Columns(columns)),
            1 => columns.into_iter().next().map(|column| column.shape),
            _ => Some(Self::Columns(columns)),
        }
    }

    fn node(node: &Value, panes: &serde_json::Map<String, Value>, count: usize) -> Option<Self> {
        let tabs_of = |pane: &str| {
            panes
                .get(pane)
                .and_then(|entry| entry["tabs"].as_array())
                .into_iter()
                .flatten()
                .filter_map(Value::as_u64)
                .filter_map(|tab| usize::try_from(tab).ok())
                .filter(|tab| *tab < count)
                .collect::<Vec<_>>()
        };
        let active_of = |pane: &str| {
            panes
                .get(pane)
                .and_then(|entry| entry["active"].as_u64())
                .and_then(|active| usize::try_from(active).ok())
                .unwrap_or(0)
        };
        match node["kind"].as_str()? {
            "leaf" => {
                let pane = node["pane"].as_str()?;
                let tabs = tabs_of(pane);
                let active = active_of(pane).min(tabs.len().saturating_sub(1));
                (!tabs.is_empty()).then(|| Self::Leaf {
                    panes: vec![pane.to_string()],
                    tabs,
                    active,
                })
            }
            "stack" => {
                let expanded = node["expanded"].as_str();
                let mut ids = Vec::new();
                let mut tabs = Vec::new();
                let mut active = 0;
                for pane in node["panes"].as_array()?.iter().filter_map(Value::as_str) {
                    if Some(pane) == expanded {
                        active = tabs.len() + active_of(pane);
                    }
                    ids.push(pane.to_string());
                    tabs.extend(tabs_of(pane));
                }
                let active = active.min(tabs.len().saturating_sub(1));
                (!tabs.is_empty()).then_some(Self::Leaf { panes: ids, tabs, active })
            }
            "split" => {
                let first = Self::node(&node["first"], panes, count);
                let second = Self::node(&node["second"], panes, count);
                match (first, second) {
                    (Some(first), Some(second)) => {
                        let edge = if node["direction"] == "down" {
                            TabDropEdge::Bottom
                        } else {
                            TabDropEdge::Right
                        };
                        let ratio = node["ratio"].as_f64().unwrap_or(0.5) as f32;
                        Some(Self::Split {
                            edge,
                            share: (1.0 - ratio).clamp(0.05, 0.95),
                            first: Box::new(first),
                            second: Box::new(second),
                        })
                    }
                    (first, second) => first.or(second),
                }
            }
            _ => None,
        }
    }

    fn each_tab(&self, visit: &mut impl FnMut(usize)) {
        match self {
            Self::Leaf { tabs, .. } => tabs.iter().copied().for_each(visit),
            Self::Split { first, second, .. } => {
                first.each_tab(visit);
                second.each_tab(visit);
            }
            Self::Columns(columns) => {
                for column in columns {
                    column.shape.each_tab(visit);
                }
            }
        }
    }

    fn first_leaf_mut(&mut self) -> &mut Self {
        // Decide with a shared borrow whether `self` is its own first leaf, then take the one
        // mutable path: returning `self` from a branch that holds a `columns` borrow (an else
        // or a failed match guard) is E0499 under today's borrow checker (#72029).
        let is_leaf = match self {
            Self::Leaf { .. } => true,
            Self::Columns(columns) => columns.is_empty(),
            Self::Split { .. } => false,
        };
        if is_leaf {
            return self;
        }
        match self {
            Self::Split { first, .. } => first.first_leaf_mut(),
            Self::Columns(columns) => columns[0].shape.first_leaf_mut(),
            Self::Leaf { .. } => self,
        }
    }

    /// The first tab of the first pane.
    fn first_tab(&self) -> Option<usize> {
        match self {
            Self::Leaf { tabs, .. } => tabs.first().copied(),
            Self::Split { first, .. } => first.first_tab(),
            Self::Columns(columns) => columns.first().and_then(|column| column.shape.first_tab()),
        }
    }
}

/// A rebuilt screen: each record's index with the tab made from it, in
/// record order, and the pane to focus.
type Rebuilt = (Vec<(usize, SurfaceId)>, Option<PaneId>);

/// A rebuild in progress: the closed screen's tab records and the tabs
/// made from them so far.
struct Build<'a> {
    actor: &'a Actor,
    tabs: &'a [Value],
    made: Vec<Option<SurfaceId>>,
    /// Each rebuilt pane: (pane, its tabs in order, selected index, the
    /// closed pane ids it stands for).
    leaves: Vec<(PaneId, Vec<usize>, usize, Vec<String>)>,
}

impl Build<'_> {
    /// Merge rebuilt panes that ended up the same pane (a split that failed
    /// built both sides in it) into one strip: earlier tabs first, the
    /// earlier selection.
    fn join_shared_panes(&mut self) {
        let mut joined: Vec<(PaneId, Vec<usize>, usize, Vec<String>)> = Vec::new();
        for (pane, tabs, active, panes) in self.leaves.drain(..) {
            if let Some(entry) = joined.iter_mut().find(|entry| entry.0 == pane) {
                entry.1.extend(tabs);
                entry.3.extend(panes);
            } else {
                joined.push((pane, tabs, active, panes));
            }
        }
        self.leaves = joined;
    }
}

impl Mux {
    /// Rebuild closed screen `screen` as `shape`, starting from its fresh
    /// screen whose only tab is `first` (`reused`: the record `first`
    /// stands for, when it reused one). Answers each record's index with
    /// the tab made from it, in record order, and the pane to focus.
    pub(super) fn rebuild_screen(
        self: &Arc<Self>,
        actor: &Actor,
        first: SurfaceId,
        reused: Option<usize>,
        screen: &Value,
        shape: &Shape,
    ) -> anyhow::Result<Rebuilt> {
        let pane =
            self.with_state(|state| state.pane_of(first)).context("new screen has no pane")?;
        let tabs = screen["tabs"].as_array().map(Vec::as_slice).unwrap_or_default();
        let mut build = Build { actor, tabs, made: vec![None; tabs.len()], leaves: Vec::new() };
        if let Some(reused) = reused {
            build.made[reused] = Some(first);
        }
        self.build_shape(&mut build, shape, pane)?;
        build.join_shared_panes();
        // Every tab in its strip place, then each pane's selected tab.
        for (pane, order, active, _) in &build.leaves {
            for (index, tab) in order.iter().enumerate() {
                let Some(surface) = build.made[*tab] else { continue };
                let placed = self.with_state(|state| {
                    state.panes.get(pane).and_then(|pane| pane.tabs.get(index).copied())
                });
                if placed != Some(surface) {
                    self.move_tab_as(actor, surface, *pane, index);
                }
            }
            if let Some(surface) = order.get(*active).and_then(|tab| build.made[*tab]) {
                let index = self.with_state(|state| {
                    state.panes.get(pane)?.tabs.iter().position(|tab| *tab == surface)
                });
                self.select_tab_as(actor, Some(*pane), index, None);
            }
        }
        let pane_of = |closed: &str| {
            build
                .leaves
                .iter()
                .find(|(_, _, _, panes)| panes.iter().any(|pane| pane == closed))
                .map(|(pane, ..)| *pane)
        };
        if let Some(zoomed) = screen["zoomed_pane"].as_str().and_then(pane_of)
            && let Err(error) = self.zoom_pane_as(actor, Some(zoomed), ZoomMode::On)
        {
            eprintln!("cmux-tui: a reopened screen could not zoom its pane again: {error:#}");
        }
        // The splits were rebuilt with undoable moves; undo must not fold them back.
        // (A lone pinned column has a pane of its own.)
        self.forget_layout_undo(build.leaves.first().map_or(pane, |leaf| leaf.0));
        // A focused pane a stash emptied: focus stays where the last selection left it.
        let focus = screen["active_pane"].as_str().and_then(pane_of);
        if let Some(focus) = focus {
            self.focus_pane_as(actor, focus);
        }
        let made = build
            .made
            .into_iter()
            .enumerate()
            .filter_map(|(tab, surface)| Some((tab, surface?)))
            .collect();
        Ok((made, focus))
    }

    /// Make the tab of record `tab` in `pane`: the reused first tab is moved
    /// there (it already exists), any other is created.
    fn make_tab(
        self: &Arc<Self>,
        build: &mut Build<'_>,
        tab: usize,
        pane: PaneId,
    ) -> anyhow::Result<SurfaceId> {
        if let Some(surface) = build.made[tab] {
            if self.with_state(|state| state.pane_of(surface)) != Some(pane) {
                let end = self.with_state(|state| state.panes.get(&pane).map(|p| p.tabs.len()));
                self.move_tab_as(build.actor, surface, pane, end.unwrap_or(0));
            }
            return Ok(surface);
        }
        let surface = self.reopen_tab_record(build.actor, pane, &build.tabs[tab], false)?;
        build.made[tab] = Some(surface);
        Ok(surface)
    }

    /// The pane of `column`, the screen's one pinned column, made around its
    /// only tab: the daemon pins a screen's only tab where it is
    /// (`pinned-dock-alone-v1`). None when it holds more, or could not be
    /// pinned: its tabs then reopen as a plain pane.
    fn make_lone_dock(
        self: &Arc<Self>,
        build: &mut Build<'_>,
        column: &ColumnShape,
        pane: PaneId,
    ) -> anyhow::Result<Option<PaneId>> {
        let Shape::Leaf { tabs, .. } = &column.shape else { return Ok(None) };
        let [only] = tabs.as_slice() else { return Ok(None) };
        let surface = self.make_tab(build, *only, pane)?;
        let (width, dock) = (Some(column.width), column.dock);
        match self.move_tab_to_column_as(build.actor, surface, pane, None, width, dock, false, None)
        {
            Ok(outcome) => Ok(Some(outcome.pane)),
            Err(error) => {
                eprintln!("cmux-tui: a reopened screen could not pin its column: {error:#}");
                Ok(None)
            }
        }
    }

    /// Build `shape` in `pane`, which covers exactly the area of `shape`.
    fn build_shape(
        self: &Arc<Self>,
        build: &mut Build<'_>,
        shape: &Shape,
        pane: PaneId,
    ) -> anyhow::Result<()> {
        match shape {
            Shape::Leaf { panes, tabs, active } => {
                for tab in tabs {
                    self.make_tab(build, *tab, pane)?;
                }
                build.leaves.push((pane, tabs.clone(), *active, panes.clone()));
                Ok(())
            }
            Shape::Split { edge, share, first, second } => {
                let Some(moved) = second.first_tab() else {
                    return self.build_shape(build, first, pane);
                };
                // A split moves a tab out, so the pane must keep another:
                // when its only tab is the reused one that moves, the first
                // side's first tab is made before.
                let alone = self.with_state(|state| {
                    let tabs = &state.panes.get(&pane)?.tabs;
                    Some(
                        tabs.len() == 1
                            && tabs.first().copied() == build.made.get(moved).copied().flatten(),
                    )
                });
                if alone == Some(true)
                    && let Some(anchor) = first.first_tab()
                {
                    self.make_tab(build, anchor, pane)?;
                }
                let surface = self.make_tab(build, moved, pane)?;
                match self.move_tab_to_split_as(
                    build.actor,
                    surface,
                    pane,
                    *edge,
                    Some(*share),
                    false,
                    None,
                ) {
                    Ok(outcome) => {
                        self.build_shape(build, first, pane)?;
                        self.build_shape(build, second, outcome.pane)
                    }
                    // The tabs stay in this pane rather than not reopening.
                    // Both sides join this pane as one strip, first side first.
                    Err(error) => {
                        eprintln!("cmux-tui: a reopened screen could not split again: {error:#}");
                        self.build_shape(build, first, pane)?;
                        self.build_shape(build, second, pane)
                    }
                }
            }
            Shape::Columns(columns) if columns.len() == 1 => {
                let pane = self.make_lone_dock(build, &columns[0], pane)?.unwrap_or(pane);
                self.build_shape(build, &columns[0].shape, pane)
            }
            Shape::Columns(columns) => {
                let Some((first_col, rest_cols)) = columns.split_first() else {
                    return Ok(());
                };
                let mut col_panes: Vec<(PaneId, &ColumnShape)> = Vec::with_capacity(columns.len());
                col_panes.push((pane, first_col));
                for col in rest_cols {
                    let Some(moved) = col.shape.first_tab() else {
                        continue;
                    };
                    // Moving a tab into a new column leaves `pane` with at least one
                    // tab: when its only tab is the reused tab about to move, make
                    // the first column's first tab in `pane` before moving.
                    let alone = self.with_state(|state| {
                        let tabs = &state.panes.get(&pane)?.tabs;
                        Some(
                            tabs.len() == 1
                                && tabs.first().copied()
                                    == build.made.get(moved).copied().flatten(),
                        )
                    });
                    if alone == Some(true)
                        && let Some(anchor) = first_col.shape.first_tab()
                    {
                        self.make_tab(build, anchor, pane)?;
                    }
                    let surface = self.make_tab(build, moved, pane)?;
                    match self.move_tab_to_column_as(
                        build.actor,
                        surface,
                        pane,
                        None,
                        Some(col.width),
                        None,
                        false,
                        None,
                    ) {
                        Ok(outcome) => {
                            col_panes.push((outcome.pane, col));
                        }
                        Err(error) => {
                            eprintln!(
                                "cmux-tui: a reopened screen could not recreate a viewport column: {error:#}"
                            );
                            col_panes.push((pane, col));
                        }
                    }
                }
                // Restore the first column's width (it starts at 1.0 when the second
                // column converts the screen into viewport columns).
                if col_panes.iter().any(|(col_pane, _)| *col_pane != pane) {
                    self.set_viewport_pane_width_as(build.actor, pane, first_col.width);
                }
                // Build each column's inner splits and tabs before applying dock flags
                // so pinned/permanent dock rules never block populating panes.
                for (col_pane, col) in &col_panes {
                    self.build_shape(build, &col.shape, *col_pane)?;
                }
                // Restore each docked column (e.g. a left-docked `agent_chat` column).
                for (col_pane, col) in &col_panes {
                    if let Some(dock) = col.dock
                        && let Err(error) =
                            self.set_column_dock_as(build.actor, *col_pane, Some(dock), None)
                    {
                        eprintln!(
                            "cmux-tui: a reopened screen could not restore a column dock: {error:#}"
                        );
                    }
                }
                Ok(())
            }
        }
    }
}
