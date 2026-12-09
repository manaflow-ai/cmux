//! The blank rows a terminal keeps below its content when its grid
//! changes, the way Ghostty resizes one (PageList.resize): a phone that
//! rotates or shows its keyboard keeps the rows a Mac resized the same way
//! keeps.

use std::cmp::Ordering;

use crate::project::{joins_at, line_start, wrap_line};
use crate::terminal::{Row, Terminal};

/// The host's last lines laid out at some width, as a terminal of that
/// width holds them (Ghostty's reflow): which rows continue a soft wrap,
/// where the content ends, and the cursor's row.
struct Shape {
    /// Per row: it continues the row above it (a soft wrap).
    continues: Vec<bool>,
    /// Per row: its line holds a shell prompt (OSC 133). Ghostty marks each
    /// row a marked host row lands on; a line is marked whole or not at all
    /// but for output that goes on in a prompt's own line.
    prompts: Vec<bool>,
    /// Rows through the last line with something in it, or the cursor's.
    end: usize,
    cursor: usize,
    /// Rows above `continues` (at least: an older line takes one or more).
    above: usize,
}

impl Shape {
    /// The host's lines from `want` host rows above its screen on, at `cols`.
    fn of(term: &Terminal, cols: usize, compact: bool, want: usize) -> Option<Shape> {
        let history_len = term.history.len();
        let from = line_start(term, history_len.saturating_sub(want), compact);
        let (cursor_x, cursor_y) = term.primary_cursor();
        let rows: Vec<&Row> =
            term.history.iter().skip(from).chain(term.primary_rows().iter()).collect();
        let cursor_row = history_len - from + cursor_y;
        let mut continues = Vec::new();
        let mut prompts = Vec::new();
        let mut keep = 0;
        let mut cursor = None;
        let mut start = 0;
        while start < rows.len() {
            let mut end = start;
            while end + 1 < rows.len() && joins_at(term, &rows, end, compact) {
                end += 1;
            }
            let in_line =
                (start..=end).contains(&cursor_row).then(|| (cursor_row - start, cursor_x));
            let line = rows.get(start..=end).unwrap_or_default();
            let wrapped = wrap_line(term, line, term.cols, cols, in_line, compact);
            if let Some((row, _)) = wrapped.cursor {
                cursor = Some(continues.len() + row);
            }
            continues.extend((0..wrapped.rows.len()).map(|k| k > 0));
            prompts.resize(continues.len(), line.iter().any(|row| row.prompt));
            if !wrapped.empty {
                keep = continues.len();
            }
            start = end + 1;
        }
        let cursor = cursor?;
        Some(Shape { continues, prompts, end: keep.max(cursor + 1), cursor, above: from })
    }

    /// Rows below the cursor's, with `pad` rows below the content.
    fn below_cursor(&self, pad: usize) -> usize {
        self.end + pad - self.cursor - 1
    }

    /// Soft-wrap continuations from the top of the active area (the last
    /// `rows` rows) down to the cursor's row.
    fn wraps_to_cursor(&self, pad: usize, rows: usize) -> usize {
        if self.below_cursor(pad) >= rows {
            return 0;
        }
        let top = (self.end + pad).saturating_sub(rows);
        self.continues.get(top..=self.cursor).map_or(0, |c| c.iter().filter(|&&w| w).count())
    }

    /// A change of rows only (PageList.resizeWithoutReflow): fewer rows trim
    /// blank ones from the bottom first; more rows pull scrollback down when
    /// the cursor is on the last row, else add blank rows at the bottom.
    ///
    /// A frame under the cursor (a row below the cursor's has text: the
    /// status rows of an inline TUI, a right prompt that wrapped) keeps its
    /// end at the bottom (Resize.anchor_frame_bottom): fewer rows leave the
    /// first blank row below it, and with at most one blank row below it
    /// more rows pull the rows the running command drew.
    fn rows_changed(&self, rows: usize, pad: usize, new_rows: usize) -> usize {
        let frame = self.end > self.cursor + 1;
        match new_rows.cmp(&rows) {
            Ordering::Less => {
                let trim = if frame { pad.saturating_sub(1) } else { pad };
                pad - trim.min(rows - new_rows)
            }
            Ordering::Greater => {
                let more = new_rows - rows;
                let pull = if self.below_cursor(pad) == 0 {
                    more
                } else if frame && pad <= 1 {
                    self.frame_rows_above(pad, rows, more)
                } else {
                    0
                };
                if pull == 0 {
                    return pad + more;
                }
                // Blank rows for what is not pulled, and for the rows the
                // scrollback does not have.
                let pad = pad + (more - pull);
                pad + new_rows.saturating_sub(self.above + self.end + pad)
            }
            Ordering::Equal => pad,
        }
    }

    /// The rows above the active area (the last `rows` rows), at most `max`,
    /// that the running command drew: up to the last row of a shell prompt
    /// (PageList.frameRowsInHistory). A prompt row on the screen, at the
    /// cursor's row or above it, means none: the frame started there.
    fn frame_rows_above(&self, pad: usize, rows: usize, max: usize) -> usize {
        let top = (self.end + pad).saturating_sub(rows);
        let on_screen = self.prompts.get(top..=self.cursor);
        if on_screen.is_none_or(|marks| marks.contains(&true)) {
            return 0;
        }
        let above = self.prompts.get(..top).unwrap_or_default();
        let drawn = above.iter().rev().take(max).take_while(|&&prompt| !prompt).count();
        if drawn == above.len() {
            // No prompt row in the rows laid out: the older ones count too.
            return max.min(drawn + self.above);
        }
        drawn
    }
}

/// A change of columns (PageList.resizeCols): the lines re-wrap, blank rows
/// at the bottom are dropped, the grid is filled to `rows`, and rows are
/// added so the cursor keeps the rows it had below it (less the rows its
/// own lines grew by above it).
fn reflowed(before: &Shape, pad: usize, after: &Shape, rows: usize) -> usize {
    let remaining = before.below_cursor(pad).min(rows.saturating_sub(1));
    let wrapped_before = before.wraps_to_cursor(pad, rows);
    let pad = rows.saturating_sub(after.above + after.end);
    let current = after.below_cursor(pad);
    if current >= rows {
        return pad;
    }
    let grew = after.wraps_to_cursor(pad, rows).saturating_sub(wrapped_before);
    pad + remaining.saturating_sub(grew).saturating_sub(current)
}

/// The blank rows a terminal keeps below the host's content after it is
/// resized from `old` (cols, rows, blank rows below the content) to `new`
/// (cols, rows), the way Ghostty resizes a grid: a phone that rotates
/// keeps the rows a Mac resized the same way would. None: no cursor on the
/// primary screen to lay out by.
pub fn rows_below_after_resize(
    term: &Terminal,
    compact: bool,
    old: (usize, usize, usize),
    new: (usize, usize),
) -> Option<usize> {
    let ((old_cols, old_rows, pad), (cols, rows)) = (old, new);
    let want = old_rows.max(rows) + 1;
    let before = Shape::of(term, old_cols, compact, want)?;
    if cols == old_cols {
        return Some(before.rows_changed(old_rows, pad, rows));
    }
    let after = Shape::of(term, cols, compact, want)?;
    Some(if cols < old_cols {
        // Rows first, then the columns (PageList.resize).
        let pad = before.rows_changed(old_rows, pad, rows);
        reflowed(&before, pad, &after, rows)
    } else {
        let pad = reflowed(&before, pad, &after, old_rows);
        after.rows_changed(old_rows, pad, rows)
    })
}

/// The blank rows the host's own grid has below its content.
pub fn host_rows_below(term: &Terminal) -> Option<usize> {
    let shape = Shape::of(term, term.cols, false, term.rows + 1)?;
    Some(shape.continues.len().saturating_sub(shape.end))
}
