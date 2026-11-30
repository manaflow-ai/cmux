//! The frames of one split tree: where each pane and divider sits, the smallest size a tree can take,
//! and the ratio a divider drag asks for (Swift `SplitGeometry`, `CmuxNextLayout/Geometry`).
//!
//! A line-by-line port in `CGFloat` (f64) arithmetic with Swift's `min`, `max` and `rounded()`, so
//! every frame is the one the Swift gave. Coordinates are flipped: y grows down.

use super::divider_band::DividerBand;
use super::{Rect, Size, SplitAxis, ceil_to_pixel, floor_to_pixel, round_to_pixel};
use crate::scroll::{swift_max, swift_min, swift_min_by};
use crate::screen_layout::{Axis, Node};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet, HashMap};

/// `SplitRatio.range`: the ratios the daemon accepts.
pub const RATIO_MIN: f64 = 0.05;
pub const RATIO_MAX: f64 = 0.95;

/// The part of `LayoutStyle` split frames read. Defaults are the Swift defaults.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SplitStyle {
    pub divider_thickness: f64,
    pub divider_hit_thickness: f64,
    pub pane_padding: f64,
    pub pane_chrome_height: f64,
    pub minimum_pane_content_width: f64,
    pub minimum_pane_content_height: f64,
}

impl Default for SplitStyle {
    fn default() -> Self {
        Self {
            divider_thickness: 1.,
            divider_hit_thickness: 7.,
            pane_padding: 0.,
            pane_chrome_height: 28.,
            minimum_pane_content_width: 200.,
            minimum_pane_content_height: 64.,
        }
    }
}

impl SplitStyle {
    /// `LayoutStyle.minimumPaneSize`: the content minimum plus the chrome and the padding.
    pub fn minimum_pane_size(&self) -> Size {
        Size {
            width: self.minimum_pane_content_width + self.pane_padding * 2.,
            height: self.pane_chrome_height + self.minimum_pane_content_height + self.pane_padding * 2.,
        }
    }

    /// `LayoutStyle.effectiveDividerHitThickness`.
    pub fn effective_divider_hit_thickness(&self) -> f64 {
        swift_max(self.divider_hit_thickness, self.pane_padding * 2. + self.divider_thickness)
    }
}

/// `DividerGeometry`: a divider's line, hit area, the rect it divides and its children's minimums.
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

/// `SplitLayoutResult`: each pane's frame (a pane id that repeats keeps its last frame, as the Swift
/// dictionary does) and the dividers in visit order.
#[derive(Clone, Debug, Default, PartialEq, Serialize)]
pub struct SplitLayout {
    pub panes: BTreeMap<String, Rect>,
    pub dividers: Vec<Divider>,
}

pub fn split_axis(axis: Axis) -> SplitAxis {
    match axis {
        Axis::Horizontal => SplitAxis::Horizontal,
        Axis::Vertical => SplitAxis::Vertical,
    }
}

/// `CGSize.extent(along:)`.
pub fn extent(size: Size, axis: SplitAxis) -> f64 {
    match axis {
        SplitAxis::Horizontal => size.width,
        SplitAxis::Vertical => size.height,
    }
}

fn combine(first: Size, second: Size, axis: SplitAxis, t: f64) -> Size {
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

/// `SplitGeometry.minimumSize(of:style:)`: a same-axis chain adds its children and dividers, a
/// perpendicular split takes the larger child.
pub fn minimum_size(node: &Node, style: &SplitStyle) -> Size {
    match node {
        Node::Leaf { .. } => style.minimum_pane_size(),
        Node::Split { axis, a, b, .. } => combine(
            minimum_size(a, style),
            minimum_size(b, style),
            split_axis(*axis),
            style.divider_thickness,
        ),
    }
}

type Minimums<'a> = HashMap<&'a str, (Size, Size)>;

fn collect_minimums<'a>(
    node: &'a Node,
    style: &SplitStyle,
    into: &mut Minimums<'a>,
    repeated: &mut BTreeSet<&'a str>,
) -> Size {
    match node {
        Node::Leaf { .. } => style.minimum_pane_size(),
        Node::Split { split, axis, a, b, .. } => {
            let first = collect_minimums(a, style, into, repeated);
            let second = collect_minimums(b, style, into, repeated);
            if into.insert(split.as_str(), (first, second)).is_some() {
                repeated.insert(split.as_str());
            }
            combine(first, second, split_axis(*axis), style.divider_thickness)
        }
    }
}

/// `SplitGeometry.layout(_:in:style:scale:)`: pane and divider frames for `node` filling `rect`, edges
/// on device pixels at `scale`.
pub fn layout(node: &Node, rect: Rect, style: &SplitStyle, scale: f64) -> SplitLayout {
    let mut minimums = Minimums::new();
    let mut repeated = BTreeSet::new();
    collect_minimums(node, style, &mut minimums, &mut repeated);
    for id in repeated {
        minimums.remove(id);
    }
    let mut result = SplitLayout::default();
    layout_into(node, rect, style, scale, &minimums, &mut result);
    result
}

fn layout_into(
    node: &Node,
    rect: Rect,
    style: &SplitStyle,
    scale: f64,
    minimums: &Minimums<'_>,
    result: &mut SplitLayout,
) {
    match node {
        Node::Leaf { pane } => {
            result.panes.insert(pane.clone(), rect);
        }
        Node::Split { split, axis, ratio, a, b } => {
            let axis = split_axis(*axis);
            let t = style.divider_thickness;
            let along = match axis {
                SplitAxis::Horizontal => rect.width(),
                SplitAxis::Vertical => rect.height(),
            };
            let available = swift_max(0., along - t);
            let (min_a, min_b) = minimums
                .get(split.as_str())
                .copied()
                .unwrap_or_else(|| (minimum_size(a, style), minimum_size(b, style)));
            let minimum_a = extent(min_a, axis);
            let minimum_b = extent(min_b, axis);
            let a_extent = first_extent(*ratio, available, minimum_a, minimum_b, scale);
            let (a_rect, divider, b_rect) = match axis {
                SplitAxis::Horizontal => {
                    let a_rect = Rect::new(rect.min_x(), rect.min_y(), a_extent, rect.height());
                    let divider = Rect::new(rect.min_x() + a_extent, rect.min_y(), t, rect.height());
                    let b_rect = Rect::new(
                        divider.max_x(),
                        rect.min_y(),
                        swift_max(0., rect.max_x() - divider.max_x()),
                        rect.height(),
                    );
                    (a_rect, divider, b_rect)
                }
                SplitAxis::Vertical => {
                    let a_rect = Rect::new(rect.min_x(), rect.min_y(), rect.width(), a_extent);
                    let divider = Rect::new(rect.min_x(), rect.min_y() + a_extent, rect.width(), t);
                    let b_rect = Rect::new(
                        rect.min_x(),
                        divider.max_y(),
                        rect.width(),
                        swift_max(0., rect.max_y() - divider.max_y()),
                    );
                    (a_rect, divider, b_rect)
                }
            };
            let (center, cross_start, cross_length) = match axis {
                SplitAxis::Horizontal => (divider.mid_x(), rect.min_y(), rect.height()),
                SplitAxis::Vertical => (divider.mid_y(), rect.min_x(), rect.width()),
            };
            let hit = DividerBand::new(
                axis,
                center,
                t,
                style.effective_divider_hit_thickness(),
                cross_start,
                cross_length,
                scale,
            )
            .hit;
            result.dividers.push(Divider {
                id: split.clone(),
                axis,
                frame: divider,
                hit_frame: hit,
                container: rect,
                minimum_a,
                minimum_b,
            });
            layout_into(a, a_rect, style, scale, minimums, result);
            layout_into(b, b_rect, style, scale, minimums, result);
        }
    }
}

/// `SplitGeometry.firstExtent`: `ratio` of the available space, clamped so both children keep their
/// minimums; when both cannot fit, shared in proportion to the minimums. Pixel-rounded.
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

/// The inputs of [`ratio_for_pointer`] (`SplitGeometry.ratio(forPointer:...)`).
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PointerRatio {
    pub pointer: f64,
    #[serde(default)]
    pub grab_offset: f64,
    pub container: Rect,
    pub axis: SplitAxis,
    #[serde(default)]
    pub style: SplitStyle,
    pub minimum_a: Option<f64>,
    pub minimum_b: Option<f64>,
    #[serde(default)]
    pub snaps: Vec<f64>,
    #[serde(default)]
    pub snap_distance: f64,
}

/// The ratio that puts a divider under the pointer, keeping both minimums and landing on a snap
/// within `snap_distance`; clamped to the daemon's range.
pub fn ratio_for_pointer(input: &PointerRatio) -> f64 {
    let (start, along) = match input.axis {
        SplitAxis::Horizontal => (input.container.min_x(), input.container.width()),
        SplitAxis::Vertical => (input.container.min_y(), input.container.height()),
    };
    let available = along - input.style.divider_thickness;
    if !(available > 0.) {
        return 0.5;
    }
    let leaf = extent(input.style.minimum_pane_size(), input.axis);
    let min_a = input.minimum_a.unwrap_or(leaf);
    let min_b = input.minimum_b.unwrap_or(leaf);
    let mut a_extent = input.pointer - input.grab_offset - start;
    if available >= min_a + min_b {
        a_extent = swift_min(swift_max(a_extent, min_a), available - min_b);
    }
    let candidates = input
        .snaps
        .iter()
        .map(|&ratio| (ratio, ratio * available))
        .filter(|&(_, at)| (at - a_extent).abs() <= input.snap_distance && at >= min_a && available - at >= min_b);
    let snap = swift_min_by(candidates, |x, y| (x.1 - a_extent).abs() < (y.1 - a_extent).abs());
    let ratio = snap.map_or(a_extent / available, |(ratio, _)| ratio);
    swift_min(swift_max(ratio, RATIO_MIN), RATIO_MAX)
}
