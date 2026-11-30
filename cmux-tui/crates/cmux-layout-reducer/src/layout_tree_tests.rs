//! The RFD 0199 area 4 bound: a drag tick, a viewport resize and a split or close touch the path and
//! the panes they move, not the screen. `baseline` is today's algorithm (Swift `SplitNode.settingRatio`
//! and `SplitGeometry.layout`, line for line), counted in the same units, so the before and after come
//! from one harness. It is also the oracle: every incremental frame must equal its frame bit for bit.

use super::layout_tree::*;
use crate::geometry::divider_band::DividerBand;
use crate::geometry::{Rect, Size, SplitAxis};
use std::collections::HashMap;

/// Today's algorithm, counted.
mod baseline {
    use super::*;

    #[derive(Default, Debug, Clone, Copy)]
    pub struct Count {
        /// Nodes rebuilt by `settingRatio`, walked by `collectMinimums` and by the layout pass.
        pub visits: u64,
        /// Panes `reconcile` places: every pane on the screen.
        pub frame_applies: u64,
    }

    pub struct Laid {
        pub panes: HashMap<String, Rect>,
        pub dividers: Vec<Divider>,
    }

    /// `settingRatio(_:for:)`: rebuilds every node.
    pub fn setting_ratio(node: &TreeNode, value: f64, id: &str, count: &mut Count) -> TreeNode {
        count.visits += 1;
        match node {
            TreeNode::Leaf { .. } => node.clone(),
            TreeNode::Split { split, axis, ratio, a, b } => TreeNode::Split {
                split: split.clone(),
                axis: *axis,
                ratio: if split == id { value } else { *ratio },
                a: Box::new(if split == id {
                    (**a).clone()
                } else {
                    setting_ratio(a, value, id, count)
                }),
                b: Box::new(if split == id {
                    (**b).clone()
                } else {
                    setting_ratio(b, value, id, count)
                }),
            },
        }
    }

    fn minimums(
        node: &TreeNode,
        style: &TreeStyle,
        out: &mut HashMap<usize, (Size, Size)>,
        count: &mut Count,
    ) -> Size {
        count.visits += 1;
        match node {
            TreeNode::Leaf { .. } => style.minimum_pane,
            TreeNode::Split { axis, a, b, .. } => {
                let first = minimums(a, style, out, count);
                let second = minimums(b, style, out, count);
                // Keyed by node, not id: a repeated split id gets its own minimums, as Swift's recursive
                // fallback gives.
                out.insert(node as *const TreeNode as usize, (first, second));
                combine(first, second, *axis, style.divider_thickness)
            }
        }
    }

    /// `SplitGeometry.layout`: a minimums pass, then a frames pass, over the whole tree.
    pub fn layout(node: &TreeNode, rect: Rect, style: &TreeStyle, count: &mut Count) -> Laid {
        let mut mins = HashMap::new();
        minimums(node, style, &mut mins, count);
        let mut laid = Laid { panes: HashMap::new(), dividers: Vec::new() };
        pass(node, rect, style, &mins, &mut laid, count);
        count.frame_applies += laid.panes.len() as u64;
        laid
    }

    fn pass(
        node: &TreeNode,
        rect: Rect,
        style: &TreeStyle,
        mins: &HashMap<usize, (Size, Size)>,
        laid: &mut Laid,
        count: &mut Count,
    ) {
        count.visits += 1;
        match node {
            TreeNode::Leaf { pane } => {
                laid.panes.insert(pane.clone(), rect);
            }
            TreeNode::Split { split, axis, ratio, a, b } => {
                let t = style.divider_thickness;
                let horizontal = *axis == SplitAxis::Horizontal;
                let extent = if horizontal { rect.width() } else { rect.height() };
                let available = f64::max(0., extent - t);
                let (ma, mb) = mins[&(node as *const TreeNode as usize)];
                let minimum_a = extent_along(ma, *axis);
                let minimum_b = extent_along(mb, *axis);
                let ae = first_extent(*ratio, available, minimum_a, minimum_b, style.scale);
                let (ar, line, br) = if horizontal {
                    let line = Rect::new(rect.min_x() + ae, rect.min_y(), t, rect.height());
                    (
                        Rect::new(rect.min_x(), rect.min_y(), ae, rect.height()),
                        line,
                        Rect::new(
                            line.max_x(),
                            rect.min_y(),
                            f64::max(0., rect.max_x() - line.max_x()),
                            rect.height(),
                        ),
                    )
                } else {
                    let line = Rect::new(rect.min_x(), rect.min_y() + ae, rect.width(), t);
                    (
                        Rect::new(rect.min_x(), rect.min_y(), rect.width(), ae),
                        line,
                        Rect::new(
                            rect.min_x(),
                            line.max_y(),
                            rect.width(),
                            f64::max(0., rect.max_y() - line.max_y()),
                        ),
                    )
                };
                let hit = DividerBand::new(
                    *axis,
                    if horizontal { line.mid_x() } else { line.mid_y() },
                    t,
                    style.divider_hit_thickness,
                    if horizontal { rect.min_y() } else { rect.min_x() },
                    if horizontal { rect.height() } else { rect.width() },
                    style.scale,
                )
                .hit;
                laid.dividers.push(Divider {
                    // struct-literal-ok: baseline builds the same Divider the tree does; tests compare field for field
                    id: split.clone(),
                    axis: *axis,
                    frame: line,
                    hit_frame: hit,
                    container: rect,
                    minimum_a,
                    minimum_b,
                });
                pass(a, ar, style, mins, laid, count);
                pass(b, br, style, mins, laid, count);
            }
        }
    }

    /// One drag tick today: `settingRatio`, then `ScreenGeometry.compute` over the screen.
    pub fn drag_tick(
        tree: &TreeNode,
        split: &str,
        ratio: f64,
        viewport: Rect,
        style: &TreeStyle,
    ) -> (TreeNode, Count) {
        let mut count = Count::default();
        let next = setting_ratio(tree, ratio, split, &mut count);
        layout(&next, viewport, style, &mut count);
        (next, count)
    }
}

// MARK: trees

fn leaf(n: usize) -> TreeNode {
    TreeNode::Leaf { pane: format!("p{n}") }
}

/// `n` panes, halved alternately across and down.
fn balanced(n: usize) -> TreeNode {
    fn build(lo: usize, hi: usize, depth: usize) -> TreeNode {
        if hi - lo == 1 {
            return leaf(lo);
        }
        let mid = lo + (hi - lo) / 2;
        TreeNode::Split {
            split: format!("s{lo}-{hi}"),
            axis: if depth % 2 == 0 { SplitAxis::Horizontal } else { SplitAxis::Vertical },
            ratio: (mid - lo) as f64 / (hi - lo) as f64,
            a: Box::new(build(lo, mid, depth + 1)),
            b: Box::new(build(mid, hi, depth + 1)),
        }
    }
    build(0, n, 0)
}

/// `n` panes in one same-axis chain: the deepest tree for its size.
fn chain(n: usize) -> TreeNode {
    let mut node = leaf(n - 1);
    for i in (0..n - 1).rev() {
        node = TreeNode::Split {
            split: format!("c{i}"),
            axis: SplitAxis::Horizontal,
            ratio: 1. / (n - i) as f64,
            a: Box::new(leaf(i)),
            b: Box::new(node),
        };
    }
    node
}

/// The deepest split whose children are both leaves.
fn deepest_two_leaf_split(node: &TreeNode) -> Option<(String, usize)> {
    match node {
        TreeNode::Leaf { .. } => None,
        TreeNode::Split { split, a, b, .. } => {
            let below = [deepest_two_leaf_split(a), deepest_two_leaf_split(b)]
                .into_iter()
                .flatten()
                .max_by_key(|(_, depth)| *depth)
                .map(|(id, depth)| (id, depth + 1));
            below.or_else(|| {
                matches!((&**a, &**b), (TreeNode::Leaf { .. }, TreeNode::Leaf { .. }))
                    .then(|| (split.clone(), 1))
            })
        }
    }
}

fn count_panes(node: &TreeNode) -> usize {
    match node {
        TreeNode::Leaf { .. } => 1,
        TreeNode::Split { a, b, .. } => count_panes(a) + count_panes(b),
    }
}

/// A style whose minimums fit `n` panes in [`VIEWPORT`], so a drag moves panes.
fn style() -> TreeStyle {
    TreeStyle { minimum_pane: Size { width: 2., height: 2. }, ..TreeStyle::default() }
}

const VIEWPORT: Rect = Rect::new(0., 0., 16_000., 9_000.);

fn tree(node: &TreeNode) -> LayoutTree {
    LayoutTree::new(Some(node), VIEWPORT, style()).expect("tree").0
}

/// The RFD bound for a change that lays out `k` panes below a node `depth` levels down.
fn within_bound(visits: u64, depth: usize, k: usize) -> bool {
    visits <= 4 * (depth + k) as u64
}

fn assert_same_frames(tree: &LayoutTree, value: &TreeNode, context: &str) {
    let mut count = baseline::Count::default();
    let expected = baseline::layout(value, tree.viewport(), &style(), &mut count);
    assert_eq!(tree.pane_count(), expected.panes.len(), "{context}: pane count");
    for (pane, rect) in &expected.panes {
        assert_eq!(tree.pane_rect(pane).as_ref(), Some(rect), "{context}: pane {pane}");
    }
    for divider in &expected.dividers {
        assert_eq!(tree.divider(&divider.id), Some(divider), "{context}: divider {}", divider.id);
    }
}

// MARK: the bound

struct Row {
    shape: &'static str,
    panes: usize,
    before: u64,
    after: u64,
    after_applies: u64,
}

fn drag_row(shape: &'static str, value: TreeNode) -> Row {
    let panes = count_panes(&value);
    let (split, depth) = deepest_two_leaf_split(&value).expect("a split");
    let old = {
        let t = tree(&value);
        t.ratio(&split).expect("ratio")
    };
    let next_ratio = if old < 0.5 { old + 0.2 } else { old - 0.2 };
    let (_, before) = baseline::drag_tick(&value, &split, next_ratio, VIEWPORT, &style());

    let mut t = tree(&value);
    let changes = t.set_ratio(&split, next_ratio).expect("set");
    let ops = t.last_ops();
    let k = t.panes_under(&split).len();
    assert!(within_bound(ops.visits, depth, k), "{shape} {panes}: {ops:?} depth {depth} k {k}");
    assert!(ops.frame_applies <= k as u64, "{shape} {panes}: {ops:?} k {k}");
    assert!(!changes.panes.is_empty(), "{shape} {panes}: the drag moved nothing");
    // The bound has teeth: today's tick breaks it.
    assert!(
        !within_bound(before.visits, depth, k),
        "{shape} {panes}: baseline {before:?} within bound"
    );
    assert!(before.frame_applies > k as u64);
    Row { shape, panes, before: before.visits, after: ops.visits, after_applies: ops.frame_applies }
}

#[test]
fn drag_tick_touches_depth_not_screen() {
    let mut rows = Vec::new();
    for n in [20, 200, 2_000] {
        rows.push(drag_row("balanced", balanced(n)));
    }
    for n in [20, 200] {
        rows.push(drag_row("chain", chain(n)));
    }
    for row in &rows {
        eprintln!(
            "drag tick {:>8} {:>5} panes: before {:>6} visits / {:>5} applies, after {:>4} visits / {} applies",
            row.shape, row.panes, row.before, row.panes, row.after, row.after_applies
        );
    }
    let balanced_20 = rows[0].after as f64;
    let balanced_200 = rows[1].after as f64;
    let balanced_2000 = rows[2].after as f64;
    assert!(balanced_200 / balanced_20 <= 1.5, "200/20 = {}", balanced_200 / balanced_20);
    assert!(balanced_2000 / balanced_20 <= 2.0, "2000/20 = {}", balanced_2000 / balanced_20);
    // Today's cost grows with the screen: 10x panes, about 10x visits.
    assert!(rows[1].before as f64 / rows[0].before as f64 >= 8.);
}

#[test]
fn viewport_resize_skips_unchanged_subtrees_and_keeps_minimums() {
    for n in [20, 200, 2_000] {
        let value = balanced(n);
        let mut t = tree(&value);

        // The same viewport: nothing to do.
        let changes = t.resize(VIEWPORT);
        assert_eq!(t.last_ops(), Ops::default(), "{n}");
        assert!(changes.panes.is_empty());

        // A resize that moves every pane costs at most every node, and no minimum.
        let changes = t.resize(Rect::new(0., 0., 15_000., 8_000.));
        let ops = t.last_ops();
        assert_eq!(ops.minimum_updates, 0, "{n}");
        assert!(ops.visits <= 2 * changes.panes.len() as u64, "{n}: {ops:?}");
        assert_same_frames(&t, &value, "resize");

        // A move with the same size changes every rect, but never a minimum.
        let changes = t.resize(Rect::new(10., 0., 15_000., 8_000.));
        assert_eq!(t.last_ops().minimum_updates, 0);
        assert_eq!(changes.panes.len(), n);

        let mut before = baseline::Count::default();
        baseline::layout(&value, t.viewport(), &style(), &mut before);
        eprintln!(
            "resize {n:>5} panes: before {:>6} visits, after {:>6} visits, 0 minimum updates",
            before.visits, ops.visits
        );
        assert!(ops.visits < before.visits);
    }
}

#[test]
fn resize_of_a_chain_at_its_minimums_moves_only_the_last_pane() {
    // 200 panes side by side, every split at ratio 0: each leading pane is pinned at its minimum, so a
    // wider window moves only the trailing pane, and only it is handed back.
    let mut value = leaf(199);
    for i in (0..199).rev() {
        value = TreeNode::Split {
            split: format!("c{i}"),
            axis: SplitAxis::Horizontal,
            ratio: 0.,
            a: Box::new(leaf(i)),
            b: Box::new(value),
        };
    }
    let mut t = tree(&value);
    t.resize(Rect::new(0., 0., 1_200., 900.));
    assert_same_frames(&t, &value, "chain at minimums");
    let changes = t.resize(Rect::new(0., 0., 1_300., 900.));
    let ops = t.last_ops();
    eprintln!("resize pinned chain 200: {} pane moved, {} visits", changes.panes.len(), ops.visits);
    assert_eq!(changes.panes.len(), 1);
    assert_eq!(changes.panes[0].0, "p199");
    assert_eq!(ops.frame_applies, 1);
    assert!(ops.visits <= 200, "{ops:?}");
    assert_same_frames(&t, &value, "chain resize");
}

#[test]
fn split_and_close_update_minimums_on_the_path_only() {
    for n in [20, 200, 2_000] {
        let value = balanced(n);
        let mut t = tree(&value);
        let target = "p7";
        let depth = t.depth_of_pane(target).expect("depth");

        let changes = t
            .split_pane(target, "new-split", SplitAxis::Vertical, 0.5, "new-pane", false)
            .expect("split");
        let split_ops = t.last_ops();
        assert!(
            split_ops.minimum_updates <= (depth + 1) as u64,
            "{n}: {split_ops:?} depth {depth}"
        );
        assert!(within_bound(split_ops.visits, depth + 1, 2), "{n}: {split_ops:?}");
        assert!(changes.panes.len() <= 2, "{n}: {:?}", changes.panes);
        assert_same_frames(&t, &t.to_tree().expect("tree"), "split");

        let changes = t.remove_pane("new-pane").expect("close");
        let close_ops = t.last_ops();
        assert!(close_ops.minimum_updates <= depth as u64, "{n}: {close_ops:?}");
        assert!(within_bound(close_ops.visits, depth, 1), "{n}: {close_ops:?}");
        assert_eq!(changes.removed_panes, vec!["new-pane".to_owned()]);
        assert_eq!(changes.removed_dividers, vec!["new-split".to_owned()]);
        assert_eq!(t.to_tree().as_ref(), Some(&value));
        assert_same_frames(&t, &value, "close");

        // Today: rebuild the value (`replacingLeaf` / `removing`, every node) and lay out the screen.
        let nodes = 2 * n as u64 - 1;
        let mut before = baseline::Count { visits: nodes, ..Default::default() };
        baseline::layout(&value, VIEWPORT, &style(), &mut before);
        eprintln!(
            "split {n:>5} panes: before {:>6} visits, after {:>3} visits + {:>2} minimum updates; close after {:>3} + {:>2}",
            before.visits,
            split_ops.visits,
            split_ops.minimum_updates,
            close_ops.visits,
            close_ops.minimum_updates
        );
    }
}

// MARK: the oracle

struct Lcg(u64);

impl Lcg {
    fn next(&mut self) -> u64 {
        self.0 =
            self.0.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
        self.0 >> 33
    }
    fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
    fn ratio(&mut self) -> f64 {
        0.05 + (self.next() % 9_001) as f64 / 10_000.
    }
}

fn random_tree(rng: &mut Lcg, panes: &mut usize, splits: &mut usize, budget: usize) -> TreeNode {
    if budget <= 1 || rng.below(4) == 0 {
        *panes += 1;
        return leaf(*panes);
    }
    *splits += 1;
    // Now and then a repeated split id (`split@<firstPane>` from a daemon without split ids).
    let id = if rng.below(10) == 0 { "dup".to_owned() } else { format!("r{splits}") };
    let left = 1 + rng.below(budget - 1);
    TreeNode::Split {
        split: id,
        axis: if rng.below(2) == 0 { SplitAxis::Horizontal } else { SplitAxis::Vertical },
        ratio: rng.ratio(),
        a: Box::new(random_tree(rng, panes, splits, left)),
        b: Box::new(random_tree(rng, panes, splits, budget - left)),
    }
}

fn all_splits(node: &TreeNode, out: &mut Vec<String>) {
    if let TreeNode::Split { split, a, b, .. } = node {
        out.push(split.clone());
        all_splits(a, out);
        all_splits(b, out);
    }
}

fn all_panes(node: &TreeNode, out: &mut Vec<String>) {
    match node {
        TreeNode::Leaf { pane } => out.push(pane.clone()),
        TreeNode::Split { a, b, .. } => {
            all_panes(a, out);
            all_panes(b, out);
        }
    }
}

#[test]
fn incremental_frames_equal_full_layout_on_random_trees() {
    let mut rng = Lcg(0x0199);
    for case in 0..1_000 {
        let (mut panes, mut splits) = (0, 0);
        let budget = 2 + rng.below(40);
        let mut value = random_tree(&mut rng, &mut panes, &mut splits, budget);
        // Small viewports and large minimums too, so the proportional (does-not-fit) path runs.
        let style = if rng.below(3) == 0 { TreeStyle::default() } else { style() };
        let viewport = Rect::new(
            rng.below(50) as f64,
            rng.below(50) as f64,
            200. + rng.below(3_000) as f64,
            150. + rng.below(2_000) as f64,
        );
        let (mut t, initial) = LayoutTree::new(Some(&value), viewport, style).expect("tree");
        assert_eq!(initial.panes.len(), count_panes(&value));
        let check = |t: &LayoutTree, value: &TreeNode, step: &str| {
            let mut count = baseline::Count::default();
            let expected = baseline::layout(value, t.viewport(), &style, &mut count);
            for (pane, rect) in &expected.panes {
                assert_eq!(
                    t.pane_rect(pane).as_ref(),
                    Some(rect),
                    "case {case} {step}: pane {pane}"
                );
            }
            assert_eq!(t.to_tree().as_ref(), Some(value), "case {case} {step}: tree");
        };
        check(&t, &value, "initial");
        for step in 0..6 {
            match rng.below(4) {
                0 | 1 => {
                    let mut ids = Vec::new();
                    all_splits(&value, &mut ids);
                    if ids.is_empty() {
                        continue;
                    }
                    let id = ids[rng.below(ids.len())].clone();
                    let ratio = rng.ratio();
                    let before: HashMap<String, Rect> = {
                        let mut ps = Vec::new();
                        all_panes(&value, &mut ps);
                        ps.into_iter()
                            .map(|p| (p.clone(), t.pane_rect(&p).expect("rect")))
                            .collect()
                    };
                    let changes = t.set_ratio(&id, ratio).expect("set");
                    let mut c = baseline::Count::default();
                    value = baseline::setting_ratio(&value, ratio, &id, &mut c);
                    check(&t, &value, &format!("ratio {step}"));
                    // Exactly the panes that moved are handed back.
                    let moved: Vec<&String> = before
                        .iter()
                        .filter(|(p, r)| t.pane_rect(p).as_ref() != Some(r))
                        .map(|(p, _)| p)
                        .collect();
                    assert_eq!(changes.panes.len(), moved.len(), "case {case}: changed set");
                }
                2 => {
                    let viewport = Rect::new(
                        0.,
                        0.,
                        200. + rng.below(3_000) as f64,
                        150. + rng.below(2_000) as f64,
                    );
                    t.resize(viewport);
                    check(&t, &value, &format!("resize {step}"));
                }
                _ => {
                    let mut ps = Vec::new();
                    all_panes(&value, &mut ps);
                    if ps.len() > 1 && rng.below(2) == 0 {
                        let pane = ps[rng.below(ps.len())].clone();
                        t.remove_pane(&pane).expect("close");
                        value = remove(&value, &pane).expect("not the last");
                    } else {
                        let pane = ps[rng.below(ps.len())].clone();
                        let new_pane = format!("n{case}-{step}");
                        let id = format!("ns{case}-{step}");
                        let axis = if rng.below(2) == 0 {
                            SplitAxis::Horizontal
                        } else {
                            SplitAxis::Vertical
                        };
                        let ratio = rng.ratio();
                        let first = rng.below(2) == 0;
                        t.split_pane(&pane, &id, axis, ratio, &new_pane, first).expect("split");
                        value = split(&value, &pane, &id, axis, ratio, &new_pane, first);
                    }
                    check(&t, &value, &format!("structural {step}"));
                }
            }
        }
    }
}

/// `SplitNode.removing(_:)`.
fn remove(node: &TreeNode, pane: &str) -> Option<TreeNode> {
    match node {
        TreeNode::Leaf { pane: p } => (p != pane).then(|| node.clone()),
        TreeNode::Split { split, axis, ratio, a, b } => {
            let Some(first) = remove(a, pane) else { return Some((**b).clone()) };
            let Some(second) = remove(b, pane) else { return Some((**a).clone()) };
            Some(TreeNode::Split {
                split: split.clone(),
                axis: *axis,
                ratio: *ratio,
                a: Box::new(first),
                b: Box::new(second),
            })
        }
    }
}

/// `SplitNode.replacingLeaf(_:with:)` with a new split.
fn split(
    node: &TreeNode,
    pane: &str,
    id: &str,
    axis: SplitAxis,
    ratio: f64,
    new_pane: &str,
    first: bool,
) -> TreeNode {
    match node {
        TreeNode::Leaf { pane: p } if p == pane => {
            let old = Box::new(node.clone());
            let new = Box::new(TreeNode::Leaf { pane: new_pane.to_owned() });
            let (a, b) = if first { (new, old) } else { (old, new) };
            TreeNode::Split { split: id.to_owned(), axis, ratio, a, b }
        }
        TreeNode::Leaf { .. } => node.clone(),
        TreeNode::Split { split: s, axis: x, ratio: r, a, b } => TreeNode::Split {
            split: s.clone(),
            axis: *x,
            ratio: *r,
            a: Box::new(split(a, pane, id, axis, ratio, new_pane, first)),
            b: Box::new(split(b, pane, id, axis, ratio, new_pane, first)),
        },
    }
}

#[test]
fn unknown_ids_and_empty_tree() {
    let (mut t, changes) = LayoutTree::new(None, VIEWPORT, style()).expect("empty");
    assert!(changes.panes.is_empty());
    assert_eq!(t.set_ratio("x", 0.5), Err(TreeError::UnknownSplit("x".into())));
    assert_eq!(t.remove_pane("p"), Err(TreeError::UnknownPane("p".into())));
    let mut t2 = tree(&balanced(4));
    assert_eq!(
        t2.split_pane("p0", "s", SplitAxis::Vertical, 0.5, "p1", false),
        Err(TreeError::DuplicatePane("p1".into()))
    );
    let generation = t2.generation();
    let ratio = t2.ratio("s0-4").expect("ratio");
    assert!(t2.set_ratio("s0-4", ratio).expect("same").panes.is_empty());
    assert_eq!(t2.generation(), generation, "an unchanged ratio is not a change");
    let mut single = tree(&leaf(0));
    let changes = single.remove_pane("p0").expect("close");
    assert_eq!(changes.removed_panes, vec!["p0".to_owned()]);
    assert_eq!(single.to_tree(), None);
}
