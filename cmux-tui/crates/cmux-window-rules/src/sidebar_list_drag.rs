//! The workspace list's drag reorder rules, ported from the app's `SidebarListDrag` and
//! `SidebarListView+Drag` (step A of the Swift-to-Rust move in RFD why-swift; the Swift stays
//! until the app-ffi re-pin, then goes). Pure geometry and choices: no I/O, no indexing.
//!
//! - [`probe_card`]: the card as drops see it (a workspace card's head row alone).
//! - [`moving_up`]: the drag's vertical direction after a move.
//! - [`probe_points`]: the leading edge and centre a card's drop is resolved at.
//! - [`probe_edge`]: which card point decided, as the drop probe names it, and its y.
//! - [`row_fraction`]: where in a row a base y falls.
//! - [`doc_card_y`]: the y a document drag hit-tests the card at.
//! - [`over_home`]: whether a block item's card is back over its own slot.
//! - [`keeps_last_gap`]: a refused place keeps the last open gap.
//! - [`rest_frame`], [`morphs`], [`lift_count`]: the lifted card's rest shape, morphing and badge.
//! - [`morph_step`]: the shape a morph goes to and the grab point it keeps.
//! - [`is_under_card`], [`look_rows`], [`is_same_frame`]: the landing's and drag look's row picks.

use serde::{Deserialize, Serialize};

/// A rectangle in list coordinates (y grows down, as the flipped list view's).
#[derive(Clone, Copy, Debug, Default, PartialEq, Deserialize, Serialize)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    pub fn max_x(&self) -> f64 {
        self.x + self.width
    }
    pub fn max_y(&self) -> f64 {
        self.y + self.height
    }
    pub fn mid_y(&self) -> f64 {
        self.y + self.height / 2.0
    }
}

/// The card as drops see it: a workspace card with a head row resolves against that row alone,
/// so its centre can still reach a row's onto band; any other card is itself.
pub fn probe_card(card: Rect, head_height: Option<f64>) -> Rect {
    match head_height {
        Some(head) => Rect { height: card.height.min(head), ..card },
        None => card,
    }
}

/// The drag's direction after the pointer moved to `y` from `last_y`: a move with no vertical
/// change keeps the direction it had.
pub fn moving_up(y: f64, last_y: f64, was_moving_up: bool) -> bool {
    if y == last_y { was_moving_up } else { y < last_y }
}

/// The card points a drop is resolved at, `(leading, centre)`: the leading edge is the card's
/// top moving up, its bottom moving down. The list's `dropY` maps each before the resolver reads it.
pub fn probe_points(card: Rect, moving_up: bool) -> (f64, f64) {
    (if moving_up { card.y } else { card.max_y() }, card.mid_y())
}

/// Which card point decided, as the drop probe names it (`"centre"`, else the leading edge's
/// `"top"` or `"bottom"`), and the display y it was at.
pub fn probe_edge(
    used_centre: bool,
    moving_up: bool,
    centre: f64,
    leading: f64,
) -> (&'static str, f64) {
    if used_centre {
        ("centre", centre)
    } else {
        (if moving_up { "top" } else { "bottom" }, leading)
    }
}

/// Where in a row (at `row_y`, `row_height` tall) the base y falls, 0 at its top; 0 for an empty row.
pub fn row_fraction(y: f64, row_y: f64, row_height: f64) -> f64 {
    if row_height > 0.0 { (y - row_y) / row_height } else { 0.0 }
}

/// The y a document drag hit-tests at. A card that morphs (one row) or a tile's card uses its
/// rest shape's centre under the pointer, which does not move when the card changes shape (no hit
/// oscillation at a block edge); any other card uses its probe card's centre.
pub fn doc_card_y(
    rest_centred: bool,
    pointer_y: f64,
    grab_offset_y: f64,
    rest_height: f64,
    lift_height: f64,
    probe_mid_y: f64,
) -> f64 {
    if rest_centred {
        pointer_y - grab_offset_y * rest_height / lift_height.max(1.0) + rest_height / 2.0
    } else {
        probe_mid_y
    }
}

/// Whether a block item's card at `display_y` is back over its own slot (`rest`'s rows, top
/// inclusive): a drop there goes where it came from.
pub fn over_home(display_y: f64, rest: Rect) -> bool {
    display_y >= rest.y && display_y < rest.max_y()
}

/// Whether a hit the document refuses keeps the drag's last open gap: so the rows do not spring
/// shut and open again at every row the drop cannot take.
pub fn keeps_last_gap(hit_accepted: bool, had_doc_target: bool, shows_gap: bool) -> bool {
    !hit_accepted && had_doc_target && shows_gap
}

/// The lifted card's rest shape as a list row: a grouped row lifts at the list's `inset`, its
/// indent coming back only for a drop into a group.
pub fn rest_frame(row: Rect, inset: f64) -> Rect {
    let step_in = (row.x - inset).max(0.0);
    Rect { x: row.x - step_in, width: row.width + step_in, ..row }
}

/// Whether the card morphs to the drop's shape: one lifted row only; a stack or a group's
/// block keeps its shape.
pub fn morphs(lifted_rows: usize, stacked: bool) -> bool {
    lifted_rows == 1 && !stacked
}

/// The count badge on the lifted card: a stack shows it only for rows its card cannot show,
/// any other card the rows it carries (`dragged`: the workspaces, 1 for anything else).
pub fn lift_count(stacked: bool, shown: usize, dragged: usize) -> usize {
    if stacked && shown >= dragged { 1 } else { dragged }
}

/// One morph step: the shape the card goes to and the grab offsets scaled to it.
#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[cfg_attr(test, derive(Default))]
#[serde(rename_all = "camelCase")]
pub struct MorphStep {
    pub frame: Rect,
    pub grab_offset_x: f64,
    pub grab_offset_y: f64,
}

/// The morph of a card now `old` to `shape` (a block slot, else its list row; `rest` says which)
/// for a pointer at `(pointer_x, pointer_y)`, or None when it has that shape already. A row shape
/// into a group steps in by `group_step_in` from `inset`. The pointer keeps the same relative grab
/// point; a rest-shaped card keeps its x locked to the shape.
#[allow(clippy::too_many_arguments)]
pub fn morph_step(
    old: Rect,
    shape: Rect,
    rest: bool,
    group_step_in: Option<f64>,
    inset: f64,
    pointer_x: f64,
    pointer_y: f64,
    grab_offset_x: f64,
    grab_offset_y: f64,
) -> Option<MorphStep> {
    let mut shape = shape;
    if rest && let Some(step_in) = group_step_in {
        shape.x = inset + step_in;
        shape.width = (shape.width - step_in).max(0.0);
    }
    let same_size = shape.width == old.width && shape.height == old.height;
    if same_size && !(rest && shape.x != old.x) {
        return None;
    }
    let sx = if old.width > 0.0 { shape.width / old.width } else { 1.0 };
    let sy = if old.height > 0.0 { shape.height / old.height } else { 1.0 };
    let (grab_offset_x, grab_offset_y) = (grab_offset_x * sx, grab_offset_y * sy);
    let x = if rest { shape.x } else { pointer_x - grab_offset_x };
    Some(MorphStep {
        frame: Rect { x, y: pointer_y - grab_offset_y, width: shape.width, height: shape.height },
        grab_offset_x,
        grab_offset_y,
    })
}

/// Whether a row at `frame` is under one of the landing `cards`: they overlap by more than two
/// points of height (a row leaving from under a card goes at once, not in a fade).
pub fn is_under_card(frame: Rect, cards: &[Rect]) -> bool {
    cards.iter().any(|card| {
        let overlap_x = frame.max_x().min(card.max_x()) - frame.x.max(card.x);
        let overlap_y = frame.max_y().min(card.max_y()) - frame.y.max(card.y);
        overlap_x > 0.0 && overlap_y > 2.0
    })
}

/// The rows a drag look moves, sorted: those with a view (`with_views`, row indexes) and those the
/// realization band `[realize_top, realize_bottom)` reaches, found from the last row starting at or
/// above its top (`row_tops` in y order; the rows do not overlap). None for the band: no realization.
pub fn look_rows(
    with_views: &[usize],
    row_tops: &[f64],
    realize: Option<(f64, f64)>,
) -> Vec<usize> {
    let mut rows: Vec<usize> = with_views.to_vec();
    if let Some((top, bottom)) = realize {
        let start = row_tops.partition_point(|y| *y <= top).saturating_sub(1);
        rows.extend(
            row_tops
                .iter()
                .enumerate()
                .skip(start)
                .take_while(|(_, y)| **y < bottom)
                .map(|(i, _)| i),
        );
    }
    rows.sort_unstable();
    rows.dedup();
    rows
}

/// Within half a point of `other` on every edge read (x, y, width, height): a landing that needs no retarget.
pub fn is_same_frame(frame: Rect, other: Rect) -> bool {
    (frame.x - other.x).abs() <= 0.5
        && (frame.y - other.y).abs() <= 0.5
        && (frame.width - other.width).abs() <= 0.5
        && (frame.height - other.height).abs() <= 0.5
}

#[cfg(test)]
#[path = "sidebar_list_drag_tests.rs"]
mod tests;
