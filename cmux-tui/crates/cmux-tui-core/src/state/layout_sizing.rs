//! Atomic split and close equalization policies (`split-sizing-policy-v1`,
//! `close-sizing-policy-v1`) and monotonic `layout_revision` fencing constants
//! (`layout-revision-fence-v1`).
//!
//! When a split or close carries a sizing policy, the daemon equalizes the
//! affected same-axis split chain (and fits scrolling columns on close when
//! requested) inside the exact same `Screen` mutation and `layout_revision`
//! commit, eliminating the two-RPC race where a follow-up client resize write
//! could clobber a concurrent split, close, swap, or reopen.

use std::collections::HashSet;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::layout::{MAX_VIEWPORT_PANE_WIDTH, MIN_VIEWPORT_PANE_WIDTH};
use crate::model::{LayoutColumn, Node, Screen, State};
use crate::{PaneId, ScreenId, SplitDir, SplitId};

/// `split`, `new-conversation-tab`, `new-frontend-browser-tab`,
/// `move-tab-to-split`, and `move-tab-group-to-split` accept `sizing`
/// (`"even"` | `"halve"`) and equalize same-axis split chains atomically in the
/// split commit.
pub const SPLIT_SIZING_POLICY_CAPABILITY: &str = "split-sizing-policy-v1";

/// `close-surface`, `close-tabs`, `close-pane`, and `close-tab-group` accept
/// `close_sizing: { even, fit_columns }` and apply post-close equalization
/// atomically in the close commit (after pre-close history capture).
pub const CLOSE_SIZING_POLICY_CAPABILITY: &str = "close-sizing-policy-v1";

/// Screens serialize monotonic `layout_revision`, and `set-split-ratio`,
/// `set-layout-sizes`, `set-viewport-pane-width`, and `set-row-heights` accept
/// optional `expected_layout_revision`, rejecting stale writes with
/// `stale-layout-revision`.
pub const LAYOUT_REVISION_FENCE_CAPABILITY: &str = "layout-revision-fence-v1";

/// Error code emitted when a layout write's `expected_layout_revision` does not
/// match the screen's current `layout_revision` under the commit lock.
pub const STALE_LAYOUT_REVISION_CODE: &str = "stale-layout-revision";

/// Internal `pane.split` intent field name for [`SplitSizingPolicy`].
pub(crate) const SPLIT_SIZING_FIELD: &str = "sizing";

/// Internal close intent field name for [`CloseSizingPolicy`].
pub(crate) const CLOSE_SIZING_FIELD: &str = "close_sizing";

/// Internal layout mutation field name for `expected_layout_revision`.
pub(crate) const EXPECTED_LAYOUT_REVISION_FIELD: &str = "expected_layout_revision";

/// Extracts `around`, `reopen_chain`, and atomic `sizing` fields from a split intent JSON object.
pub(crate) fn split_intent_fields(
    intent: &Value,
    around_field: &str,
) -> (
    Option<SplitId>,
    Option<crate::state::closed_pane_chain::ReopenChainPlan>,
    Option<SplitSizingPolicy>,
) {
    let fields = intent.get("fields").and_then(Value::as_object);
    let around = fields.and_then(|map| map.get(around_field)).and_then(Value::as_u64);
    let reopen_chain =
        fields.and_then(crate::state::closed_pane_chain::ReopenChainPlan::from_fields);
    let sizing = SplitSizingPolicy::from_fields(fields);
    (around, reopen_chain, sizing)
}

/// Split ratio policy applied atomically when a split creates a pane.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SplitSizingPolicy {
    /// Equalize every cell of the new pane's same-axis split chain.
    Even,
    /// Keep the default 50/50 split of the target pane (no chain equalization).
    Halve,
}

impl SplitSizingPolicy {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Even => "even",
            Self::Halve => "halve",
        }
    }

    pub(crate) fn parse_str(value: &str) -> Option<Self> {
        match value {
            "even" => Some(Self::Even),
            "halve" => Some(Self::Halve),
            _ => None,
        }
    }

    pub(crate) fn from_fields(fields: Option<&Map<String, Value>>) -> Option<Self> {
        fields?.get(SPLIT_SIZING_FIELD)?.as_str().and_then(Self::parse_str)
    }

    pub(crate) fn insert_field(self, fields: &mut Map<String, Value>) {
        fields.insert(SPLIT_SIZING_FIELD.into(), Value::String(self.as_str().into()));
    }
}

/// Post-close sizing policy applied atomically when a close removes pane(s).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloseSizingPolicy {
    /// Equalize the surviving same-axis split chain of each closed pane when
    /// the screen is unzoomed after removal (including when closing the zoomed
    /// pane unzooms the screen).
    #[serde(default)]
    pub even: bool,
    /// When scrolling columns fitted the viewport before the close and a
    /// scrolling column closed, rescale the surviving scrolling columns equally
    /// across the viewport.
    #[serde(default)]
    pub fit_columns: bool,
}

impl CloseSizingPolicy {
    pub(crate) fn is_active(self) -> bool {
        self.even || self.fit_columns
    }

    pub(crate) fn from_fields(fields: Option<&Map<String, Value>>) -> Option<Self> {
        let value = fields?.get(CLOSE_SIZING_FIELD)?;
        serde_json::from_value::<Self>(value.clone()).ok().filter(|policy| policy.is_active())
    }

    pub(crate) fn insert_field(self, fields: &mut Map<String, Value>) {
        if self.is_active()
            && let Ok(value) = serde_json::to_value(self)
        {
            fields.insert(CLOSE_SIZING_FIELD.into(), value);
        }
    }
}

/// Equalizes the same-axis split chain containing `pane` along `dir` inside
/// `screen`, respecting column and row boundaries.
pub(crate) fn equalize_split_chain_in_screen(screen: &mut Screen, pane: PaneId, dir: SplitDir) {
    if screen.layout_columns_active() {
        let Some(col) = screen.layout_column_for_pane_mut(pane) else { return };
        let row_splits: HashSet<SplitId> = col.rows.iter().map(|row| row.id).collect();
        let top = {
            let scoped = row_subtree_ref(&col.root, col, pane);
            highest_same_axis_split_above_pane(scoped, pane, dir, &row_splits)
        };
        if let Some(top_split) = top {
            equalize_from_split_id(&mut col.root, top_split, dir, &row_splits);
        }
    } else {
        let empty = HashSet::new();
        if let Some(top_split) = highest_same_axis_split_above_pane(&screen.root, pane, dir, &empty)
        {
            equalize_from_split_id(&mut screen.root, top_split, dir, &empty);
        }
    }
}

/// Applies `policy` atomically to every surviving screen in `changed_screens`
/// inside `after_state`, using `before_state` to identify closed panes and
/// their pre-close same-axis chains and scrolling-column counts.
pub(crate) fn apply_close_sizing(
    before_state: &State,
    after_state: &mut State,
    changed_screens: &[ScreenId],
    policy: CloseSizingPolicy,
) {
    if !policy.is_active() {
        return;
    }
    for &screen_id in changed_screens {
        let Some(before_screen) = find_screen(before_state, screen_id) else { continue };
        let Some(after_screen) = find_screen_mut(after_state, screen_id) else { continue };
        apply_close_sizing_to_screen(before_screen, after_screen, policy);
    }
}

pub(crate) fn apply_close_sizing_to_screen(
    before_screen: &Screen,
    after_screen: &mut Screen,
    policy: CloseSizingPolicy,
) {
    if !policy.is_active() || after_screen.zoomed_pane.is_some() {
        return;
    }
    let before_panes = before_screen.root.pane_ids_vec();
    let after_panes: HashSet<PaneId> = after_screen.root.pane_ids_vec().into_iter().collect();
    let closed_panes: Vec<PaneId> =
        before_panes.into_iter().filter(|pane| !after_panes.contains(pane)).collect();
    if closed_panes.is_empty() {
        return;
    }

    let mut columns_mutated = false;

    if policy.even {
        for &closed_pane in &closed_panes {
            let Some((old_tree, old_row_splits)) =
                scoped_node_and_row_splits(before_screen, closed_pane)
            else {
                continue;
            };
            let Some((axis, surviving)) = surviving_chain_panes_for_closed(
                old_tree,
                closed_pane,
                &after_panes,
                &old_row_splits,
            ) else {
                continue;
            };
            let Some(&rep) = surviving.first() else { continue };
            let surviving_set: HashSet<PaneId> = surviving.into_iter().collect();
            if after_screen.layout_columns_active() {
                let Some(col) = after_screen.layout_column_for_pane_mut(rep) else { continue };
                let row_splits: HashSet<SplitId> = col.rows.iter().map(|row| row.id).collect();
                let top = {
                    let scoped = row_subtree_ref(&col.root, col, rep);
                    highest_same_axis_split_above_set(scoped, &surviving_set, axis, &row_splits)
                };
                if let Some(top_split) = top {
                    equalize_from_split_id(&mut col.root, top_split, axis, &row_splits);
                    columns_mutated = true;
                }
            } else {
                let empty = HashSet::new();
                if let Some(top_split) = highest_same_axis_split_above_set(
                    &after_screen.root,
                    &surviving_set,
                    axis,
                    &empty,
                ) {
                    equalize_from_split_id(&mut after_screen.root, top_split, axis, &empty);
                }
            }
        }
    }

    if policy.fit_columns && after_screen.layout_columns_active() {
        let before_strip: Vec<f32> = before_screen
            .layout_columns
            .iter()
            .filter(|col| col.dock.is_none())
            .map(|col| col.width)
            .collect();
        let after_strip_count =
            after_screen.layout_columns.iter().filter(|col| col.dock.is_none()).count();
        let before_sum: f32 = before_strip.iter().copied().sum();
        if after_strip_count < before_strip.len()
            && after_strip_count > 0
            && before_sum.is_finite()
            && before_sum <= 1.001
        {
            let share = (1.0 / after_strip_count as f32)
                .clamp(MIN_VIEWPORT_PANE_WIDTH, MAX_VIEWPORT_PANE_WIDTH);
            for col in after_screen.layout_columns.iter_mut().filter(|col| col.dock.is_none()) {
                if (col.width - share).abs() > 0.001 {
                    col.width = share;
                    columns_mutated = true;
                }
            }
        }
    }

    if columns_mutated && after_screen.layout_columns_active() {
        after_screen.sync_layout_column_projection();
    }
}

/// Captures pre-close screen snapshots for `panes` when `close_sizing` is active.
pub(crate) fn capture_screens_for_panes(
    state: &State,
    panes: &[PaneId],
    close_sizing: Option<CloseSizingPolicy>,
) -> Vec<Screen> {
    if !close_sizing.is_some_and(CloseSizingPolicy::is_active) {
        return Vec::new();
    }
    let mut seen = HashSet::new();
    let mut screens = Vec::new();
    for pane in panes {
        if let Some((wi, si)) = state.screen_of(*pane)
            && let Some(screen) = state.workspaces.get(wi).and_then(|w| w.screens.get(si))
            && seen.insert(screen.id)
        {
            screens.push(screen.clone());
        }
    }
    screens
}

/// Applies `close_sizing` to each live screen matching `before_screens`.
pub(crate) fn apply_close_sizing_for_screens(
    state: &mut State,
    before_screens: &[Screen],
    close_sizing: Option<CloseSizingPolicy>,
) {
    let Some(policy) = close_sizing.filter(|policy| policy.is_active()) else { return };
    for before_screen in before_screens {
        if let Some(after_screen) = state
            .workspaces
            .iter_mut()
            .flat_map(|workspace| workspace.screens.iter_mut())
            .find(|screen| screen.id == before_screen.id)
        {
            apply_close_sizing_to_screen(before_screen, after_screen, policy);
        }
    }
}

/// Re-equalizes collapsed source chains (same-screen or cross-screen) and the
/// destination split chain after `move-tab-to-split` / `move-tab-group-to-split`
/// with `sizing: "even"` empties its source pane.
pub(crate) fn re_equalize_after_tab_drag_collapse(
    state: &mut State,
    before_source_screen: Option<&Screen>,
    target_screen: ScreenId,
    new_pane: PaneId,
    dir: SplitDir,
) {
    if let Some(before_src) = before_source_screen
        && let Some(after_src) = find_screen_mut(state, before_src.id)
    {
        apply_close_sizing_to_screen(
            before_src,
            after_src,
            CloseSizingPolicy { even: true, fit_columns: false },
        );
    }
    if let Some(after_target) = find_screen_mut(state, target_screen) {
        equalize_split_chain_in_screen(after_target, new_pane, dir);
        if after_target.layout_columns_active() {
            after_target.sync_layout_column_projection();
        }
    }
}

fn find_screen(state: &State, id: ScreenId) -> Option<&Screen> {
    state
        .workspaces
        .iter()
        .flat_map(|workspace| workspace.screens.iter())
        .find(|screen| screen.id == id)
}

fn find_screen_mut(state: &mut State, id: ScreenId) -> Option<&mut Screen> {
    state
        .workspaces
        .iter_mut()
        .flat_map(|workspace| workspace.screens.iter_mut())
        .find(|screen| screen.id == id)
}

fn scoped_node_and_row_splits(screen: &Screen, pane: PaneId) -> Option<(&Node, HashSet<SplitId>)> {
    if screen.layout_columns_active() {
        let col = screen.layout_columns.iter().find(|col| col.root.contains(pane))?;
        let row_splits = col.rows.iter().map(|row| row.id).collect();
        Some((row_subtree_ref(&col.root, col, pane), row_splits))
    } else {
        screen.root.contains(pane).then(|| (&screen.root, HashSet::new()))
    }
}

fn row_subtree_ref<'a>(mut node: &'a Node, col: &LayoutColumn, target: PaneId) -> &'a Node {
    if col.rows.len() < 2 {
        return node;
    }
    while let Node::Split { id, dir: SplitDir::Down, a, b, .. } = node {
        if !col.is_row_split(*id) {
            break;
        }
        if b.contains(target) {
            return b;
        }
        node = a;
    }
    node
}

fn cell_count(node: &Node, dir: SplitDir, row_splits: &HashSet<SplitId>) -> usize {
    match node {
        Node::Split { id, dir: node_dir, a, b, .. }
            if *node_dir == dir && !row_splits.contains(id) =>
        {
            cell_count(a, dir, row_splits) + cell_count(b, dir, row_splits)
        }
        _ => 1,
    }
}

fn clamp_ratio(ratio: f32) -> f32 {
    if ratio.is_finite() { ratio.clamp(0.05, 0.95) } else { 0.5 }
}

fn equalize_subtree(node: &mut Node, dir: SplitDir, row_splits: &HashSet<SplitId>) {
    let Node::Split { id, dir: node_dir, ratio, a, b, .. } = node else { return };
    if *node_dir != dir || row_splits.contains(id) {
        return;
    }
    let wa = cell_count(a, dir, row_splits) as f64;
    let wb = cell_count(b, dir, row_splits) as f64;
    let total = wa + wb;
    if total > 0.0 {
        *ratio = clamp_ratio((wa / total) as f32);
    }
    equalize_subtree(a, dir, row_splits);
    equalize_subtree(b, dir, row_splits);
}

fn equalize_from_split_id(
    node: &mut Node,
    target_split: SplitId,
    dir: SplitDir,
    row_splits: &HashSet<SplitId>,
) -> bool {
    let Node::Split { id, a, b, .. } = node else { return false };
    if *id == target_split {
        equalize_subtree(node, dir, row_splits);
        return true;
    }
    equalize_from_split_id(a, target_split, dir, row_splits)
        || equalize_from_split_id(b, target_split, dir, row_splits)
}

fn path_to_pane(node: &Node, pane: PaneId, path: &mut Vec<(SplitId, SplitDir)>) -> bool {
    match node {
        Node::Leaf(id) => *id == pane,
        Node::Stack { panes, .. } => panes.contains(&pane),
        Node::Split { id, dir, a, b, .. } => {
            path.push((*id, *dir));
            if path_to_pane(a, pane, path) || path_to_pane(b, pane, path) {
                return true;
            }
            path.pop();
            false
        }
    }
}

fn highest_same_axis_split_above_pane(
    root: &Node,
    pane: PaneId,
    dir: SplitDir,
    row_splits: &HashSet<SplitId>,
) -> Option<SplitId> {
    let mut path = Vec::new();
    if !path_to_pane(root, pane, &mut path) {
        return None;
    }
    let mut top = None;
    for &(split_id, split_dir) in path.iter().rev() {
        if split_dir != dir || row_splits.contains(&split_id) {
            break;
        }
        top = Some(split_id);
    }
    top
}

/// Returns `(axis, surviving_panes)` for `closed_pane`'s same-axis chain in
/// `old_tree`. Prefers `closed_pane`'s immediate sibling; if the entire sibling
/// also closed in a batch close, walks up `closed_pane`'s same-axis ancestors
/// until finding surviving panes in that chain.
fn surviving_chain_panes_for_closed(
    old_tree: &Node,
    closed_pane: PaneId,
    after_panes: &HashSet<PaneId>,
    row_splits: &HashSet<SplitId>,
) -> Option<(SplitDir, Vec<PaneId>)> {
    let mut ancestors: Vec<(SplitId, SplitDir, &Node)> = Vec::new();
    let mut stack_still_occupied = false;
    collect_ancestors_with_sibling(
        old_tree,
        closed_pane,
        after_panes,
        &mut ancestors,
        &mut stack_still_occupied,
    );
    // Closing one pane inside a multi-pane stack keeps the stack cell in its
    // parent split; do not rewrite outer split ratios when the cell survived.
    if stack_still_occupied {
        return None;
    }
    let &(parent_id, axis, immediate_sibling) = ancestors.last()?;
    if row_splits.contains(&parent_id) {
        return None;
    }
    let mut surviving: Vec<PaneId> = immediate_sibling
        .pane_ids_vec()
        .into_iter()
        .filter(|pane| after_panes.contains(pane))
        .collect();
    if !surviving.is_empty() {
        return Some((axis, surviving));
    }
    for &(split_id, split_dir, sibling) in ancestors.iter().rev().skip(1) {
        if split_dir != axis || row_splits.contains(&split_id) {
            break;
        }
        surviving =
            sibling.pane_ids_vec().into_iter().filter(|pane| after_panes.contains(pane)).collect();
        if !surviving.is_empty() {
            return Some((axis, surviving));
        }
    }
    None
}

fn collect_ancestors_with_sibling<'a>(
    node: &'a Node,
    pane: PaneId,
    after_panes: &HashSet<PaneId>,
    out: &mut Vec<(SplitId, SplitDir, &'a Node)>,
    stack_still_occupied: &mut bool,
) -> bool {
    match node {
        Node::Leaf(id) => *id == pane,
        Node::Stack { panes, .. } => {
            if panes.contains(&pane) {
                if panes.iter().any(|other| *other != pane && after_panes.contains(other)) {
                    *stack_still_occupied = true;
                }
                true
            } else {
                false
            }
        }
        Node::Split { id, dir, a, b, .. } => {
            if a.contains(pane) {
                out.push((*id, *dir, b));
                return collect_ancestors_with_sibling(
                    a,
                    pane,
                    after_panes,
                    out,
                    stack_still_occupied,
                );
            }
            if b.contains(pane) {
                out.push((*id, *dir, a));
                return collect_ancestors_with_sibling(
                    b,
                    pane,
                    after_panes,
                    out,
                    stack_still_occupied,
                );
            }
            false
        }
    }
}

/// Finds the lowest common ancestor of `targets` in `root`, then walks up any
/// contiguous `axis`-aligned non-row splits above (and including) that LCA.
fn highest_same_axis_split_above_set(
    root: &Node,
    targets: &HashSet<PaneId>,
    axis: SplitDir,
    row_splits: &HashSet<SplitId>,
) -> Option<SplitId> {
    if targets.is_empty() {
        return None;
    }
    let mut path = Vec::new();
    let lca = find_lca(root, targets, &mut path)?;
    let mut top = match lca {
        Node::Split { id, dir, .. } if *dir == axis && !row_splits.contains(id) => Some(*id),
        _ => None,
    };
    for &(split_id, split_dir) in path.iter().rev() {
        if split_dir != axis || row_splits.contains(&split_id) {
            break;
        }
        top = Some(split_id);
    }
    top
}

fn contains_all(node: &Node, targets: &HashSet<PaneId>) -> bool {
    let present: HashSet<PaneId> = node.pane_ids_vec().into_iter().collect();
    targets.iter().all(|pane| present.contains(pane))
}

fn find_lca<'a>(
    node: &'a Node,
    targets: &HashSet<PaneId>,
    path: &mut Vec<(SplitId, SplitDir)>,
) -> Option<&'a Node> {
    if !contains_all(node, targets) {
        return None;
    }
    if let Node::Split { id, dir, a, b, .. } = node {
        if contains_all(a, targets) {
            path.push((*id, *dir));
            return find_lca(a, targets, path);
        }
        if contains_all(b, targets) {
            path.push((*id, *dir));
            return find_lca(b, targets, path);
        }
    }
    Some(node)
}
