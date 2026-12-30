//! The blank rows a terminal keeps below its content when its grid
//! changes, the way Ghostty resizes one (PageList.resize): a phone that
//! rotates or shows its keyboard keeps the rows a Mac resized the same way
//! keeps.

use std::cmp::Ordering;

use crate::project::{joins_at, line_start, wrap_line};
use crate::terminal::{Cell, Row, Terminal};

/// The host's last lines laid out at some width, as a terminal of that
/// width holds them (Ghostty's reflow): which rows continue a soft wrap,
/// where the content ends, and the cursor's row.
struct Shape {
    /// Per row: it continues the row above it (a soft wrap).
    continues: Vec<bool>,
    /// Per row: a host row of its line has a shell prompt mark (OSC 133).
    /// Ghostty's reflow marks the rows a marked host row lands on, so a
    /// line with marked and unmarked host rows has more marks here.
    prompts: Vec<bool>,
    /// Rows through the last line with something in it, or the cursor's.
    end: usize,
    /// Rows through the last row with text. A cell that holds only a
    /// background color is something a line keeps and is no text
    /// (Cell.hasText): Ghostty's trim and its frame rule take such a row
    /// for a blank one.
    text_end: usize,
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
        let cursor_row = history_len.saturating_sub(from).saturating_add(cursor_y);
        let mut continues = Vec::new();
        let mut prompts = Vec::new();
        let mut keep = 0;
        let mut text_end = 0;
        let mut cursor = None;
        let mut start = 0;
        while start < rows.len() {
            let mut end = start;
            while end.saturating_add(1) < rows.len() && joins_at(term, &rows, end, compact) {
                end = end.saturating_add(1);
            }
            let in_line = (start..=end)
                .contains(&cursor_row)
                .then(|| (cursor_row.saturating_sub(start), cursor_x));
            let line = rows.get(start..=end).unwrap_or_default();
            let wrapped = wrap_line(term, line, term.cols, cols, in_line, compact);
            let first = continues.len();
            if let Some((row, _)) = wrapped.cursor {
                cursor = Some(first.saturating_add(row));
            }
            // The line's last row with text. Compact drops spaces a program
            // printed, which are text: the line's first row stands for them.
            let has_text = |cells: &[Cell]| cells.iter().any(|cell| cell.ch != 0);
            let text_row = wrapped
                .rows
                .iter()
                .rposition(|row| has_text(&row.cells))
                .or_else(|| line.iter().any(|row| has_text(&row.cells)).then_some(0));
            if let Some(row) = text_row {
                text_end = first.saturating_add(row).saturating_add(1);
            }
            continues.extend((0..wrapped.rows.len()).map(|k| k > 0));
            prompts.resize(continues.len(), line.iter().any(|row| row.prompt));
            if !wrapped.empty {
                keep = continues.len();
            }
            start = end.saturating_add(1);
        }
        let cursor = cursor?;
        Some(Shape {
            continues,
            prompts,
            end: keep.max(cursor.saturating_add(1)),
            text_end,
            cursor,
            above: from,
        })
    }

    /// Rows below the cursor's, with `pad` rows below the content.
    fn below_cursor(&self, pad: usize) -> usize {
        self.end.saturating_add(pad).saturating_sub(self.cursor).saturating_sub(1)
    }

    /// Soft-wrap continuations from the top of the active area (the last
    /// `rows` rows) down to the cursor's row.
    fn wraps_to_cursor(&self, pad: usize, rows: usize) -> usize {
        if self.below_cursor(pad) >= rows {
            return 0;
        }
        let top = self.end.saturating_add(pad).saturating_sub(rows);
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
    /// more rows pull the rows the running command drew. A row with no text
    /// is a blank row for this rule, also one that holds a background color.
    fn rows_changed(&self, rows: usize, pad: usize, new_rows: usize) -> usize {
        let frame = self.text_end > self.cursor.saturating_add(1);
        // Counted from the bottom of the grid: in the compact layout the
        // last row with text can be below `end` (a row of printed spaces).
        let blank = self.end.saturating_add(pad).saturating_sub(self.text_end);
        match new_rows.cmp(&rows) {
            Ordering::Less => {
                let trim = if frame { pad.min(blank.saturating_sub(1)) } else { pad };
                pad.saturating_sub(trim.min(rows.saturating_sub(new_rows)))
            }
            Ordering::Greater => {
                let more = new_rows.saturating_sub(rows);
                let pull = if self.below_cursor(pad) == 0 {
                    more
                } else if frame && blank <= 1 {
                    self.frame_rows_above(pad, rows, more)
                } else {
                    0
                };
                if pull == 0 {
                    return pad.saturating_add(more);
                }
                // Blank rows for what is not pulled, and for the rows the
                // scrollback does not have.
                let pad = pad.saturating_add(more.saturating_sub(pull));
                pad.saturating_add(
                    new_rows
                        .saturating_sub(self.above.saturating_add(self.end).saturating_add(pad)),
                )
            }
            Ordering::Equal => pad,
        }
    }

    /// The rows above the active area (the last `rows` rows), at most `max`,
    /// that the running command drew: up to the last row of a shell prompt
    /// (PageList.frameRowsInHistory). A prompt row on the screen, at the
    /// cursor's row or above it, means none: the frame started there.
    fn frame_rows_above(&self, pad: usize, rows: usize, max: usize) -> usize {
        let top = self.end.saturating_add(pad).saturating_sub(rows);
        let on_screen = self.prompts.get(top..=self.cursor);
        if on_screen.is_none_or(|marks| marks.contains(&true)) {
            return 0;
        }
        let above = self.prompts.get(..top).unwrap_or_default();
        let drawn = above.iter().rev().take(max).take_while(|&&prompt| !prompt).count();
        if drawn == above.len() {
            // No prompt row in the rows laid out: the older ones count too.
            // A phone wider than the host joins wrapped lines, so the rows
            // laid out can be fewer than the pull, and a prompt row older
            // than them is not seen.
            return max.min(drawn.saturating_add(self.above));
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
    let pad = rows.saturating_sub(after.above.saturating_add(after.end));
    let current = after.below_cursor(pad);
    if current >= rows {
        return pad;
    }
    let grew = after.wraps_to_cursor(pad, rows).saturating_sub(wrapped_before);
    pad.saturating_add(remaining.saturating_sub(grew).saturating_sub(current))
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
    let want = old_rows.max(rows).saturating_add(1);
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
    let shape = Shape::of(term, term.cols, false, term.rows.saturating_add(1))?;
    Some(shape.continues.len().saturating_sub(shape.end))
}
