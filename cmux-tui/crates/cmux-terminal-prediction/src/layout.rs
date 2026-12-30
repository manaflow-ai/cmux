//! Which predicted glyphs fit on the cursor row, and the span of cells the
//! overlay covers to draw them. Pure cell arithmetic: the host supplies the
//! grid geometry and turns cells into points.

use crate::glyph::{PredictedGlyph, Standing};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PredictionOverlayLayout {
    /// The glyphs to draw, each keeping its offset from the live cursor.
    pub glyphs: Vec<PredictedGlyph>,
    /// Offset from the cursor of the overlay's first cell. Negative while a
    /// confirmed glyph is held, positive when the first drawn glyph follows
    /// keystrokes that were never shown.
    pub leading_offset: i32,
    /// Offset of the caret marking where typing continues, or `None` when that
    /// cell is past the right margin.
    pub caret_offset: Option<i32>,
    /// Cells from `leading_offset` through the last glyph or the caret.
    pub cell_count: i32,
}

impl PredictionOverlayLayout {
    /// `cursor_column`: the cursor's zero-based column on screen; `columns`:
    /// the grid's width. `None` when nothing should be drawn.
    pub fn new(glyphs: &[PredictedGlyph], cursor_column: i32, columns: i32) -> Option<Self> {
        // On the last column the cursor may be waiting to wrap, and nothing
        // says whether the character under it is already printed. Offsets
        // there could be off by one cell either way, so prediction stops at the
        // margin rather than guess.
        if columns <= 0 || cursor_column < 0 || cursor_column >= columns.saturating_sub(1) {
            return None;
        }
        // Single pass over `glyphs`: collect on-row glyphs while computing row bounds,
        // caret anchor, and speculative flag.
        let mut on_row = Vec::with_capacity(glyphs.len());
        let mut first = i32::MAX;
        let mut last = i32::MIN;
        let mut min_all = i32::MAX;
        let mut last_typed: Option<i32> = None;
        let mut any_speculative = false;
        for &glyph in glyphs {
            let off = glyph.offset;
            if off < min_all {
                min_all = off;
            }
            if glyph.standing != Standing::Erased {
                last_typed = Some(match last_typed {
                    Some(prev) => prev.max(off),
                    None => off,
                });
                if glyph.standing == Standing::Speculative {
                    any_speculative = true;
                }
            }
            if let Some(col) = cursor_column.checked_add(off)
                && (0..columns).contains(&col)
            {
                if off < first {
                    first = off;
                }
                if off > last {
                    last = off;
                }
                on_row.push(glyph);
            }
        }
        if on_row.is_empty() {
            return None;
        }
        // Typing continues after the last live glyph, or, when every drawn cell
        // is a deleted one, at the first of those.
        let caret = match last_typed {
            Some(offset) => offset.saturating_add(1),
            None => min_all,
        };
        // Left of the cursor with nothing speculative, the caret would mark where
        // typing resumes once a pending erase lands, beside the live cursor
        // ghostty already draws. Only a drawn prediction justifies a second one.
        let caret_is_ahead = caret >= 0 || any_speculative;
        let caret_offset = (caret_is_ahead
            && cursor_column.checked_add(caret).is_some_and(|col| col < columns))
        .then_some(caret);
        let right = last.max(caret_offset.unwrap_or(last));
        Some(Self {
            glyphs: on_row,
            leading_offset: first,
            caret_offset,
            cell_count: right.saturating_sub(first).saturating_add(1),
        })
    }
}
