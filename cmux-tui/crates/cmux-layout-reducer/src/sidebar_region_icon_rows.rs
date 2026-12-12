//! The pinned bands' icon rows (`sidebar_region_layout`'s child, its own file for the god-file budget): a list
//! item with its label hidden, and a line of icon-only items.

use super::{Flow, Lines, Metrics, Row, RowKind, align_of, chunk, gap_of, int, lay};
use crate::sidebar_drag_geometry::Rect;
use crate::sidebar_layout::{Alignment, Item, Section};
use std::collections::HashMap;

/// One item of a list section at `(x, y)`, `width` wide: a full row, or with its label hidden (Hide Label, an
/// item's `shows_label` false) the icon alone, a row-height square whose glyph stays on the rows' glyph column.
/// Leo 2026-12-10: "hide label doesnt do anything" on the Chief row, a list item, where only a line hid labels.
pub(super) fn list_row(
    section: &Section,
    item: &Item,
    x: f64,
    y: f64,
    width: f64,
    m: &Metrics,
) -> Row {
    let ids = (item.id.clone(), section.id.clone());
    if item.shows_label {
        return Row {
            kind: RowKind::Item { item: ids.0, section: ids.1 },
            frame: Rect { x, y, width, height: m.row_height },
        };
    }
    let side = m.row_height;
    let shift = m.glyph_column.map_or(0.0, |column| 0f64.max(column - side / 2.0));
    Row {
        kind: RowKind::Tile { item: ids.0, section: ids.1 },
        frame: Rect { x: x + shift, y, width: side.min(0f64.max(width - shift)), height: side },
    }
}

/// A line of icon-only items: row-height squares, no gap unless the section
/// sets one, wrapped when they do not fit. Leading lines put the first glyph
/// on the rows' glyph column.
pub(super) fn place_icon_line(
    section: &Section,
    column: f64,
    (x, y): (f64, f64),
    width: f64,
    icon_widths: &HashMap<String, f64>,
    m: &Metrics,
) -> Flow {
    let side = m.row_height;
    let gap = gap_of(section).unwrap_or(0.0);
    let align = align_of(section);
    let shift = if align == Alignment::Leading { 0f64.max(column - side / 2.0) } else { 0.0 };
    let icon = |item: &Item| icon_widths.get(&item.id).copied().unwrap_or(side);
    let widest = section
        .items
        .iter()
        .map(icon)
        .fold(None, |widest: Option<f64>, w| Some(widest.map_or(w, |v| v.max(w))));
    let widest = widest.unwrap_or(side);
    let per_line = 1.max(int((width - shift + gap) / (widest + gap)));
    let tile = |item: &Item| RowKind::Tile { item: item.id.clone(), section: section.id.clone() };
    let lines = Lines { gap, align, line_height: side, full_line: None };
    let mut flow = lay(
        &chunk(&section.items, per_line),
        &tile,
        &icon,
        (x + shift, y),
        0f64.max(width - shift),
        lines,
    );
    flow.fixed_gap = Some(gap);
    flow
}
