//! The math of a scrolling strip of columns (Swift `ColumnStripGeometry`, `CmuxNextLayout/Geometry/
//! ColumnGeometry.swift`): a column's pixel width and its inverse, the content-space frames of a strip,
//! its resting offsets and the column nearest the leading edge. Offsets are the content-space x of the
//! viewport's leading edge.

use super::{Rect, Size, ceil_to_pixel, round_to_pixel};
use crate::scroll::{swift_max, swift_min, swift_min_by};
use serde::Serialize;

/// `ColumnWidthPreset.defaultWidth`.
pub const DEFAULT_WIDTH: f64 = 0.5;
/// `ColumnWidthPreset.widthRange`.
pub const WIDTH_MIN: f64 = 0.1;
pub const WIDTH_MAX: f64 = 1.0;
/// `ColumnStripGeometry.edgeTolerance`: float slack when a column's unrounded end meets the edge.
pub const EDGE_TOLERANCE: f64 = 0.01;

/// `pixelWidth(fraction:viewportWidth:gap:)`: `(viewport - gap) * fraction - gap`, at least 1.
pub fn pixel_width(fraction: f64, viewport_width: f64, gap: f64) -> f64 {
    swift_max(1., (viewport_width - gap) * fraction - gap)
}

/// `fraction(forPixelWidth:viewportWidth:gap:)`: the inverse of [`pixel_width`], clamped to the
/// daemon range.
pub fn fraction(width: f64, viewport_width: f64, gap: f64) -> f64 {
    let denominator = viewport_width - gap;
    if !(denominator > 0.) {
        return DEFAULT_WIDTH;
    }
    swift_min(swift_max((width + gap) / denominator, WIDTH_MIN), WIDTH_MAX)
}

/// A strip's column frames and its content width.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StripFrames {
    pub frames: Vec<Rect>,
    pub content_width: f64,
}

/// `frames(widths:viewport:gap:scale:minimumWidths:)`: columns left to right with a gap before,
/// between and after them. A strip whose columns fit ends exactly at the trailing edge; a column below
/// its minimum width widens (up to the viewport minus its gaps), and from there on nothing snaps.
pub fn frames(widths: &[f64], viewport: Size, gap: f64, scale: f64, minimum_widths: &[f64]) -> StripFrames {
    let mut x = gap;
    let mut ideal_x = gap;
    let mut widened = false;
    let trailing_edge = viewport.width - gap;
    let widest = swift_max(1., viewport.width - gap * 2.);
    let mut frames = Vec::with_capacity(widths.len());
    for (index, &fraction) in widths.iter().enumerate() {
        let ideal = pixel_width(fraction, viewport.width, gap);
        let mut width = round_to_pixel(ideal, scale);
        let ideal_end = ideal_x + ideal;
        ideal_x = ideal_end + gap;
        let room = trailing_edge - x;
        if !widened
            && room >= 1.
            && ideal_end <= trailing_edge + EDGE_TOLERANCE
            && (width > room || (ideal_end - trailing_edge).abs() <= EDGE_TOLERANCE)
        {
            width = room;
        }
        if let Some(&minimum) = minimum_widths.get(index) {
            if width < minimum {
                let minimum = ceil_to_pixel(swift_min(minimum, widest), scale);
                if minimum > width {
                    width = minimum;
                    widened = true;
                }
            }
        }
        frames.push(Rect::new(x, 0., width, viewport.height));
        x += width + gap;
    }
    let content_width = if frames.is_empty() {
        viewport.width
    } else if x - viewport.width < 0.001 {
        swift_min(x, viewport.width)
    } else {
        x
    };
    StripFrames { frames, content_width }
}

/// `maxOffset(contentWidth:viewportWidth:)`.
pub fn max_offset(content_width: f64, viewport_width: f64) -> f64 {
    swift_max(0., content_width - viewport_width)
}

/// `clamp(_:contentWidth:viewportWidth:)`.
pub fn clamp(offset: f64, content_width: f64, viewport_width: f64) -> f64 {
    swift_min(swift_max(offset, 0.), max_offset(content_width, viewport_width))
}

/// `snapOffsets(frames:contentWidth:viewportWidth:gap:)`: each column's leading edge at the
/// viewport's leading edge and each trailing edge at the trailing edge, clamped, ascending, with
/// values within half a point of the previous kept dropped.
pub fn snap_offsets(frames: &[Rect], content_width: f64, viewport_width: f64, gap: f64) -> Vec<f64> {
    let mut values = vec![0., max_offset(content_width, viewport_width)];
    for frame in frames {
        values.push(clamp(frame.min_x() - gap, content_width, viewport_width));
        values.push(clamp(frame.max_x() + gap - viewport_width, content_width, viewport_width));
    }
    values.sort_by(f64::total_cmp);
    let mut result: Vec<f64> = Vec::with_capacity(values.len());
    for value in values {
        if result.last().is_none_or(|last| (last - value).abs() > 0.5) {
            result.push(value);
        }
    }
    result
}

/// `leadingColumnIndex(frames:offset:gap:)`: the column whose leading edge is nearest the viewport's
/// leading edge (the first on a tie).
pub fn leading_column_index(frames: &[Rect], offset: f64, gap: f64) -> Option<usize> {
    let distance = |i: &usize| (frames[*i].min_x() - gap - offset).abs();
    swift_min_by(0..frames.len(), |a, b| distance(a) < distance(b))
}
