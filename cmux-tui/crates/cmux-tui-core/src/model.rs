//! The session tree: workspaces own screens; each screen is a binary
//! split tree of panes; each pane holds an ordered list of tabs
//! (surfaces).

use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::sync::Arc;

use crate::resource::{
    ContentPublicId, PanePublicId, PublicSlotIndexes, ScreenPublicId, TabPublicId,
    TabResourceIdentity, TerminalPublicId, WorkspacePublicId,
};
use crate::{PaneId, ScreenId, SplitDir, SplitId, Surface, SurfaceId, WorkspaceId};

mod floating_panes;
mod layout_columns;
mod layout_fit;
mod layout_rows;
mod layout_snapshot;
mod one_pane_screen;
mod split_around;

pub use layout_columns::{ColumnDock, DockEdge, DockMode, DockRole, ViewportColumn};
pub(crate) use layout_columns::{
    ColumnProjection, LONE_DOCK_NEIGHBOR_WIDTH, LayoutColumn, LayoutMutationKey, LayoutResizeOwner,
    dock_columns_are_consistent, dock_flags_are_consistent, flags_are_lone_pinned,
    project_layout_columns,
};
#[cfg(test)]
pub(crate) use layout_columns::{LONE_DOCK_WIDTH, normalize_dock_columns};
pub(crate) use layout_rows::{LayoutRow, ROW_HEIGHT_PERMILLE};
pub(crate) use layout_snapshot::ScreenLayoutSnapshot;

#[derive(Debug, Clone)]
pub(crate) struct LayoutUndoEntry {
    pub before: ScreenLayoutSnapshot,
    pub after_revision: u64,
    pub created_panes: Vec<PaneId>,
    pub coalesce: Option<LayoutMutationKey>,
    /// A tab drag inside one screen: undo moves the tab back to its origin
    /// pane before restoring `before`, instead of closing anything.
    pub tab_restore: Option<LayoutUndoTabRestore>,
}

/// Where a dragged tab came from, and the pane the drag created for it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct LayoutUndoTabRestore {
    pub surface: SurfaceId,
    pub origin_pane: PaneId,
    pub origin_index: usize,
    /// The pane the drag created (a new split or column), removed by undo.
    pub created_pane: Option<PaneId>,
}

const LAYOUT_UNDO_LIMIT: usize = 32;

/// Pane membership for a stack. Construction rejects empty stacks so layout
/// and protocol consumers never need to assume a member exists.
#[derive(Debug, Clone)]
pub struct StackPanes(Vec<PaneId>);

impl StackPanes {
    pub fn new(panes: Vec<PaneId>) -> Option<Self> {
        (!panes.is_empty()).then_some(Self(panes))
    }

    pub fn as_slice(&self) -> &[PaneId] {
        &self.0
    }

    fn iter_mut(&mut self) -> impl Iterator<Item = &mut PaneId> {
        self.0.iter_mut()
    }

    fn retain(&mut self, predicate: impl FnMut(&PaneId) -> bool) {
        self.0.retain(predicate);
    }
}

impl std::ops::Deref for StackPanes {
    type Target = [PaneId];

    fn deref(&self) -> &Self::Target {
        self.as_slice()
    }
}

/// Binary split tree over panes for one screen.
#[derive(Debug, Clone)]
pub enum Node {
    Leaf(PaneId),
    Split {
        id: SplitId,
        dir: SplitDir,
        ratio: f32,
        a: Box<Node>,
        b: Box<Node>,
        /// The divider between `a` and `b` is drawn as hidden. Only the look
        /// changes: the split, its ratio and its panes stay as they are.
        divider_hidden: bool,
    },
    /// Zellij-style stacked panes. `expanded` preserves the selected member
    /// while focus is elsewhere in the split tree.
    Stack {
        panes: StackPanes,
        expanded: PaneId,
    },
}

impl Node {
    pub fn stack(panes: Vec<PaneId>) -> Option<Self> {
        let expanded = *panes.last()?;
        StackPanes::new(panes).map(|panes| Self::Stack { panes, expanded })
    }

    pub fn stack_with_expanded(panes: Vec<PaneId>, expanded: PaneId) -> Option<Self> {
        let panes = StackPanes::new(panes)?;
        panes.contains(&expanded).then_some(Self::Stack { panes, expanded })
    }

    pub fn pane_ids(&self, out: &mut Vec<PaneId>) {
        match self {
            Node::Leaf(id) => out.push(*id),
            Node::Split { a, b, .. } => {
                a.pane_ids(out);
                b.pane_ids(out);
            }
            Node::Stack { panes, .. } => out.extend(panes.iter().copied()),
        }
    }

    pub fn pane_ids_vec(&self) -> Vec<PaneId> {
        let mut panes = Vec::new();
        self.pane_ids(&mut panes);
        panes
    }

    pub fn contains(&self, target: PaneId) -> bool {
        match self {
            Node::Leaf(id) => *id == target,
            Node::Split { a, b, .. } => a.contains(target) || b.contains(target),
            Node::Stack { panes, .. } => panes.contains(&target),
        }
    }

    pub(crate) fn contains_stack_pane(&self, target: PaneId) -> bool {
        match self {
            Node::Leaf(_) => false,
            Node::Split { a, b, .. } => {
                a.contains_stack_pane(target) || b.contains_stack_pane(target)
            }
            Node::Stack { panes, .. } => panes.contains(&target),
        }
    }

    pub(crate) fn expand_stack_pane(&mut self, target: PaneId) -> bool {
        match self {
            Node::Leaf(_) => false,
            Node::Split { a, b, .. } => a.expand_stack_pane(target) || b.expand_stack_pane(target),
            Node::Stack { panes, expanded } if panes.contains(&target) && *expanded != target => {
                *expanded = target;
                true
            }
            Node::Stack { .. } => false,
        }
    }

    pub(crate) fn stack_expanded_pane(&self) -> Option<PaneId> {
        match self {
            Node::Leaf(_) => None,
            Node::Split { a, b, .. } => a.stack_expanded_pane().or_else(|| b.stack_expanded_pane()),
            Node::Stack { expanded, .. } => Some(*expanded),
        }
    }

    fn collect_stack_expansions(&self, expansions: &mut BTreeMap<Vec<PaneId>, PaneId>) {
        match self {
            Node::Leaf(_) => {}
            Node::Split { a, b, .. } => {
                a.collect_stack_expansions(expansions);
                b.collect_stack_expansions(expansions);
            }
            Node::Stack { panes, expanded } => {
                let mut membership = panes.as_slice().to_vec();
                membership.sort_unstable();
                expansions.insert(membership, *expanded);
            }
        }
    }

    fn restore_stack_expansions(&mut self, expansions: &BTreeMap<Vec<PaneId>, PaneId>) {
        match self {
            Node::Leaf(_) => {}
            Node::Split { a, b, .. } => {
                a.restore_stack_expansions(expansions);
                b.restore_stack_expansions(expansions);
            }
            Node::Stack { panes, expanded } => {
                let mut membership = panes.as_slice().to_vec();
                membership.sort_unstable();
                if let Some(current) =
                    expansions.get(&membership).copied().filter(|pane| panes.contains(pane))
                {
                    *expanded = current;
                }
            }
        }
    }

    pub(crate) fn first_visible_pane(&self) -> PaneId {
        match self {
            Node::Leaf(pane) => *pane,
            Node::Split { a, .. } => a.first_visible_pane(),
            Node::Stack { expanded, .. } => *expanded,
        }
    }

    pub fn contains_split(&self, target: SplitId) -> bool {
        match self {
            Node::Leaf(_) => false,
            Node::Split { id, a, b, .. } => {
                *id == target || a.contains_split(target) || b.contains_split(target)
            }
            Node::Stack { .. } => false,
        }
    }

    pub(crate) fn swap_leaves(&mut self, first: PaneId, second: PaneId) -> bool {
        if first == second || !self.contains(first) || !self.contains(second) {
            return false;
        }
        self.swap_leaf_ids(first, second);
        true
    }

    pub(crate) fn swap_leaf_ids(&mut self, first: PaneId, second: PaneId) {
        match self {
            Node::Leaf(id) if *id == first => *id = second,
            Node::Leaf(id) if *id == second => *id = first,
            Node::Leaf(_) => {}
            Node::Split { a, b, .. } => {
                a.swap_leaf_ids(first, second);
                b.swap_leaf_ids(first, second);
            }
            Node::Stack { panes, expanded } => {
                let first_in_stack = panes.contains(&first);
                let second_in_stack = panes.contains(&second);
                for pane in panes.iter_mut() {
                    if *pane == first {
                        *pane = second;
                    } else if *pane == second {
                        *pane = first;
                    }
                }
                if first_in_stack != second_in_stack {
                    if *expanded == first {
                        *expanded = second;
                    } else if *expanded == second {
                        *expanded = first;
                    }
                }
            }
        }
    }

    pub(crate) fn split_leaf(
        &mut self,
        target: PaneId,
        split_id: SplitId,
        dir: SplitDir,
        new_pane: PaneId,
    ) -> bool {
        match self {
            Node::Leaf(id) if *id == target => {
                let old = Node::Leaf(*id);
                *self = Node::Split {
                    id: split_id,
                    dir,
                    ratio: 0.5,
                    a: Box::new(old),
                    b: Box::new(Node::Leaf(new_pane)),
                    divider_hidden: false,
                };
                true
            }
            Node::Leaf(_) => false,
            Node::Split { a, b, .. } => {
                a.split_leaf(target, split_id, dir, new_pane)
                    || b.split_leaf(target, split_id, dir, new_pane)
            }
            Node::Stack { panes, expanded } if panes.contains(&target) => {
                *expanded = target;
                let old = std::mem::replace(self, Node::Leaf(target));
                *self = Node::Split {
                    id: split_id,
                    dir,
                    ratio: 0.5,
                    a: Box::new(old),
                    b: Box::new(Node::Leaf(new_pane)),
                    divider_hidden: false,
                };
                true
            }
            Node::Stack { .. } => false,
        }
    }

    pub fn viewport_column_owner(
        &self,
        target: PaneId,
        viewport_splits: &BTreeMap<SplitId, f32>,
    ) -> Option<ViewportColumn> {
        match self {
            Node::Split { id, a, b, .. } if viewport_splits.contains_key(id) => {
                if b.contains(target) {
                    Some(ViewportColumn::Split(*id))
                } else {
                    a.viewport_column_owner(target, viewport_splits)
                }
            }
            node => node.contains(target).then_some(ViewportColumn::Base),
        }
    }

    /// Remove a leaf, collapsing its parent split. Returns None when the
    /// whole node was the removed leaf.
    pub(crate) fn remove_leaf(self, target: PaneId) -> Option<Node> {
        match self {
            Node::Leaf(id) if id == target => None,
            leaf @ Node::Leaf(_) => Some(leaf),
            Node::Split { id, dir, ratio, a, b, divider_hidden } => {
                match (a.remove_leaf(target), b.remove_leaf(target)) {
                    (Some(a), Some(b)) => Some(Node::Split {
                        id,
                        dir,
                        ratio,
                        a: Box::new(a),
                        b: Box::new(b),
                        divider_hidden,
                    }),
                    (Some(a), None) => Some(a),
                    (None, Some(b)) => Some(b),
                    (None, None) => None,
                }
            }
            Node::Stack { panes, expanded } if !panes.contains(&target) => {
                Some(Node::Stack { panes, expanded })
            }
            Node::Stack { mut panes, expanded } => {
                panes.retain(|pane| *pane != target);
                match panes.as_slice() {
                    [] => None,
                    [pane] => Some(Node::Leaf(*pane)),
                    _ => {
                        let expanded = if expanded == target {
                            *panes.last().expect("retained stack is non-empty")
                        } else {
                            expanded
                        };
                        Some(Node::Stack { panes, expanded })
                    }
                }
            }
        }
    }

    pub(crate) fn deepest_split_for_pane(&self, target: PaneId, dir: SplitDir) -> Option<SplitId> {
        fn walk(node: &Node, target: PaneId, dir: SplitDir) -> (bool, Option<SplitId>) {
            match node {
                Node::Leaf(id) => (*id == target, None),
                Node::Split { id, dir: split_dir, a, b, .. } => {
                    let (a_contains, a_split) = walk(a, target, dir);
                    if a_split.is_some() {
                        return (true, a_split);
                    }
                    let (b_contains, b_split) = walk(b, target, dir);
                    if b_split.is_some() {
                        return (true, b_split);
                    }
                    let contains = a_contains || b_contains;
                    if contains && *split_dir == dir { (true, Some(*id)) } else { (contains, None) }
                }
                Node::Stack { panes, .. } => (panes.contains(&target), None),
            }
        }

        walk(self, target, dir).1
    }

    pub(crate) fn set_split_ratio(&mut self, target: SplitId, new_ratio: f32) -> bool {
        match self {
            Node::Leaf(_) => false,
            Node::Split { id, ratio, a, b, .. } => {
                if *id == target {
                    *ratio = new_ratio;
                    true
                } else {
                    a.set_split_ratio(target, new_ratio) || b.set_split_ratio(target, new_ratio)
                }
            }
            Node::Stack { .. } => false,
        }
    }

    /// Set whether split `target`'s divider is hidden. `Some(true)` when the
    /// value changed, `Some(false)` when it already had that value, `None`
    /// when `target` is not in this tree.
    pub(crate) fn set_divider_hidden(&mut self, target: SplitId, hidden: bool) -> Option<bool> {
        match self {
            Node::Leaf(_) | Node::Stack { .. } => None,
            Node::Split { id, divider_hidden, a, b, .. } => {
                if *id == target {
                    let changed = *divider_hidden != hidden;
                    *divider_hidden = hidden;
                    Some(changed)
                } else {
                    a.set_divider_hidden(target, hidden)
                        .or_else(|| b.set_divider_hidden(target, hidden))
                }
            }
        }
    }

    /// Whether split `target`'s divider is hidden, or `None` when `target`
    /// is not in this tree.
    pub(crate) fn divider_hidden(&self, target: SplitId) -> Option<bool> {
        match self {
            Node::Leaf(_) | Node::Stack { .. } => None,
            Node::Split { id, divider_hidden, a, b, .. } => {
                if *id == target {
                    Some(*divider_hidden)
                } else {
                    a.divider_hidden(target).or_else(|| b.divider_hidden(target))
                }
            }
        }
    }

    /// Append the id of every split in this tree whose divider is hidden.
    pub fn hidden_dividers(&self, out: &mut Vec<SplitId>) {
        if let Node::Split { id, a, b, divider_hidden, .. } = self {
            if *divider_hidden {
                out.push(*id);
            }
            a.hidden_dividers(out);
            b.hidden_dividers(out);
        }
    }

    pub(crate) fn split_ratio(&self, target: SplitId) -> Option<f32> {
        match self {
            Node::Leaf(_) | Node::Stack { .. } => None,
            Node::Split { id, ratio, a, b, .. } => {
                if *id == target {
                    Some(*ratio)
                } else {
                    a.split_ratio(target).or_else(|| b.split_ratio(target))
                }
            }
        }
    }
}

/// A split-tree leaf: an ordered list of tabs (surfaces) with one active.
#[derive(Debug, Clone)]
pub struct Pane {
    pub id: PaneId,
    pub public_id: PanePublicId,
    /// User-assigned name; falls back to the active tab's title.
    pub name: Option<String>,
    pub tabs: Vec<SurfaceId>,
    pub active_tab: usize,
    pub active_at: u64,
    /// Monotonic sequence updated only when this pane receives focus.
    pub focused_at: u64,
}

impl Pane {
    pub fn active_surface(&self) -> Option<SurfaceId> {
        self.tabs.get(self.active_tab).copied()
    }
}

/// One split-tree of panes. A workspace can hold many screens; exactly
/// one is visible at a time (the status bar switches between them).
#[derive(Debug, Clone)]
pub struct Screen {
    pub id: ScreenId,
    pub public_id: ScreenPublicId,
    /// User-assigned name; display falls back to the screen's number.
    pub name: Option<String>,
    pub root: Node,
    pub active_pane: PaneId,
    pub zoomed_pane: Option<PaneId>,
    /// Stable pane creation order for the default auto-layout family.
    /// `None` means the screen owns a custom/damaged layout.
    pub creation_order_auto_layout: Option<Vec<PaneId>>,
    /// Horizontal splits created as viewport columns. The value is the
    /// right-hand column width as a fraction of the frontend viewport.
    pub viewport_splits: BTreeMap<SplitId, f32>,
    /// Width of the first viewport column. `None` when horizontal viewport
    /// layout has not been activated for this screen.
    pub viewport_base_width: Option<f32>,
    /// Stable horizontal layout containers. Empty means the screen follows
    /// the ordinary single-tree behavior. `root`, `viewport_splits`, and
    /// `viewport_base_width` are derived compatibility projections while
    /// this list is non-empty.
    pub(crate) layout_columns: Vec<LayoutColumn>,
    /// `floating-panes-v1`: the panes shown above the tiled layout, back to front (model/floating_panes.rs).
    pub(crate) floating: Vec<cmux_layout_reducer::floating_panes::Floating<PaneId>>,
    /// Monotonic structural revision used to fence layout undo.
    pub(crate) layout_revision: u64,
    /// In-memory only. Pane processes cannot be resurrected across daemon
    /// restarts, so persisting this history would create unsafe expectations.
    pub(crate) layout_undo: VecDeque<LayoutUndoEntry>,
}

impl Screen {
    fn coalesces_layout_change(&self, key: LayoutMutationKey) -> bool {
        self.layout_undo.back().is_some_and(|entry| {
            entry.created_panes.is_empty()
                && entry.coalesce == Some(key)
                && entry.after_revision == self.layout_revision
        })
    }

    pub(crate) fn layout_snapshot_for_coalescing_change(
        &self,
        key: Option<LayoutMutationKey>,
    ) -> Option<ScreenLayoutSnapshot> {
        if key.is_some_and(|key| self.coalesces_layout_change(key)) {
            None
        } else {
            Some(self.layout_snapshot())
        }
    }

    pub(crate) fn record_layout_change(
        &mut self,
        before: ScreenLayoutSnapshot,
        created_panes: Vec<PaneId>,
        coalesce: Option<LayoutMutationKey>,
    ) {
        self.record_prepared_layout_change(Some(before), created_panes, coalesce);
    }

    pub(crate) fn record_prepared_layout_change(
        &mut self,
        before: Option<ScreenLayoutSnapshot>,
        created_panes: Vec<PaneId>,
        coalesce: Option<LayoutMutationKey>,
    ) {
        self.layout_revision = self.layout_revision.saturating_add(1);
        if created_panes.is_empty()
            && coalesce.is_some()
            && self.layout_undo.back().is_some_and(|entry| {
                entry.created_panes.is_empty()
                    && entry.coalesce == coalesce
                    && entry.after_revision.saturating_add(1) == self.layout_revision
            })
        {
            if let Some(entry) = self.layout_undo.back_mut() {
                entry.after_revision = self.layout_revision;
            }
            return;
        }
        // crash-allow: pre-existing invariant; hidden from the ratchet behind a test module until the unit-test deletion (cx-034r)
        let before = before.expect("non-coalesced layout changes require a prior snapshot");
        self.layout_undo.push_back(LayoutUndoEntry {
            before,
            after_revision: self.layout_revision,
            created_panes,
            coalesce,
            tab_restore: None,
        });
        while self.layout_undo.len() > LAYOUT_UNDO_LIMIT {
            self.layout_undo.pop_front();
        }
    }

    /// Record a same-screen tab drag. `before` is this screen's layout
    /// before the drag; undo moves the tab back and restores it. The entry
    /// creates no pane that undo must close, so it never needs confirmation.
    pub(crate) fn record_tab_drag_change(
        &mut self,
        before: ScreenLayoutSnapshot,
        restore: LayoutUndoTabRestore,
    ) {
        self.layout_revision = self.layout_revision.saturating_add(1);
        self.layout_undo.push_back(LayoutUndoEntry {
            before,
            after_revision: self.layout_revision,
            created_panes: Vec::new(),
            coalesce: None,
            tab_restore: Some(restore),
        });
        while self.layout_undo.len() > LAYOUT_UNDO_LIMIT {
            self.layout_undo.pop_front();
        }
    }

    pub(crate) fn invalidate_layout_undo(&mut self) {
        self.layout_revision = self.layout_revision.saturating_add(1);
        self.layout_undo.clear();
    }

    pub(crate) fn restore_layout_snapshot(&mut self, mut snapshot: ScreenLayoutSnapshot) {
        let active_pane = self.active_pane;
        // Focus changes are not structural layout transactions. Preserve their
        // per-stack selection when an undo restores the same pane membership.
        let mut stack_expansions = BTreeMap::new();
        if self.layout_columns_active() {
            for column in &self.layout_columns {
                column.root.collect_stack_expansions(&mut stack_expansions);
            }
        } else {
            self.root.collect_stack_expansions(&mut stack_expansions);
        }
        snapshot.root.restore_stack_expansions(&stack_expansions);
        for column in &mut snapshot.layout_columns {
            column.root.restore_stack_expansions(&stack_expansions);
        }
        self.root = snapshot.root;
        self.zoomed_pane = snapshot.zoomed_pane.filter(|pane| self.root.contains(*pane));
        self.active_pane = self.zoomed_pane.unwrap_or_else(|| {
            if self.root.contains(active_pane) { active_pane } else { snapshot.active_pane }
        });
        self.creation_order_auto_layout = snapshot.creation_order_auto_layout;
        self.viewport_splits = snapshot.viewport_splits;
        self.viewport_base_width = snapshot.viewport_base_width;
        self.layout_columns = snapshot.layout_columns;
        self.restore_floating_panes(snapshot.floating);
        // The pane that has the focus now is the front pane, also in a list from before it got the focus.
        self.raise_floating_pane(self.active_pane);
    }
}

#[derive(Debug, Clone)]
pub struct Workspace {
    pub id: WorkspaceId,
    pub public_id: WorkspacePublicId,
    /// Stable external identity used by detached frontends. Unlike `id`, this
    /// survives snapshot/reconciliation boundaries and is safe to persist in
    /// a frontend's richer layout state.
    pub key: String,
    pub name: String,
    /// Who chose `name` (the registry's `name_source`).
    pub name_source: crate::resource_name::NameSource,
    /// The registry's `name_revision` for `name`.
    pub name_revision: u64,
    pub screens: Vec<Screen>,
    pub active_screen: usize,
}

impl Workspace {
    pub fn active_screen_ref(&self) -> Option<&Screen> {
        self.screens.get(self.active_screen)
    }
}

/// A count of the workspaces named `workspace-N` by `N`: the highest one is the last key.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct WorkspaceNameNumbers(BTreeMap<usize, usize>);

impl WorkspaceNameNumbers {
    /// The `N` of a name `workspace-N`.
    pub(crate) fn number(name: &str) -> Option<usize> {
        name.strip_prefix("workspace-")?.parse::<usize>().ok()
    }

    /// The numbers of `workspaces` (a walk of the list: a restore or an index rebuild).
    pub(crate) fn of(workspaces: &[Workspace]) -> Self {
        let mut numbers = Self::default();
        for workspace in workspaces {
            numbers.add(&workspace.name);
        }
        numbers
    }

    pub(crate) fn add(&mut self, name: &str) {
        if let Some(number) = Self::number(name) {
            *self.0.entry(number).or_default() += 1;
        }
    }

    pub(crate) fn remove(&mut self, name: &str) {
        let Some(number) = Self::number(name) else { return };
        if let std::collections::btree_map::Entry::Occupied(mut entry) = self.0.entry(number) {
            *entry.get_mut() -= 1;
            if *entry.get() == 0 {
                entry.remove();
            }
        }
    }

    /// The highest `N`, or 0 when no workspace is named `workspace-N`.
    pub(crate) fn highest(&self) -> usize {
        self.0.last_key_value().map_or(0, |(number, _)| *number)
    }
}

/// The full mutable session state, exposed to [`crate::Mux::with_state`]
/// closures.
#[derive(Clone)]
pub struct State {
    pub workspaces: Vec<Workspace>,
    pub(crate) workspace_index_by_id: HashMap<WorkspaceId, usize>,
    pub(crate) workspace_id_by_key: HashMap<String, WorkspaceId>,
    /// The `N` of each workspace named `workspace-N`, so the next default name reads the
    /// highest one without a walk of the list (`Mux::default_workspace_name`).
    pub(crate) workspace_name_numbers: WorkspaceNameNumbers,
    /// Monotonic version of the ordered workspace registry. Pane, screen, and
    /// tab-only mutations do not advance this counter.
    pub workspace_revision: u64,
    /// Monotonic version of the live pane-ID set. Focus, layout, tab, screen,
    /// and workspace selection changes do not advance this counter.
    pub pane_revision: u64,
    /// Monotonic version of the public resource tree. Every atomic resource
    /// mutation advances this counter exactly once.
    pub resource_revision: u64,
    pub(crate) focus_sequence: u64,
    pub active_workspace: usize,
    pub panes: HashMap<PaneId, Pane>,
    /// View placements keyed by daemon-local placement identity.
    pub surfaces: crate::route_table::RouteTable<SurfaceId, Arc<Surface>>,
    /// Stable terminal content kept alive independently of view placement.
    pub(crate) terminal_catalog: crate::route_table::RouteTable<TerminalPublicId, Arc<Surface>>,
    /// Reverse lookup for catalog owners addressed by daemon-local runtime ID.
    pub(crate) terminal_catalog_by_runtime:
        crate::route_table::RouteTable<SurfaceId, TerminalPublicId>,
    /// Host terminal id -> catalog owner (mux/terminal_catalog_index.rs). Copy-on-write and published with the
    /// routes, so the live-terminal lookup reads it with no lock (R-DAEMON-STATE stage S1).
    pub(crate) terminal_catalog_by_host: crate::route_table::RouteTable<String, TerminalPublicId>,
    pub(crate) split_screens: HashMap<SplitId, (usize, usize, ScreenId)>,
    pub(crate) resource_indexes: PublicSlotIndexes,
    /// The tab creations that have a place (`tab-create-place-v1`): one value for each copy.
    pub(crate) tab_places: crate::mux::tab_strip::tab_place::SharedPlaceLists,
}

impl State {
    pub(crate) fn next_focus_sequence(&mut self) -> u64 {
        self.focus_sequence = self.focus_sequence.saturating_add(1);
        self.focus_sequence
    }

    pub(crate) fn insert_pane(&mut self, pane: Pane) {
        let id = pane.id;
        let public_id = pane.public_id.clone();
        let replaced = self.panes.insert(id, pane);
        debug_assert!(replaced.is_none(), "pane {id} was inserted twice");
        if replaced.is_none() {
            // The index write must run in release builds too: inside the
            // `debug_assert!` it was compiled out there.
            let previous = self.resource_indexes.panes.insert(public_id.clone(), id);
            debug_assert!(previous.is_none(), "pane public id {public_id} was inserted twice");
            self.resource_indexes.pane_ids.insert(id, public_id);
            self.pane_revision = self.pane_revision.saturating_add(1);
        }
    }

    pub(crate) fn remove_pane(&mut self, pane: PaneId) -> Option<Pane> {
        let removed = self.panes.remove(&pane);
        if let Some(removed) = removed.as_ref() {
            self.resource_indexes.panes.remove(&removed.public_id);
            self.resource_indexes.pane_ids.remove(&pane);
            self.resource_indexes.pane_screen.remove(&pane);
            self.pane_revision = self.pane_revision.saturating_add(1);
        }
        removed
    }

    pub(crate) fn push_workspace(&mut self, workspace: Workspace) {
        let index = self.workspaces.len();
        debug_assert!(!self.workspace_index_by_id.contains_key(&workspace.id));
        debug_assert!(!self.workspace_id_by_key.contains_key(&workspace.key));
        self.workspace_index_by_id.insert(workspace.id, index);
        self.workspace_id_by_key.insert(workspace.key.clone(), workspace.id);
        self.resource_indexes.workspaces.insert(workspace.public_id.clone(), workspace.id);
        self.resource_indexes.workspace_ids.insert(workspace.id, workspace.public_id.clone());
        self.workspace_name_numbers.add(&workspace.name);
        self.workspaces.push(workspace);
    }

    /// Rename the workspace at `index` (the rename's only writer of a live workspace's name,
    /// so [`Self::workspace_name_numbers`] follows it).
    pub(crate) fn set_workspace_name(&mut self, index: usize, name: String) {
        let Some(workspace) = self.workspaces.get_mut(index) else { return };
        self.workspace_name_numbers.remove(&workspace.name);
        self.workspace_name_numbers.add(&name);
        workspace.name = name;
    }

    pub(crate) fn remove_workspace(&mut self, index: usize) -> Workspace {
        let workspace = self.workspaces.remove(index);
        self.resource_indexes.workspaces.remove(&workspace.public_id);
        self.resource_indexes.workspace_ids.remove(&workspace.id);
        self.rebuild_workspace_indexes();
        workspace
    }

    pub(crate) fn move_workspace(&mut self, old_index: usize, new_index: usize) {
        let workspace = self.workspaces.remove(old_index);
        self.workspaces.insert(new_index, workspace);
        // Only the workspaces between the two positions changed place; the keys did not change.
        let (low, high) = (old_index.min(new_index), old_index.max(new_index));
        for (index, workspace) in
            self.workspaces.iter().enumerate().take(high.saturating_add(1)).skip(low)
        {
            self.workspace_index_by_id.insert(workspace.id, index);
        }
    }

    pub(crate) fn rebuild_workspace_indexes(&mut self) {
        self.workspace_index_by_id.clear();
        self.workspace_id_by_key.clear();
        self.workspace_name_numbers = WorkspaceNameNumbers::of(&self.workspaces);
        for (index, workspace) in self.workspaces.iter().enumerate() {
            self.workspace_index_by_id.insert(workspace.id, index);
            self.workspace_id_by_key.insert(workspace.key.clone(), workspace.id);
        }
    }

    /// Record the durable identity of one tab slot. This is the only writer
    /// of tab identity, so a slot can never disagree with the topology it is
    /// placed in.
    pub(crate) fn register_tab_identity(
        &mut self,
        slot: SurfaceId,
        identity: &TabResourceIdentity,
    ) {
        self.resource_indexes.tabs.insert(identity.tab_id.clone(), slot);
        self.resource_indexes.tab_ids.insert(slot, identity.tab_id.clone());
        let placements = self
            .resource_indexes
            .content_placements
            .entry(identity.content_id.clone())
            .or_default();
        if !placements.contains(&slot) {
            placements.push(slot);
        }
        self.resource_indexes.content_ids.insert(slot, identity.content_id.clone());
    }

    /// Placing a live surface's slot in a pane records the identity the
    /// surface was created with when the topology has none, so a placement
    /// can never leave a tab without durable identity (cx-95uaf).
    pub(crate) fn register_placed_tab_identity(&mut self, slot: SurfaceId) {
        if self.resource_indexes.tab_ids.contains_key(&slot)
            && self.resource_indexes.content_ids.contains_key(&slot)
        {
            return;
        }
        let Some(identity) =
            self.surfaces.get(&slot).and_then(|surface| surface.resource_identity().cloned())
        else {
            return;
        };
        // A half record (tab id without content id) must not leave its old
        // tab id pointing at this slot.
        if let Some(old) = self.resource_indexes.tab_ids.get(&slot)
            && old != &identity.tab_id
        {
            let old = old.clone();
            self.resource_indexes.tabs.remove(&old);
        }
        self.register_tab_identity(slot, &identity);
    }

    /// Every placed tab must carry a durable identity. Losing one would make
    /// the next projection tombstone live durable rows, so this fails the
    /// mutation instead of silently dropping the tab.
    pub(crate) fn ensure_tab_identity_coverage(&self) -> anyhow::Result<()> {
        for pane in self.panes.values() {
            for slot in &pane.tabs {
                anyhow::ensure!(
                    self.resource_indexes.tab_ids.contains_key(slot)
                        && self.resource_indexes.content_ids.contains_key(slot),
                    "tab slot {slot} has no durable identity"
                );
            }
        }
        Ok(())
    }

    pub(crate) fn rebuild_resource_indexes(&mut self) {
        #[cfg(test)]
        crate::walk_counters::index_rebuild_visited(self.workspaces.len());
        let mut indexes = PublicSlotIndexes::default();
        let mut live_split_slots = self.split_screens.keys().copied().collect::<HashSet<_>>();
        for workspace in &self.workspaces {
            let old = indexes.workspaces.insert(workspace.public_id.clone(), workspace.id);
            debug_assert!(old.is_none(), "duplicate workspace public id");
            indexes.workspace_ids.insert(workspace.id, workspace.public_id.clone());
            for screen in &workspace.screens {
                for column in &screen.layout_columns {
                    live_split_slots.extend(std::iter::once(column.id).chain(column.row_ids()));
                }
                let old = indexes.screens.insert(screen.public_id.clone(), screen.id);
                debug_assert!(old.is_none(), "duplicate screen public id");
                indexes.screen_ids.insert(screen.id, screen.public_id.clone());
                indexes.screen_workspace.insert(screen.id, workspace.id);
                for pane_id in screen.root.pane_ids_vec() {
                    if let Some(pane) = self.panes.get(&pane_id) {
                        let old = indexes.panes.insert(pane.public_id.clone(), pane.id);
                        debug_assert!(old.is_none(), "duplicate pane public id");
                        indexes.pane_ids.insert(pane.id, pane.public_id.clone());
                        indexes.pane_screen.insert(pane.id, screen.id);
                        for surface_id in &pane.tabs {
                            // Tab identity is owned by the topology. A
                            // restored or detached tab has no surface, and
                            // rebuilding must not lose it.
                            let Some((tab_id, content_id)) = self.tab_identity_of(*surface_id)
                            else {
                                continue;
                            };
                            let old = indexes.tabs.insert(tab_id.clone(), *surface_id);
                            debug_assert!(old.is_none(), "duplicate tab public id");
                            indexes.tab_ids.insert(*surface_id, tab_id);
                            indexes
                                .content_placements
                                .entry(content_id.clone())
                                .or_default()
                                .push(*surface_id);
                            indexes.content_ids.insert(*surface_id, content_id);
                            indexes.tab_pane.insert(*surface_id, pane.id);
                        }
                    }
                }
            }
        }
        for split in live_split_slots {
            if let Some(public_id) = self.resource_indexes.split_ids.get(&split).cloned() {
                indexes.splits.insert(public_id.clone(), split);
                indexes.split_ids.insert(split, public_id);
            }
        }
        // A live surface in no pane keeps its identity: a create between its
        // insert and its pane binding. Dropping it here let the binding add
        // a tab with no durable identity, and every later projection failed
        // (cx-95uaf). A tab of a pane outside every screen is not carried:
        // the projection would tombstone it, so coverage must fail instead.
        let placed =
            self.panes.values().flat_map(|pane| pane.tabs.iter().copied()).collect::<HashSet<_>>();
        for (slot, tab_id) in &self.resource_indexes.tab_ids {
            if indexes.tab_ids.contains_key(slot)
                || indexes.tabs.contains_key(tab_id)
                || !self.surfaces.contains_key(slot)
                || placed.contains(slot)
            {
                continue;
            }
            let Some(content_id) = self.resource_indexes.content_ids.get(slot) else { continue };
            indexes.tabs.insert(tab_id.clone(), *slot);
            indexes.tab_ids.insert(*slot, tab_id.clone());
            let placements = indexes.content_placements.entry(content_id.clone()).or_default();
            if !placements.contains(slot) {
                placements.push(*slot);
            }
            indexes.content_ids.insert(*slot, content_id.clone());
        }
        self.resource_indexes = indexes;
    }

    /// The durable identity of tab `slot`: the topology's record, else the
    /// identity its live surface was created with. The fallback repairs a
    /// slot whose record was lost, so one bad slot cannot fail every later
    /// projection; a slot with neither still fails loudly.
    pub(crate) fn tab_identity_of(
        &self,
        slot: SurfaceId,
    ) -> Option<(TabPublicId, ContentPublicId)> {
        if let (Some(tab_id), Some(content_id)) =
            (self.resource_indexes.tab_ids.get(&slot), self.resource_indexes.content_ids.get(&slot))
        {
            return Some((tab_id.clone(), content_id.clone()));
        }
        let identity = self.surfaces.get(&slot)?.resource_identity()?;
        Some((identity.tab_id.clone(), identity.content_id.clone()))
    }

    pub fn workspace_by_public_id(&self, id: &WorkspacePublicId) -> Option<&Workspace> {
        self.resource_indexes.workspaces.get(id).and_then(|id| self.workspace_by_id(*id))
    }

    pub fn screen_by_public_id(&self, id: &ScreenPublicId) -> Option<&Screen> {
        let slot = self.resource_indexes.screens.get(id)?;
        let workspace = self.resource_indexes.screen_workspace.get(slot)?;
        self.workspace_by_id(*workspace)?.screens.iter().find(|screen| screen.id == *slot)
    }

    pub fn pane_by_public_id(&self, id: &PanePublicId) -> Option<&Pane> {
        self.resource_indexes.panes.get(id).and_then(|slot| self.panes.get(slot))
    }

    /// The slot whose tab identity (`resource_indexes.tab_ids`) is the text `tab`: the reverse
    /// index when it agrees with that slot's identity, else the walk of every slot it saves (a
    /// stale reverse entry, or a text that names no tab).
    pub(crate) fn tab_slot_by_public_text(&self, tab: &str) -> Option<SurfaceId> {
        let indexes = &self.resource_indexes;
        TabPublicId::parse(tab)
            .ok()
            .and_then(|id| indexes.tabs.get(&id).copied())
            .filter(|slot| indexes.tab_ids.get(slot).is_some_and(|id| id.as_str() == tab))
            .or_else(|| {
                indexes.tab_ids.iter().find_map(|(slot, id)| (id.as_str() == tab).then_some(*slot))
            })
    }

    pub fn surface_by_tab_public_id(&self, id: &TabPublicId) -> Option<&Arc<Surface>> {
        self.resource_indexes.tabs.get(id).and_then(|slot| self.surfaces.get(slot))
    }

    pub fn surface_by_content_public_id(&self, id: &ContentPublicId) -> Option<&Arc<Surface>> {
        if let ContentPublicId::Terminal(terminal_id) = id
            && let Some(surface) = self.terminal_catalog.get(terminal_id)
        {
            return Some(surface);
        }
        self.single_placement_of_content(id).and_then(|slot| self.surfaces.get(&slot))
    }

    pub fn placements_of_content(&self, id: &ContentPublicId) -> &[SurfaceId] {
        self.resource_indexes.content_placements.get(id).map(Vec::as_slice).unwrap_or_default()
    }

    /// Return the placement for content whose model requires exactly one live
    /// view. Zero or multiple placements fail closed instead of selecting an
    /// arbitrary traversal-order winner.
    pub fn single_placement_of_content(&self, id: &ContentPublicId) -> Option<SurfaceId> {
        let [placement] = self.placements_of_content(id) else { return None };
        Some(*placement)
    }

    pub(crate) fn workspace_index(&self, id: WorkspaceId) -> Option<usize> {
        self.workspace_index_by_id.get(&id).copied()
    }

    pub(crate) fn workspace_by_id(&self, id: WorkspaceId) -> Option<&Workspace> {
        self.workspace_index(id).and_then(|index| self.workspaces.get(index))
    }

    /// The position of workspace `id` in the list, the answer of a walk of it: the index map's
    /// position when the list holds `id` there, else the walk (a staged state's list can be ahead
    /// of its map, and a missing workspace is found missing by it).
    pub(crate) fn workspace_position(&self, id: WorkspaceId) -> Option<usize> {
        self.workspace_index(id)
            .filter(|index| self.workspaces.get(*index).is_some_and(|workspace| workspace.id == id))
            .or_else(|| self.workspaces.iter().position(|workspace| workspace.id == id))
    }

    /// [`Self::workspace_position`] of the workspace whose public id is `id`.
    pub(crate) fn workspace_position_by_public_id(&self, id: &WorkspacePublicId) -> Option<usize> {
        self.resource_indexes
            .workspaces
            .get(id)
            .and_then(|slot| self.workspace_index(*slot))
            .filter(|index| {
                self.workspaces.get(*index).is_some_and(|workspace| workspace.public_id == *id)
            })
            .or_else(|| self.workspaces.iter().position(|workspace| workspace.public_id == *id))
    }

    pub(crate) fn workspace_by_key(&self, key: &str) -> Option<&Workspace> {
        self.workspace_id_by_key.get(key).and_then(|id| self.workspace_by_id(*id))
    }

    pub(crate) fn workspace_index_by_key(&self, key: &str) -> Option<usize> {
        self.workspace_id_by_key.get(key).and_then(|id| self.workspace_index(*id))
    }

    /// Workspace and screen indices of the screen containing a pane.
    pub fn screen_of(&self, pane: PaneId) -> Option<(usize, usize)> {
        if let Some(screen_id) = self.resource_indexes.pane_screen.get(&pane).copied()
            && let Some(workspace_id) =
                self.resource_indexes.screen_workspace.get(&screen_id).copied()
            && let Some(workspace_index) = self.workspace_index(workspace_id)
            && let Some(workspace) = self.workspaces.get(workspace_index)
            && let Some(screen_index) =
                workspace.screens.iter().position(|screen| screen.id == screen_id)
        {
            return Some((workspace_index, screen_index));
        }

        // Resource projection can stage a pane before its reverse indexes are
        // committed. Keep the topology scan as a bounded compatibility path
        // for that transient state only.
        self.workspaces.iter().enumerate().find_map(|(wi, ws)| {
            ws.screens.iter().position(|screen| screen.root.contains(pane)).map(|si| (wi, si))
        })
    }

    /// The pane a surface currently lives in.
    pub fn pane_of(&self, surface: SurfaceId) -> Option<PaneId> {
        self.resource_indexes.tab_pane.get(&surface).copied().or_else(|| {
            // A resource mutation can temporarily stage a local placement
            // before its public indexes are committed. Preserve lookup for
            // that bounded transient state without penalizing steady state.
            self.panes.values().find(|pane| pane.tabs.contains(&surface)).map(|pane| pane.id)
        })
    }

    pub fn active_pane(&self) -> Option<PaneId> {
        self.workspaces
            .get(self.active_workspace)?
            .active_screen_ref()
            .map(|screen| screen.active_pane)
    }
}
