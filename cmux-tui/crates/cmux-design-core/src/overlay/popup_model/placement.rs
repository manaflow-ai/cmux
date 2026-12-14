//! `PopupPlacement` (Overlay/PopupPlacement.swift): where a page's popup goes on the screen once
//! it has no room in its web view, like a Mac menu. Screen coordinates, y up.

use super::super::popup::Rect;
use serde::{Deserialize, Serialize};

/// `PopupPlacement.sideGap`: a submenu's gap from the row it opens beside.
pub const SIDE_GAP: f64 = crate::menu::look::SIDE_GAP;
/// `PopupPlacement.defaultGap`: `frame(...)`'s default vertical gap.
pub const GAP: f64 = 1.0;
/// `frame(...)`'s and `sideBySideFrame(...)`'s default margin.
pub const MARGIN: f64 = 6.0;

/// A `CGSize`.
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Size {
    pub width: f64,
    pub height: f64,
}

/// `PopupPlacement.Side`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Side {
    Below,
    Above,
}

/// `PopupPlacement.HorizontalSide`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum HorizontalSide {
    Right,
    Left,
}

/// A frame and the side it went on.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Placed<S> {
    pub frame: Rect,
    pub side: S,
}

fn min_x(r: Rect) -> f64 {
    r.x.min(r.x + r.width)
}
fn max_x(r: Rect) -> f64 {
    r.x.max(r.x + r.width)
}
fn min_y(r: Rect) -> f64 {
    r.y.min(r.y + r.height)
}
fn max_y(r: Rect) -> f64 {
    r.y.max(r.y + r.height)
}
fn mid_x(r: Rect) -> f64 {
    (min_x(r) + max_x(r)) / 2.0
}

/// `CGRect.integral`: standardized, origin floored and far corner ceiled.
pub fn integral(r: Rect) -> Rect {
    let (x0, y0) = (min_x(r).floor(), min_y(r).floor());
    Rect::new(x0, y0, max_x(r).ceil() - x0, max_y(r).ceil() - y0)
}

/// `frame(anchor:size:preferred:trailing:centered:screen:gap:margin:)`
/// (PopupPlacement.swift:17): below the anchor when it fits, else above, else the side with more
/// room, slid inside `screen` less `margin`. `trailing` lines the trailing edges up; `centered`
/// (over `trailing`) centers on the anchor. A point anchor (zero size) may take its other corner
/// and is not rounded; any other frame is `integral`.
#[allow(clippy::too_many_arguments, reason = "Swift's parameter list, one for one")]
pub fn frame(
    anchor: Rect,
    size: Size,
    preferred: Side,
    trailing: bool,
    centered: bool,
    screen: Rect,
    gap: f64,
    margin: f64,
) -> Placed<Side> {
    let room_below = min_y(anchor) - gap - (min_y(screen) + margin);
    let room_above = (max_y(screen) - margin) - (max_y(anchor) + gap);
    let order = if preferred == Side::Below {
        [Side::Below, Side::Above]
    } else {
        [Side::Above, Side::Below]
    };
    let room = |side: Side| if side == Side::Below { room_below } else { room_above };
    let side = order
        .into_iter()
        .find(|s| room(*s) >= size.height)
        .unwrap_or(if room_below >= room_above { Side::Below } else { Side::Above });
    let screen_height = max_y(screen) - min_y(screen);
    let screen_width = max_x(screen) - min_x(screen);
    let height = size.height.min((screen_height - 2.0 * margin).max(0.0));
    let width = size.width.min((screen_width - 2.0 * margin).max(0.0));
    let origin_y =
        if side == Side::Below { min_y(anchor) - gap - height } else { max_y(anchor) + gap };
    let y = (min_y(screen) + margin).max(origin_y).min(max_y(screen) - margin - height);
    // A centered card starts on a whole point, so `integral` never widens it past its content.
    let leading = if centered {
        (mid_x(anchor) - width / 2.0).round()
    } else if trailing {
        max_x(anchor) - width
    } else {
        min_x(anchor)
    };
    let point = anchor.width == 0.0 && anchor.height == 0.0;
    let mut origin_x = leading;
    if point && !centered {
        // At a pointer the other corner is just as good, and keeps the click on the edge.
        let other = if trailing { min_x(anchor) } else { max_x(anchor) - width };
        if (leading < min_x(screen) + margin || leading + width > max_x(screen) - margin)
            && other >= min_x(screen) + margin
            && other + width <= max_x(screen) - margin
        {
            origin_x = other;
        }
    }
    let x = (min_x(screen) + margin).max(origin_x).min(max_x(screen) - margin - width);
    let placed = Rect::new(x, y, width, height);
    Placed { frame: if point { placed } else { integral(placed) }, side }
}

/// `sideBySideFrame(anchor:size:screen:gap:margin:)` (PopupPlacement.swift:50): a submenu right
/// of its row, left when it does not fit there and the left has more room; its top on the row's,
/// clamped to the screen.
pub fn side_by_side_frame(
    anchor: Rect,
    size: Size,
    screen: Rect,
    gap: f64,
    margin: f64,
) -> Placed<HorizontalSide> {
    let screen_width = max_x(screen) - min_x(screen);
    let screen_height = max_y(screen) - min_y(screen);
    let width = size.width.min(screen_width - 2.0 * margin);
    let room_right = max_x(screen) - margin - max_x(anchor) - gap;
    let room_left = min_x(anchor) - gap - (min_x(screen) + margin);
    let side = if room_right >= width || room_right >= room_left {
        HorizontalSide::Right
    } else {
        HorizontalSide::Left
    };
    let raw_x = if side == HorizontalSide::Right {
        max_x(anchor) + gap
    } else {
        min_x(anchor) - gap - width
    };
    let x = (min_x(screen) + margin).max(raw_x).min(max_x(screen) - margin - width);
    let height = size.height.min(screen_height - 2.0 * margin);
    let raw_y = max_y(anchor) - height;
    let y = (min_y(screen) + margin).max(raw_y).min(max_y(screen) - margin - height);
    Placed { frame: integral(Rect::new(x, y, width, height)), side }
}

/// `pointerConfinement(at:size:viewport:)` (PopupPlacement.swift:83): the space AppKit may track
/// a pointer menu in: the viewport's part on the side the menu opens, when the menu fits there.
pub fn pointer_confinement(x: f64, y: f64, size: Size, viewport: Rect) -> Rect {
    let anchor = Rect::new(x, y, 0.0, 0.0);
    let placed = frame(anchor, size, Side::Below, false, false, viewport, 0.0, 0.0);
    let width = max_x(viewport) - min_x(viewport);
    if placed.side == Side::Below && y - min_y(viewport) >= size.height {
        return Rect::new(min_x(viewport), min_y(viewport), width, y - min_y(viewport));
    }
    if placed.side == Side::Above && max_y(viewport) - y >= size.height {
        return Rect::new(min_x(viewport), y, width, max_y(viewport) - y);
    }
    viewport
}
