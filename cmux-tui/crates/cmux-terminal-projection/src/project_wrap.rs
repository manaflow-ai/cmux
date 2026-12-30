//! Reusable-buffer line wrapping and settled-line encoding for [`super::View`].

use super::{
    MIN_PAD_RUN, ProjectedRow, Wrapped, end_after_autowrap, is_blank, is_right_edge, is_rule,
    plain_keeping_link, write_style,
};
use crate::relayout;
use crate::style::{Color, FAINT, Style};
use crate::terminal::{Cell, Row, SPACER_HEAD, Terminal, WIDE, WIDE_TAIL};

/// Reusable scratch buffers and `Vec<Cell>` pool for `wrap_line_into`,
/// eliminating per-line intermediate allocations across `paint_now`.
#[derive(Default)]
pub(super) struct WrapScratch {
    pub(super) units: Vec<(usize, Cell)>,
    pub(super) spacer_heads: Vec<usize>,
    pub(super) encode_buf: Vec<u8>,
    rows_buf: Vec<ProjectedRow>,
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
        if compact && padded && col.saturating_add(blanks) >= cols {
            cursor_at = Some((
                out.len().saturating_sub(1).saturating_sub(base_row),
                col.min(cols.saturating_sub(1)),
            ));
        } else if col.saturating_add(blanks) < cols {
            cursor_at = Some((
                out.len().saturating_sub(1).saturating_sub(base_row),
                col.saturating_add(blanks),
            ));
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
    let trim = if cells.last().is_some_and(|c| {
        c.ch != 0 && c.ch != u32::from(b' ') && c.kind != SPACER_HEAD && c.kind != WIDE_TAIL
    }) {
        cells.len()
    } else {
        let edge = cells.get(host_cols.saturating_sub(1)).is_some_and(|c| c.ch == u32::from(b' '));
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
        trim
    };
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
    if cell.style == 0 {
        return if compact { true } else { cell.ch == 0 && cell.kind != WIDE };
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
/// it, then a line break. Writes bytes into `scratch.encode_buf` and returns
/// its projected row count at `cols`.
pub(super) fn encode_line_into(
    term: &Terminal,
    rows: &[&Row],
    cols: usize,
    compact: bool,
    scratch: &mut WrapScratch,
) -> u64 {
    let mut wrapped_rows = std::mem::take(&mut scratch.rows_buf);
    wrapped_rows.clear();
    wrap_line_into(term, rows, term.cols, cols, None, compact, scratch, &mut wrapped_rows);
    let est = wrapped_rows.iter().fold(16usize, |acc, r| acc.saturating_add(r.cells.len()));
    let mut out = std::mem::take(&mut scratch.encode_buf);
    out.clear();
    out.reserve(est);
    let mut style = Style::default();
    let mut style_id: Option<u16> = Some(0);
    let mut previous_wrapped = false;
    let row_count = wrapped_rows.len() as u64;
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
                out.push(if cell.ch == 0 { b' ' } else { u8::try_from(cell.ch).unwrap_or(b' ') });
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
    for row in wrapped_rows.drain(..) {
        scratch.recycle_row(row);
    }
    scratch.rows_buf = wrapped_rows;
    scratch.encode_buf = out;
    row_count
}

/// A program lays some rows out by the host's width: a right prompt or
/// status at the last column, a header box whose border is padded to the
/// edge (Claude Code's welcome box, Codex's header). Re-wrapped, such a row
/// breaks in two and its right part lands on the left. Laid out at the
/// phone's width instead, as the program would draw it for that width:
/// the row's padding (runs of blanks, or of one rule glyph such as `─`)
/// shrinks until the row fits, so left content stays left and right
/// content ends at the phone's edge.
///
/// A title centered on the host is centered on the phone ([`recenter`]).
///
/// Only a single hard host row (not soft-wrapped) that is wider than the
/// phone, ends within two cells of the host's edge or at a frame's right edge,
/// and has enough padding: prose and column output (`ls`) have short runs
/// and wrap as before. Each run keeps at least two cells (one for a rule).
pub(super) fn compact_anchored(
    term: &Terminal,
    rows: &[&Row],
    host_cols: usize,
    cols: usize,
    units: &mut Vec<(usize, Cell)>,
) -> bool {
    let [row] = rows else { return false };
    if row.wrapped {
        return false;
    }
    let Some(&(last_offset, last)) = units.last() else { return false };
    let end = last_offset.saturating_add(last.width());
    if is_blank(last) {
        return false;
    }
    let by_edge = end.saturating_add(3) >= host_cols;
    let anchored = by_edge || is_right_edge(last.ch);
    // The host's right margin stays (Claude Code's status ends a cell short
    // of the edge, as it does at any width).
    let margin = if by_edge { host_cols.saturating_sub(end) } else { 0 };
    if end.saturating_add(margin) <= cols {
        return false;
    }
    if !anchored {
        if key_hints_cut(term, cols, units) {
            return true;
        }
        recenter(host_cols, cols, end, units);
        return false;
    }
    let need = end.saturating_add(margin).saturating_sub(cols);
    // Runs: (first unit index, length, cells it keeps at least).
    let mut runs: Vec<(usize, usize, usize)> = Vec::new();
    let mut i = 0;
    while let Some(&(_, cell)) = units.get(i) {
        let blank = is_blank(cell);
        if cell.width() != 1 || !(blank || is_rule(cell.ch)) {
            i = i.saturating_add(1);
            continue;
        }
        let mut j = i.saturating_add(1);
        while let Some(&(_, next)) = units.get(j) {
            let same = next.width() == 1
                && next.style == cell.style
                && if blank { is_blank(next) } else { next.ch == cell.ch };
            if !same {
                break;
            }
            j = j.saturating_add(1);
        }
        let rlen = j.saturating_sub(i);
        if rlen >= MIN_PAD_RUN {
            runs.push((i, rlen, if blank { 2 } else { 1 }));
        }
        i = j;
    }
    let spare: usize = runs.iter().map(|&(_, len, keep)| len.saturating_sub(keep)).sum();
    if spare < need {
        right_part_on_its_own_row(&runs, cols, margin, units);
        return false;
    }
    // The rightmost run shrinks first, down to what it keeps, then the one
    // before it: the padding before a right part or a frame's edge goes,
    // and the spacing inside the content (`model:     gpt`) stays as long
    // as it can.
    let mut cut = vec![0usize; runs.len()];
    let mut left = need;
    for (k, &(_, len, keep)) in runs.iter().enumerate().rev() {
        if left == 0 {
            break;
        }
        let n = len.saturating_sub(keep).min(left);
        if let Some(c) = cut.get_mut(k) {
            *c = n;
        }
        left = left.saturating_sub(n);
    }
    let mut drop = vec![false; units.len()];
    for (&(start, len, _), &n) in runs.iter().zip(&cut) {
        // A run keeps its first cells; the cut comes off its end.
        for d in drop.iter_mut().skip(start.saturating_add(len).saturating_sub(n)).take(n) {
            *d = true;
        }
    }
    let mut k = 0;
    units.retain(|_| {
        let keep = !drop.get(k).copied().unwrap_or(false);
        k = k.saturating_add(1);
        keep
    });
    false
}

/// A key-hint footer (faint text in columns: `⏎ send   ⇧⏎ newline   ⌃C quit`)
/// is cut at the phone's edge, as the app cuts it at a narrow width
/// (ratatui truncates a line to its area) instead of wrapping it.
fn key_hints_cut(term: &Terminal, cols: usize, units: &mut Vec<(usize, Cell)>) -> bool {
    let faint =
        units.iter().all(|&(_, c)| is_blank(c) || term.styles.get(c.style).flags & FAINT != 0);
    if !faint {
        return false;
    }
    let mut gaps = 0usize;
    let mut run = 0usize;
    let mut seen = false;
    for &(_, c) in units.iter() {
        if is_blank(c) {
            run = run.saturating_add(1);
        } else {
            if seen && run >= MIN_PAD_RUN {
                gaps = gaps.saturating_add(1);
            }
            seen = true;
            run = 0;
        }
    }
    if gaps < 2 {
        return false;
    }
    let mut used = 0usize;
    let keep = units
        .iter()
        .take_while(|&&(_, c)| {
            used = used.saturating_add(c.width());
            used <= cols
        })
        .count();
    units.truncate(keep);
    while units.last().is_some_and(|&(_, c)| is_blank(c)) {
        units.pop();
    }
    true
}

/// A row centered on the host (a title: as many blanks before it as after
/// it, give or take one) that fits the phone without its leading blanks is
/// centered on the phone instead of pushed past its edge.
fn recenter(host_cols: usize, cols: usize, end: usize, units: &mut Vec<(usize, Cell)>) {
    let lead = units.iter().take_while(|&&(_, c)| c.width() == 1 && is_blank(c)).count();
    if lead < MIN_PAD_RUN {
        return;
    }
    let rest = end.saturating_sub(lead);
    if rest > cols || lead.abs_diff(host_cols.saturating_sub(end)) > 1 {
        return;
    }
    let keep = cols.saturating_sub(rest) >> 1;
    units.drain(keep..lead);
}

/// A row whose left and right parts cannot share the phone's row (zsh's
/// right prompt beside a long left one, a frame row whose text is wider
/// than the phone): the gap before the right part is set so the right part
/// ends at the phone's edge, on the left part's last row when there is
/// room for both with two cells between them, else on the row after it.
/// The right part stays whole and right-aligned, never split by the wrap.
fn right_part_on_its_own_row(
    runs: &[(usize, usize, usize)],
    cols: usize,
    margin: usize,
    units: &mut Vec<(usize, Cell)>,
) {
    let Some(&(start, len, _)) = runs
        .iter()
        .rev()
        .find(|&&(start, _, _)| units.get(start).is_some_and(|&(_, cell)| is_blank(cell)))
    else {
        return;
    };
    let width = |part: &[(usize, Cell)]| part.iter().map(|(_, c)| c.width()).sum::<usize>();
    let left = width(units.get(..start).unwrap_or_default());
    let right = width(units.get(start.saturating_add(len)..).unwrap_or_default());
    if right == 0 || right.saturating_add(margin) > cols {
        return;
    }
    // The host's right margin stays past the right part.
    let right = right.saturating_add(margin);
    // Where the left part ends on its last phone row (0: it fills it).
    let rem = if left == 0 {
        0
    } else {
        left.saturating_sub(1).checked_rem(cols).unwrap_or(0).saturating_add(1)
    };
    let rem = if rem == cols { 0 } else { rem };
    let blanks = if rem.saturating_add(2).saturating_add(right) <= cols {
        cols.saturating_sub(rem).saturating_sub(right)
    } else {
        cols.saturating_sub(rem).saturating_add(cols.saturating_sub(right))
    };
    // The run's own cells first (their offsets place the cursor), then
    // copies of its last cell when the gap must be longer than the run.
    let Some(&last) = units.get(start.saturating_add(len).saturating_sub(1)) else { return };
    let keep = blanks.min(len);
    let extra = blanks.saturating_sub(keep);
    let tail: Vec<(usize, Cell)> =
        units.drain(start.saturating_add(keep)..).skip(len.saturating_sub(keep)).collect();
    units.extend(std::iter::repeat_n(last, extra));
    units.extend(tail);
}
