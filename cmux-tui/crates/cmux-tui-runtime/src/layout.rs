//! Pure layout math shared by frontends: a screen's split tree plus a
//! rectangle produce pane rects that tile the area exactly.

use std::collections::{BTreeMap, HashSet};

use crate::{Node, PaneId, SplitDir, SplitId, ViewportColumn};

pub const DEFAULT_VIEWPORT_PANE_WIDTH: f32 = 2.0 / 3.0;
pub const MIN_VIEWPORT_PANE_WIDTH: f32 = 0.1;
pub const MAX_VIEWPORT_PANE_WIDTH: f32 = 1.0;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Rect {
    pub x: u16,
    pub y: u16,
    pub width: u16,
    pub height: u16,
}

impl Rect {
    pub fn contains(&self, x: u16, y: u16) -> bool {
        x >= self.x
            && x < self.x.saturating_add(self.width)
            && y >= self.y
            && y < self.y.saturating_add(self.height)
    }
}

/// A pane rectangle in a horizontally extended viewport.
///
/// Terminal-local dimensions remain `u16`, but horizontal position and
/// extent use `u64` so an arbitrary number of columns never collapse onto
/// `u16::MAX`. Frontends narrow these coordinates only after viewport clipping.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct VirtualRect {
    pub x: u64,
    pub y: u16,
    pub width: u64,
    pub height: u16,
}

impl VirtualRect {
    pub fn contains(&self, x: u64, y: u16) -> bool {
        x >= self.x
            && x < self.x.saturating_add(self.width)
            && y >= self.y
            && y < self.y.saturating_add(self.height)
    }
}

impl From<Rect> for VirtualRect {
    fn from(rect: Rect) -> Self {
        Self { x: u64::from(rect.x), y: rect.y, width: u64::from(rect.width), height: rect.height }
    }
}

/// Bounding geometry for one horizontal viewport column.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ViewportColumnRect {
    pub owner: ViewportColumn,
    /// Any visible pane in the column, suitable for pane-addressed commands.
    pub representative: PaneId,
    pub rect: VirtualRect,
}

#[derive(Debug, Default)]
pub struct LayoutResult {
    pub panes: Vec<(PaneId, Rect)>,
    /// Pane rows that represent collapsed Zellij stack headers rather than
    /// terminal content.
    pub stacked_headers: HashSet<PaneId>,
    /// Horizontal extent occupied by the layout, including viewport columns.
    pub virtual_width: u16,
}

impl LayoutResult {
    pub fn rect_of(&self, pane: PaneId) -> Option<Rect> {
        self.panes.iter().find(|(id, _)| *id == pane).map(|(_, r)| *r)
    }

    pub fn pane_at(&self, x: u16, y: u16) -> Option<PaneId> {
        self.panes.iter().find(|(_, r)| r.contains(x, y)).map(|(id, _)| *id)
    }

    /// Best pane in a direction from `from`, matching the cmux app's
    /// bonsplit neighbor heuristic: greater perpendicular overlap wins,
    /// then smaller axial gap. No wraparound.
    pub fn neighbor(&self, from: PaneId, dx: i32, dy: i32) -> Option<PaneId> {
        directional_neighbor(&self.panes, from, dx, dy)
    }

    /// Zellij-style directional focus: among panes that share the requested
    /// edge, return the one focused most recently.
    pub fn neighbor_by_recency<R: Ord>(
        &self,
        from: PaneId,
        dx: i32,
        dy: i32,
        recency: impl Fn(PaneId) -> R,
    ) -> Option<PaneId> {
        directional_neighbor_by_recency(&self.panes, from, dx, dy, recency)
    }
}

#[derive(Debug, Default)]
pub struct ViewportLayoutResult {
    pub panes: Vec<(PaneId, VirtualRect)>,
    /// Column bounds emitted during the same traversal as `panes`.
    pub columns: Vec<ViewportColumnRect>,
    /// Pane rows that represent collapsed Zellij stack headers rather than
    /// terminal content.
    pub stacked_headers: HashSet<PaneId>,
    /// Horizontal extent occupied by all viewport columns.
    pub virtual_width: u64,
}

impl ViewportLayoutResult {
    pub fn rect_of(&self, pane: PaneId) -> Option<VirtualRect> {
        self.panes.iter().find(|(id, _)| *id == pane).map(|(_, rect)| *rect)
    }

    pub fn pane_at(&self, x: u64, y: u16) -> Option<PaneId> {
        self.panes.iter().find(|(_, rect)| rect.contains(x, y)).map(|(id, _)| *id)
    }

    pub fn neighbor(&self, from: PaneId, dx: i32, dy: i32) -> Option<PaneId> {
        virtual_directional_neighbor(&self.panes, from, dx, dy)
    }

    pub fn neighbor_by_recency<R: Ord>(
        &self,
        from: PaneId,
        dx: i32,
        dy: i32,
        recency: impl Fn(PaneId) -> R,
    ) -> Option<PaneId> {
        virtual_directional_neighbor_by_recency(&self.panes, from, dx, dy, recency)
    }
}

impl From<LayoutResult> for ViewportLayoutResult {
    fn from(layout: LayoutResult) -> Self {
        let mut result = Self {
            stacked_headers: layout.stacked_headers,
            virtual_width: u64::from(layout.virtual_width),
            ..Default::default()
        };
        for (pane, rect) in layout.panes {
            record_viewport_pane(&mut result, ViewportColumn::Base, pane, rect.into());
        }
        result
    }
}

pub fn directional_neighbor(
    panes: &[(PaneId, Rect)],
    from: PaneId,
    dx: i32,
    dy: i32,
) -> Option<PaneId> {
    let cur = panes.iter().find(|(id, _)| *id == from).map(|(_, rect)| *rect)?;
    let direction = if dx < 0 {
        Direction::Left
    } else if dx > 0 {
        Direction::Right
    } else if dy < 0 {
        Direction::Up
    } else if dy > 0 {
        Direction::Down
    } else {
        return None;
    };
    panes
        .iter()
        .copied()
        .enumerate()
        .filter(|(_, (id, rect))| *id != from && rect.width > 0 && rect.height > 0)
        .filter_map(|(order, (id, rect))| {
            direction.score(cur, rect).map(|score| (order, id, score))
        })
        .min_by_key(|(order, _, score)| (std::cmp::Reverse(score.overlap), score.distance, *order))
        .map(|(_, id, _)| id)
}

pub fn directional_neighbor_by_recency<R: Ord>(
    panes: &[(PaneId, Rect)],
    from: PaneId,
    dx: i32,
    dy: i32,
    recency: impl Fn(PaneId) -> R,
) -> Option<PaneId> {
    let cur = panes.iter().find(|(id, _)| *id == from).map(|(_, rect)| *rect)?;
    let direction = Direction::from_delta(dx, dy)?;
    panes
        .iter()
        .copied()
        .enumerate()
        .filter(|(_, (id, rect))| *id != from && rect.width > 0 && rect.height > 0)
        .filter_map(|(order, (id, rect))| {
            direction
                .score(cur, rect)
                .filter(|score| score.distance == 0 && score.overlap > 0)
                .map(|_| (recency(id), order, id))
        })
        .max_by(|(a_recency, a_order, _), (b_recency, b_order, _)| {
            a_recency.cmp(b_recency).then_with(|| b_order.cmp(a_order))
        })
        .map(|(_, _, id)| id)
}

fn virtual_directional_neighbor(
    panes: &[(PaneId, VirtualRect)],
    from: PaneId,
    dx: i32,
    dy: i32,
) -> Option<PaneId> {
    let current = panes.iter().find(|(id, _)| *id == from).map(|(_, rect)| *rect)?;
    let direction = Direction::from_delta(dx, dy)?;
    panes
        .iter()
        .copied()
        .enumerate()
        .filter(|(_, (id, rect))| *id != from && rect.width > 0 && rect.height > 0)
        .filter_map(|(order, (id, rect))| {
            direction.score_virtual(current, rect).map(|score| (order, id, score))
        })
        .min_by_key(|(order, _, score)| (std::cmp::Reverse(score.overlap), score.distance, *order))
        .map(|(_, id, _)| id)
}

fn virtual_directional_neighbor_by_recency<R: Ord>(
    panes: &[(PaneId, VirtualRect)],
    from: PaneId,
    dx: i32,
    dy: i32,
    recency: impl Fn(PaneId) -> R,
) -> Option<PaneId> {
    let current = panes.iter().find(|(id, _)| *id == from).map(|(_, rect)| *rect)?;
    let direction = Direction::from_delta(dx, dy)?;
    panes
        .iter()
        .copied()
        .enumerate()
        .filter(|(_, (id, rect))| *id != from && rect.width > 0 && rect.height > 0)
        .filter_map(|(order, (id, rect))| {
            direction
                .score_virtual(current, rect)
                .filter(|score| score.distance == 0 && score.overlap > 0)
                .map(|_| (recency(id), order, id))
        })
        .max_by(|(a_recency, a_order, _), (b_recency, b_order, _)| {
            a_recency.cmp(b_recency).then_with(|| b_order.cmp(a_order))
        })
        .map(|(_, _, id)| id)
}

#[derive(Clone, Copy)]
enum Direction {
    Left,
    Right,
    Up,
    Down,
}

#[derive(Clone, Copy)]
struct NeighborScore {
    overlap: u16,
    distance: u16,
}

#[derive(Clone, Copy)]
struct VirtualNeighborScore {
    overlap: u64,
    distance: u64,
}

impl Direction {
    fn from_delta(dx: i32, dy: i32) -> Option<Self> {
        if dx < 0 {
            Some(Direction::Left)
        } else if dx > 0 {
            Some(Direction::Right)
        } else if dy < 0 {
            Some(Direction::Up)
        } else if dy > 0 {
            Some(Direction::Down)
        } else {
            None
        }
    }

    fn score(self, cur: Rect, cand: Rect) -> Option<NeighborScore> {
        let (overlap, distance) = match self {
            Direction::Left => {
                let cur_min = cur.x;
                let cand_max = cand.x.saturating_add(cand.width);
                if cand_max > cur_min {
                    return None;
                }
                (
                    overlap_len(cur.y, cur.height, cand.y, cand.height),
                    cur_min.saturating_sub(cand_max),
                )
            }
            Direction::Right => {
                let cur_max = cur.x.saturating_add(cur.width);
                if cand.x < cur_max {
                    return None;
                }
                (
                    overlap_len(cur.y, cur.height, cand.y, cand.height),
                    cand.x.saturating_sub(cur_max),
                )
            }
            Direction::Up => {
                let cur_min = cur.y;
                let cand_max = cand.y.saturating_add(cand.height);
                if cand_max > cur_min {
                    return None;
                }
                (
                    overlap_len(cur.x, cur.width, cand.x, cand.width),
                    cur_min.saturating_sub(cand_max),
                )
            }
            Direction::Down => {
                let cur_max = cur.y.saturating_add(cur.height);
                if cand.y < cur_max {
                    return None;
                }
                (overlap_len(cur.x, cur.width, cand.x, cand.width), cand.y.saturating_sub(cur_max))
            }
        };
        (overlap > 0).then_some(NeighborScore { overlap, distance })
    }

    fn score_virtual(
        self,
        current: VirtualRect,
        candidate: VirtualRect,
    ) -> Option<VirtualNeighborScore> {
        let (overlap, distance) = match self {
            Direction::Left => {
                let candidate_max = candidate.x.saturating_add(candidate.width);
                if candidate_max > current.x {
                    return None;
                }
                (
                    overlap_len_u64(
                        u64::from(current.y),
                        u64::from(current.height),
                        u64::from(candidate.y),
                        u64::from(candidate.height),
                    ),
                    current.x.saturating_sub(candidate_max),
                )
            }
            Direction::Right => {
                let current_max = current.x.saturating_add(current.width);
                if candidate.x < current_max {
                    return None;
                }
                (
                    overlap_len_u64(
                        u64::from(current.y),
                        u64::from(current.height),
                        u64::from(candidate.y),
                        u64::from(candidate.height),
                    ),
                    candidate.x.saturating_sub(current_max),
                )
            }
            Direction::Up => {
                let current_min = u64::from(current.y);
                let candidate_max =
                    u64::from(candidate.y).saturating_add(u64::from(candidate.height));
                if candidate_max > current_min {
                    return None;
                }
                (
                    overlap_len_u64(current.x, current.width, candidate.x, candidate.width),
                    current_min.saturating_sub(candidate_max),
                )
            }
            Direction::Down => {
                let current_max = u64::from(current.y).saturating_add(u64::from(current.height));
                let candidate_min = u64::from(candidate.y);
                if candidate_min < current_max {
                    return None;
                }
                (
                    overlap_len_u64(current.x, current.width, candidate.x, candidate.width),
                    candidate_min.saturating_sub(current_max),
                )
            }
        };
        (overlap > 0).then_some(VirtualNeighborScore { overlap, distance })
    }
}

fn overlap_len(a_start: u16, a_len: u16, b_start: u16, b_len: u16) -> u16 {
    let start = a_start.max(b_start);
    let end = a_start.saturating_add(a_len).min(b_start.saturating_add(b_len));
    end.saturating_sub(start)
}

fn overlap_len_u64(a_start: u64, a_len: u64, b_start: u64, b_len: u64) -> u64 {
    let start = a_start.max(b_start);
    let end = a_start.saturating_add(a_len).min(b_start.saturating_add(b_len));
    end.saturating_sub(start)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SplitEdge {
    Left,
    Right,
    Top,
    Bottom,
}

impl SplitEdge {
    fn dir(self) -> SplitDir {
        match self {
            SplitEdge::Left | SplitEdge::Right => SplitDir::Right,
            SplitEdge::Top | SplitEdge::Bottom => SplitDir::Down,
        }
    }

    fn after_first(self) -> bool {
        matches!(self, SplitEdge::Right | SplitEdge::Bottom)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SplitResize {
    pub area: Rect,
    /// Pane id chosen so `Mux::set_ratio(pane, dir, ratio)` targets this split.
    pub set_pane: PaneId,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ExactSplitResize {
    pub area: Rect,
    pub split: SplitId,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ExactViewportSplitResize {
    pub area: VirtualRect,
    pub split: SplitId,
}

impl From<ExactSplitResize> for ExactViewportSplitResize {
    fn from(resize: ExactSplitResize) -> Self {
        Self { area: resize.area.into(), split: resize.split }
    }
}

/// Compute pane rects for a screen. Panes tile the area exactly; each
/// pane draws its own border box inside its rect, so no divider cells
/// are reserved between siblings.
pub fn layout_screen(root: &Node, area: Rect, active_pane: Option<PaneId>) -> LayoutResult {
    let mut result = LayoutResult { virtual_width: area.width, ..Default::default() };
    walk(root, area, active_pane, &mut result);
    result
}

/// Compute a screen layout with selected right splits extending the horizontal
/// viewport instead of subdividing it.
///
/// Each marked split maps to the width of its right side as a fraction of the
/// frontend viewport. Unmarked splits keep their ordinary tiled behavior.
pub fn layout_screen_with_viewport(
    root: &Node,
    area: Rect,
    active_pane: Option<PaneId>,
    base_width: f32,
    viewport_splits: &BTreeMap<SplitId, f32>,
) -> ViewportLayoutResult {
    let mut result = ViewportLayoutResult::default();
    let base_area = VirtualRect {
        x: u64::from(area.x),
        y: area.y,
        width: u64::from(viewport_column_cells(area.width, base_width)),
        height: area.height,
    };
    let end = walk_viewport(
        root,
        base_area,
        area.width,
        active_pane,
        viewport_splits,
        ViewportColumn::Base,
        &mut result,
    );
    result.virtual_width = end.saturating_sub(u64::from(area.x)).max(u64::from(area.width));
    result
}

fn viewport_column_cells(viewport_width: u16, width: f32) -> u16 {
    let width = width.clamp(MIN_VIEWPORT_PANE_WIDTH, MAX_VIEWPORT_PANE_WIDTH);
    split_edge::round_f32_to_u16(f32::from(viewport_width) * width).clamp(1, viewport_width.max(1))
}

/// Reproduce Zellij's default auto-layout sequence for panes in creation
/// order. Through twelve panes, the `vertical` family fills columns of four.
/// Above twelve panes, Zellij advances to `stacked`: the first pane stays
/// full-height on the left while the remaining panes stack on the right.
pub fn zellij_default_pane_layout(panes: &[PaneId]) -> Option<Node> {
    let mut next_split_id: SplitId = 1;
    zellij_default_pane_layout_with_ids(panes, &mut || {
        let id = next_split_id;
        next_split_id = next_split_id.saturating_add(1);
        id
    })
}

pub fn zellij_default_pane_layout_with_ids(
    panes: &[PaneId],
    next_split_id: &mut impl FnMut() -> SplitId,
) -> Option<Node> {
    match panes {
        [] => None,
        [pane] => Some(Node::Leaf(*pane)),
        [first, rest @ ..] if panes.len() > 12 => {
            Some(zellij_stacked_layout(*first, rest, next_split_id))
        }
        _ => {
            let first_column_len = if panes.len() <= 5 {
                1
            } else {
                let remainder = panes.len() & 3;
                if remainder == 0 { 4 } else { remainder }
            };
            let (first_slice, rest) = panes.split_at_checked(first_column_len)?;
            // At most 3 columns (12 panes / 4 = 3): build directly on stack without Vec/VecDeque.
            let mut cols: [Option<Node>; 3] = [None, None, None];
            let mut count = 0usize;
            if let Some(node) = equal_split_slice(first_slice, SplitDir::Down, next_split_id)
                && let Some(slot) = cols.get_mut(count)
            {
                *slot = Some(node);
                count = count.saturating_add(1);
            }
            for column in rest.chunks(4) {
                if let Some(node) = equal_split_slice(column, SplitDir::Down, next_split_id)
                    && let Some(slot) = cols.get_mut(count)
                {
                    *slot = Some(node);
                    count = count.saturating_add(1);
                }
            }
            equal_nodes_slice(cols.get_mut(..count)?, SplitDir::Right, next_split_id)
        }
    }
}

fn zellij_stacked_layout(
    first: PaneId,
    rest: &[PaneId],
    next_split_id: &mut impl FnMut() -> SplitId,
) -> Node {
    let b = Node::stack(rest.to_vec()).unwrap_or(Node::Leaf(first));
    Node::Split {
        id: next_split_id(),
        dir: SplitDir::Right,
        ratio: 0.5,
        a: Box::new(Node::Leaf(first)),
        b: Box::new(b),
        divider_hidden: false,
    }
}

fn equal_split_slice(
    panes: &[PaneId],
    dir: SplitDir,
    next_split_id: &mut impl FnMut() -> SplitId,
) -> Option<Node> {
    let (&first, rest) = panes.split_first()?;
    if rest.is_empty() {
        return Some(Node::Leaf(first));
    }
    let ratio = 1.0 / (panes.len() as f32);
    let b = equal_split_slice(rest, dir, next_split_id)?;
    Some(Node::Split {
        id: next_split_id(),
        dir,
        ratio,
        a: Box::new(Node::Leaf(first)),
        b: Box::new(b),
        divider_hidden: false,
    })
}

fn equal_nodes_slice(
    nodes: &mut [Option<Node>],
    dir: SplitDir,
    next_split_id: &mut impl FnMut() -> SplitId,
) -> Option<Node> {
    let (first_slot, rest) = nodes.split_first_mut()?;
    let first = first_slot.take()?;
    if rest.is_empty() {
        return Some(first);
    }
    let ratio = 1.0 / (rest.len().saturating_add(1) as f32);
    let b = equal_nodes_slice(rest, dir, next_split_id)?;
    Some(Node::Split {
        id: next_split_id(),
        dir,
        ratio,
        a: Box::new(first),
        b: Box::new(b),
        divider_hidden: false,
    })
}

fn walk(node: &Node, area: Rect, active_pane: Option<PaneId>, out: &mut LayoutResult) {
    match node {
        Node::Leaf(id) => out.panes.push((*id, area)),
        Node::Split { dir, ratio, a, b, .. } => {
            // Too small to hold two panes: give the whole area to the
            // first side and zero-size the second (frontends draw nothing
            // for empty rects; pane sizes clamp to 1).
            let too_small = match dir {
                SplitDir::Right => area.width < 2,
                SplitDir::Down => area.height < 2,
            };
            if too_small {
                walk(a, area, active_pane, out);
                walk(b, Rect { width: 0, height: 0, ..area }, active_pane, out);
                return;
            }
            let (a_rect, b_rect) = split_sides(area, *dir, *ratio);
            walk(a, a_rect, active_pane, out);
            walk(b, b_rect, active_pane, out);
        }
        Node::Stack { panes, expanded } => {
            let panes = panes.as_slice();
            let expanded = active_pane.filter(|pane| panes.contains(pane)).unwrap_or(*expanded);
            walk_stack(panes, expanded, area, out);
        }
    }
}

/// Lay out `node` and return the first unused absolute x coordinate.
fn walk_viewport(
    node: &Node,
    area: VirtualRect,
    viewport_width: u16,
    active_pane: Option<PaneId>,
    viewport_splits: &BTreeMap<SplitId, f32>,
    owner: ViewportColumn,
    out: &mut ViewportLayoutResult,
) -> u64 {
    match node {
        Node::Leaf(id) => {
            record_viewport_pane(out, owner, *id, area);
            area.x.saturating_add(area.width)
        }
        Node::Split { id, dir: SplitDir::Right, a, b, .. } if viewport_splits.contains_key(id) => {
            let a_end =
                walk_viewport(a, area, viewport_width, active_pane, viewport_splits, owner, out);
            let width = viewport_column_cells(viewport_width, viewport_splits[id]);
            walk_viewport(
                b,
                VirtualRect { x: a_end, width: u64::from(width), ..area },
                viewport_width,
                active_pane,
                viewport_splits,
                ViewportColumn::Split(*id),
                out,
            )
        }
        Node::Split { dir, ratio, a, b, .. } => {
            let too_small = match dir {
                SplitDir::Right => area.width < 2,
                SplitDir::Down => area.height < 2,
            };
            if too_small {
                let a_end = walk_viewport(
                    a,
                    area,
                    viewport_width,
                    active_pane,
                    viewport_splits,
                    owner,
                    out,
                );
                let b_end = walk_viewport(
                    b,
                    VirtualRect { width: 0, height: 0, ..area },
                    viewport_width,
                    active_pane,
                    viewport_splits,
                    owner,
                    out,
                );
                return a_end.max(b_end);
            }
            let (a_rect, b_rect) = split_virtual_sides(area, *dir, *ratio);
            let a_end =
                walk_viewport(a, a_rect, viewport_width, active_pane, viewport_splits, owner, out);
            let b_end =
                walk_viewport(b, b_rect, viewport_width, active_pane, viewport_splits, owner, out);
            a_end.max(b_end)
        }
        Node::Stack { panes, expanded } => {
            let panes = panes.as_slice();
            let expanded = active_pane.filter(|pane| panes.contains(pane)).unwrap_or(*expanded);
            walk_viewport_stack(panes, expanded, area, owner, out);
            area.x.saturating_add(area.width)
        }
    }
}

fn record_viewport_pane(
    out: &mut ViewportLayoutResult,
    owner: ViewportColumn,
    pane: PaneId,
    rect: VirtualRect,
) {
    out.panes.push((pane, rect));
    if rect.width == 0 || rect.height == 0 {
        return;
    }
    if let Some(column) = out.columns.last_mut()
        && column.owner == owner
    {
        let right =
            column.rect.x.saturating_add(column.rect.width).max(rect.x.saturating_add(rect.width));
        let bottom = column
            .rect
            .y
            .saturating_add(column.rect.height)
            .max(rect.y.saturating_add(rect.height));
        column.rect.x = column.rect.x.min(rect.x);
        column.rect.y = column.rect.y.min(rect.y);
        column.rect.width = right.saturating_sub(column.rect.x);
        column.rect.height = bottom.saturating_sub(column.rect.y);
        return;
    }
    out.columns.push(ViewportColumnRect { owner, representative: pane, rect });
}

fn walk_viewport_stack(
    panes: &[PaneId],
    expanded: PaneId,
    area: VirtualRect,
    owner: ViewportColumn,
    out: &mut ViewportLayoutResult,
) {
    let mut y = area.y;
    walk_stack_rows(panes, expanded, area.height, |_, pane, height, is_expanded| {
        record_viewport_pane(out, owner, pane, VirtualRect { y, height, ..area });
        if height == 1 && !is_expanded {
            out.stacked_headers.insert(pane);
        }
        y = y.saturating_add(height);
    });
}

fn walk_stack(panes: &[PaneId], expanded: PaneId, area: Rect, out: &mut LayoutResult) {
    let mut y = area.y;
    walk_stack_rows(panes, expanded, area.height, |_, pane, height, is_expanded| {
        out.panes.push((pane, Rect { y, height, ..area }));
        if height == 1 && !is_expanded {
            out.stacked_headers.insert(pane);
        }
        y = y.saturating_add(height);
    });
}

/// Visit each pane in a stack with its allocated row height.
///
/// Keeping row allocation in one traversal ensures normal and viewport
/// layouts expose the same expanded pane and header ordering.
fn walk_stack_rows(
    panes: &[PaneId],
    expanded: PaneId,
    area_height: u16,
    mut visit: impl FnMut(usize, PaneId, u16, bool),
) {
    debug_assert!(!panes.is_empty());
    let expanded_index = panes
        .iter()
        .position(|pane| *pane == expanded)
        .unwrap_or_else(|| panes.len().saturating_sub(1));
    let visible_headers =
        usize::from(area_height.saturating_sub(1)).min(panes.len().saturating_sub(1));
    let available_before = expanded_index;
    let available_after = panes.len().saturating_sub(expanded_index).saturating_sub(1);
    let mut headers_before: usize = 0;
    let mut headers_after: usize = 0;
    while headers_before.saturating_add(headers_after) < visible_headers {
        let can_take_before = headers_before < available_before;
        let can_take_after = headers_after < available_after;
        if can_take_before && (!can_take_after || headers_before <= headers_after) {
            headers_before = headers_before.saturating_add(1);
        } else if can_take_after {
            headers_after = headers_after.saturating_add(1);
        } else {
            break;
        }
    }
    let used_headers =
        u16::try_from(headers_before.saturating_add(headers_after)).unwrap_or(u16::MAX);
    let expanded_height = area_height.saturating_sub(used_headers);
    let first_visible = expanded_index.saturating_sub(headers_before);
    let last_visible = expanded_index.saturating_add(headers_after);
    for (index, pane) in panes.iter().copied().enumerate() {
        let height = if index == expanded_index {
            expanded_height
        } else if index >= first_visible && index < expanded_index
            || index > expanded_index && index <= last_visible
        {
            1
        } else {
            0
        };
        visit(index, pane, height, index == expanded_index);
    }
}

#[path = "layout_split_edge.rs"]
mod split_edge;
use split_edge::split_virtual_sides;
pub use split_edge::{
    exact_split_for_pane_edge, exact_split_for_pane_edge_with_viewport, split_for_pane_edge,
    split_sides,
};

#[cfg(test)]
#[path = "layout_tests.rs"]
mod tests;
