//! The per-cell render path as it was before #84069 (bulk `GhosttyCellsView`
//! decode, per-row style-id cache, next-dirty partial frames), kept verbatim
//! as the differential oracle for [`crate::render_differential`].
//!
//! Every cell is read through the per-cell FFI (`ROW_CELLS_DATA_RAW`,
//! `GRAPHEMES_*`, `STYLE`, and the render state's own resolved `FG_COLOR` /
//! `BG_COLOR`), and every frame walks every row. Slow on purpose: it shares
//! no decoding, caching or dirty-row logic with the fast path, so a fast path
//! bug cannot hide in both.
//!
//! Compiled only for tests and the `reference` feature (the cargo-fuzz crate
//! in `fuzz/` turns it on); production builds never contain it.

use std::ffi::c_void;

use ghostty_vt_sys as sys;

use super::{
    Cell, CellWidth, Dirty, RenderFrame, RenderRow, RenderState, Rgb, apply_style, cell_width,
    render_cell_color,
};
use crate::{Result, check};

impl RenderState {
    /// [`RenderState::build_frame`] as of the commit before #84069: walks
    /// every row and decodes each dirty (or non-reusable) row cell by cell.
    pub fn build_frame_reference(&mut self) -> Result<RenderFrame> {
        let dirty = self.dirty();
        let size = self.size();
        let cursor_visual = self.cursor_visual()?;
        let cursor = self.cursor();
        let cursor_color = self.cursor_color();
        let default_colors = self.default_colors();
        let mut rows: Vec<RenderRow> = Vec::with_capacity(size.1 as usize);
        let mut dirty_rows = Vec::new();

        let reuse =
            dirty != Dirty::Full && self.frame_rows.reusable(size, default_colors, &self.palette);
        let previous = std::mem::take(&mut self.frame_rows.rows);
        self.frame_rows.invalidate();
        self.walk_rows_reusing_reference(
            |row| reuse && row < previous.len(),
            |row, row_dirty, cells| {
                let shared = match (cells, previous.get(row)) {
                    (Some(cells), _) => RenderRow::from(cells),
                    (None, Some(kept)) => kept.clone(),
                    (None, None) => RenderRow::from(&[][..]),
                };
                rows.push(shared);
                if row_dirty {
                    dirty_rows.push(row as u16);
                }
            },
        )?;
        drop(previous);

        if dirty == Dirty::Full {
            dirty_rows.clear();
            dirty_rows.extend(0..rows.len() as u16);
        }
        self.clear_dirty();
        let palette =
            self.frame_rows.palette.get_or_insert_with(|| Box::new([Rgb::default(); 256]));
        **palette = self.palette;
        self.frame_rows.rows.clone_from(&rows);
        self.frame_rows.size = size;
        self.frame_rows.default_colors = default_colors;
        self.frame_rows.valid = true;

        self.next_frame_seq = self.next_frame_seq.wrapping_add(1);
        Ok(RenderFrame {
            seq: self.next_frame_seq,
            dirty,
            size,
            cursor,
            cursor_visual,
            cursor_color,
            default_colors,
            dirty_rows,
            kitty_graphics: self.kitty_graphics.clone(),
            kitty_graphics_delta: self.kitty_graphics_delta.clone(),
            rows,
        })
    }

    /// [`RenderState::walk_rows`] as of the commit before #84069.
    pub fn walk_rows_reference(&mut self, mut f: impl FnMut(usize, bool, &[Cell])) -> Result<()> {
        self.frame_rows.invalidate();
        self.walk_rows_reusing_reference(
            |_| false,
            |row, dirty, cells| f(row, dirty, cells.unwrap_or(&[])),
        )
    }

    fn walk_rows_reusing_reference(
        &mut self,
        keep: impl Fn(usize) -> bool,
        mut f: impl FnMut(usize, bool, Option<&[Cell]>),
    ) -> Result<()> {
        check(unsafe {
            sys::ghostty_render_state_get(
                self.raw,
                sys::GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
                &mut self.rows as *mut _ as *mut c_void,
            )
        })?;

        let mut row_index = 0usize;
        while unsafe { sys::ghostty_render_state_row_iterator_next(self.rows) } {
            let mut dirty = false;
            unsafe {
                sys::ghostty_render_state_row_get(
                    self.rows,
                    sys::GHOSTTY_RENDER_STATE_ROW_DATA_DIRTY,
                    &mut dirty as *mut _ as *mut c_void,
                );
            }

            if !dirty && keep(row_index) {
                f(row_index, false, None);
                row_index += 1;
                continue;
            }

            check(unsafe {
                sys::ghostty_render_state_row_get(
                    self.rows,
                    sys::GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
                    &mut self.cells as *mut _ as *mut c_void,
                )
            })?;

            let mut col = 0usize;
            while unsafe { sys::ghostty_render_state_row_cells_next(self.cells) } {
                if self.row_buf.len() <= col {
                    self.row_buf.push(Cell::default());
                }
                if let Some(cell) = self.row_buf.get_mut(col) {
                    fill_cell_reference(self.cells, cell, &mut self.grapheme_buf);
                }
                col += 1;
            }
            self.row_buf.truncate(col);

            if dirty {
                let clean = false;
                unsafe {
                    sys::ghostty_render_state_row_set(
                        self.rows,
                        sys::GHOSTTY_RENDER_STATE_ROW_OPT_DIRTY,
                        &clean as *const _ as *const c_void,
                    );
                }
            }

            f(row_index, dirty, Some(&self.row_buf));
            row_index += 1;
        }
        Ok(())
    }
}

/// The pre-#84069 `fill_cell`: one cell through the per-cell FFI.
fn fill_cell_reference(
    cells: sys::GhosttyRenderStateRowCells,
    cell: &mut Cell,
    grapheme_buf: &mut Vec<u32>,
) {
    cell.text.clear();

    let mut raw = sys::GhosttyCell::default();
    let raw_ok = unsafe {
        sys::ghostty_render_state_row_cells_get(
            cells,
            sys::GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW,
            &mut raw as *mut _ as *mut c_void,
        )
    } == sys::GHOSTTY_SUCCESS;
    cell.width = if raw_ok { cell_width(raw) } else { CellWidth::Narrow };

    let mut grapheme_len: u32 = 0;
    unsafe {
        sys::ghostty_render_state_row_cells_get(
            cells,
            sys::GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN,
            &mut grapheme_len as *mut _ as *mut c_void,
        );
    }
    if grapheme_len > 0 {
        grapheme_buf.clear();
        grapheme_buf.resize(grapheme_len as usize, 0);
        let mut out = sys::GhosttyCodepointBuffer {
            ptr: grapheme_buf.as_mut_ptr(),
            cap: grapheme_buf.len(),
            len: 0,
        };
        let result = unsafe {
            sys::ghostty_render_state_row_cells_get(
                cells,
                sys::GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF,
                &mut out as *mut _ as *mut c_void,
            )
        };
        if result == sys::GHOSTTY_SUCCESS {
            grapheme_buf.truncate(out.len.min(grapheme_buf.len()));
            for &cp in grapheme_buf.iter() {
                cell.text.push(char::from_u32(cp).unwrap_or('\u{FFFD}'));
            }
        }
    }

    let mut style = sys::GhosttyStyle::default();
    let style_ok = unsafe {
        sys::ghostty_render_state_row_cells_get(
            cells,
            sys::GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE,
            &mut style as *mut _ as *mut c_void,
        )
    } == sys::GHOSTTY_SUCCESS;
    if style_ok {
        apply_style(cell, raw, &style);
    } else {
        cell.bold = false;
        cell.faint = false;
        cell.italic = false;
        cell.underline = false;
        cell.underline_style = None;
        cell.strikethrough = false;
        cell.inverse = false;
        cell.blink = false;
        cell.invisible = false;
        cell.fg = super::ColorSpec::Default;
        cell.bg = super::ColorSpec::Default;
    }

    cell.resolved_fg = render_cell_color(cells, sys::GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR);
    cell.resolved_bg = render_cell_color(cells, sys::GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR);
}
