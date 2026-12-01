//! Control anchors: `PopupAnchor` (PopupAnchor.swift), a card or menu opened from a control,
//! and `CmuxPopoverAnchor` (PopoverAnchor.swift), the point an `NSMenu` pops up at.

use super::super::popup::{Point, Rect};
use super::placement::Size;
use serde::{Deserialize, Serialize};

/// `PopupAnchor.Edge`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Edge {
    #[default]
    Leading,
    Trailing,
}

/// `Metrics.space1` at interface scale 1: `PopupAnchor`'s default gap.
pub const DEFAULT_GAP: f64 = crate::tokens::metrics::SPACE_BASES[0];
/// `Metrics.space2` at interface scale 1: `PopupAnchor`'s default margin.
pub const DEFAULT_MARGIN: f64 = crate::tokens::metrics::SPACE_BASES[1];
/// `CmuxPopoverAnchor.defaultGap`.
pub const POPOVER_GAP: f64 = 6.0;

/// `CGRect.infinite`: what `cardFrame` keeps to on an axis with no screen.
pub const INFINITE: Rect = Rect::new(-f64::MAX / 2.0, -f64::MAX / 2.0, f64::MAX, f64::MAX);

/// `PopupAnchor`: a control's rect, the edge a popup lines up with, the gap and the margin.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PopupAnchor {
    pub rect: Rect,
    #[serde(default)]
    pub edge: Edge,
    #[serde(default = "default_gap")]
    pub gap: f64,
    #[serde(default = "default_margin")]
    pub margin: f64,
}

fn default_gap() -> f64 {
    DEFAULT_GAP
}
fn default_margin() -> f64 {
    DEFAULT_MARGIN
}

fn max_x(r: Rect) -> f64 {
    r.x + r.width
}
fn max_y(r: Rect) -> f64 {
    r.y + r.height
}

impl PopupAnchor {
    /// `init(rect:edge:gap:margin:)`.
    pub fn new(rect: Rect, edge: Edge, gap: f64, margin: f64) -> Self {
        PopupAnchor { rect, edge, gap, margin }
    }

    /// `init(point:)` (PopupAnchor.swift:51): a right-click; leading edge, no gap.
    pub fn at_point(point: Point) -> Self {
        PopupAnchor::new(Rect::new(point.x, point.y, 0.0, 0.0), Edge::Leading, 0.0, DEFAULT_MARGIN)
    }

    /// `cardFrame(size:visible:window:)` (PopupAnchor.swift:68): under the control on `edge`,
    /// above it with no room below, on the other edge when that one fits, slid inside the area.
    pub fn card_frame(&self, size: Size, visible: Option<Rect>, window: Option<Rect>) -> Rect {
        let rect = self.rect;
        let mut x = if self.edge == Edge::Leading { rect.x } else { max_x(rect) - size.width };
        let mut y = rect.y - self.gap - size.height;
        let Some(area) = self.area(size, visible, window) else {
            return Rect::new(x, y, size.width, size.height);
        };
        if y < area.y + self.margin
            && max_y(rect) + self.gap + size.height <= max_y(area) - self.margin
        {
            y = max_y(rect) + self.gap;
        }
        y = y.max(area.y + self.margin).min(max_y(area) - size.height - self.margin);
        let lowest = area.x + self.margin;
        let highest = max_x(area) - size.width - self.margin;
        let other = if self.edge == Edge::Leading { max_x(rect) - size.width } else { rect.x };
        let fits = |v: f64| v >= lowest && v <= lowest.max(highest);
        if !fits(x) && fits(other) {
            x = other;
        }
        x = x.max(lowest).min(highest);
        Rect::new(x, y, size.width, size.height)
    }

    /// `area(for:visible:window:)` (PopupAnchor.swift:87): per axis the window's part of the
    /// screen when the card fits in it with margins, else the screen; `None` with neither.
    fn area(&self, size: Size, visible: Option<Rect>, window: Option<Rect>) -> Option<Rect> {
        if visible.is_none() && window.is_none() {
            return None;
        }
        let visible = visible.unwrap_or(INFINITE);
        let Some(window) = window else { return Some(visible) };
        let Some(inside) = window.intersection(visible) else { return Some(visible) };
        let fits_x = size.width + 2.0 * self.margin <= inside.width;
        let fits_y = size.height + 2.0 * self.margin <= inside.height;
        Some(Rect::new(
            if fits_x { inside.x } else { visible.x },
            if fits_y { inside.y } else { visible.y },
            if fits_x { inside.width } else { visible.width },
            if fits_y { inside.height } else { visible.height },
        ))
    }

    /// `menuOrigin(size:flipped:)` (PopupAnchor.swift:106): the top-leading corner
    /// `NSMenu.popUp(positioning:at:in:)` takes, in the view's coordinates.
    pub fn menu_origin(&self, size: Size, flipped: bool) -> Point {
        let x =
            if self.edge == Edge::Leading { self.rect.x } else { max_x(self.rect) - size.width };
        Point { x, y: if flipped { max_y(self.rect) + self.gap } else { self.rect.y - self.gap } }
    }
}

/// `NSRectEdge`, as `menuPoint(in:gap:edge:)` reads it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RectEdge {
    MinX,
    MinY,
    MaxX,
    #[default]
    MaxY,
}

/// `CmuxPopoverAnchor.menuPoint(in:gap:edge:)` (PopoverAnchor.swift:15): the trigger's leading
/// edge, past the bottom (`maxY`, in view terms) or top (`minY`) by `gap`; a side edge takes
/// the bounds' maxY.
pub fn menu_point(bounds: Rect, flipped: bool, gap: f64, edge: RectEdge) -> Point {
    let y = match edge {
        RectEdge::MaxY => {
            if flipped {
                max_y(bounds) + gap
            } else {
                bounds.y - gap
            }
        }
        RectEdge::MinY => {
            if flipped {
                bounds.y - gap
            } else {
                max_y(bounds) + gap
            }
        }
        RectEdge::MinX | RectEdge::MaxX => max_y(bounds),
    };
    Point { x: bounds.x, y }
}

/// `menuPoint(for:in:gap:)` (PopoverAnchor.swift:38): above the trigger by the menu's height in
/// a toolbar that opens upward, else `menu_point` on `maxY`.
pub fn menu_point_for_menu(
    bounds: Rect,
    flipped: bool,
    gap: f64,
    opens_upward: bool,
    menu_height: f64,
) -> Point {
    if !opens_upward {
        return menu_point(bounds, flipped, gap, RectEdge::MaxY);
    }
    Point {
        x: bounds.x,
        y: if flipped { bounds.y - gap - menu_height } else { max_y(bounds) + gap + menu_height },
    }
}
