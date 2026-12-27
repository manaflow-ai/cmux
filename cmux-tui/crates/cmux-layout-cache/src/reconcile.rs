//! Fitting the cached layout to what the daemon says exists now, without moving anything that
//! did not have to move. Every pane, tab and row whose id survives keeps its cached geometry
//! exactly (the same `f64`s, not a recomputation that rounds differently). A pane that vanished
//! gives its space to its siblings and a new pane splits its neighbour evenly (the app's default);
//! both come back as transitions so the app animates the change once, after the first frame drew
//! the cached layout, instead of the layout settling over several frames.
use std::collections::{HashMap, HashSet};

use serde::{Deserialize, Serialize};

use crate::model::{
    Axis, EPSILON, Leaf, MAX_DEPTH, PaneKind, PaneNode, Rect, RowHeight, Split, TabSlot,
};

/// The split structure the daemon says exists. Leaves carry the kind, for panes the cache lacks.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum LiveNode {
    Split {
        #[serde(default)]
        axis: Axis,
        #[serde(default)]
        children: Vec<LiveNode>,
    },
    Leaf {
        pane_id: String,
        #[serde(default)]
        kind: PaneKind,
    },
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct LiveTree {
    /// The live pane ids. Used when `root` is absent: the cached structure, pruned to these, with
    /// any id the cache lacks split off its last pane.
    pub panes: Vec<String>,
    pub root: Option<LiveNode>,
    /// The window's content area; absent: the cached tree's bounds.
    pub bounds: Option<Rect>,
    /// The divider between panes, for a split the cache cannot infer it from.
    pub divider: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TransitionKind {
    /// These panes are gone; their siblings grew into their space.
    Removed,
    /// These panes are new; they took an even share of a neighbour.
    Added,
    /// The split structure changed beyond removals and additions (reordered, axis flipped):
    /// these panes were laid out anew, evenly.
    Restructured,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Transition {
    pub kind: TransitionKind,
    pub panes: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Moved {
    pub pane_id: String,
    pub from: Rect,
    pub to: Rect,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Applied {
    /// The tree to show: cached geometry wherever the identity survived.
    pub node: PaneNode,
    /// Empty when the cache matched exactly: the first frame is the final frame.
    pub transitions: Vec<Transition>,
    /// Surviving panes whose frame changed, with both frames, for the one animation.
    pub moved: Vec<Moved>,
}

/// Root-to-leaf child index path in a cached split tree (depth <= `MAX_DEPTH`).
#[derive(Clone, Copy)]
struct LeafPath {
    steps: [usize; MAX_DEPTH],
    len: usize,
}

impl LeafPath {
    fn common_prefix_len(&self, other: &Self) -> usize {
        let max = self.len.min(other.len);
        let mut i = 0;
        while i < max {
            if self.steps.get(i) != other.steps.get(i) {
                break;
            }
            i += 1;
        }
        i
    }
}

struct CachedIndex<'a> {
    list: Vec<&'a Leaf>,
    leaves: HashMap<&'a str, &'a Leaf>,
    paths: Option<HashMap<&'a str, LeafPath>>,
}

fn index_cached_tree(cached: &PaneNode) -> CachedIndex<'_> {
    let mut list = Vec::new();
    let mut leaves = HashMap::new();
    let mut paths = HashMap::new();
    let mut cur = [0usize; MAX_DEPTH];
    let mut can_use_paths = true;

    #[allow(clippy::too_many_arguments)]
    fn walk<'a>(
        node: &'a PaneNode,
        depth: usize,
        cur: &mut [usize; MAX_DEPTH],
        list: &mut Vec<&'a Leaf>,
        leaves: &mut HashMap<&'a str, &'a Leaf>,
        paths: &mut HashMap<&'a str, LeafPath>,
        can_use_paths: &mut bool,
    ) {
        match node {
            PaneNode::Leaf(l) => {
                list.push(l);
                if leaves.insert(l.pane_id.as_str(), l).is_some() {
                    *can_use_paths = false;
                }
                if *can_use_paths {
                    if depth <= MAX_DEPTH {
                        paths.insert(l.pane_id.as_str(), LeafPath { steps: *cur, len: depth });
                    } else {
                        *can_use_paths = false;
                    }
                }
            }
            PaneNode::Split(s) => {
                for (idx, child) in s.children.iter().enumerate() {
                    if let Some(slot) = cur.get_mut(depth) {
                        *slot = idx;
                    } else {
                        *can_use_paths = false;
                    }
                    walk(child, depth + 1, cur, list, leaves, paths, can_use_paths);
                }
            }
        }
    }

    walk(cached, 0, &mut cur, &mut list, &mut leaves, &mut paths, &mut can_use_paths);
    CachedIndex { list, leaves, paths: can_use_paths.then_some(paths) }
}

fn visit_live_leaves<'a>(n: &'a LiveNode, f: &mut impl FnMut(&'a str)) {
    match n {
        LiveNode::Leaf { pane_id, .. } => f(pane_id.as_str()),
        LiveNode::Split { children, .. } => {
            for c in children {
                visit_live_leaves(c, f);
            }
        }
    }
}

/// Fits `cached` to `live`; see the module comment for the rule.
pub fn reconcile(cached: &PaneNode, live: &LiveTree) -> Applied {
    let CachedIndex { list: cached_list, leaves: cached_leaves, paths } = index_cached_tree(cached);
    let derived;
    let root = match &live.root {
        Some(r) => r,
        None => {
            derived = derived_live(cached, &live.panes);
            &derived
        }
    };
    let slot = live.bounds.or_else(|| cached.bounds()).unwrap_or_default();
    let mut ctx = Ctx {
        cached,
        leaves: &cached_leaves,
        paths: paths.as_ref(),
        divider: live.divider,
        restructured: Vec::new(),
    };
    let node = ctx.build(root, slot);

    let mut live_ids: HashSet<&str> = HashSet::with_capacity(cached_list.len());
    let mut added: Vec<String> = Vec::new();
    visit_live_leaves(root, &mut |id| {
        live_ids.insert(id);
        if !cached_leaves.contains_key(id) {
            added.push(id.to_owned());
        }
    });
    let removed: Vec<String> = cached_list
        .iter()
        .filter(|l| !live_ids.contains(l.pane_id.as_str()))
        .map(|l| l.pane_id.clone())
        .collect();
    let mut moved: Vec<Moved> = Vec::new();
    node.visit_leaves(&mut |l| {
        if let Some(c) = cached_leaves.get(l.pane_id.as_str())
            && c.frame != l.frame
        {
            moved.push(Moved { pane_id: l.pane_id.clone(), from: c.frame, to: l.frame });
        }
    });
    let mut transitions = Vec::new();
    for (kind, panes) in [
        (TransitionKind::Removed, removed),
        (TransitionKind::Added, added),
        (TransitionKind::Restructured, std::mem::take(&mut ctx.restructured)),
    ] {
        if !panes.is_empty() {
            transitions.push(Transition { kind, panes });
        }
    }
    Applied { node, transitions, moved }
}

/// The cached structure pruned to `panes` (a split left with one child becomes that child), with
/// each id the cache lacks split off the last pane, side by side.
pub fn derived_live(cached: &PaneNode, panes: &[String]) -> LiveNode {
    let keep: HashSet<&str> = panes.iter().map(String::as_str).collect();
    fn prune(n: &PaneNode, keep: &HashSet<&str>) -> Option<LiveNode> {
        match n {
            PaneNode::Leaf(l) => keep
                .contains(l.pane_id.as_str())
                .then(|| LiveNode::Leaf { pane_id: l.pane_id.clone(), kind: l.kind }),
            PaneNode::Split(s) => {
                let mut kids: Vec<LiveNode> =
                    s.children.iter().filter_map(|c| prune(c, keep)).collect();
                match kids.len() {
                    0 => None,
                    1 => kids.pop(),
                    _ => Some(LiveNode::Split { axis: s.axis, children: kids }),
                }
            }
        }
    }
    let mut cached_ids: HashSet<&str> = HashSet::new();
    cached.visit_leaves(&mut |l| {
        cached_ids.insert(l.pane_id.as_str());
    });
    let new: Vec<LiveNode> = panes
        .iter()
        .filter(|id| !cached_ids.contains(id.as_str()))
        .map(|id| LiveNode::Leaf { pane_id: id.clone(), kind: PaneKind::Other })
        .collect();
    let root = prune(cached, &keep);
    if new.is_empty() {
        return root.unwrap_or(LiveNode::Split { axis: Axis::Horizontal, children: Vec::new() });
    }
    // The new panes split the last pane: replace the last leaf with a split of it and them.
    match root {
        None if new.len() == 1 => new
            .into_iter()
            .next()
            .unwrap_or(LiveNode::Split { axis: Axis::Horizontal, children: Vec::new() }),
        None => LiveNode::Split { axis: Axis::Horizontal, children: new },
        Some(mut r) => {
            fn split_last_leaf(n: &mut LiveNode, new: Vec<LiveNode>) {
                if let LiveNode::Split { children, .. } = n
                    && let Some(tail) = children.last_mut()
                {
                    split_last_leaf(tail, new);
                    return;
                }
                let old = std::mem::replace(
                    n,
                    LiveNode::Split { axis: Axis::Horizontal, children: Vec::new() },
                );
                let mut children = Vec::with_capacity(1 + new.len());
                children.push(old);
                children.extend(new);
                *n = LiveNode::Split { axis: Axis::Horizontal, children };
            }
            split_last_leaf(&mut r, new);
            r
        }
    }
}

struct Ctx<'a> {
    cached: &'a PaneNode,
    leaves: &'a HashMap<&'a str, &'a Leaf>,
    paths: Option<&'a HashMap<&'a str, LeafPath>>,
    divider: f64,
    restructured: Vec<String>,
}

/// A span along one axis: `lo` to `hi`.
#[derive(Clone, Copy)]
struct Span {
    lo: f64,
    hi: f64,
}

fn span(r: &Rect, axis: Axis) -> Span {
    match axis {
        Axis::Horizontal => Span { lo: r.x, hi: r.max_x() },
        Axis::Vertical => Span { lo: r.y, hi: r.max_y() },
    }
}

fn with_span(slot: &Rect, axis: Axis, s: Span) -> Rect {
    match axis {
        Axis::Horizontal => Rect::new(s.lo, slot.y, s.hi - s.lo, slot.height),
        Axis::Vertical => Rect::new(slot.x, s.lo, slot.width, s.hi - s.lo),
    }
}

impl Ctx<'_> {
    fn build(&mut self, live: &LiveNode, slot: Rect) -> PaneNode {
        match live {
            LiveNode::Leaf { pane_id, kind } => match self.leaves.get(pane_id.as_str()) {
                Some(c) => {
                    let mut l = (*c).clone();
                    // Exactly the cached numbers when the place is the same: no rounding drift.
                    if !c.frame.same_place(&slot) {
                        l.frame = slot;
                    }
                    PaneNode::Leaf(l)
                }
                None => PaneNode::Leaf(Leaf {
                    pane_id: pane_id.clone(),
                    kind: *kind,
                    frame: slot,
                    ..Leaf::default()
                }),
            },
            LiveNode::Split { axis, children } if children.is_empty() => {
                PaneNode::Split(Split { axis: *axis, fractions: Vec::new(), children: Vec::new() })
            }
            LiveNode::Split { axis, children } => {
                let (spans, fractions) = match self.matched_spans(*axis, children, slot) {
                    Some(r) => r,
                    None => {
                        let mut survivors = Vec::new();
                        for child in children {
                            visit_live_leaves(child, &mut |id| {
                                if self.leaves.contains_key(id) {
                                    survivors.push(id.to_owned());
                                }
                            });
                        }
                        if survivors.len() > 1 {
                            self.restructured.extend(survivors);
                        }
                        let gap = self.divider;
                        let spans = even(span(&slot, *axis), children.len(), gap);
                        (spans, vec![1.0 / children.len() as f64; children.len()])
                    }
                };
                let kids = children
                    .iter()
                    .zip(&spans)
                    .map(|(c, s)| self.build(c, with_span(&slot, *axis, *s)))
                    .collect();
                PaneNode::Split(Split { axis: *axis, fractions, children: kids })
            }
        }
    }

    /// Resolves the deepest cached split holding all `survivors` and maps each live child with
    /// survivors to a strictly increasing cached child index. Uses precomputed root-to-leaf LCP
    /// paths in O(total_survivors) for well-formed trees.
    fn resolve_split_mapping<'b>(
        &'b self,
        axis: Axis,
        survivors: &[Vec<&str>],
    ) -> Option<(&'b Split, Vec<(usize, usize)>)> {
        if let Some(paths) = self.paths {
            let mut lcp: Option<LeafPath> = None;
            for group in survivors {
                for &id in group {
                    let p = paths.get(id)?;
                    lcp = Some(match lcp {
                        None => *p,
                        Some(mut cur) => {
                            cur.len = cur.common_prefix_len(p);
                            cur
                        }
                    });
                }
            }
            let lcp = lcp?;
            let mut node = self.cached;
            for &step in lcp.steps.get(..lcp.len)? {
                let PaneNode::Split(s) = node else { return None };
                node = s.children.get(step)?;
            }
            let PaneNode::Split(split) = node else { return None };
            if split.axis != axis {
                return None;
            }
            let depth = lcp.len;
            let mut anchors = Vec::with_capacity(survivors.len());
            let mut last: Option<usize> = None;
            for (i, group) in survivors.iter().enumerate() {
                let Some(&first) = group.first() else { continue };
                let j = *paths.get(first)?.steps.get(depth)?;
                if last.is_some_and(|p| j <= p) {
                    return None;
                }
                for &id in group.get(1..).unwrap_or_default() {
                    if paths.get(id)?.steps.get(depth).copied() != Some(j) {
                        return None;
                    }
                }
                last = Some(j);
                anchors.push((i, j));
            }
            return Some((split, anchors));
        }
        // Fallback when `cached` has duplicate pane ids or exceeds `MAX_DEPTH`.
        let all: HashSet<&str> = survivors.iter().flatten().copied().collect();
        let PaneNode::Split(split) = lowest_holding(self.cached, &all)? else { return None };
        if split.axis != axis {
            return None;
        }
        let mut anchors = Vec::with_capacity(survivors.len());
        let mut last: Option<usize> = None;
        for (i, group) in survivors.iter().enumerate() {
            let Some(&first) = group.first() else { continue };
            let j = split.children.iter().position(|c| c.any_leaf(&mut |l| l.pane_id == first))?;
            let inside = split.children.get(j)?;
            if !group.iter().all(|&id| inside.any_leaf(&mut |l| l.pane_id == id))
                || last.is_some_and(|p| j <= p)
            {
                return None;
            }
            last = Some(j);
            anchors.push((i, j));
        }
        Some((split, anchors))
    }

    /// The live children's spans from the cached split they came from, or None when there is
    /// none to follow (no survivors, a different axis, a reordering).
    fn matched_spans(
        &self,
        axis: Axis,
        children: &[LiveNode],
        slot: Rect,
    ) -> Option<(Vec<Span>, Vec<f64>)> {
        let mut survivors: Vec<Vec<&str>> = Vec::with_capacity(children.len());
        let mut non_empty = 0usize;
        for c in children {
            let mut group = Vec::new();
            visit_live_leaves(c, &mut |id| {
                if self.leaves.contains_key(id) {
                    group.push(id);
                }
            });
            if !group.is_empty() {
                non_empty += 1;
            }
            survivors.push(group);
        }
        if non_empty < 2 {
            return None;
        }
        let (split, anchors) = self.resolve_split_mapping(axis, &survivors)?;
        let slots: Vec<Span> =
            split.children.iter().map(|c| span(&c.bounds().unwrap_or_default(), axis)).collect();
        let gap = match slots.as_slice() {
            [first, second, ..] => (second.lo - first.hi).max(0.0),
            _ => self.divider,
        };
        let whole = span(&slot, axis);
        // Each surviving child's span: from its cached start (the first: the slot's start) to just
        // before the next survivor's cached start (the last: the slot's end). Vanished cached
        // children between them are absorbed by the survivor before them.
        let mut spans = vec![Span { lo: 0.0, hi: 0.0 }; children.len()];
        for (k, &(i, j)) in anchors.iter().enumerate() {
            let lo = if k == 0 { whole.lo } else { slots.get(j)?.lo };
            let hi = match anchors.get(k + 1) {
                Some(&(_, next)) => slots.get(next.checked_sub(1)?)?.hi,
                None => whole.hi,
            };
            // New children before the next survivor (or before the first) share this span.
            let group_start = if k == 0 { 0 } else { i };
            let group_end = anchors.get(k + 1).map_or(children.len(), |&(ni, _)| ni);
            let parts = even(Span { lo, hi }, group_end.saturating_sub(group_start), gap);
            for (offset, s) in parts.into_iter().enumerate() {
                if let Some(dst) = spans.get_mut(group_start.saturating_add(offset)) {
                    *dst = s;
                }
            }
        }
        let unchanged = children.len() == split.children.len()
            && anchors.iter().all(|&(i, j)| i == j)
            && slots.first().is_some_and(|first| first.lo == whole.lo)
            && slots.last().is_some_and(|last| (last.hi - whole.hi).abs() < EPSILON);
        let fractions = if unchanged {
            split.fractions.clone()
        } else {
            let total: f64 = spans.iter().map(|s| (s.hi - s.lo).max(0.0)).sum();
            spans
                .iter()
                .map(|s| {
                    if total > 0.0 {
                        (s.hi - s.lo).max(0.0) / total
                    } else {
                        1.0 / spans.len() as f64
                    }
                })
                .collect()
        };
        Some((spans, fractions))
    }
}

/// `n` equal spans with `gap` between them.
fn even(s: Span, n: usize, gap: f64) -> Vec<Span> {
    if n <= 1 {
        return vec![s; n];
    }
    let gap = gap.max(0.0).min((s.hi - s.lo) / (n as f64 - 1.0));
    let each = ((s.hi - s.lo) - gap * (n as f64 - 1.0)) / n as f64;
    (0..n)
        .map(|i| {
            let lo = s.lo + i as f64 * (each + gap);
            let hi = if i == n - 1 { s.hi } else { lo + each };
            Span { lo, hi }
        })
        .collect()
}

/// The deepest cached node whose leaves include every id in `ids` (fallback for malformed trees).
fn lowest_holding<'a>(n: &'a PaneNode, ids: &HashSet<&str>) -> Option<&'a PaneNode> {
    let holds = |n: &PaneNode| {
        let mut have = HashSet::new();
        n.visit_leaves(&mut |l| {
            have.insert(l.pane_id.as_str());
        });
        ids.iter().all(|id| have.contains(id))
    };
    if !holds(n) {
        return None;
    }
    if let PaneNode::Split(s) = n {
        for c in &s.children {
            if let Some(deeper) = lowest_holding(c, ids) {
                return Some(deeper);
            }
        }
    }
    Some(n)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ChangeKind {
    Removed,
    Added,
    Moved,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct StripChange {
    pub id: String,
    pub kind: ChangeKind,
    /// Before (absent for an added tab).
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub from_x: Option<f64>,
    /// After (absent for a removed tab).
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub to_x: Option<f64>,
    pub width: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct StripApplied {
    pub tabs: Vec<TabSlot>,
    /// Only what differs from the cache.
    pub changes: Vec<StripChange>,
}

/// The tab strip for `live` ids in order. Surviving tabs keep their cached width, and their x
/// while nothing before them changed; a gap a closed tab left closes and a new tab takes
/// `default_width` at its place.
pub fn reconcile_strip(cached: &[TabSlot], live: &[String], default_width: f64) -> StripApplied {
    let mut by_id: HashMap<&str, &TabSlot> = HashMap::with_capacity(cached.len());
    for t in cached {
        by_id.insert(t.id.as_str(), t);
    }
    let gap = match cached {
        [first, second, ..] => (second.x - first.x - first.width).max(0.0),
        _ => 0.0,
    };
    let mut x = cached.first().map_or(0.0, |t| t.x);
    let mut tabs = Vec::with_capacity(live.len());
    let mut changes = Vec::new();
    for id in live {
        let slot = match by_id.get(id.as_str()) {
            Some(c) => {
                let at = if (c.x - x).abs() < EPSILON { c.x } else { x };
                if at != c.x {
                    changes.push(StripChange {
                        id: id.clone(),
                        kind: ChangeKind::Moved,
                        from_x: Some(c.x),
                        to_x: Some(at),
                        width: c.width,
                    });
                }
                TabSlot { id: id.clone(), x: at, width: c.width }
            }
            None => {
                changes.push(StripChange {
                    id: id.clone(),
                    kind: ChangeKind::Added,
                    from_x: None,
                    to_x: Some(x),
                    width: default_width,
                });
                TabSlot { id: id.clone(), x, width: default_width }
            }
        };
        x = slot.x + slot.width + gap;
        tabs.push(slot);
    }
    if !cached.is_empty() {
        let mut live_set: HashSet<&str> = HashSet::with_capacity(live.len());
        for id in live {
            live_set.insert(id.as_str());
        }
        for c in cached.iter().filter(|c| !live_set.contains(c.id.as_str())) {
            changes.push(StripChange {
                id: c.id.clone(),
                kind: ChangeKind::Removed,
                from_x: Some(c.x),
                to_x: None,
                width: c.width,
            });
        }
    }
    StripApplied { tabs, changes }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RowsApplied {
    pub rows: Vec<RowHeight>,
    pub added: Vec<String>,
    pub removed: Vec<String>,
}

/// Sidebar rows for `live` ids in order: surviving rows keep their measured height, new rows
/// take `default_height` until measured.
pub fn reconcile_rows(cached: &[RowHeight], live: &[String], default_height: f64) -> RowsApplied {
    let mut by_id: HashMap<&str, f64> = HashMap::with_capacity(cached.len());
    for r in cached {
        by_id.insert(r.id.as_str(), r.height);
    }
    let mut rows = Vec::with_capacity(live.len());
    let mut added = Vec::new();
    let mut live_set: HashSet<&str> =
        if cached.is_empty() { HashSet::new() } else { HashSet::with_capacity(live.len()) };
    for id in live {
        if !cached.is_empty() {
            live_set.insert(id.as_str());
        }
        let height = match by_id.get(id.as_str()).copied() {
            Some(h) => h,
            None => {
                added.push(id.clone());
                default_height
            }
        };
        rows.push(RowHeight { id: id.clone(), height });
    }
    let removed = if cached.is_empty() {
        Vec::new()
    } else {
        cached.iter().filter(|r| !live_set.contains(r.id.as_str())).map(|r| r.id.clone()).collect()
    };
    RowsApplied { rows, added, removed }
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct IdRect {
    pub id: String,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl IdRect {
    pub fn rect(&self) -> Rect {
        Rect::new(self.x, self.y, self.width, self.height)
    }
}

/// How much the layout jumped, like the web's cumulative layout shift: over every id in both,
/// (distance moved / viewport diagonal) * (union of its two rects / viewport area). The distance
/// is the larger of its top-left and bottom-right corners' moves, so a resize counts too. 0 when
/// nothing moved; appearing and vanishing elements are transitions, not shifts.
pub fn shift_score(before: &[IdRect], after: &[IdRect], viewport: &Rect) -> f64 {
    let diagonal = (viewport.width.powi(2) + viewport.height.powi(2)).sqrt();
    let area = viewport.area();
    if diagonal <= 0.0 || area <= 0.0 {
        return 0.0;
    }
    let mut after_map: HashMap<&str, Rect> = HashMap::with_capacity(after.len());
    for r in after {
        after_map.insert(r.id.as_str(), r.rect());
    }
    let mut total = 0.0;
    for b in before {
        let Some(&after_rect) = after_map.get(b.id.as_str()) else { continue };
        let a = b.rect();
        if a == after_rect {
            continue;
        }
        let corner =
            |x0: f64, y0: f64, x1: f64, y1: f64| ((x1 - x0).powi(2) + (y1 - y0).powi(2)).sqrt();
        let moved = corner(a.x, a.y, after_rect.x, after_rect.y).max(corner(
            a.max_x(),
            a.max_y(),
            after_rect.max_x(),
            after_rect.max_y(),
        ));
        if moved == 0.0 {
            continue;
        }
        let union = (a.intersection_area(viewport) + after_rect.intersection_area(viewport)
            - clip_overlap(&a, &after_rect, viewport))
        .max(0.0);
        total += (moved / diagonal) * (union / area);
    }
    total
}

fn clip_overlap(a: &Rect, b: &Rect, viewport: &Rect) -> f64 {
    let x = a.x.max(b.x);
    let y = a.y.max(b.y);
    let w = a.max_x().min(b.max_x()) - x;
    let h = a.max_y().min(b.max_y()) - y;
    if w <= 0.0 || h <= 0.0 { 0.0 } else { Rect::new(x, y, w, h).intersection_area(viewport) }
}

#[cfg(test)]
#[path = "reconcile_tests.rs"]
mod tests;
