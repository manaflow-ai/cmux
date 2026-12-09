//! Exact same-axis pane-share capture and refolding for `closed.reopen`.
//!
//! Closing a pane in a same-axis chain records normalized cell shares on
//! `member["split"]["chain"]`, scoped strictly inside its viewport column and
//! row subtree so column/row compat splits are never crossed. Reopen handles:
//! - **Case A** (single-pane close, unmodified surviving chain matching even,
//!   raw un-equalized, or proportional post-close shares): exact pre-close shares.
//! - **Case B** (post-close user resize or structural change): live surviving
//!   cells scaled by `(1.0 - share)` with the reopened pane at `share`.
//! - **Case C** (multi-pane single-gesture reopen, e.g. Close Other Panes):
//!   when surviving anchors were unmodified before the gesture began, present
//!   recorded cells normalized to `[w_i / sum_present]`.

use std::collections::{HashMap, HashSet};

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::model::{LayoutColumn, Node, Screen, State};
use crate::mux::tab_groups::pane_by_public_id;
use crate::mux::tree_edit::clamp_split_ratio;
use crate::resource::PanePublicId;
use crate::{PaneId, SplitDir, SplitId};

use super::closed_pane_split::SplitPane;

mod capture;
pub(super) use capture::{
    ScopedLayout, compat_split_ids, extract_chain, load_screen_rows, retarget_chain,
    scoped_layout_for_pane,
};

/// Daemon-internal `pane.split` intent field carrying [`ReopenChainPlan`].
pub(crate) const REOPEN_CHAIN_FIELD: &str = "reopen_pane_chain";

/// Absorbs `f32` storage and the client flush tolerance (`0.002`) while
/// staying far below a keyboard resize step (`0.05`).
const MATCH_TOLERANCE: f64 = 0.003;
const RATIO_NOOP_TOLERANCE: f64 = 1e-5;
const SUM_TOLERANCE: f64 = 0.05;
const SHARE_MISMATCH_TOLERANCE: f64 = 0.01;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct ChainCell {
    pub(crate) panes: Vec<String>,
    pub(crate) share: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct PaneChain {
    pub(crate) axis: String,
    pub(crate) share: f64,
    pub(crate) index: usize,
    pub(crate) cells: Vec<ChainCell>,
    /// Half-open `[start, end)` range in `cells` of the immediate sibling subtree.
    pub(crate) sibling_range: [usize; 2],
}

#[derive(Default)]
pub(super) struct ReopenGestureState {
    multi_pane_unmodified: HashMap<String, bool>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct ReopenChainPlan {
    pub(crate) chain: PaneChain,
    pub(crate) multi_pane_unmodified: Option<bool>,
    #[serde(default)]
    pub(crate) reopened_panes: HashMap<String, String>,
}

pub(crate) struct LiveChain {
    axis: SplitDir,
    cells: Vec<ChainCell>,
    /// True when `top` sits beneath a perpendicular split inside an outer
    /// same-axis ancestor or while another recorded cell lives elsewhere in
    /// the scoped tree (so `top` is only a fraction of the recorded chain).
    nested_under_outer_chain: bool,
}

enum AfterCell {
    NewPane,
    Existing(Vec<String>),
}

impl PaneChain {
    pub(crate) fn split_dir(&self) -> Option<SplitDir> {
        match self.axis.as_str() {
            "right" => Some(SplitDir::Right),
            "down" => Some(SplitDir::Down),
            _ => None,
        }
    }

    pub(crate) fn from_json(value: &Value) -> Option<Self> {
        serde_json::from_value::<Self>(value.clone()).ok()?.validate_and_normalize()
    }

    fn validate_and_normalize(mut self) -> Option<Self> {
        let _ = self.split_dir()?;
        let [start, end] = self.sibling_range;
        if self.cells.len() < 2
            || self.index >= self.cells.len()
            || !self.share.is_finite()
            || self.share <= 0.0
            || self.share >= 1.0
            || start >= end
            || end > self.cells.len()
            || (start..end).contains(&self.index)
        {
            return None;
        }
        let mut seen = HashSet::new();
        let mut sum = 0.0_f64;
        for cell in &self.cells {
            if cell.panes.is_empty() || !cell.share.is_finite() || cell.share <= 0.0 {
                return None;
            }
            for pane in &cell.panes {
                if pane.is_empty() || !seen.insert(pane.as_str()) {
                    return None;
                }
            }
            sum += cell.share;
        }
        if !sum.is_finite() || sum <= 0.0 || (sum - 1.0).abs() > SUM_TOLERANCE {
            return None;
        }
        if (self.share - self.cells.get(self.index)?.share).abs() > SHARE_MISMATCH_TOLERANCE {
            return None;
        }
        for cell in &mut self.cells {
            cell.share /= sum;
            if !cell.share.is_finite() || cell.share <= 0.0 {
                return None;
            }
        }
        let share = self.cells.get(self.index)?.share;
        if !share.is_finite() || share <= 0.0 || share >= 1.0 {
            return None;
        }
        self.share = share;
        Some(self)
    }

    pub(super) fn to_json(&self) -> Value {
        json!({
            "axis": self.axis,
            "share": self.share,
            "index": self.index,
            "cells": self.cells,
            "sibling_range": self.sibling_range,
        })
    }
}

impl ReopenGestureState {
    pub(super) fn capture(state: &State, all_members: &[Value], restore: &[Value]) -> Self {
        let group_closed: HashSet<&str> = all_members
            .iter()
            .filter(|m| m["kind"] == "tab" && m["split"].is_object())
            .filter_map(|m| m["pane_id"].as_str())
            .collect();
        let mut multi_pane_unmodified = HashMap::new();
        if group_closed.len() < 2 {
            return Self { multi_pane_unmodified };
        }
        for member in restore {
            let Some(pane_id) = member["pane_id"].as_str() else { continue };
            if multi_pane_unmodified.contains_key(pane_id) {
                continue;
            }
            let Some(chain) =
                member.get("split").and_then(|s| s.get("chain")).and_then(PaneChain::from_json)
            else {
                continue;
            };
            let closed_cells: Vec<usize> = chain
                .cells
                .iter()
                .enumerate()
                .filter(|(_, c)| c.panes.iter().all(|p| group_closed.contains(p.as_str())))
                .map(|(i, _)| i)
                .collect();
            if closed_cells.len() >= 2 {
                let ok = check_gesture_anchors_unmodified(state, member, &chain, &closed_cells);
                multi_pane_unmodified.insert(pane_id.to_string(), ok);
            }
        }
        Self { multi_pane_unmodified }
    }

    pub(super) fn plan_for_member(
        &self,
        state: &State,
        neighbor: PaneId,
        member: &Value,
        reopened_panes: &HashMap<String, SplitPane>,
    ) -> Option<ReopenChainPlan> {
        let split = member.get("split")?;
        if let Some(expected) = split.get("screen").and_then(Value::as_str) {
            let (wi, si) = state.screen_of(neighbor)?;
            if state.workspaces.get(wi)?.screens.get(si)?.public_id.as_str() != expected {
                return None;
            }
        }
        let chain = PaneChain::from_json(split.get("chain")?)?;
        let multi_pane_unmodified =
            member["pane_id"].as_str().and_then(|id| self.multi_pane_unmodified.get(id).copied());
        let remapped = if multi_pane_unmodified.is_some() {
            reopened_panes.iter().map(|(k, v)| (k.clone(), v.pane.clone())).collect()
        } else {
            HashMap::new()
        };
        Some(ReopenChainPlan { chain, multi_pane_unmodified, reopened_panes: remapped })
    }
}

impl ReopenChainPlan {
    pub(crate) fn from_fields(fields: &serde_json::Map<String, Value>) -> Option<Self> {
        let mut plan: Self =
            serde_json::from_value(fields.get(REOPEN_CHAIN_FIELD)?.clone()).ok()?;
        plan.chain = plan.chain.validate_and_normalize()?;
        Some(plan)
    }

    pub(crate) fn insert_field(&self, fields: &mut serde_json::Map<String, Value>) {
        if let Ok(value) = serde_json::to_value(self) {
            fields.insert(REOPEN_CHAIN_FIELD.to_string(), value);
        }
    }

    fn capture_before(
        &self,
        screen: &Screen,
        target: PaneId,
        around: Option<SplitId>,
        dir: SplitDir,
        before_target: bool,
        pane_ids: &HashMap<PaneId, PanePublicId>,
    ) -> Option<LiveChain> {
        let axis = self.chain.split_dir().filter(|&a| a == dir)?;
        let scoped = scoped_node_in_screen(screen, target)?;
        let wrap = around.filter(|split| {
            !is_row_split_for_pane(screen, target, *split)
                && split_matches_around(scoped, *split, target, before_target)
        });
        let mut path = Vec::new();
        let found = match wrap {
            Some(split) => path_to_split(scoped, split, &mut path),
            None => path_to_pane(scoped, target, &mut path),
        };
        if !found {
            return None;
        }
        let top = walk_up_axis(&path, axis)?;
        let top_idx = path.iter().position(|n| std::ptr::eq(*n, top))?;
        let mut cells = Vec::new();
        flatten_live_node(top, axis, 1.0, pane_ids, &mut cells)?;
        let has_axis_ancestor = path
            .get(..top_idx)
            .into_iter()
            .flatten()
            .any(|n| matches!(n, Node::Split { dir, .. } if *dir == axis));
        let top_panes: HashSet<&str> =
            cells.iter().flat_map(|c| c.panes.iter().map(String::as_str)).collect();
        let other_recorded_outside = !has_axis_ancestor
            && scoped.pane_ids_vec().into_iter().filter_map(|p| pane_ids.get(&p)).any(|pub_id| {
                let id = pub_id.as_str();
                !top_panes.contains(id)
                    && self.chain.cells.iter().enumerate().any(|(i, c)| {
                        i != self.chain.index
                            && c.panes.iter().any(|p| {
                                self.reopened_panes.get(p).map(String::as_str).unwrap_or(p.as_str())
                                    == id
                            })
                    })
            });
        Some(LiveChain {
            axis,
            cells,
            nested_under_outer_chain: has_axis_ancestor || other_recorded_outside,
        })
    }

    fn compute_ratios(
        &self,
        before: &LiveChain,
        screen: &Screen,
        new_split: SplitId,
        new_pane: PaneId,
        pane_ids: &HashMap<PaneId, PanePublicId>,
    ) -> Vec<(SplitId, f32)> {
        let Some(axis) = self.chain.split_dir().filter(|&a| a == before.axis) else {
            return Vec::new();
        };
        let Some(scoped_after) = scoped_node_in_screen(screen, new_pane) else { return Vec::new() };
        let mut path = Vec::new();
        if !path_to_split(scoped_after, new_split, &mut path) {
            return Vec::new();
        }
        let Some(top_after) = walk_up_axis(&path, axis) else { return Vec::new() };
        let mut after_cells = Vec::new();
        if !flatten_after_node(top_after, axis, new_pane, pane_ids, &mut after_cells)
            || after_cells.iter().filter(|c| matches!(c, AfterCell::NewPane)).count() != 1
        {
            return Vec::new();
        }
        let Some(weights) = self.target_weights(before, &after_cells) else { return Vec::new() };
        let (mut out, mut cursor) = (Vec::new(), 0);
        if refold_node(top_after, axis, &weights, &mut cursor, &mut out).is_none()
            || cursor != weights.len()
        {
            return Vec::new();
        }
        out
    }

    fn target_weights(&self, before: &LiveChain, after: &[AfterCell]) -> Option<Vec<f64>> {
        if self.multi_pane_unmodified == Some(true)
            && let Some(weights) = self.case_c_weights(after)
        {
            return Some(weights);
        }
        let existing: Vec<&[String]> = after
            .iter()
            .filter_map(|c| match c {
                AfterCell::Existing(p) => Some(p.as_slice()),
                AfterCell::NewPane => None,
            })
            .collect();
        if existing.len() != before.cells.len()
            || existing.iter().zip(&before.cells).any(|(a, b)| *a != b.panes.as_slice())
        {
            return None;
        }
        if self.multi_pane_unmodified.is_none() {
            let rec: Vec<&ChainCell> = self
                .chain
                .cells
                .iter()
                .enumerate()
                .filter(|(i, _)| *i != self.chain.index)
                .map(|(_, c)| c)
                .collect();
            if cells_match_in_order(&before.cells, &rec)
                && matches_unmodified_single_close(&self.chain, &before.cells)
            {
                let new_share = self.chain.cells.get(self.chain.index)?.share;
                let mut iter = rec.into_iter().map(|c| c.share);
                return after
                    .iter()
                    .map(|c| match c {
                        AfterCell::NewPane => Some(new_share),
                        AfterCell::Existing(_) => iter.next(),
                    })
                    .collect();
            }
        }
        // Case B: when wrapped inside a perpendicular split beneath an outer
        // same-axis chain (or with another recorded cell elsewhere in the tree),
        // keep parent-relative `split.ratio` instead of outer `chain.share`.
        if before.cells.len() == 1 && before.nested_under_outer_chain {
            return None;
        }
        // Otherwise scale live surviving cells by (1 - w_c), give reopened pane w_c.
        let w_c = self.chain.share;
        let scale = 1.0 - w_c;
        if !scale.is_finite() || scale <= 0.0 {
            return None;
        }
        let mut iter = before.cells.iter().map(|c| c.share * scale);
        after
            .iter()
            .map(|c| match c {
                AfterCell::NewPane => Some(w_c),
                AfterCell::Existing(_) => iter.next(),
            })
            .collect()
    }

    fn case_c_weights(&self, after: &[AfterCell]) -> Option<Vec<f64>> {
        let mut used = vec![false; self.chain.cells.len()];
        *used.get_mut(self.chain.index)? = true;
        let mut raw = Vec::with_capacity(after.len());
        for cell in after {
            match cell {
                AfterCell::NewPane => raw.push(self.chain.cells.get(self.chain.index)?.share),
                AfterCell::Existing(live) => {
                    let mut matched = None;
                    for (idx, rec) in self.chain.cells.iter().enumerate() {
                        if idx != self.chain.index
                            && rec_intersects_live(rec, live, &self.reopened_panes)
                        {
                            if matched.is_some() {
                                return None;
                            }
                            matched = Some(idx);
                        }
                    }
                    let idx = matched?;
                    let slot = used.get_mut(idx)?;
                    if *slot {
                        return None;
                    }
                    *slot = true;
                    raw.push(self.chain.cells.get(idx)?.share);
                }
            }
        }
        let sum: f64 = raw.iter().sum();
        (sum.is_finite() && sum > 0.0).then(|| raw.into_iter().map(|w| w / sum).collect())
    }
}

/// Inserts `new_pane` beside `target` (optionally wrapping `around`), applies
/// legacy `ratio`, any refolded `plan` ratios, or atomic [`SplitSizingPolicy`]
/// equalization in the same commit, and syncs active viewport column
/// projections.
#[allow(clippy::too_many_arguments)]
pub(crate) fn apply_split_in_screen(
    screen: &mut Screen,
    target: PaneId,
    around: Option<SplitId>,
    new_split: SplitId,
    new_pane: PaneId,
    dir: SplitDir,
    before_target: bool,
    ratio: Option<f32>,
    strict_around: bool,
    plan: Option<&ReopenChainPlan>,
    sizing: Option<crate::state::layout_sizing::SplitSizingPolicy>,
    pane_ids: &HashMap<PaneId, PanePublicId>,
) -> anyhow::Result<()> {
    let before =
        plan.and_then(|p| p.capture_before(screen, target, around, dir, before_target, pane_ids));
    let in_column = screen.layout_columns_active();
    {
        let (root, around) = if in_column {
            let col = screen
                .layout_column_for_pane_mut(target)
                .ok_or_else(|| anyhow::anyhow!("target pane has no viewport column"))?;
            col.creation_order_auto_layout = None;
            let around = around.filter(|s| !col.is_row_split(*s));
            (&mut col.root, around)
        } else {
            (&mut screen.root, around)
        };
        let wrapped = match around {
            Some(split) if strict_around => {
                anyhow::ensure!(
                    !before_target,
                    "bad request: around needs direction \"right\" or \"down\""
                );
                anyhow::ensure!(
                    root.split_around(split, target, new_split, dir, new_pane, false),
                    "bad request: around split {split} does not end at pane {target}"
                );
                true
            }
            Some(split) => {
                root.split_around(split, target, new_split, dir, new_pane, before_target)
            }
            None => false,
        };
        if !wrapped {
            anyhow::ensure!(
                root.split_leaf(target, new_split, dir, new_pane),
                "target pane disappeared from its layout"
            );
            if before_target {
                anyhow::ensure!(
                    root.swap_leaves(target, new_pane),
                    "new split leaves could not be ordered"
                );
            }
        }
        if let Some(new_ratio) = ratio {
            let split_ratio = if before_target { new_ratio } else { 1.0 - new_ratio };
            anyhow::ensure!(
                root.set_split_ratio(new_split, split_ratio),
                "new split ratio could not be applied"
            );
        }
    }
    if let (Some(plan), Some(before)) = (plan, before) {
        let ratios = plan.compute_ratios(&before, screen, new_split, new_pane, pane_ids);
        if in_column {
            if let Some(col) = screen.layout_column_for_pane_mut(new_pane) {
                for (split, r) in ratios {
                    if !col.is_row_split(split) {
                        col.root.set_split_ratio(split, r);
                    }
                }
            }
        } else {
            for (split, r) in ratios {
                screen.root.set_split_ratio(split, r);
            }
        }
    } else if plan.is_none()
        && ratio.is_none()
        && sizing == Some(crate::state::layout_sizing::SplitSizingPolicy::Even)
    {
        crate::state::layout_sizing::equalize_split_chain_in_screen(screen, new_pane, dir);
    }
    if in_column {
        screen.sync_layout_column_projection();
    } else {
        screen.creation_order_auto_layout = None;
    }
    Ok(())
}

// MARK: Live Node helpers & matching

fn scoped_node_in_screen(screen: &Screen, target: PaneId) -> Option<&Node> {
    if screen.layout_columns_active() {
        let col = screen.layout_columns.iter().find(|c| c.root.contains(target))?;
        Some(row_subtree_ref(&col.root, col, target))
    } else {
        screen.root.contains(target).then_some(&screen.root)
    }
}

fn is_row_split_for_pane(screen: &Screen, target: PaneId, split: SplitId) -> bool {
    screen.layout_columns_active()
        && screen
            .layout_columns
            .iter()
            .find(|c| c.root.contains(target))
            .is_some_and(|c| c.is_row_split(split))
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

fn split_matches_around(node: &Node, target: SplitId, edge: PaneId, before: bool) -> bool {
    fn edge_pane(n: &Node, first: bool) -> Option<PaneId> {
        match n {
            Node::Leaf(p) | Node::Stack { expanded: p, .. } => Some(*p),
            Node::Split { a, b, .. } => edge_pane(if first { a } else { b }, first),
        }
    }
    match node {
        Node::Split { id, .. } if *id == target => edge_pane(node, before) == Some(edge),
        Node::Split { a, b, .. } => {
            split_matches_around(a, target, edge, before)
                || split_matches_around(b, target, edge, before)
        }
        _ => false,
    }
}

fn path_to_pane<'a>(node: &'a Node, target: PaneId, path: &mut Vec<&'a Node>) -> bool {
    path.push(node);
    let ok = match node {
        Node::Leaf(id) => *id == target,
        Node::Stack { panes, .. } => panes.contains(&target),
        Node::Split { a, b, .. } => path_to_pane(a, target, path) || path_to_pane(b, target, path),
    };
    if !ok {
        path.pop();
    }
    ok
}

fn path_to_split<'a>(node: &'a Node, target: SplitId, path: &mut Vec<&'a Node>) -> bool {
    let Node::Split { id, a, b, .. } = node else { return false };
    path.push(node);
    if *id == target || path_to_split(a, target, path) || path_to_split(b, target, path) {
        return true;
    }
    path.pop();
    false
}

fn walk_up_axis<'a>(path: &[&'a Node], axis: SplitDir) -> Option<&'a Node> {
    let mut top = *path.last()?;
    for ancestor in path.iter().rev().skip(1) {
        if matches!(ancestor, Node::Split { dir, .. } if *dir == axis) {
            top = *ancestor;
        } else {
            break;
        }
    }
    Some(top)
}

fn flatten_live_node(
    node: &Node,
    axis: SplitDir,
    span: f64,
    pane_ids: &HashMap<PaneId, PanePublicId>,
    out: &mut Vec<ChainCell>,
) -> Option<()> {
    if !span.is_finite() || span <= 0.0 {
        return None;
    }
    if let Node::Split { dir, ratio, a, b, .. } = node
        && *dir == axis
    {
        let r = f64::from(*ratio);
        if !r.is_finite() || r <= 0.0 || r >= 1.0 {
            return None;
        }
        flatten_live_node(a, axis, span * r, pane_ids, out)?;
        return flatten_live_node(b, axis, span * (1.0 - r), pane_ids, out);
    }
    let panes: Option<Vec<String>> =
        node.pane_ids_vec().into_iter().map(|p| Some(pane_ids.get(&p)?.as_str().into())).collect();
    let panes = panes.filter(|p| !p.is_empty())?;
    out.push(ChainCell { panes, share: span });
    Some(())
}

fn flatten_after_node(
    node: &Node,
    axis: SplitDir,
    new_pane: PaneId,
    pane_ids: &HashMap<PaneId, PanePublicId>,
    out: &mut Vec<AfterCell>,
) -> bool {
    match node {
        Node::Split { dir, a, b, .. } if *dir == axis => {
            flatten_after_node(a, axis, new_pane, pane_ids, out)
                && flatten_after_node(b, axis, new_pane, pane_ids, out)
        }
        Node::Leaf(id) if *id == new_pane => {
            out.push(AfterCell::NewPane);
            true
        }
        _ => {
            let mut panes = Vec::new();
            for p in node.pane_ids_vec() {
                if p == new_pane {
                    return false;
                }
                let Some(pub_id) = pane_ids.get(&p) else { return false };
                panes.push(pub_id.as_str().to_string());
            }
            if panes.is_empty() {
                return false;
            }
            out.push(AfterCell::Existing(panes));
            true
        }
    }
}

fn refold_node(
    node: &Node,
    axis: SplitDir,
    weights: &[f64],
    cursor: &mut usize,
    out: &mut Vec<(SplitId, f32)>,
) -> Option<f64> {
    match node {
        Node::Split { id, dir, ratio, a, b, .. } if *dir == axis => {
            let left = refold_node(a, axis, weights, cursor, out)?;
            let right = refold_node(b, axis, weights, cursor, out)?;
            let total = left + right;
            if !total.is_finite() || total <= 0.0 {
                return None;
            }
            let target = clamp_split_ratio((left / total) as f32);
            if (f64::from(target) - f64::from(*ratio)).abs() > RATIO_NOOP_TOLERANCE {
                out.push((*id, target));
            }
            Some(total)
        }
        _ => {
            let w = *weights.get(*cursor)?;
            *cursor += 1;
            (w.is_finite() && w > 0.0).then_some(w)
        }
    }
}

fn shares_close(live: &[ChainCell], reference: &[f64]) -> bool {
    live.len() == reference.len()
        && live
            .iter()
            .zip(reference)
            .all(|(c, t)| t.is_finite() && (c.share - *t).abs() <= MATCH_TOLERANCE)
}

fn rec_intersects_live(rec: &ChainCell, live: &[String], map: &HashMap<String, String>) -> bool {
    rec.panes.iter().any(|p| {
        let translated = map.get(p).map(String::as_str).unwrap_or(p.as_str());
        live.iter().any(|q| q == translated)
    })
}

fn cells_match_in_order(live: &[ChainCell], recorded: &[&ChainCell]) -> bool {
    live.len() == recorded.len()
        && live.iter().enumerate().all(|(i, lc)| {
            recorded
                .iter()
                .enumerate()
                .all(|(j, rc)| (i == j) == lc.panes.iter().any(|p| rc.panes.iter().any(|q| p == q)))
        })
}

fn matches_unmodified_single_close(chain: &PaneChain, live: &[ChainCell]) -> bool {
    let n = chain.cells.len().saturating_sub(1);
    if n == 0 || live.len() != n {
        return false;
    }
    if shares_close(live, &vec![1.0 / (n as f64); n]) {
        return true;
    }
    let Some(w_c) = chain.cells.get(chain.index).map(|c| c.share) else { return false };
    let [s0, s1] = chain.sibling_range;
    let sum_sib: f64 = chain.cells.get(s0..s1).into_iter().flatten().map(|c| c.share).sum();
    if sum_sib.is_finite() && sum_sib > 0.0 {
        let factor = (sum_sib + w_c) / sum_sib;
        let raw: Vec<f64> = chain
            .cells
            .iter()
            .enumerate()
            .filter(|(i, _)| *i != chain.index)
            .map(|(i, c)| if (s0..s1).contains(&i) { c.share * factor } else { c.share })
            .collect();
        if shares_close(live, &raw) {
            return true;
        }
    }
    let rem = 1.0 - w_c;
    if rem.is_finite() && rem > 0.0 {
        let prop: Vec<f64> = chain
            .cells
            .iter()
            .enumerate()
            .filter(|(i, _)| *i != chain.index)
            .map(|(_, c)| c.share / rem)
            .collect();
        if shares_close(live, &prop) {
            return true;
        }
    }
    false
}

fn check_gesture_anchors_unmodified(
    state: &State,
    member: &Value,
    chain: &PaneChain,
    closed_cells: &[usize],
) -> bool {
    let Some(axis) = chain.split_dir() else { return false };
    let (ws_id, scr_id) = (member["workspace_id"].as_str(), member["split"]["screen"].as_str());
    let rec_anchors: Vec<&ChainCell> = chain
        .cells
        .iter()
        .enumerate()
        .filter(|(i, _)| !closed_cells.contains(i))
        .map(|(_, c)| c)
        .collect();
    if rec_anchors.is_empty() {
        return false;
    }
    let (mut live_panes, mut loc) = (Vec::new(), None);
    for anchor in &rec_anchors {
        let before_len = live_panes.len();
        for pub_id in &anchor.panes {
            let Some(pane) = pane_by_public_id(state, pub_id) else { continue };
            let Some((wi, si)) = state.screen_of(pane) else { continue };
            let Some(ws) = state.workspaces.get(wi) else { continue };
            let Some(scr) = ws.screens.get(si) else { continue };
            if ws_id != Some(ws.public_id.as_str())
                || scr_id.is_some_and(|id| id != scr.public_id.as_str())
                || loc.is_some_and(|prev| prev != (wi, si))
            {
                return false;
            }
            loc = Some((wi, si));
            live_panes.push(pane);
        }
        if live_panes.len() == before_len {
            return false;
        }
    }
    let Some((wi, si)) = loc else { return false };
    let Some(screen) = state.workspaces.get(wi).and_then(|w| w.screens.get(si)) else {
        return false;
    };
    let Some(&first) = live_panes.first() else { return false };
    let Some(scoped) = scoped_node_in_screen(screen, first) else { return false };
    if !live_panes.iter().all(|p| scoped.contains(*p)) {
        return false;
    }
    let Some(lca) = lca_path_for_panes(scoped, &live_panes) else { return false };
    if rec_anchors.len() >= 2
        && !matches!(lca.last(), Some(Node::Split { dir, .. }) if *dir == axis)
    {
        return false;
    }
    let Some(top) = walk_up_axis(&lca, axis) else { return false };
    let mut live = Vec::new();
    if flatten_live_node(top, axis, 1.0, &state.resource_indexes.pane_ids, &mut live).is_none()
        || !cells_match_in_order(&live, &rec_anchors)
    {
        return false;
    }
    if shares_close(&live, &vec![1.0 / (rec_anchors.len() as f64); rec_anchors.len()]) {
        return true;
    }
    let anchor_sum: f64 = rec_anchors.iter().map(|c| c.share).sum();
    if anchor_sum.is_finite()
        && anchor_sum > 0.0
        && shares_close(
            &live,
            &rec_anchors.iter().map(|c| c.share / anchor_sum).collect::<Vec<_>>(),
        )
    {
        return true;
    }
    let (Some(&lo), Some(&last)) = (closed_cells.first(), closed_cells.last()) else {
        return false;
    };
    let hi = last + 1;
    if hi - lo != closed_cells.len() {
        return false;
    }
    let closed_sum: f64 = chain.cells.get(lo..hi).into_iter().flatten().map(|c| c.share).sum();
    [lo.checked_sub(1), (hi < chain.cells.len()).then_some(hi)].into_iter().flatten().any(|abs| {
        let raw: Vec<f64> = chain
            .cells
            .iter()
            .enumerate()
            .filter(|(i, _)| !(lo..hi).contains(i))
            .map(|(i, c)| if i == abs { c.share + closed_sum } else { c.share })
            .collect();
        shares_close(&live, &raw)
    })
}

fn lca_path_for_panes<'a>(root: &'a Node, panes: &[PaneId]) -> Option<Vec<&'a Node>> {
    let (&first, rest) = panes.split_first()?;
    let (mut common, mut next) = (Vec::new(), Vec::new());
    if !path_to_pane(root, first, &mut common) {
        return None;
    }
    for &pane in rest {
        next.clear();
        if !path_to_pane(root, pane, &mut next) {
            return None;
        }
        let shared = common.iter().zip(&next).take_while(|(a, b)| std::ptr::eq(**a, **b)).count();
        common.truncate(shared);
        if common.is_empty() {
            return None;
        }
    }
    Some(common)
}
