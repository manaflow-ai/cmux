pub use cmux_tui_runtime::layout_columns::*;

use super::{Node, Screen};
use crate::{PaneId, SplitId};

impl Screen {
    pub(crate) fn layout_columns_active(&self) -> bool {
        !self.layout_columns.is_empty()
    }

    pub(crate) fn layout_column_for_pane_mut(&mut self, pane: PaneId) -> Option<&mut LayoutColumn> {
        self.layout_columns.iter_mut().find(|column| column.root.contains(pane))
    }

    /// Inserts `column` after the column of `target`. A split screen first
    /// becomes the column `base_id`; a lone column with rows keeps its id
    /// (the store revives its parked split identity, screen_rows.rs).
    pub(crate) fn insert_layout_column_after(
        &mut self,
        target: PaneId,
        base_id: SplitId,
        column: LayoutColumn,
    ) -> bool {
        self.insert_layout_column_beside(target, base_id, column, false)
    }

    /// Inserts `column` beside the column of `target`: before it when
    /// `before` (`new-pane-right {side: "left"}`, `column-left-v1`), else
    /// after it. A split screen first becomes the column `base_id`.
    pub(crate) fn insert_layout_column_beside(
        &mut self,
        target: PaneId,
        base_id: SplitId,
        column: LayoutColumn,
        before: bool,
    ) -> bool {
        if self.layout_columns.is_empty() {
            if !self.root.contains(target) {
                return false;
            }
            let root = std::mem::replace(&mut self.root, Node::Leaf(0));
            let width = self.viewport_base_width.unwrap_or(1.0);
            let auto_layout = self.creation_order_auto_layout.take();
            self.layout_columns.push(LayoutColumn::new(base_id, width, root, auto_layout));
        }
        let Some(index) =
            self.layout_columns.iter().position(|candidate| candidate.root.contains(target))
        else {
            return false;
        };
        let mut column = column;
        if is_lone_pinned(&self.layout_columns)
            && let Some(dock) = self.layout_columns.first_mut()
        {
            even_lone_dock_split(dock, &mut column);
        }
        self.layout_columns.insert(if before { index } else { index + 1 }, column);
        self.sync_layout_column_projection();
        true
    }

    /// Re-derives `root`, `viewport_splits`, `viewport_base_width` and the
    /// auto layout from the columns ([`project_layout_columns`]). A screen
    /// left with one column without rows collapses back to its split tree.
    pub(crate) fn sync_layout_column_projection(&mut self) {
        match project_layout_columns(&mut self.layout_columns) {
            ColumnProjection::Unchanged => {
                self.viewport_splits.clear();
                self.viewport_base_width = None;
            }
            ColumnProjection::Tree { root, creation_order_auto_layout } => {
                self.root = root;
                self.creation_order_auto_layout = creation_order_auto_layout;
                self.viewport_splits.clear();
                self.viewport_base_width = None;
            }
            ColumnProjection::Columns { root, viewport_splits, base_width } => {
                self.root = root;
                self.viewport_splits = viewport_splits;
                self.viewport_base_width = Some(base_width);
                self.creation_order_auto_layout = None;
                debug_assert!(self.layout_column_projection_is_consistent());
            }
        }
    }

    pub(crate) fn collapse_single_layout_column(&mut self) {
        self.sync_layout_column_projection();
    }

    pub(crate) fn layout_column_projection_is_consistent(&self) -> bool {
        if self.layout_columns.is_empty() {
            return self.viewport_splits.is_empty() && self.viewport_base_width.is_none();
        }
        if (self.layout_columns.len() < 2
            && !self.has_lone_row_column()
            && !is_lone_pinned(&self.layout_columns))
            || self.creation_order_auto_layout.is_some()
            || self.viewport_base_width != self.layout_columns.first().map(|column| column.width)
            || self.viewport_splits.len() + 1 != self.layout_columns.len()
        {
            return false;
        }

        let projected_panes = self.root.pane_ids_vec();
        let column_panes = self
            .layout_columns
            .iter()
            .flat_map(|column| column.root.pane_ids_vec())
            .collect::<Vec<_>>();
        if projected_panes != column_panes {
            return false;
        }

        self.layout_columns.iter().enumerate().all(|(index, column)| {
            let expected_owner =
                if index == 0 { ViewportColumn::Base } else { ViewportColumn::Split(column.id) };
            (index == 0 || self.viewport_splits.get(&column.id).copied() == Some(column.width))
                && column.root.pane_ids_vec().into_iter().all(|pane| {
                    self.root.viewport_column_owner(pane, &self.viewport_splits)
                        == Some(expected_owner)
                })
        })
    }
}
