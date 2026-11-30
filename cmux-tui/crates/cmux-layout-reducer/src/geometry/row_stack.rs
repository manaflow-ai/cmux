//! The rows of one column (Swift `RowStackGeometry`, plans/cmux-next/rows.md Geometry): where each row
//! sits in content space, how tall the stack is, whether it scrolls, and the handles between rows.

use super::divider_band::DividerBand;
use super::{Rect, SplitAxis, ceil_to_pixel, round_to_pixel};
use crate::scroll::{swift_max, swift_min};
use serde::{Deserialize, Serialize};

/// `LayoutRow.heightRange`.
pub const HEIGHT_MIN: i64 = 100;
pub const HEIGHT_MAX: i64 = 1000;

/// A row as the stack reads it: its id and its height in permille of the column.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct RowInput {
    pub id: String,
    pub height: i64,
}

/// `RowFrame`.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct RowFrame {
    pub id: String,
    pub frame: Rect,
}

/// `RowEdgeGeometry` without its column: the handle between `upper` and `lower`.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RowEdge {
    pub upper: String,
    pub lower: String,
    pub hit_frame: Rect,
}

/// `RowStackGeometry`.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RowStack {
    pub frame: Rect,
    pub rows: Vec<RowFrame>,
    pub content_height: f64,
    pub gap: f64,
}

/// `pixelHeight(permille:columnHeight:gap:)`: `(height + gap) * p / 1000 - gap`, at least 1.
pub fn pixel_height(permille: f64, column_height: f64, gap: f64) -> f64 {
    swift_max(1., (column_height + gap) * permille / 1000. - gap)
}

/// `permille(forPixelHeight:columnHeight:gap:)`: the inverse of [`pixel_height`], rounded and
/// clamped to 100...1000.
pub fn permille(height: f64, column_height: f64, gap: f64) -> i64 {
    let denominator = column_height + gap;
    if !(denominator > 0.) {
        return HEIGHT_MAX;
    }
    let value = ((height + gap) / denominator * 1000.).round() as i64;
    value.clamp(HEIGHT_MIN, HEIGHT_MAX)
}

/// `RowStackGeometry.compute`: rows summing to at most 1000 fill `frame` in proportion, above 1000
/// they keep their heights and the stack scrolls; `fits` always fills and never scrolls. A row keeps
/// its `minimum_heights` entry unless `fits` cannot give it.
pub fn compute(rows: &[RowInput], minimum_heights: &[f64], frame: Rect, gap: f64, fits: bool, scale: f64) -> RowStack {
    let sum: i64 = rows.iter().map(|row| row.height.max(1)).sum();
    let fill = fits || sum <= 1000;
    let factor = if fill && sum > 0 { 1000. / sum as f64 } else { 1. };
    let frame_height = frame.height();
    let mut heights: Vec<f64> = rows
        .iter()
        .map(|row| round_to_pixel(pixel_height(row.height.max(1) as f64 * factor, frame_height, gap), scale))
        .collect();
    let with_minimums: Vec<f64> = heights
        .iter()
        .enumerate()
        .map(|(index, &height)| match minimum_heights.get(index) {
            Some(&minimum) => swift_max(height, ceil_to_pixel(minimum, scale)),
            None => height,
        })
        .collect();
    let available = frame_height - gap * rows.len().saturating_sub(1) as f64;
    if !fits || with_minimums.iter().sum::<f64>() <= available + 0.5 {
        heights = with_minimums;
    }
    let total: f64 = heights.iter().sum();
    let mut y = frame.min_y();
    let mut placed = Vec::with_capacity(rows.len());
    for (index, row) in rows.iter().enumerate() {
        let mut height = heights[index];
        if fill && index == rows.len() - 1 && total <= available + 0.5 {
            height = swift_max(1., frame.max_y() - y);
        }
        placed.push(RowFrame { id: row.id.clone(), frame: Rect::new(frame.min_x(), y, frame.width(), height) });
        y += height + gap;
    }
    let content = placed.last().map_or(frame_height, |last| last.frame.max_y() - frame.min_y());
    RowStack {
        frame,
        rows: placed,
        content_height: if fits { swift_min(content, frame_height) } else { content },
        gap,
    }
}

impl RowStack {
    /// `scrolls`: the rows overflow the column.
    pub fn scrolls(&self) -> bool {
        self.content_height > self.frame.height() + 0.5
    }

    /// `maxOffset`.
    pub fn max_offset(&self) -> f64 {
        swift_max(0., self.content_height - self.frame.height())
    }

    /// `edges(lineThickness:hitThickness:scale:)`: the handle centered on each gap between rows.
    pub fn edges(&self, line_thickness: f64, hit_thickness: f64, scale: f64) -> Vec<RowEdge> {
        self.rows
            .windows(2)
            .map(|pair| {
                let (upper, lower) = (&pair[0], &pair[1]);
                let mid = (upper.frame.max_y() + lower.frame.min_y()) / 2.;
                let band = DividerBand::new(
                    SplitAxis::Vertical,
                    mid,
                    line_thickness,
                    hit_thickness,
                    self.frame.min_x(),
                    self.frame.width(),
                    scale,
                );
                RowEdge { upper: upper.id.clone(), lower: lower.id.clone(), hit_frame: band.hit }
            })
            .collect()
    }
}
