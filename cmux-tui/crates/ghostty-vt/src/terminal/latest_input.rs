//! The input of the newest shell command on the primary screen, read from
//! the OSC 133 semantics Ghostty stores per row and cell: the resume offer's
//! program word and the command history line (cmux-tui-core shell_history).

use super::*;

impl Terminal {
    /// Plain text of the newest block of shell input on the primary screen: the
    /// cells OSC 133 marks as input (after `B`, until `C`), in the contiguous
    /// rows that hold input nearest above or at the cursor, up to the first row
    /// of their prompt, scanning at most `max_rows` rows up. Ghostty assigns the
    /// semantic as it parses each byte, so the result does not depend on how
    /// output was chunked (typeahead, redraws) and survives reflow. `None` on the
    /// alternate screen or when no input cell is found.
    pub fn latest_input_text(&mut self, max_rows: u32) -> Option<String> {
        if self.active_screen() == Screen::Alternate {
            return None;
        }
        let scrollbar = self.scrollbar()?;
        let (_, cursor_y) = self.cursor_position()?;
        let active_top = scrollbar.total.checked_sub(u64::from(self.rows()))?;
        let cursor_row = active_top.saturating_add(u64::from(cursor_y));
        let lowest = cursor_row.saturating_sub(u64::from(max_rows));
        let cols = self.cols();
        let mut first: Option<(u16, u64)> = None;
        let mut last: Option<(u16, u64)> = None;
        let mut row = cursor_row;
        loop {
            match (self.input_span(row, cols), last) {
                (Some((start, end)), None) => {
                    first = Some((start, row));
                    last = Some((end, row));
                }
                (Some((start, _)), Some(_)) => first = Some((start, row)),
                (None, Some(_)) => break,
                (None, None) => {}
            }
            // A prompt's first row (`A`, not a continuation) starts the
            // command: the input rows above it belong to an earlier command
            // (no output between them, or a `clear` that moved the screen
            // into the scrollback right above this prompt).
            if last.is_some()
                && self.row_prompt_semantic(sys::GHOSTTY_POINT_TAG_SCREEN, row)
                    == Some(sys::GHOSTTY_ROW_SEMANTIC_PROMPT)
            {
                break;
            }
            if row <= lowest {
                break;
            }
            row = row.saturating_sub(1);
        }
        self.selection_text_absolute(first?, last?)
    }

    /// First and last column of the cells OSC 133 marks as input in screen
    /// row `row`.
    pub(super) fn input_span(&self, row: u64, cols: u16) -> Option<(u16, u16)> {
        let mut first = None;
        let mut last = None;
        for x in 0..cols {
            let grid_ref = self.grid_ref(sys::GHOSTTY_POINT_TAG_SCREEN, x, row)?;
            let mut cell = sys::GhosttyCell::default();
            if check(unsafe { sys::ghostty_grid_ref_cell(&grid_ref, &mut cell) }).is_err() {
                continue;
            }
            let mut semantic = sys::GHOSTTY_CELL_SEMANTIC_OUTPUT;
            let read = check(unsafe {
                sys::ghostty_cell_get(
                    cell,
                    sys::GHOSTTY_CELL_DATA_SEMANTIC_CONTENT,
                    (&mut semantic as *mut sys::GhosttyCellSemanticContent).cast(),
                )
            });
            if read.is_ok() && semantic == sys::GHOSTTY_CELL_SEMANTIC_INPUT {
                first.get_or_insert(x);
                last = Some(x);
            }
        }
        Some((first?, last?))
    }
}
