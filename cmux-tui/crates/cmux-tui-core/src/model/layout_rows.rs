pub(crate) use cmux_tui_runtime::layout_rows::*;

use super::{LayoutColumn, Node, Screen};
use crate::{PaneId, SplitId};

impl Screen {
    /// `new-row`: a row of `row.height` holding `pane` below the row of
    /// `target`. On a split screen the tree first becomes the only row of
    /// one column `base_column`.
    pub(crate) fn insert_layout_row_below(
        &mut self,
        target: PaneId,
        base_column: SplitId,
        base_row: SplitId,
        row: LayoutRow,
        pane: PaneId,
    ) -> bool {
        if self.layout_columns.is_empty() {
            if !self.root.contains(target) {
                return false;
            }
            let root = std::mem::replace(&mut self.root, Node::Leaf(0));
            self.layout_columns.push(LayoutColumn::new(base_column, 1.0, root, None));
            self.creation_order_auto_layout = None;
        }
        let inserted = self
            .layout_column_for_pane_mut(target)
            .is_some_and(|column| column.insert_row_below(target, base_row, row, Node::Leaf(pane)));
        self.sync_layout_column_projection();
        inserted
    }

    /// A screen in columns mode with one column, which then has 2+ rows.
    pub(crate) fn has_lone_row_column(&self) -> bool {
        self.layout_columns.len() == 1 && self.layout_columns[0].rows.len() >= 2
    }
}
