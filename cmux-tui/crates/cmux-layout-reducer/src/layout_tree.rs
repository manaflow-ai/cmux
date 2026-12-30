//! An incremental split tree that a screen keeps between frames (cmuxterm-hq RFD 0199, area 4, "Pane
//! resize and split lag").
//!
//! The Swift app holds a screen's split tree as a value (`SplitNode`) and, on every divider-drag tick,
//! rebuilds it (`settingRatio`), walks it twice (`SplitGeometry.layout`: minimums, then frames) and
//! places every pane: O(N) per tick for N panes. [`LayoutTree`] keeps the tree in an arena with
//!
//! - a split id -> node map and a pane id -> leaf map, and a parent link per node;
//! - per node, the cached minimum size of its subtree, its last rect (and a split's last divider);
//! - a dirty bit per node.
//!
//! so each change touches only what it moves:
//!
//! - [`LayoutTree::set_ratio`] (a drag tick): one map lookup, the path to the root marked dirty, the
//!   split's subtree laid out: O(depth + k) visits for k panes under the split, and only the panes whose
//!   rect changed are handed back.
//! - [`LayoutTree::resize`] (a window or viewport resize): no minimum pass at all (a resize can't change
//!   a minimum); subtrees whose rect did not change are skipped.
//! - [`LayoutTree::split_pane`] and [`LayoutTree::remove_pane`] (structural): minimums are recomputed
//!   along the path to the root only.
//!
//! Every frame is the one `SplitGeometry.layout` gives for the same tree, bit for bit (the oracle in
//! `layout_tree_tests.rs` checks it over random trees, ratios and edits). The [`Ops`] counter makes the
//! bound a test, the way ghostty-vt's `HISTORY_GRID_LOOKUPS` counts lookups.

use crate::geometry::divider_band::DividerBand;
use crate::geometry::{Rect, Size, SplitAxis, ceil_to_pixel, floor_to_pixel, round_to_pixel};
use crate::scroll::{swift_max, swift_min};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;

/// A split tree as the wire and the app's `SplitNode` hold it: `{"pane": id}` or
/// `{"split": id, "axis", "ratio", "a", "b"}`. `ratio` is the fraction of the space minus the divider
/// that `a` (leading or top) gets.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum TreeNode {
    Leaf { pane: String },
    Split { split: String, axis: SplitAxis, ratio: f64, a: Box<TreeNode>, b: Box<TreeNode> },
}

/// The `LayoutStyle` values split geometry reads.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TreeStyle {
    /// `minimumPaneSize`.
    pub minimum_pane: Size,
    /// `dividerThickness`.
    pub divider_thickness: f64,
    /// `effectiveDividerHitThickness`.
    pub divider_hit_thickness: f64,
    /// Device pixels per point.
    pub scale: f64,
}

impl Default for TreeStyle {
    fn default() -> Self {
        Self {
            minimum_pane: Size { width: 120., height: 80. },
            divider_thickness: 1.,
            divider_hit_thickness: 7.,
            scale: 2.,
        }
    }
}

/// A divider (Swift `DividerGeometry`): the visible line, the drag area, the rect the split divides,
/// and the extent along the axis each child needs so its panes keep the minimum.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Divider {
    pub id: String,
    pub axis: SplitAxis,
    pub frame: Rect,
    pub hit_frame: Rect,
    pub container: Rect,
    pub minimum_a: f64,
    pub minimum_b: f64,
}

impl Divider {
    /// Every field, in order; the tree and the test baseline both build dividers through this.
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        id: String,
        axis: SplitAxis,
        frame: Rect,
        hit_frame: Rect,
        container: Rect,
        minimum_a: f64,
        minimum_b: f64,
    ) -> Self {
        Self { id, axis, frame, hit_frame, container, minimum_a, minimum_b }
    }
}

/// What one change moved: the panes whose rect changed (with the new rect), the dividers whose geometry
/// changed, and what a structural change removed. A pane not listed keeps its frame and its shape.
#[derive(Clone, Debug, Default, PartialEq, Serialize)]
pub struct Changes {
    pub panes: Vec<(String, Rect)>,
    pub dividers: Vec<Divider>,
    pub removed_panes: Vec<String>,
    pub removed_dividers: Vec<String>,
}

/// Work done by the last operation.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
pub struct Ops {
    /// Nodes whose frames were computed.
    pub visits: u64,
    /// Nodes whose cached minimum was recomputed.
    pub minimum_updates: u64,
    /// Panes handed back with a new rect (each is one `place` on the app side).
    pub frame_applies: u64,
}

/// Why an operation did nothing.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub enum TreeError {
    UnknownSplit(String),
    UnknownPane(String),
    DuplicatePane(String),
}

#[derive(Clone, Debug)]
enum Kind {
    Leaf { pane: String },
    Split { id: String, axis: SplitAxis, ratio: f64, a: usize, b: usize },
}

#[derive(Clone, Debug)]
struct Node {
    parent: Option<usize>,
    kind: Kind,
    minimum: Size,
    /// The rect last laid out; `None` before the first layout.
    rect: Option<Rect>,
    divider: Option<Divider>,
    dirty: bool,
}

/// The tree's nodes, addressed by the index [`LayoutTree::alloc`] handed out. An index lives in a
/// parent link, a child link, `splits` or `panes` only while its node is live, so indexing is the
/// arena's invariant, not input: the one place that indexes is here.
#[derive(Clone, Debug)]
struct Arena(Vec<Node>);

impl std::ops::Index<usize> for Arena {
    type Output = Node;
    #[allow(
        clippy::indexing_slicing,
        reason = "an arena index comes only from alloc and stays live while any link names it; a stale one is a bug in this module, not input"
    )]
    fn index(&self, index: usize) -> &Node {
        &self.0[index]
    }
}

impl std::ops::IndexMut<usize> for Arena {
    #[allow(
        clippy::indexing_slicing,
        reason = "an arena index comes only from alloc and stays live while any link names it; a stale one is a bug in this module, not input"
    )]
    fn index_mut(&mut self, index: usize) -> &mut Node {
        &mut self.0[index]
    }
}

/// The incremental split tree of one screen.
#[derive(Clone, Debug)]
pub struct LayoutTree {
    nodes: Arena,
    free: Vec<usize>,
    root: Option<usize>,
    /// A split id can repeat in one tree (`split@<firstPane>` from a daemon without split ids); a ratio
    /// set reaches each outermost node with that id and not one nested under another, as
    /// `settingRatio` does.
    splits: HashMap<String, Vec<usize>>,
    panes: HashMap<String, usize>,
    style: TreeStyle,
    viewport: Rect,
    generation: u64,
    ops: Ops,
}

impl LayoutTree {
    /// The tree for `root` laid out in `viewport`: O(N), every pane in the changes.
    pub fn new(
        root: Option<&TreeNode>,
        viewport: Rect,
        style: TreeStyle,
    ) -> Result<(Self, Changes), TreeError> {
        let mut tree = Self {
            nodes: Arena(Vec::new()),
            free: Vec::new(),
            root: None,
            splits: HashMap::new(),
            panes: HashMap::new(),
            style,
            viewport,
            generation: 0,
            ops: Ops::default(),
        };
        if let Some(root) = root {
            let index = tree.insert(root, None)?;
            tree.root = Some(index);
        }
        let mut changes = Changes::default();
        tree.flush(&mut changes);
        Ok((tree, changes))
    }

    /// Work done by the last operation.
    pub fn last_ops(&self) -> Ops {
        self.ops
    }

    /// Bumped by every change that can move a frame: the app compares this, not the whole tree.
    pub fn generation(&self) -> u64 {
        self.generation
    }

    pub fn viewport(&self) -> Rect {
        self.viewport
    }

    pub fn pane_count(&self) -> usize {
        self.panes.len()
    }

    /// A pane's last rect: one map lookup.
    pub fn pane_rect(&self, pane: &str) -> Option<Rect> {
        self.panes.get(pane).and_then(|&index| self.nodes[index].rect)
    }

    /// A split's ratio: one map lookup (Swift `ratio(of:)` is a DFS).
    pub fn ratio(&self, split: &str) -> Option<f64> {
        let &index = self.outermost(split).first()?;
        match self.nodes[index].kind {
            Kind::Split { ratio, .. } => Some(ratio),
            Kind::Leaf { .. } => None,
        }
    }

    /// A split's last divider.
    pub fn divider(&self, split: &str) -> Option<&Divider> {
        let &index = self.outermost(split).first()?;
        self.nodes[index].divider.as_ref()
    }

    /// Nodes from `pane`'s leaf up to the root, the leaf included.
    pub fn depth_of_pane(&self, pane: &str) -> Option<usize> {
        let mut index = *self.panes.get(pane)?;
        let mut depth: usize = 1;
        while let Some(parent) = self.nodes[index].parent {
            depth = depth.saturating_add(1);
            index = parent;
        }
        Some(depth)
    }

    /// Panes under `split`, in visual order.
    pub fn panes_under(&self, split: &str) -> Vec<String> {
        let mut out = Vec::new();
        if let Some(&index) = self.outermost(split).first() {
            self.collect_panes(index, &mut out);
        }
        out
    }

    /// The value tree, for the wire and persistence: O(N), never on a drag tick.
    pub fn to_tree(&self) -> Option<TreeNode> {
        self.root.map(|root| self.export(root))
    }

    /// A divider drag tick: `split`'s ratio set to `ratio`, only its subtree laid out again.
    pub fn set_ratio(&mut self, split: &str, ratio: f64) -> Result<Changes, TreeError> {
        self.ops = Ops::default();
        let Some(nodes) = self.splits.get(split) else {
            return Err(TreeError::UnknownSplit(split.to_owned()));
        };
        let mut moved = false;
        if let &[index] = nodes.as_slice() {
            if let Kind::Split { ratio: old, .. } = &mut self.nodes[index].kind
                && old.to_bits() != ratio.to_bits()
            {
                *old = ratio;
                moved = true;
                self.mark_path_dirty(index);
            }
        } else {
            let targets = self.outermost(split);
            for index in targets {
                if let Kind::Split { ratio: old, .. } = &mut self.nodes[index].kind
                    && old.to_bits() != ratio.to_bits()
                {
                    *old = ratio;
                    moved = true;
                    self.mark_path_dirty(index);
                }
            }
        }
        let mut changes = Changes::default();
        if moved {
            self.generation = self.generation.saturating_add(1);
            self.flush(&mut changes);
        }
        Ok(changes)
    }

    /// A window or viewport resize: the cached minimums are kept, and a subtree whose rect is unchanged
    /// is skipped.
    pub fn resize(&mut self, viewport: Rect) -> Changes {
        self.ops = Ops::default();
        let mut changes = Changes::default();
        if viewport != self.viewport {
            self.viewport = viewport;
            self.generation = self.generation.saturating_add(1);
            self.flush(&mut changes);
        }
        changes
    }

    /// Splits `pane`: its leaf becomes split `split` holding `pane` and `new_pane` (`new_pane` second
    /// unless `new_first`). Minimums are recomputed along the path to the root only.
    pub fn split_pane(
        &mut self,
        pane: &str,
        split: &str,
        axis: SplitAxis,
        ratio: f64,
        new_pane: &str,
        new_first: bool,
    ) -> Result<Changes, TreeError> {
        self.ops = Ops::default();
        let &leaf = self.panes.get(pane).ok_or_else(|| TreeError::UnknownPane(pane.to_owned()))?;
        if self.panes.contains_key(new_pane) {
            return Err(TreeError::DuplicatePane(new_pane.to_owned()));
        }
        let parent = self.nodes[leaf].parent;
        let added = self.alloc(Node {
            parent: None,
            kind: Kind::Leaf { pane: new_pane.to_owned() },
            minimum: self.style.minimum_pane,
            rect: None,
            divider: None,
            dirty: true,
        });
        self.panes.insert(new_pane.to_owned(), added);
        let (a, b) = if new_first { (added, leaf) } else { (leaf, added) };
        let node = self.alloc(Node {
            parent,
            kind: Kind::Split { id: split.to_owned(), axis, ratio, a, b },
            minimum: Size::default(),
            rect: None,
            divider: None,
            dirty: true,
        });
        self.splits.entry(split.to_owned()).or_default().push(node);
        self.nodes[leaf].parent = Some(node);
        self.nodes[added].parent = Some(node);
        self.replace_child(parent, leaf, node);
        self.refresh_minimums_from(node);
        self.mark_path_dirty(node);
        self.generation = self.generation.saturating_add(1);
        let mut changes = Changes::default();
        self.flush(&mut changes);
        Ok(changes)
    }

    /// Closes `pane`: its sibling takes the parent's place. Minimums are recomputed along the path to
    /// the root only.
    pub fn remove_pane(&mut self, pane: &str) -> Result<Changes, TreeError> {
        self.ops = Ops::default();
        let leaf =
            self.panes.remove(pane).ok_or_else(|| TreeError::UnknownPane(pane.to_owned()))?;
        let mut changes = Changes { removed_panes: vec![pane.to_owned()], ..Changes::default() };
        self.generation = self.generation.saturating_add(1);
        match self.nodes[leaf].parent {
            None => {
                self.root = None;
                self.free.push(leaf);
            }
            Some(parent) => {
                let Kind::Split { id, a, b, .. } = self.nodes[parent].kind.clone() else {
                    return Ok(changes);
                };
                let sibling = if a == leaf { b } else { a };
                let grandparent = self.nodes[parent].parent;
                self.nodes[sibling].parent = grandparent;
                self.replace_child(grandparent, parent, sibling);
                if let Some(nodes) = self.splits.get_mut(&id) {
                    nodes.retain(|&node| node != parent);
                    if nodes.is_empty() {
                        self.splits.remove(&id);
                    }
                }
                changes.removed_dividers.push(id);
                self.free.push(leaf);
                self.free.push(parent);
                if let Some(grandparent) = grandparent {
                    self.refresh_minimums_from(grandparent);
                }
                // The sibling's rect grows into the freed space: lay it out again.
                self.mark_path_dirty(sibling);
                self.flush(&mut changes);
            }
        }
        Ok(changes)
    }

    /// The nodes with id `split` that no node with the same id holds: one entry unless the id repeats.
    fn outermost(&self, split: &str) -> Vec<usize> {
        let Some(nodes) = self.splits.get(split) else { return Vec::new() };
        if nodes.len() == 1 {
            return nodes.clone();
        }
        nodes
            .iter()
            .copied()
            .filter(|&node| {
                let mut at = self.nodes[node].parent;
                while let Some(index) = at {
                    if matches!(&self.nodes[index].kind, Kind::Split { id, .. } if id == split) {
                        return false;
                    }
                    at = self.nodes[index].parent;
                }
                true
            })
            .collect()
    }

    // MARK: arena

    fn alloc(&mut self, node: Node) -> usize {
        if let Some(index) = self.free.pop() {
            self.nodes[index] = node;
            index
        } else {
            self.nodes.0.push(node);
            self.nodes.0.len().saturating_sub(1)
        }
    }

    fn insert(&mut self, value: &TreeNode, parent: Option<usize>) -> Result<usize, TreeError> {
        match value {
            TreeNode::Leaf { pane } => {
                if self.panes.contains_key(pane) {
                    return Err(TreeError::DuplicatePane(pane.clone()));
                }
                let index = self.alloc(Node {
                    parent,
                    kind: Kind::Leaf { pane: pane.clone() },
                    minimum: self.style.minimum_pane,
                    rect: None,
                    divider: None,
                    dirty: true,
                });
                self.panes.insert(pane.clone(), index);
                self.ops.minimum_updates = self.ops.minimum_updates.saturating_add(1);
                Ok(index)
            }
            TreeNode::Split { split, axis, ratio, a, b } => {
                let index = self.alloc(Node {
                    parent,
                    kind: Kind::Leaf { pane: String::new() },
                    minimum: Size::default(),
                    rect: None,
                    divider: None,
                    dirty: true,
                });
                let a = self.insert(a, Some(index))?;
                let b = self.insert(b, Some(index))?;
                self.nodes[index].kind =
                    Kind::Split { id: split.clone(), axis: *axis, ratio: *ratio, a, b };
                self.nodes[index].minimum = combine(
                    self.nodes[a].minimum,
                    self.nodes[b].minimum,
                    *axis,
                    self.style.divider_thickness,
                );
                self.ops.minimum_updates = self.ops.minimum_updates.saturating_add(1);
                self.splits.entry(split.clone()).or_default().push(index);
                Ok(index)
            }
        }
    }

    fn replace_child(&mut self, parent: Option<usize>, old: usize, new: usize) {
        match parent {
            None => self.root = Some(new),
            Some(parent) => {
                if let Kind::Split { a, b, .. } = &mut self.nodes[parent].kind {
                    if *a == old {
                        *a = new;
                    } else if *b == old {
                        *b = new;
                    }
                }
            }
        }
    }

    /// Recomputes minimums from `index` up, stopping where a minimum comes out unchanged.
    fn refresh_minimums_from(&mut self, mut index: usize) {
        loop {
            self.ops.minimum_updates = self.ops.minimum_updates.saturating_add(1);
            let minimum = match self.nodes[index].kind {
                Kind::Leaf { .. } => self.style.minimum_pane,
                Kind::Split { axis, a, b, .. } => combine(
                    self.nodes[a].minimum,
                    self.nodes[b].minimum,
                    axis,
                    self.style.divider_thickness,
                ),
            };
            let unchanged = minimum == self.nodes[index].minimum;
            self.nodes[index].minimum = minimum;
            // A changed minimum can move the parent's divider: the parent is laid out again.
            self.nodes[index].dirty = true;
            match self.nodes[index].parent {
                Some(parent) if !unchanged => index = parent,
                Some(parent) => {
                    self.nodes[parent].dirty = true;
                    return;
                }
                None => return,
            }
        }
    }

    fn mark_path_dirty(&mut self, mut index: usize) {
        loop {
            self.nodes[index].dirty = true;
            match self.nodes[index].parent {
                Some(parent) => index = parent,
                None => return,
            }
        }
    }

    // MARK: layout

    fn flush(&mut self, changes: &mut Changes) {
        if let Some(root) = self.root {
            let viewport = self.viewport;
            self.layout(root, viewport, changes);
        }
        self.ops.frame_applies = changes.panes.len() as u64;
    }

    /// `SplitGeometry.layout` for one node, descending only into children that are dirty or whose rect
    /// changed.
    fn layout(&mut self, index: usize, rect: Rect, changes: &mut Changes) {
        self.ops.visits = self.ops.visits.saturating_add(1);
        let previous = self.nodes[index].rect;
        self.nodes[index].rect = Some(rect);
        self.nodes[index].dirty = false;
        let (axis, ratio, a, b) = match &self.nodes[index].kind {
            Kind::Leaf { pane } => {
                if previous != Some(rect) {
                    changes.panes.push((pane.clone(), rect));
                }
                return;
            }
            Kind::Split { axis, ratio, a, b, .. } => (*axis, *ratio, *a, *b),
        };
        let style = self.style;
        let t = style.divider_thickness;
        let extent = if axis == SplitAxis::Horizontal { rect.width() } else { rect.height() };
        let available = swift_max(0., extent - t);
        let minimum_a = extent_along(self.nodes[a].minimum, axis);
        let minimum_b = extent_along(self.nodes[b].minimum, axis);
        let a_extent = first_extent(ratio, available, minimum_a, minimum_b, style.scale);
        let (a_rect, line, b_rect) = match axis {
            SplitAxis::Horizontal => {
                let a_rect = Rect::new(rect.min_x(), rect.min_y(), a_extent, rect.height());
                let line = Rect::new(rect.min_x() + a_extent, rect.min_y(), t, rect.height());
                let b_rect = Rect::new(
                    line.max_x(),
                    rect.min_y(),
                    swift_max(0., rect.max_x() - line.max_x()),
                    rect.height(),
                );
                (a_rect, line, b_rect)
            }
            SplitAxis::Vertical => {
                let a_rect = Rect::new(rect.min_x(), rect.min_y(), rect.width(), a_extent);
                let line = Rect::new(rect.min_x(), rect.min_y() + a_extent, rect.width(), t);
                let b_rect = Rect::new(
                    rect.min_x(),
                    line.max_y(),
                    rect.width(),
                    swift_max(0., rect.max_y() - line.max_y()),
                );
                (a_rect, line, b_rect)
            }
        };
        let horizontal = axis == SplitAxis::Horizontal;
        let hit = DividerBand::new(
            axis,
            if horizontal { line.mid_x() } else { line.mid_y() },
            t,
            style.divider_hit_thickness,
            if horizontal { rect.min_y() } else { rect.min_x() },
            if horizontal { rect.height() } else { rect.width() },
            style.scale,
        )
        .hit;
        let unchanged = self.nodes[index].divider.as_ref().is_some_and(|prev| {
            prev.axis == axis
                && prev.frame == line
                && prev.hit_frame == hit
                && prev.container == rect
                && prev.minimum_a == minimum_a
                && prev.minimum_b == minimum_b
        });
        if !unchanged {
            if let Some(prev) = self.nodes[index].divider.as_mut() {
                prev.axis = axis;
                prev.frame = line;
                prev.hit_frame = hit;
                prev.container = rect;
                prev.minimum_a = minimum_a;
                prev.minimum_b = minimum_b;
                changes.dividers.push(prev.clone());
            } else if let Kind::Split { id, .. } = &self.nodes[index].kind {
                let divider = Divider {
                    id: id.clone(),
                    axis,
                    frame: line,
                    hit_frame: hit,
                    container: rect,
                    minimum_a,
                    minimum_b,
                };
                changes.dividers.push(divider.clone());
                self.nodes[index].divider = Some(divider);
            }
        }
        for (child, child_rect) in [(a, a_rect), (b, b_rect)] {
            if self.nodes[child].dirty || self.nodes[child].rect != Some(child_rect) {
                self.layout(child, child_rect, changes);
            }
        }
    }

    fn collect_panes(&self, index: usize, out: &mut Vec<String>) {
        match &self.nodes[index].kind {
            Kind::Leaf { pane } => out.push(pane.clone()),
            Kind::Split { a, b, .. } => {
                self.collect_panes(*a, out);
                self.collect_panes(*b, out);
            }
        }
    }

    fn export(&self, index: usize) -> TreeNode {
        match &self.nodes[index].kind {
            Kind::Leaf { pane } => TreeNode::Leaf { pane: pane.clone() },
            Kind::Split { id, axis, ratio, a, b } => TreeNode::Split {
                split: id.clone(),
                axis: *axis,
                ratio: *ratio,
                a: Box::new(self.export(*a)),
                b: Box::new(self.export(*b)),
            },
        }
    }
}

/// `SplitGeometry.combine`: a same-axis split adds its children and the divider, a perpendicular one
/// takes the larger child.
pub(crate) fn combine(first: Size, second: Size, axis: SplitAxis, t: f64) -> Size {
    match axis {
        SplitAxis::Horizontal => Size {
            width: first.width + t + second.width,
            height: swift_max(first.height, second.height),
        },
        SplitAxis::Vertical => Size {
            width: swift_max(first.width, second.width),
            height: first.height + t + second.height,
        },
    }
}

/// `CGSize.extent(along:)`.
pub(crate) fn extent_along(size: Size, axis: SplitAxis) -> f64 {
    if axis == SplitAxis::Horizontal { size.width } else { size.height }
}

/// `SplitGeometry.firstExtent`: `ratio` of the available space, clamped so both children keep their
/// minimums; when both can't fit, shared in proportion to the minimums. Pixel-rounded.
pub(crate) fn first_extent(
    ratio: f64,
    available: f64,
    minimum_a: f64,
    minimum_b: f64,
    scale: f64,
) -> f64 {
    let mut value = available * ratio;
    if available >= minimum_a + minimum_b {
        value = swift_min(swift_max(value, minimum_a), available - minimum_b);
        let rounded = round_to_pixel(value, scale);
        if rounded < minimum_a {
            return ceil_to_pixel(minimum_a, scale);
        }
        if available - rounded < minimum_b {
            return floor_to_pixel(available - minimum_b, scale);
        }
        return rounded;
    } else if minimum_a + minimum_b > 0. {
        value = available * minimum_a / (minimum_a + minimum_b);
    }
    round_to_pixel(swift_min(swift_max(0., value), available), scale)
}
