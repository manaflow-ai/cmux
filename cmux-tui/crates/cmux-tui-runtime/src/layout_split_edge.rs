use super::*;

/// Split boundary matching a concrete pane border edge. Outer pane edges return
/// `None`; only visible boundaries shared with a sibling split produce a target.
pub fn split_for_pane_edge(
    root: &Node,
    area: Rect,
    active_pane: Option<PaneId>,
    pane: PaneId,
    edge: SplitEdge,
) -> Option<SplitResize> {
    let pane_rect = layout_screen(root, area, active_pane).rect_of(pane)?;
    let mut best = None;
    split_for_pane_edge_walk(root, area, active_pane, pane, pane_rect, edge, &mut best);
    best
}

/// Find the exact split node behind a concrete pane border edge.
///
/// Unlike [`split_for_pane_edge`], this remains unambiguous when both
/// sides contain nested splits in the same direction.
pub fn exact_split_for_pane_edge(
    root: &Node,
    area: Rect,
    active_pane: Option<PaneId>,
    pane: PaneId,
    edge: SplitEdge,
) -> Option<ExactSplitResize> {
    let pane_rect = layout_screen(root, area, active_pane).rect_of(pane)?;
    let mut best = None;
    exact_split_for_pane_edge_walk(root, area, pane, pane_rect, edge, &mut best);
    best
}

/// Find the exact split behind a pane edge in a horizontally extended
/// viewport layout.
pub fn exact_split_for_pane_edge_with_viewport(
    root: &Node,
    area: Rect,
    active_pane: Option<PaneId>,
    pane: PaneId,
    edge: SplitEdge,
    base_width: f32,
    viewport_splits: &BTreeMap<SplitId, f32>,
) -> Option<ExactViewportSplitResize> {
    let pane_rect =
        layout_screen_with_viewport(root, area, active_pane, base_width, viewport_splits)
            .rect_of(pane)?;
    let mut best = None;
    let base_area = VirtualRect {
        x: u64::from(area.x),
        y: area.y,
        width: u64::from(viewport_column_cells(area.width, base_width)),
        height: area.height,
    };
    exact_split_for_pane_edge_viewport_walk(
        root,
        base_area,
        area.width,
        active_pane,
        viewport_splits,
        pane,
        pane_rect,
        edge,
        &mut best,
    );
    best
}

#[allow(clippy::too_many_arguments)]
fn exact_split_for_pane_edge_viewport_walk(
    node: &Node,
    area: VirtualRect,
    viewport_width: u16,
    active_pane: Option<PaneId>,
    viewport_splits: &BTreeMap<SplitId, f32>,
    pane: PaneId,
    pane_rect: VirtualRect,
    edge: SplitEdge,
    best: &mut Option<ExactViewportSplitResize>,
) {
    let Node::Split { id, dir, ratio, a, b, .. } = node else {
        return;
    };
    let (a_rect, b_rect, split_area) =
        if *dir == SplitDir::Right && viewport_splits.contains_key(id) {
            let mut ignored = ViewportLayoutResult::default();
            let a_end = walk_viewport(
                a,
                area,
                viewport_width,
                active_pane,
                viewport_splits,
                ViewportColumn::Base,
                &mut ignored,
            );
            let width = viewport_column_cells(viewport_width, viewport_splits[id]);
            let b_rect = VirtualRect { x: a_end, width: u64::from(width), ..area };
            (
                area,
                b_rect,
                VirtualRect {
                    width: b_rect.x.saturating_add(b_rect.width).saturating_sub(area.x),
                    ..area
                },
            )
        } else {
            let too_small = match dir {
                SplitDir::Right => area.width < 2,
                SplitDir::Down => area.height < 2,
            };
            if too_small {
                return;
            }
            let (a_rect, b_rect) = split_virtual_sides(area, *dir, *ratio);
            (a_rect, b_rect, area)
        };
    let pane_in_a = a.contains(pane);
    let pane_in_b = b.contains(pane);
    if *dir == edge.dir() {
        let boundary = match dir {
            SplitDir::Right => b_rect.x,
            SplitDir::Down => u64::from(b_rect.y),
        };
        let matches_boundary = match edge {
            SplitEdge::Right => {
                pane_in_a && pane_rect.x.saturating_add(pane_rect.width) == boundary
            }
            SplitEdge::Left => pane_in_b && pane_rect.x == boundary,
            SplitEdge::Bottom => {
                pane_in_a && u64::from(pane_rect.y.saturating_add(pane_rect.height)) == boundary
            }
            SplitEdge::Top => pane_in_b && u64::from(pane_rect.y) == boundary,
        };
        if matches_boundary {
            *best = Some(ExactViewportSplitResize { area: split_area, split: *id });
        }
    }
    if pane_in_a {
        exact_split_for_pane_edge_viewport_walk(
            a,
            a_rect,
            viewport_width,
            active_pane,
            viewport_splits,
            pane,
            pane_rect,
            edge,
            best,
        );
    } else if pane_in_b {
        exact_split_for_pane_edge_viewport_walk(
            b,
            b_rect,
            viewport_width,
            active_pane,
            viewport_splits,
            pane,
            pane_rect,
            edge,
            best,
        );
    }
}

fn exact_split_for_pane_edge_walk(
    node: &Node,
    area: Rect,
    pane: PaneId,
    pane_rect: Rect,
    edge: SplitEdge,
    best: &mut Option<ExactSplitResize>,
) {
    let Node::Split { id, dir, ratio, a, b, .. } = node else { return };
    let too_small = match dir {
        SplitDir::Right => area.width < 2,
        SplitDir::Down => area.height < 2,
    };
    if too_small {
        return;
    }
    let (a_rect, b_rect) = split_sides(area, *dir, *ratio);
    let pane_in_a = a.contains(pane);
    let pane_in_b = b.contains(pane);
    if *dir == edge.dir() {
        let boundary = match dir {
            SplitDir::Right => b_rect.x,
            SplitDir::Down => b_rect.y,
        };
        let matches_boundary = match edge {
            SplitEdge::Right => {
                pane_in_a && pane_rect.x.saturating_add(pane_rect.width) == boundary
            }
            SplitEdge::Left => pane_in_b && pane_rect.x == boundary,
            SplitEdge::Bottom => {
                pane_in_a && pane_rect.y.saturating_add(pane_rect.height) == boundary
            }
            SplitEdge::Top => pane_in_b && pane_rect.y == boundary,
        };
        if matches_boundary {
            *best = Some(ExactSplitResize { area, split: *id });
        }
    }
    if pane_in_a {
        exact_split_for_pane_edge_walk(a, a_rect, pane, pane_rect, edge, best);
    } else if pane_in_b {
        exact_split_for_pane_edge_walk(b, b_rect, pane, pane_rect, edge, best);
    }
}

fn split_for_pane_edge_walk(
    node: &Node,
    area: Rect,
    active_pane: Option<PaneId>,
    pane: PaneId,
    pane_rect: Rect,
    edge: SplitEdge,
    best: &mut Option<SplitResize>,
) {
    let Node::Split { dir, ratio, a, b, .. } = node else { return };
    let too_small = match dir {
        SplitDir::Right => area.width < 2,
        SplitDir::Down => area.height < 2,
    };
    if too_small {
        return;
    }
    let (a_rect, b_rect) = split_sides(area, *dir, *ratio);
    if *dir == edge.dir() {
        let pane_in_a = a.contains(pane);
        let pane_in_b = b.contains(pane);
        let boundary = match dir {
            SplitDir::Right => b_rect.x,
            SplitDir::Down => b_rect.y,
        };
        let matches_boundary = match edge {
            SplitEdge::Right => {
                pane_in_a && pane_rect.x.saturating_add(pane_rect.width) == boundary
            }
            SplitEdge::Left => pane_in_b && pane_rect.x == boundary,
            SplitEdge::Bottom => {
                pane_in_a && pane_rect.y.saturating_add(pane_rect.height) == boundary
            }
            SplitEdge::Top => pane_in_b && pane_rect.y == boundary,
        };
        if matches_boundary {
            let first = leaf_without_crossing_dir(a, *dir, active_pane);
            let second = leaf_without_crossing_dir(b, *dir, active_pane);
            let set_pane = if edge.after_first() { second.or(first) } else { first.or(second) };
            if let Some(set_pane) = set_pane {
                *best = Some(SplitResize { area, set_pane });
            }
        }
    }
    if a.contains(pane) {
        split_for_pane_edge_walk(a, a_rect, active_pane, pane, pane_rect, edge, best);
    } else if b.contains(pane) {
        split_for_pane_edge_walk(b, b_rect, active_pane, pane, pane_rect, edge, best);
    }
}

fn leaf_without_crossing_dir(
    node: &Node,
    dir: SplitDir,
    active_pane: Option<PaneId>,
) -> Option<PaneId> {
    match node {
        Node::Leaf(id) => Some(*id),
        Node::Split { dir: split_dir, a, b, .. } => {
            if *split_dir == dir {
                None
            } else {
                leaf_without_crossing_dir(a, dir, active_pane)
                    .or_else(|| leaf_without_crossing_dir(b, dir, active_pane))
            }
        }
        Node::Stack { panes, expanded } => {
            active_pane.filter(|pane| panes.contains(pane)).or(Some(*expanded))
        }
    }
}

/// The two rects a split of `area` produces. Shared by the layout walk
/// and by frontends predicting the size of a pane about to be created.
pub fn split_sides(area: Rect, dir: SplitDir, ratio: f32) -> (Rect, Rect) {
    match dir {
        SplitDir::Right => {
            let (first_width, second_width) = split_extent(area.width, ratio);
            (
                Rect { width: first_width, ..area },
                Rect { x: area.x.saturating_add(first_width), width: second_width, ..area },
            )
        }
        SplitDir::Down => {
            let (first_height, second_height) = split_extent(area.height, ratio);
            (
                Rect { height: first_height, ..area },
                Rect { y: area.y.saturating_add(first_height), height: second_height, ..area },
            )
        }
    }
}

pub(super) fn round_f32_to_u16(value: f32) -> u16 {
    if !value.is_finite() || value <= 0.0 {
        return 0;
    }
    let clamped = value.round().clamp(0.0, f32::from(u16::MAX));
    let bits = clamped.to_bits();
    let exp = i32::try_from((bits >> 23) & 0xFF).unwrap_or(0).saturating_sub(127);
    if exp < 0 {
        return 0;
    }
    let mantissa = (bits & 0x007F_FFFF) | 0x0080_0000;
    let shift = 23_i32.saturating_sub(exp);
    let raw = if shift >= 0 {
        mantissa >> u32::try_from(shift).unwrap_or(0)
    } else {
        mantissa.checked_shl(u32::try_from(shift.saturating_neg()).unwrap_or(0)).unwrap_or(u32::MAX)
    };
    u16::try_from(raw).unwrap_or(u16::MAX)
}

fn round_f64_to_u64(value: f64) -> u64 {
    if !value.is_finite() || value <= 0.0 {
        return 0;
    }
    let rounded = value.round();
    if rounded >= 18_446_744_073_709_551_616.0 {
        return u64::MAX;
    }
    let bits = rounded.to_bits();
    let exp = i32::try_from((bits >> 52) & 0x7FF).unwrap_or(0).saturating_sub(1023);
    if exp < 0 {
        return 0;
    }
    let mantissa = (bits & 0x000F_FFFF_FFFF_FFFF) | 0x0010_0000_0000_0000;
    let shift = 52_i32.saturating_sub(exp);
    if shift >= 0 {
        mantissa >> u32::try_from(shift).unwrap_or(0)
    } else {
        mantissa.checked_shl(u32::try_from(shift.saturating_neg()).unwrap_or(0)).unwrap_or(u64::MAX)
    }
}

pub(super) fn split_extent(extent: u16, ratio: f32) -> (u16, u16) {
    if extent == 0 {
        return (0, 0);
    }
    let first = round_f32_to_u16(f32::from(extent) * ratio);
    let first = first.clamp(1, extent.saturating_sub(1).max(1));
    (first, extent.saturating_sub(first))
}

pub(super) fn split_virtual_extent(extent: u64, ratio: f32) -> (u64, u64) {
    if extent == 0 {
        return (0, 0);
    }
    let first = round_f64_to_u64((extent as f64) * f64::from(ratio));
    let first = first.clamp(1, extent.saturating_sub(1).max(1));
    (first, extent.saturating_sub(first))
}

pub(super) fn split_virtual_sides(
    area: VirtualRect,
    dir: SplitDir,
    ratio: f32,
) -> (VirtualRect, VirtualRect) {
    match dir {
        SplitDir::Right => {
            let (first_width, second_width) = split_virtual_extent(area.width, ratio);
            (
                VirtualRect { width: first_width, ..area },
                VirtualRect { x: area.x.saturating_add(first_width), width: second_width, ..area },
            )
        }
        SplitDir::Down => {
            let (first_height, second_height) = split_extent(area.height, ratio);
            (
                VirtualRect { height: first_height, ..area },
                VirtualRect {
                    y: area.y.saturating_add(first_height),
                    height: second_height,
                    ..area
                },
            )
        }
    }
}
