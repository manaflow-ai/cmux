//! Split tree geometry (Swift `SplitGeometry`, `PushResize`, `LayoutModel.evenRowHeights`): pane and
//! divider frames for one split tree, the smallest size a tree can take, the ratio a divider drag
//! sets, the widths and ratios a push resize sets, and the even row heights Equalize gives a column.
//! Rects use a top-left origin; edges are rounded to device pixels so panes never straddle one.

use crate::geometry::divider_band::DividerBand;
use crate::geometry::{
    Rect, Size, SplitAxis, ceil_to_pixel, column_pixel_width, floor_to_pixel, round_to_pixel,
    swift_max, swift_min,
};
use crate::screen_layout::{Axis, Node};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};

/// The daemon's split ratio range (`SplitRatio.range`).
pub const SPLIT_RATIO_RANGE: (f64, f64) = (0.05, 0.95);
/// The daemon's column width range (`ColumnWidthPreset.widthRange`).
pub const COLUMN_WIDTH_RANGE: (f64, f64) = (0.1, 1.0);
/// `ColumnWidthPreset.defaultWidth`.
pub const DEFAULT_COLUMN_WIDTH: f64 = 0.5;
/// `LayoutRow.heightRange`, in permille.
pub const ROW_HEIGHT_RANGE: (i64, i64) = (100, 1000);

/// The parts of `LayoutStyle` split geometry reads.
#[derive(Clone, Copy, Debug, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SplitStyle {
    pub minimum_pane_size: Size,
    pub divider_thickness: f64,
    /// `effectiveDividerHitThickness`.
    pub divider_hit_thickness: f64,
}

/// `DividerGeometry`.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Divider {
    pub id: String,
    pub axis: SplitAxis,
    pub frame: Rect,
    pub hit_frame: Rect,
    pub container: Rect,
    pub minimum_a: f64,
    pub minimum_b: f64,
}

/// One pane's frame.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct PaneFrame {
    pub pane: String,
    pub frame: Rect,
}

/// `SplitLayoutResult`, panes in tree order (leading first).
#[derive(Clone, Debug, Default, PartialEq, Serialize)]
pub struct SplitLayout {
    pub panes: Vec<PaneFrame>,
    pub dividers: Vec<Divider>,
}

fn split_axis(axis: Axis) -> SplitAxis {
    match axis {
        Axis::Horizontal => SplitAxis::Horizontal,
        Axis::Vertical => SplitAxis::Vertical,
    }
}

fn extent(size: Size, axis: Axis) -> f64 {
    match axis {
        Axis::Horizontal => size.width,
        Axis::Vertical => size.height,
    }
}

fn combine(first: Size, second: Size, axis: Axis, divider: f64) -> Size {
    match axis {
        Axis::Horizontal => Size {
            width: first.width + divider + second.width,
            height: swift_max(first.height, second.height),
        },
        Axis::Vertical => Size {
            width: swift_max(first.width, second.width),
            height: first.height + divider + second.height,
        },
    }
}

/// `SplitGeometry.minimumSize(of:style:)`: a same-axis chain adds its children and dividers, a
/// perpendicular split takes the larger child.
pub fn minimum_size(node: &Node, style: &SplitStyle) -> Size {
    match node {
        Node::Leaf { .. } => style.minimum_pane_size,
        Node::Split { axis, a, b, .. } => {
            combine(minimum_size(a, style), minimum_size(b, style), *axis, style.divider_thickness)
        }
    }
}

fn collect_minimums(
    node: &Node,
    style: &SplitStyle,
    minimums: &mut HashMap<String, (Size, Size)>,
    repeated: &mut HashSet<String>,
) -> Size {
    match node {
        Node::Leaf { .. } => style.minimum_pane_size,
        Node::Split { split, axis, a, b, .. } => {
            let first = collect_minimums(a, style, minimums, repeated);
            let second = collect_minimums(b, style, minimums, repeated);
            if minimums.insert(split.clone(), (first, second)).is_some() {
                repeated.insert(split.clone());
            }
            combine(first, second, *axis, style.divider_thickness)
        }
    }
}

/// `SplitGeometry.firstExtent`: child `a`'s extent, `ratio` of the available space clamped so both
/// sides keep their minimums; when both cannot fit, shared in proportion to the minimums.
pub fn first_extent(ratio: f64, available: f64, minimum_a: f64, minimum_b: f64, scale: f64) -> f64 {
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

/// `SplitGeometry.layout(_:in:style:scale:)`: pane and divider frames for `node` filling `rect`.
pub fn layout(node: &Node, rect: Rect, style: &SplitStyle, scale: f64) -> SplitLayout {
    // Child minimums of every split in one bottom-up pass; a split id that repeats in one tree
    // (`split@<firstPane>` from a daemon without split ids) takes the recursive path.
    let mut minimums = HashMap::new();
    let mut repeated = HashSet::new();
    collect_minimums(node, style, &mut minimums, &mut repeated);
    for id in &repeated {
        minimums.remove(id);
    }
    let mut result = SplitLayout::default();
    place(node, rect, style, scale, &minimums, &mut result);
    result
}

fn place(
    node: &Node,
    rect: Rect,
    style: &SplitStyle,
    scale: f64,
    minimums: &HashMap<String, (Size, Size)>,
    result: &mut SplitLayout,
) {
    match node {
        Node::Leaf { pane } => {
            if let Some(entry) = result.panes.iter_mut().find(|p| &p.pane == pane) {
                entry.frame = rect;
            } else {
                result.panes.push(PaneFrame { pane: pane.clone(), frame: rect });
            }
        }
        Node::Split { split, axis, ratio, a, b } => {
            let t = style.divider_thickness;
            let horizontal = *axis == Axis::Horizontal;
            let full = if horizontal { rect.width() } else { rect.height() };
            let available = swift_max(0., full - t);
            let (min_a, min_b) = minimums
                .get(split)
                .copied()
                .unwrap_or_else(|| (minimum_size(a, style), minimum_size(b, style)));
            let minimum_a = extent(min_a, *axis);
            let minimum_b = extent(min_b, *axis);
            let a_extent = first_extent(*ratio, available, minimum_a, minimum_b, scale);
            let (a_rect, divider, b_rect) = if horizontal {
                let divider = Rect::new(rect.min_x() + a_extent, rect.min_y(), t, rect.height());
                (
                    Rect::new(rect.min_x(), rect.min_y(), a_extent, rect.height()),
                    divider,
                    Rect::new(
                        divider.max_x(),
                        rect.min_y(),
                        swift_max(0., rect.max_x() - divider.max_x()),
                        rect.height(),
                    ),
                )
            } else {
                let divider = Rect::new(rect.min_x(), rect.min_y() + a_extent, rect.width(), t);
                (
                    Rect::new(rect.min_x(), rect.min_y(), rect.width(), a_extent),
                    divider,
                    Rect::new(
                        rect.min_x(),
                        divider.max_y(),
                        rect.width(),
                        swift_max(0., rect.max_y() - divider.max_y()),
                    ),
                )
            };
            let hit = DividerBand::new(
                split_axis(*axis),
                if horizontal { divider.mid_x() } else { divider.mid_y() },
                t,
                style.divider_hit_thickness,
                if horizontal { rect.min_y() } else { rect.min_x() },
                if horizontal { rect.height() } else { rect.width() },
                scale,
            )
            .hit;
            result.dividers.push(Divider {
                id: split.clone(),
                axis: split_axis(*axis),
                frame: divider,
                hit_frame: hit,
                container: rect,
                minimum_a,
                minimum_b,
            });
            place(a, a_rect, style, scale, minimums, result);
            place(b, b_rect, style, scale, minimums, result);
        }
    }
}

/// A divider drag's pointer (`SplitGeometry.ratio(forPointer:...)`).
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PointerRatio {
    pub pointer: f64,
    #[serde(default)]
    pub grab_offset: f64,
    pub container: Rect,
    pub axis: SplitAxis,
    pub style: SplitStyle,
    #[serde(default)]
    pub minimum_a: Option<f64>,
    #[serde(default)]
    pub minimum_b: Option<f64>,
    #[serde(default)]
    pub snaps: Vec<f64>,
    #[serde(default)]
    pub snap_distance: f64,
}

impl Default for PointerRatio {
    fn default() -> Self {
        Self {
            pointer: 0.,
            grab_offset: 0.,
            container: Rect::default(),
            axis: SplitAxis::Horizontal,
            style: SplitStyle::default(),
            minimum_a: None,
            minimum_b: None,
            snaps: Vec::new(),
            snap_distance: 0.,
        }
    }
}

/// The ratio that puts a divider under the pointer; a divider within `snap_distance` of a snap
/// ratio lands on it if both sides keep their minimums there.
pub fn ratio_for_pointer(r: &PointerRatio) -> f64 {
    let horizontal = r.axis == SplitAxis::Horizontal;
    let start = if horizontal { r.container.min_x() } else { r.container.min_y() };
    let full = if horizontal { r.container.width() } else { r.container.height() };
    let available = full - r.style.divider_thickness;
    if available <= 0. {
        return 0.5;
    }
    let leaf =
        if horizontal { r.style.minimum_pane_size.width } else { r.style.minimum_pane_size.height };
    let min_a = r.minimum_a.unwrap_or(leaf);
    let min_b = r.minimum_b.unwrap_or(leaf);
    let mut a_extent = r.pointer - r.grab_offset - start;
    if available >= min_a + min_b {
        a_extent = swift_min(swift_max(a_extent, min_a), available - min_b);
    }
    // Swift `min(by:)` keeps the first of equally near snaps.
    let mut snap: Option<(f64, f64)> = None;
    for &ratio in &r.snaps {
        let at = ratio * available;
        let near = (at - a_extent).abs() <= r.snap_distance;
        if near
            && at >= min_a
            && available - at >= min_b
            && snap.is_none_or(|(_, best)| (at - a_extent).abs() < (best - a_extent).abs())
        {
            snap = Some((ratio, at));
        }
    }
    let ratio = snap.map_or(a_extent / available, |(ratio, _)| ratio);
    swift_min(swift_max(ratio, SPLIT_RATIO_RANGE.0), SPLIT_RATIO_RANGE.1)
}

/// `ColumnStripGeometry.fraction(forPixelWidth:)`: inverse of `column_pixel_width`, clamped.
pub fn column_fraction(width: f64, viewport_width: f64, gap: f64) -> f64 {
    let denominator = viewport_width - gap;
    if denominator <= 0. {
        return DEFAULT_COLUMN_WIDTH;
    }
    swift_min(swift_max((width + gap) / denominator, COLUMN_WIDTH_RANGE.0), COLUMN_WIDTH_RANGE.1)
}

/// One divider's frame as `PushResize` reads it.
#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PushDivider {
    pub id: String,
    pub frame: Rect,
    pub container: Rect,
    #[serde(default)]
    pub minimum_a: f64,
}

/// A push resize's start (`PushResize.init`).
#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PushStart {
    pub split: String,
    pub column: String,
    /// Whether the column is docked; a docked column does not push.
    #[serde(default)]
    pub docked: bool,
    pub trees: Vec<Node>,
    pub column_width: f64,
    pub dividers: Vec<PushDivider>,
    pub viewport: f64,
    pub gap: f64,
    pub divider_thickness: f64,
}

/// One horizontal split on the path to the dragged one.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PushAncestor {
    pub split: String,
    pub leading: f64,
    pub available: f64,
    pub grows_leading: bool,
}

/// `PushResize`: dragging a divider in a strip column widens the column instead of moving the
/// divider, keeping every pane's width but the ones beside it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PushResize {
    pub column: String,
    pub column_width: f64,
    pub ancestors: Vec<PushAncestor>,
    pub minimum_delta: f64,
    pub maximum_delta: f64,
    pub viewport: f64,
    pub gap: f64,
}

/// A value a divider drag sets (`DividerDragValue`).
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum DragValue {
    Ratio { split: String, ratio: f64 },
    Width { column: String, width: f64 },
}

/// `SplitNode.horizontalPath(to:)`: the horizontal splits from `node` down to `split`, each with
/// whether the path goes through its leading side; nil when `split` is not horizontal or absent.
pub fn horizontal_path(node: &Node, split: &str) -> Option<Vec<(String, bool)>> {
    let Node::Split { split: id, axis, a, b, .. } = node else { return None };
    if id == split {
        return (*axis == Axis::Horizontal).then(|| vec![(id.clone(), true)]);
    }
    for (child, leading) in [(a, true), (b, false)] {
        let Some(rest) = horizontal_path(child, split) else { continue };
        if *axis == Axis::Horizontal {
            let mut path = vec![(id.clone(), leading)];
            path.extend(rest);
            return Some(path);
        }
        return Some(rest);
    }
    None
}

fn contains_split(node: &Node, split: &str) -> bool {
    match node {
        Node::Leaf { .. } => false,
        Node::Split { split: id, a, b, .. } => {
            id == split || contains_split(a, split) || contains_split(b, split)
        }
    }
}

impl PushResize {
    /// The push for dragging `split`; nil when the column is docked, or the split is not a
    /// horizontal one in it, or a divider on its path has no frame.
    pub fn start(s: &PushStart) -> Option<Self> {
        if s.docked {
            return None;
        }
        let tree = s.trees.iter().find(|tree| contains_split(tree, &s.split))?;
        let path = horizontal_path(tree, &s.split)?;
        if path.is_empty() {
            return None;
        }
        let frame = |id: &str| s.dividers.iter().find(|d| d.id == id);
        let mut ancestors = Vec::with_capacity(path.len());
        for (split, grows_leading) in path {
            let divider = frame(&split)?;
            ancestors.push(PushAncestor {
                split,
                leading: divider.frame.min_x() - divider.container.min_x(),
                available: swift_max(1., divider.container.width() - s.divider_thickness),
                grows_leading,
            });
        }
        let dragged = frame(&s.split)?;
        let narrowest = column_pixel_width(COLUMN_WIDTH_RANGE.0, s.viewport, s.gap);
        let widest = column_pixel_width(COLUMN_WIDTH_RANGE.1, s.viewport, s.gap);
        Some(Self {
            column: s.column.clone(),
            column_width: s.column_width,
            ancestors,
            minimum_delta: swift_min(
                0.,
                swift_max(
                    dragged.minimum_a - (dragged.frame.min_x() - dragged.container.min_x()),
                    narrowest - s.column_width,
                ),
            ),
            maximum_delta: swift_max(0., widest - s.column_width),
            viewport: s.viewport,
            gap: s.gap,
        })
    }

    /// The column width and ancestor ratios for a drag of `delta` points.
    pub fn targets(&self, delta: f64) -> Vec<DragValue> {
        let delta = swift_min(swift_max(delta, self.minimum_delta), self.maximum_delta);
        let width = column_fraction(self.column_width + delta, self.viewport, self.gap);
        let mut values = vec![DragValue::Width { column: self.column.clone(), width }];
        values.extend(self.ancestors.iter().map(|step| {
            let leading = step.leading + if step.grows_leading { delta } else { 0. };
            let ratio = leading / (step.available + delta);
            DragValue::Ratio {
                split: step.split.clone(),
                ratio: swift_min(swift_max(ratio, SPLIT_RATIO_RANGE.0), SPLIT_RATIO_RANGE.1),
            }
        }));
        values
    }
}

/// `EvenSplitRatios.evenShares`: `total` shared evenly, a cell whose minimum is above its share
/// keeping its minimum and the rest sharing what it leaves.
pub fn even_shares(total: f64, minimums: &[f64]) -> Vec<f64> {
    let mut held = vec![false; minimums.len()];
    loop {
        let free = held.iter().filter(|h| !**h).count();
        if free == 0 {
            return minimums.to_vec();
        }
        let taken: f64 = minimums.iter().zip(&held).filter(|(_, h)| **h).map(|(m, _)| *m).sum();
        let share = (total - taken) / free as f64;
        let mut raised = false;
        for (h, m) in held.iter_mut().zip(minimums) {
            if !*h && *m > share {
                *h = true;
                raised = true;
            }
        }
        if !raised {
            return minimums.iter().zip(&held).map(|(m, h)| if *h { *m } else { share }).collect();
        }
    }
}

/// A row as Equalize reads it.
#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct EvenRow {
    pub id: String,
    pub root: Node,
}

/// The stack the rows show in (`RowStackGeometry`'s frame height and gap).
#[derive(Clone, Copy, Debug, PartialEq, Deserialize)]
pub struct EvenStack {
    pub height: f64,
    pub gap: f64,
}

/// `LayoutModel.evenRowHeights`: whole permille summing to 1000, even on screen when the stack's
/// height is known and every row fits at its minimum; nil when the rows cannot all keep the floor.
pub fn even_row_heights(
    rows: &[EvenRow],
    stack: Option<EvenStack>,
    style: &SplitStyle,
) -> Option<Vec<(String, i64)>> {
    let floor = ROW_HEIGHT_RANGE.0;
    let total: i64 = 1000;
    if rows.is_empty() || rows.len() as i64 * floor > total {
        return None;
    }
    let mut shares = vec![total as f64 / rows.len() as f64; rows.len()];
    if let Some(stack) = stack.filter(|s| s.height > 0.) {
        let available = stack.height - stack.gap * (rows.len() - 1) as f64;
        let minimums: Vec<f64> = rows.iter().map(|r| minimum_size(&r.root, style).height).collect();
        if minimums.iter().sum::<f64>() <= available + 0.5 {
            let sized: Vec<f64> = even_shares(available, &minimums)
                .into_iter()
                .map(|share| (share + stack.gap) / (stack.height + stack.gap) * total as f64)
                .collect();
            if sized.iter().all(|&s| s >= floor as f64) {
                shares = sized;
            }
        }
    }
    // Round down, then hand the rest out by the largest remainders (a stable sort, as Swift's).
    let mut values: Vec<i64> = shares.iter().map(|s| s.floor() as i64).collect();
    let remainders: Vec<f64> = shares.iter().zip(&values).map(|(s, v)| s - *v as f64).collect();
    let mut order: Vec<usize> = (0..shares.len()).collect();
    order.sort_by(|&x, &y| {
        let rx = remainders.get(x).copied().unwrap_or(0.);
        let ry = remainders.get(y).copied().unwrap_or(0.);
        ry.partial_cmp(&rx).unwrap_or(std::cmp::Ordering::Equal)
    });
    let rest = swift_max(0., (total - values.iter().sum::<i64>()) as f64) as usize;
    for &i in order.iter().take(rest) {
        if let Some(v) = values.get_mut(i) {
            *v += 1;
        }
    }
    Some(rows.iter().map(|r| r.id.clone()).zip(values).collect())
}

#[cfg(test)]
#[path = "split_geometry_tests.rs"]
mod tests;
