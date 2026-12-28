//! Tracked screen points, semantic word/line selections, and plain-text
//! extraction for [`Terminal`].

use std::ptr;

use ghostty_vt_sys as sys;

use super::{SelectionPoint, SelectionRange, Terminal, TrackedScreenPoint};
use crate::formatter_options::{FormatterTerminalExtra, FormatterTerminalOptions};
use crate::render::CellWidth;
use crate::{Error, Result, check};

impl Terminal {
    /// Track one cell in full-screen coordinates. The anchor continues to
    /// identify that cell as history grows or older rows are pruned.
    pub fn track_screen_point(&mut self, x: u16, y: u32) -> Result<TrackedScreenPoint> {
        let point = sys::GhosttyPoint {
            tag: sys::GHOSTTY_POINT_TAG_SCREEN,
            value: sys::GhosttyPointValue { coordinate: sys::GhosttyPointCoordinate { x, y } },
        };
        let mut raw: sys::GhosttyTrackedGridRef = ptr::null_mut();
        check(unsafe { sys::ghostty_terminal_grid_ref_track(self.raw, point, &mut raw) })?;
        if raw.is_null() {
            return Err(Error::NoValue);
        }
        Ok(TrackedScreenPoint { raw, terminal_instance_id: self.instance_id })
    }

    /// Resolve an anchor into the current full-screen coordinate space.
    /// `None` means its row was pruned or belongs to a replaced terminal.
    pub fn tracked_screen_point(&self, point: &TrackedScreenPoint) -> Option<(u16, u32)> {
        if point.terminal_instance_id != self.instance_id || point.raw.is_null() {
            return None;
        }
        let mut coordinate = sys::GhosttyPointCoordinate::default();
        (unsafe {
            sys::ghostty_tracked_grid_ref_point(
                point.raw,
                sys::GHOSTTY_POINT_TAG_SCREEN,
                &mut coordinate,
            )
        } == sys::GHOSTTY_SUCCESS)
            .then_some((coordinate.x, coordinate.y))
    }

    /// Move an existing anchor to a new full-screen coordinate.
    pub fn set_tracked_screen_point(
        &mut self,
        tracked: &mut TrackedScreenPoint,
        x: u16,
        y: u32,
    ) -> Result<()> {
        if tracked.terminal_instance_id != self.instance_id || tracked.raw.is_null() {
            return Err(Error::InvalidValue);
        }
        let point = sys::GhosttyPoint {
            tag: sys::GHOSTTY_POINT_TAG_SCREEN,
            value: sys::GhosttyPointValue { coordinate: sys::GhosttyPointCoordinate { x, y } },
        };
        check(unsafe { sys::ghostty_tracked_grid_ref_set(tracked.raw, self.raw, point) })
    }

    /// Move a screen selection point from a wide grapheme continuation cell
    /// to the grapheme's lead cell. Ghostty represents a wide grapheme that
    /// wraps at the right edge as a spacer head on one row and a wide lead on
    /// the next row. The spacer head has no text of its own, so semantic
    /// selection must address the lead cell.
    pub fn normalize_selection_point_screen(
        &self,
        point: SelectionPoint,
    ) -> Option<SelectionPoint> {
        let width = self.cell_width_screen(point)?;
        match width {
            CellWidth::SpacerTail => {
                let prev_col = point.column.checked_sub(1)?;
                let leading = SelectionPoint { column: prev_col, ..point };
                (self.cell_width_screen(leading) == Some(CellWidth::Wide)).then_some(leading)
            }
            CellWidth::SpacerHead => {
                let leading = SelectionPoint { column: 0, row: point.row.checked_add(1)? };
                (self.cell_width_screen(leading) == Some(CellWidth::Wide)).then_some(leading)
            }
            _ => Some(point),
        }
    }

    fn cell_width_screen(&self, point: SelectionPoint) -> Option<CellWidth> {
        let grid_ref =
            self.grid_ref(sys::GHOSTTY_POINT_TAG_SCREEN, point.column, u64::from(point.row))?;
        let mut raw = sys::GhosttyCell::default();
        check(unsafe { sys::ghostty_grid_ref_cell(&grid_ref, &mut raw) }).ok()?;
        Some(crate::render::cell_width(raw))
    }

    /// Select the word containing an absolute screen coordinate using
    /// Ghostty's configured word-boundary rules.
    pub fn select_word_screen(&self, point: SelectionPoint) -> Result<Option<SelectionRange>> {
        let grid_ref = self
            .grid_ref(sys::GHOSTTY_POINT_TAG_SCREEN, point.column, u64::from(point.row))
            .ok_or(Error::InvalidValue)?;
        let options = sys::GhosttyTerminalSelectWordOptions {
            size: size_of::<sys::GhosttyTerminalSelectWordOptions>(),
            ref_: grid_ref,
            boundary_codepoints: ptr::null(),
            boundary_codepoints_len: 0,
        };
        let mut selection = sys::GhosttySelection { ..Default::default() };
        let result =
            unsafe { sys::ghostty_terminal_select_word(self.raw, &options, &mut selection) };
        if result == sys::GHOSTTY_NO_VALUE {
            return Ok(None);
        }
        check(result)?;
        self.selection_range(&selection).map(Some)
    }

    /// Select the nearest word between two absolute screen coordinates.
    /// This is useful while dragging because it skips whitespace and other
    /// empty cells without inventing boundaries in the UI layer.
    pub fn select_word_between_screen(
        &self,
        start: SelectionPoint,
        end: SelectionPoint,
    ) -> Result<Option<SelectionRange>> {
        let start_ref = self
            .grid_ref(sys::GHOSTTY_POINT_TAG_SCREEN, start.column, u64::from(start.row))
            .ok_or(Error::InvalidValue)?;
        let end_ref = self
            .grid_ref(sys::GHOSTTY_POINT_TAG_SCREEN, end.column, u64::from(end.row))
            .ok_or(Error::InvalidValue)?;
        let options = sys::GhosttyTerminalSelectWordBetweenOptions {
            size: size_of::<sys::GhosttyTerminalSelectWordBetweenOptions>(),
            start: start_ref,
            end: end_ref,
            boundary_codepoints: ptr::null(),
            boundary_codepoints_len: 0,
        };
        let mut selection = sys::GhosttySelection { ..Default::default() };
        let result = unsafe {
            sys::ghostty_terminal_select_word_between(self.raw, &options, &mut selection)
        };
        if result == sys::GHOSTTY_NO_VALUE {
            return Ok(None);
        }
        check(result)?;
        self.selection_range(&selection).map(Some)
    }

    /// Select the logical line containing an absolute screen coordinate.
    pub fn select_line_screen(&self, point: SelectionPoint) -> Result<Option<SelectionRange>> {
        self.select_line_screen_with_whitespace(point, ptr::null(), 0)
    }

    /// Select a logical line without trimming its leading or trailing cells.
    /// This is used only as the blank-line fallback for a triple-click drag.
    pub fn select_line_screen_untrimmed(
        &self,
        point: SelectionPoint,
    ) -> Result<Option<SelectionRange>> {
        // A non-null pointer with a zero length tells Ghostty to use an
        // explicitly empty whitespace set instead of its default trim set.
        const EMPTY_WHITESPACE: u32 = 0;
        let selection = self.select_line_screen_with_whitespace(point, &EMPTY_WHITESPACE, 0)?;
        if selection.is_some() {
            return Ok(selection);
        }

        // Ghostty still returns no value when every cell lacks text. The
        // validated blank row remains a selectable line for a line-wise drag.
        let Some(last_column) = self.cols().checked_sub(1) else { return Ok(None) };
        Ok(Some(SelectionRange {
            start: SelectionPoint { column: 0, row: point.row },
            end: SelectionPoint { column: last_column, row: point.row },
        }))
    }

    fn select_line_screen_with_whitespace(
        &self,
        point: SelectionPoint,
        whitespace: *const u32,
        whitespace_len: usize,
    ) -> Result<Option<SelectionRange>> {
        let grid_ref = self
            .grid_ref(sys::GHOSTTY_POINT_TAG_SCREEN, point.column, u64::from(point.row))
            .ok_or(Error::InvalidValue)?;
        let options = sys::GhosttyTerminalSelectLineOptions {
            size: size_of::<sys::GhosttyTerminalSelectLineOptions>(),
            ref_: grid_ref,
            whitespace,
            whitespace_len,
            semantic_prompt_boundary: true,
        };
        let mut selection = sys::GhosttySelection { ..Default::default() };
        let result =
            unsafe { sys::ghostty_terminal_select_line(self.raw, &options, &mut selection) };
        if result == sys::GHOSTTY_NO_VALUE {
            return Ok(None);
        }
        check(result)?;
        self.selection_range(&selection).map(Some)
    }

    pub(super) fn selection_range(
        &self,
        selection: &sys::GhosttySelection,
    ) -> Result<SelectionRange> {
        Ok(SelectionRange {
            start: self.selection_point(&selection.start)?,
            end: self.selection_point(&selection.end)?,
        })
    }

    fn selection_point(&self, grid_ref: &sys::GhosttyGridRef) -> Result<SelectionPoint> {
        let mut coordinate = sys::GhosttyPointCoordinate::default();
        check(unsafe {
            sys::ghostty_terminal_point_from_grid_ref(
                self.raw,
                grid_ref,
                sys::GHOSTTY_POINT_TAG_SCREEN,
                &mut coordinate,
            )
        })?;
        Ok(SelectionPoint { column: coordinate.x, row: coordinate.y })
    }

    /// Plain text of a selection range given in viewport coordinates
    /// (inclusive). Returns `None` when either endpoint is out of bounds.
    pub fn selection_text(&mut self, start: (u16, u16), end: (u16, u16)) -> Option<String> {
        self.selection_text_with_tag(
            sys::GHOSTTY_POINT_TAG_VIEWPORT,
            (start.0, u64::from(start.1)),
            (end.0, u64::from(end.1)),
        )
    }

    /// Plain-text dump of the currently rendered viewport.
    ///
    /// This uses the terminal formatter's read-only selection path rather
    /// than `RenderState::update`, so callers can inspect the viewport
    /// without clearing dirty flags needed by a concurrent renderer.
    pub fn viewport_text(&mut self) -> Result<String> {
        let cols = self.cols();
        let rows = self.rows();
        if cols == 0 || rows == 0 {
            return Ok(String::new());
        }
        self.selection_text_with_tag_options(
            sys::GHOSTTY_POINT_TAG_VIEWPORT,
            (0, 0),
            (cols.saturating_sub(1), u64::from(rows.saturating_sub(1))),
            false,
            true,
        )
        .ok_or(Error::InvalidValue)
    }

    /// Plain text of a selection range given in absolute screen
    /// coordinates (scrollbar offset + viewport row), inclusive.
    /// Clamps the end row when scrollback has trimmed rows after the
    /// selection was captured.
    pub fn selection_text_absolute(
        &mut self,
        start: (u16, u64),
        end: (u16, u64),
    ) -> Option<String> {
        let sb = self.scrollbar()?;
        let last_row = sb.total.checked_sub(1)?;
        if start.1 > last_row {
            return None;
        }
        let end = (end.0, end.1.min(last_row));
        if (end.1, end.0) < (start.1, start.0) {
            return None;
        }
        self.selection_text_with_tag(sys::GHOSTTY_POINT_TAG_SCREEN, start, end)
    }

    fn selection_text_with_tag(
        &mut self,
        tag: sys::GhosttyPointTag,
        start: (u16, u64),
        end: (u16, u64),
    ) -> Option<String> {
        self.selection_text_with_tag_options(tag, start, end, true, true)
    }

    pub(super) fn selection_text_with_tag_options(
        &mut self,
        tag: sys::GhosttyPointTag,
        start: (u16, u64),
        end: (u16, u64),
        unwrap_lines: bool,
        trim: bool,
    ) -> Option<String> {
        let selection = sys::GhosttySelection {
            start: self.grid_ref(tag, start.0, start.1)?,
            end: self.grid_ref(tag, end.0, end.1)?,
            rectangle: false,
        };
        let opts = FormatterTerminalOptions {
            emit: sys::GHOSTTY_FORMATTER_FORMAT_PLAIN,
            unwrap: unwrap_lines,
            trim,
            extra: FormatterTerminalExtra { ..Default::default() },
            selection: &selection,
        };
        let bytes = self.format(opts).ok()?;
        Some(String::from_utf8_lossy(&bytes).into_owned())
    }

    /// Plain-text dump of the active screen's full page list, INCLUDING
    /// scrollback. For the rendered viewport only, use [`Self::viewport_text`].
    pub fn plain_text(&mut self) -> Result<String> {
        let opts = FormatterTerminalOptions {
            emit: sys::GHOSTTY_FORMATTER_FORMAT_PLAIN,
            unwrap: false,
            trim: true,
            extra: FormatterTerminalExtra { ..Default::default() },
            selection: ptr::null(),
        };
        Ok(String::from_utf8_lossy(&self.format(opts)?).into_owned())
    }

    /// Bounded plain text of the active screen and its retained history.
    /// `None` means the formatter would exceed `max_bytes`; it never builds
    /// an unbounded output buffer first.
    pub fn plain_text_bounded(&mut self, max_bytes: usize) -> Result<Option<String>> {
        let opts = FormatterTerminalOptions {
            emit: sys::GHOSTTY_FORMATTER_FORMAT_PLAIN,
            unwrap: false,
            trim: true,
            extra: FormatterTerminalExtra { ..Default::default() },
            selection: ptr::null(),
        };
        Ok(self
            .format_bounded(opts, max_bytes)?
            .map(|bytes| String::from_utf8_lossy(&bytes).into_owned()))
    }
}
