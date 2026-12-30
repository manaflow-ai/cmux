//! Reusable-buffer line wrapping and settled-line encoding for [`super::View`].

use super::{
    MIN_PAD_RUN, ProjectedRow, Wrapped, compact_anchored, end_after_autowrap, is_blank,
    is_right_edge, plain_keeping_link, write_style,
};
use crate::relayout;
use crate::style::{Color, FAINT, Style};
use crate::terminal::{Cell, NARROW, Row, SPACER_HEAD, Terminal, WIDE, WIDE_TAIL};

/// Reusable scratch buffers and `Vec<Cell>` pool for `wrap_line_into`,
/// eliminating per-line intermediate allocations across `paint_now`.
#[derive(Default)]
pub(super) struct WrapScratch {
    pub(super) units: Vec<(usize, Cell)>,
    pub(super) spacer_heads: Vec<usize>,
    cell_pool: Vec<Vec<Cell>>,
}

const MAX_CELL_POOL: usize = 256;

impl WrapScratch {
    #[inline]
    pub(super) fn take_cells(&mut self, cap: usize) -> Vec<Cell> {
        if let Some(mut v) = self.cell_pool.pop() {
            v.clear();
            if v.capacity() < cap {
                v.reserve(cap.saturating_sub(v.capacity()));
            }
            v
        } else {
            Vec::with_capacity(cap)
        }
    }

    #[inline]
    pub(super) fn recycle_row(&mut self, mut row: ProjectedRow) {
        if self.cell_pool.len() < MAX_CELL_POOL && row.cells.capacity() > 0 {
            row.cells.clear();
            self.cell_pool.push(row.cells);
        }
    }
}

/// Re-wraps one logical line (host rows, the last one not wrapped, or the
/// screen's last) at `cols`. `cursor`: (host row index in `rows`, column).
pub fn wrap_line(
    term: &Terminal,
    rows: &[&Row],
    host_cols: usize,
    cols: usize,
    cursor: Option<(usize, usize)>,
    compact: bool,
) -> Wrapped {
    let mut scratch = WrapScratch::default();
    let mut out = Vec::new();
    let (cursor_at, empty) =
        wrap_line_into(term, rows, host_cols, cols, cursor, compact, &mut scratch, &mut out);
    Wrapped { rows: out, cursor: cursor_at, empty }
}

/// Appends the wrapped rows of one logical line into `out`, reusing `scratch`.
/// Returns `(cursor_offset_in_appended_rows, empty)`.
#[allow(clippy::too_many_arguments)]
pub(super) fn wrap_line_into(
    term: &Terminal,
    rows: &[&Row],
    host_cols: usize,
    cols: usize,
    cursor: Option<(usize, usize)>,
    compact: bool,
    scratch: &mut WrapScratch,
    out: &mut Vec<ProjectedRow>,
) -> (Option<(usize, usize)>, bool) {
    let cols = cols.max(2);
    let base_row = out.len();
    if compact && let Some(laid) = relayout::layout(term, rows, host_cols, cols, cursor) {
        out.extend(laid.rows);
        return (laid.cursor, laid.empty);
    }
    // Fast single-pass path for a single unwrapped host row without cursor:
    // trims trailing blanks on the slice and streams directly into `out`
    // whenever `compact_anchored` is provably a no-op (avoiding the
    // intermediate `scratch.units` copy completely).
    if let [row] = rows
        && !row.wrapped
        && cursor.is_none()
        && let Some(empty) =
            try_wrap_single_row_direct(term, row, host_cols, cols, compact, scratch, out)
    {
        return (None, empty);
    }
    let padded = line_units_into(term, rows, host_cols, compact, cursor.is_some(), scratch);
    if scratch.units.is_empty() && cursor.is_none() {
        out.push(ProjectedRow::default());
        return (None, true);
    }
    let cursor_cell = cursor.map(|(k, x)| k.saturating_mul(host_cols).saturating_add(x));
    let cursor_spacers =
        cursor_cell.map_or(0, |c| scratch.spacer_heads.partition_point(|&at| at < c));
    let cut = compact && compact_anchored(term, rows, host_cols, cols, &mut scratch.units);
    let cursor_offset = cursor_cell.map(|c| c.saturating_sub(cursor_spacers));
    let first_cap = if scratch.units.is_empty() { 0 } else { cols.min(scratch.units.len()) };
    let first_cells = if first_cap == 0 { Vec::new() } else { scratch.take_cells(first_cap) };
    out.push(ProjectedRow { cells: first_cells, wrapped: false });
    let mut col = 0usize;
    let mut cursor_at = None;
    let mut end_offset = 0usize;
    let unit_len = scratch.units.len();
    for idx in 0..unit_len {
        let Some(&(offset, cell)) = scratch.units.get(idx) else { break };
        let width = cell.width();
        if let Some(target) = cursor_offset
            && cursor_at.is_none()
            && offset >= target
        {
            // The cursor is on this glyph (or on the empty cells before it).
            let need_w = 1.max(if offset == target { width } else { 1 });
            if col.saturating_add(need_w) > cols {
                if let Some(row) = out.last_mut() {
                    row.wrapped = true;
                }
                let cells = scratch.take_cells(cols.min(unit_len.saturating_sub(idx)));
                out.push(ProjectedRow { cells, wrapped: false });
                col = 0;
            }
            cursor_at = Some((out.len().saturating_sub(1).saturating_sub(base_row), col));
        }
        if col.saturating_add(width) > cols {
            if let Some(row) = out.last_mut() {
                row.wrapped = true;
            }
            let cells = scratch.take_cells(cols.min(unit_len.saturating_sub(idx)));
            out.push(ProjectedRow { cells, wrapped: false });
            col = 0;
        }
        if let Some(out_row) = out.last_mut() {
            out_row.cells.push(cell);
        }
        col = col.saturating_add(width);
        end_offset = offset.saturating_add(width);
    }
    if cut && cursor_offset.is_some() && cursor_at.is_none() {
        // Past a row cut at the phone's edge: the cursor stays on it.
        cursor_at = Some((
            out.len().saturating_sub(1).saturating_sub(base_row),
            col.min(cols.saturating_sub(1)),
        ));
    }
    if let (Some(target), None) = (cursor_offset, cursor_at) {
        // Past the line's end: the blank cells up to the cursor count.
        let blanks = target.saturating_sub(end_offset);
        let after_blanks = col.saturating_add(blanks);
        if compact && padded && after_blanks >= cols {
            cursor_at = Some((
                out.len().saturating_sub(1).saturating_sub(base_row),
                col.min(cols.saturating_sub(1)),
            ));
        } else if after_blanks < cols {
            cursor_at = Some((out.len().saturating_sub(1).saturating_sub(base_row), after_blanks));
        } else {
            for _ in 0..=blanks {
                if col.saturating_add(1) > cols {
                    if let Some(row) = out.last_mut() {
                        row.wrapped = true;
                    }
                    let cells = scratch.take_cells(cols);
                    out.push(ProjectedRow { cells, wrapped: false });
                    col = 0;
                }
                cursor_at = Some((out.len().saturating_sub(1).saturating_sub(base_row), col));
                if let Some(row) = out.last_mut() {
                    row.cells.push(Cell::blank(0));
                }
                col = col.saturating_add(1);
            }
        }
    }
    let empty = scratch.units.is_empty() && cursor_at.is_none();
    (cursor_at, empty)
}

/// Fast single-pass wrap for a single unwrapped row with no cursor.
/// Returns `Some(empty)` if handled directly, or `None` to fall back to the
/// general `line_units_into` + `compact_anchored` path.
fn try_wrap_single_row_direct(
    term: &Terminal,
    row: &Row,
    host_cols: usize,
    cols: usize,
    compact: bool,
    scratch: &mut WrapScratch,
    out: &mut Vec<ProjectedRow>,
) -> Option<bool> {
    let cells = &row.cells;
    // Fast-trim trailing `Cell::default()` in a single zero-style-lookup pass.
    let mut trim = cells.len();
    while let Some(&cell) = trim.checked_sub(1).and_then(|i| cells.get(i)) {
        if cell == Cell::default() {
            trim = trim.saturating_sub(1);
        } else {
            break;
        }
    }
    if trim > 0
        && let Some(&last) = cells.get(trim.saturating_sub(1))
        && (last.ch == 0
            || last.ch == u32::from(b' ')
            || last.kind == SPACER_HEAD
            || last.kind == WIDE_TAIL)
    {
        let edge = cells.get(host_cols.saturating_sub(1)).is_some_and(|c| c.ch == u32::from(b' '));
        let run = cells
            .get(..trim)
            .unwrap_or_default()
            .iter()
            .rev()
            .filter(|c| c.kind != SPACER_HEAD && c.kind != WIDE_TAIL)
            .skip_while(|c| c.ch == 0)
            .take_while(|c| c.ch == u32::from(b' '))
            .take(2)
            .count();
        let padded = edge || run >= 2;
        while trim > 0 {
            let Some(&cell) = cells.get(trim.saturating_sub(1)) else { break };
            if cell.kind == SPACER_HEAD
                || cell.kind == WIDE_TAIL
                || is_trimmed_blank(term, cell, compact, padded)
            {
                trim = trim.saturating_sub(1);
            } else {
                break;
            }
        }
    }
    if trim == 0 {
        out.push(ProjectedRow::default());
        return Some(true);
    }
    let slice = cells.get(..trim).unwrap_or_default();
    if compact {
        let last = slice.last().copied()?;
        if !is_blank(last) {
            // Conservative end width (at least the true end without spacer heads).
            let end = trim.saturating_sub(1).saturating_add(last.width());
            let by_edge = end.saturating_add(3) >= host_cols;
            if end > cols || by_edge {
                if by_edge || is_right_edge(last.ch) {
                    return None;
                }
                // Check whether `key_hints_cut` or `recenter` could fire.
                let lead = slice.iter().take_while(|c| c.width() == 1 && is_blank(**c)).count();
                if lead >= MIN_PAD_RUN && end.saturating_sub(lead) <= cols {
                    return None;
                }
                if let Some(&first_non_blank) = slice.get(lead)
                    && first_non_blank.style != 0
                    && term.styles.get(first_non_blank.style).flags & FAINT != 0
                {
                    return None;
                }
            }
        }
    }
    // Pure narrow rows (all ASCII / width-1 glyphs, the common case): copy each wrapped chunk
    // in one `extend_from_slice` instead of pushing cell-by-cell.
    if slice.iter().all(|c| c.kind == NARROW) {
        let chunks = slice.chunks(cols);
        let n_chunks = chunks.len();
        for (idx, chunk) in chunks.enumerate() {
            let mut cur = scratch.take_cells(chunk.len());
            cur.extend_from_slice(chunk);
            out.push(ProjectedRow { cells: cur, wrapped: idx.saturating_add(1) < n_chunks });
        }
        return Some(false);
    }
    let mut cur = scratch.take_cells(cols.min(trim));
    let mut col = 0usize;
    let mut rem = trim;
    for &cell in slice {
        rem = rem.saturating_sub(1);
        if cell.kind == SPACER_HEAD || cell.kind == WIDE_TAIL {
            continue;
        }
        let width = cell.width();
        if col.saturating_add(width) > cols {
            out.push(ProjectedRow { cells: cur, wrapped: true });
            cur = scratch.take_cells(cols.min(rem.saturating_add(1)));
            col = 0;
        }
        cur.push(cell);
        col = col.saturating_add(width);
    }
    out.push(ProjectedRow { cells: cur, wrapped: false });
    Some(false)
}

/// A logical line's glyphs for the cell-by-cell wrap: each with its offset
/// in the host line, its trailing blanks trimmed.
pub(super) struct Units {
    pub(super) units: Vec<(usize, Cell)>,
    /// Host offsets of the line's spacer heads, ascending.
    pub(super) spacer_heads: Vec<usize>,
    /// Compact: the line's end was written padding, dropped.
    pub(super) padded: bool,
}

#[inline]
fn is_trimmed_blank(term: &Terminal, cell: Cell, compact: bool, padded: bool) -> bool {
    if cell.ch != 0 && !(compact && padded && cell.ch == u32::from(b' ')) {
        return false;
    }
    let style = term.styles.get(cell.style);
    if compact {
        (cell.ch == 0 || (padded && cell.is_empty_or_space())) && style.is_invisible_when_blank()
    } else {
        cell.ch == 0 && cell.kind != WIDE && style.bg == Color::Default
    }
}

fn line_units_into(
    term: &Terminal,
    rows: &[&Row],
    host_cols: usize,
    compact: bool,
    need_spacers: bool,
    scratch: &mut WrapScratch,
) -> bool {
    scratch.units.clear();
    scratch.spacer_heads.clear();
    let edge = rows
        .last()
        .and_then(|row| row.cells.get(host_cols.saturating_sub(1)))
        .is_some_and(|c| c.ch == u32::from(b' '));
    // Fast path for a single row without cursor: trim trailing invisible blanks
    // directly on the row slice before copying into `scratch.units`.
    if let [row] = rows
        && !need_spacers
    {
        let cells = &row.cells;
        let run = cells
            .iter()
            .rev()
            .filter(|c| c.kind != SPACER_HEAD && c.kind != WIDE_TAIL)
            .skip_while(|c| c.ch == 0)
            .take_while(|c| c.ch == u32::from(b' '))
            .take(2)
            .count();
        let padded = edge || run >= 2;
        let mut trim = cells.len();
        while trim > 0 {
            let Some(&cell) = cells.get(trim.saturating_sub(1)) else { break };
            if cell.kind == SPACER_HEAD
                || cell.kind == WIDE_TAIL
                || is_trimmed_blank(term, cell, compact, padded)
            {
                trim = trim.saturating_sub(1);
            } else {
                break;
            }
        }
        if trim == 0 {
            return padded;
        }
        scratch.units.reserve(trim);
        let mut spacers = 0usize;
        for (x, &cell) in cells.get(..trim).unwrap_or_default().iter().enumerate() {
            if cell.kind == SPACER_HEAD {
                spacers = spacers.saturating_add(1);
                continue;
            }
            if cell.kind == WIDE_TAIL {
                continue;
            }
            scratch.units.push((x.saturating_sub(spacers), cell));
        }
        return padded;
    }
    let cap: usize = rows.iter().map(|r| r.cells.len()).sum();
    scratch.units.reserve(cap);
    for (k, row) in rows.iter().enumerate() {
        let base = k.saturating_mul(host_cols);
        for (x, &cell) in row.cells.iter().enumerate() {
            let at = base.saturating_add(x);
            if cell.kind == SPACER_HEAD {
                scratch.spacer_heads.push(at);
                continue;
            }
            if cell.kind == WIDE_TAIL {
                continue;
            }
            scratch.units.push((at.saturating_sub(scratch.spacer_heads.len()), cell));
        }
    }
    let run = scratch
        .units
        .iter()
        .rev()
        .skip_while(|(_, c)| c.ch == 0)
        .take_while(|(_, c)| c.ch == u32::from(b' '))
        .take(2)
        .count();
    let padded = edge || run >= 2;
    while let Some(&(_, cell)) = scratch.units.last() {
        if is_trimmed_blank(term, cell, compact, padded) {
            scratch.units.pop();
        } else {
            break;
        }
    }
    padded
}

pub(super) fn line_units(term: &Terminal, rows: &[&Row], host_cols: usize, compact: bool) -> Units {
    let mut scratch = WrapScratch::default();
    let padded = line_units_into(term, rows, host_cols, compact, true, &mut scratch);
    Units { units: scratch.units, spacer_heads: scratch.spacer_heads, padded }
}

/// A settled line as a reset writes it: from the default style, back to
/// it, then a line break. Its bytes and its rows at `cols`.
pub(super) fn encode_line_with(
    term: &Terminal,
    rows: &[&Row],
    cols: usize,
    compact: bool,
    scratch: &mut WrapScratch,
) -> (Vec<u8>, u64) {
    let mut wrapped_rows = Vec::new();
    wrap_line_into(term, rows, term.cols, cols, None, compact, scratch, &mut wrapped_rows);
    let est: usize = wrapped_rows.iter().map(|r| r.cells.len()).sum::<usize>().saturating_add(16);
    let mut out = Vec::with_capacity(est);
    let mut style = Style::default();
    let mut style_id: Option<u16> = Some(0);
    let mut previous_wrapped = false;
    let row_count = u64::try_from(wrapped_rows.len()).unwrap_or(u64::MAX);
    for row in &wrapped_rows {
        // A line's rows follow by the phone's own autowrap.
        let entered = row.cells.first().map(|c| term.styles.get(c.style));
        for &cell in &row.cells {
            if style_id != Some(cell.style) {
                let next = term.styles.get(cell.style);
                if next != style {
                    write_style(term, &mut out, Some(style), next);
                    style = next;
                }
                style_id = Some(cell.style);
            }
            if cell.ch < 0x80 {
                let [b, ..] = cell.ch.to_le_bytes();
                out.push(if b == 0 { b' ' } else { b });
            } else {
                term.write_cell(cell, &mut out);
            }
        }
        if previous_wrapped && end_after_autowrap(row, entered, cols) {
            style = plain_keeping_link(&mut out, style);
            style_id = None;
            out.extend_from_slice(b"\x1b[K");
        }
        previous_wrapped = row.wrapped;
    }
    if style != Style::default() {
        write_style(term, &mut out, Some(style), Style::default());
    }
    out.extend_from_slice(b"\r\n");
    for row in wrapped_rows {
        scratch.recycle_row(row);
    }
    (out, row_count)
}
