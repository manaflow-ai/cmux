//! Compact-mode anchored layout (`compact_anchored`, `recenter`, `key_hints_cut`) and
//! bidirectional host/phone cell mapping (`locate`, `host_cell`, `wrap_line_cells`).

use super::joins_at;
use super::wrap::{Units, line_units, wrap_line};
use crate::style::FAINT;
use crate::terminal::{Cell, Row, SPACER_HEAD, Terminal, WIDE_TAIL};

/// Runs shorter than this are word spacing, not padding, and stay.
pub(super) const MIN_PAD_RUN: usize = 3;

/// Horizontal rules a program pads a frame with (`─` in `╭────╮`). Box
/// drawing only: ASCII runs (`===`, `---`) can be content.
fn is_rule(ch: u32) -> bool {
    matches!(char::from_u32(ch), Some('─' | '━' | '═' | '┄' | '┅' | '┈' | '┉' | '╌' | '╍'))
}

/// A frame's right edge (`│`, `╮`, `╯` and their kin).
pub(super) fn is_right_edge(ch: u32) -> bool {
    matches!(
        char::from_u32(ch),
        Some(
            '│' | '┃'
                | '║'
                | '╮'
                | '╯'
                | '┐'
                | '┘'
                | '╗'
                | '╝'
                | '┤'
                | '┫'
                | '╣'
                | '┓'
                | '┛'
                | '╢'
                | '╡'
        )
    )
}

/// A blank cell (never written, or a space).
pub(super) fn is_blank(cell: Cell) -> bool {
    cell.ch == 0 || cell.ch == u32::from(b' ')
}

/// Where each host cell `(row in rows, column)` of `cells` lands on the
/// phone, as `wrap_line(.., Some(cell), ..).cursor` would give it, from one
/// pass over the line (a long line has as many cells as glyphs: one
/// `wrap_line` per cell is quadratic).
pub fn wrap_line_cells(
    term: &Terminal,
    rows: &[&Row],
    host_cols: usize,
    cols: usize,
    compact: bool,
    cells: &[(usize, usize)],
) -> Vec<Option<(usize, usize)>> {
    let cols = cols.max(2);
    let Units { mut units, spacer_heads, padded } = line_units(term, rows, host_cols, compact);
    let cut = compact && compact_anchored(term, rows, host_cols, cols, &mut units);
    let mut targets: Vec<(usize, usize)> = cells
        .iter()
        .enumerate()
        .map(|(i, &(k, x))| {
            let c = k.saturating_mul(host_cols).saturating_add(x);
            (c.saturating_sub(spacer_heads.partition_point(|&at| at < c)), i)
        })
        .collect();
    targets.sort_unstable();
    let mut out = vec![None; cells.len()];
    let mut next = 0usize;
    let (mut row, mut col) = (0usize, 0usize);
    let mut end_offset = 0usize;
    for (offset, cell) in &units {
        let width = cell.width();
        while let Some(&(target, i)) = targets.get(next)
            && *offset >= target
        {
            let w = 1.max(if *offset == target { width } else { 1 });
            if let Some(slot) = out.get_mut(i) {
                *slot = Some(if col.saturating_add(w) > cols {
                    (row.saturating_add(1), 0)
                } else {
                    (row, col)
                });
            }
            next = next.saturating_add(1);
        }
        if col.saturating_add(width) > cols {
            row = row.saturating_add(1);
            col = 0;
        }
        col = col.saturating_add(width);
        end_offset = offset.saturating_add(width);
    }
    // Past the line's end, by `wrap_line`'s rules: a row cut at the phone's
    // edge, or compact padding it dropped, keeps the cell at the last row's
    // end; else the blank cells up to the cell count, the line going on in
    // blank cells past the phone's edge.
    for &(target, i) in targets.get(next..).unwrap_or_default() {
        let blanks = target.saturating_sub(end_offset);
        let after_blanks = col.saturating_add(blanks);
        let at = if cut || (compact && padded && after_blanks >= cols) {
            (row, col.min(cols.saturating_sub(1)))
        } else if after_blanks < cols {
            (row, after_blanks)
        } else {
            let (mut r, mut c, mut at) = (row, col, (row, col));
            for _ in 0..=blanks {
                if c.saturating_add(1) > cols {
                    r = r.saturating_add(1);
                    c = 0;
                }
                at = (r, c);
                c = c.saturating_add(1);
            }
            at
        };
        // `i` indexes `cells`, and `out` has one slot per cell.
        if let Some(slot) = out.get_mut(i) {
            *slot = Some(at);
        }
    }
    out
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
    let mut i = 0usize;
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
        let run_len = j.saturating_sub(i);
        if run_len >= MIN_PAD_RUN {
            runs.push((i, run_len, if blank { 2 } else { 1 }));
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
    let mut k = 0usize;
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

/// Where a host cell lands once the host's lines are re-wrapped at `cols`:
/// the daemon's `terminal-find` gives a hit as rows from the bottom of the
/// host's rows (1: the screen's last row) and a host column, and a phone
/// re-wrapping the same lines needs its own row and column for it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Located {
    /// Rows from the bottom of the re-wrapped content (1: its last row).
    pub from_bottom: usize,
    /// The column on that row, in phone cells.
    pub column: usize,
}

/// The re-wrapped place of host row `host_from_bottom` (1 is the screen's
/// last row), host column `host_column`. None: the model holds fewer rows
/// than that (the hit is older than what the phone has replayed) or the
/// column is outside the host's grid.
pub fn locate(
    term: &Terminal,
    cols: usize,
    compact: bool,
    host_from_bottom: usize,
    host_column: usize,
) -> Option<Located> {
    let rows: Vec<&Row> = term.history.iter().chain(term.primary_rows().iter()).collect();
    if host_from_bottom == 0 || host_from_bottom > rows.len() || host_column >= term.cols {
        return None;
    }
    let at = rows.len().saturating_sub(host_from_bottom);
    let mut first = at;
    while first > 0 && joins_at(term, &rows, first.saturating_sub(1), compact) {
        first = first.saturating_sub(1);
    }
    let mut last = at;
    while last.saturating_add(1) < rows.len() && joins_at(term, &rows, last, compact) {
        last = last.saturating_add(1);
    }
    let line = rows.get(first..=last)?;
    let wrapped = wrap_line(
        term,
        line,
        term.cols,
        cols,
        Some((at.saturating_sub(first), host_column)),
        compact,
    );
    let (row, column) = wrapped.cursor?;
    let mut from_bottom = wrapped.rows.len().saturating_sub(row);
    let mut start = last.saturating_add(1);
    while start < rows.len() {
        let mut end = start;
        while end.saturating_add(1) < rows.len() && joins_at(term, &rows, end, compact) {
            end = end.saturating_add(1);
        }
        let below = rows.get(start..=end)?;
        from_bottom = from_bottom
            .saturating_add(wrap_line(term, below, term.cols, cols, None, compact).rows.len());
        start = end.saturating_add(1);
    }
    Some(Located { from_bottom, column })
}

/// The host cell under a phone cell: the inverse of [`locate`], for a tap or
/// a mouse click on the primary screen of an app that asked for the mouse.
pub fn host_cell(
    term: &Terminal,
    cols: usize,
    compact: bool,
    phone_from_bottom: usize,
    phone_column: usize,
) -> Option<(usize, usize)> {
    let rows: Vec<&Row> = term.history.iter().chain(term.primary_rows().iter()).collect();
    if phone_from_bottom == 0 || rows.is_empty() {
        return None;
    }
    // Logical lines from the bottom, counting the phone rows each takes.
    let mut below = 0usize;
    let mut end = rows.len();
    while end > 0 {
        let mut first = end.saturating_sub(1);
        while first > 0 && joins_at(term, &rows, first.saturating_sub(1), compact) {
            first = first.saturating_sub(1);
        }
        let line = rows.get(first..end)?;
        let wrapped = wrap_line(term, line, term.cols, cols, None, compact);
        let taken = wrapped.rows.len().max(1);
        if phone_from_bottom <= below.saturating_add(taken) {
            let target_row = taken.saturating_sub(phone_from_bottom.saturating_sub(below));
            // The last host cell of the line that lands at or before the
            // tapped cell on the tapped row.
            let mut best: Option<(usize, usize, usize)> = None;
            let mut first_on_row: Option<(usize, usize)> = None;
            let glyphs: Vec<(usize, usize)> = line
                .iter()
                .enumerate()
                .flat_map(|(k, row)| {
                    row.cells.iter().enumerate().filter_map(move |(x, &cell)| {
                        let skip =
                            cell.kind == WIDE_TAIL || cell.kind == SPACER_HEAD || cell.ch == 0;
                        (!skip).then_some((k, x))
                    })
                })
                .collect();
            let places = wrap_line_cells(term, line, term.cols, cols, compact, &glyphs);
            for (&(k, x), at) in glyphs.iter().zip(places) {
                let Some((r, c)) = at else { continue };
                if r != target_row {
                    continue;
                }
                if first_on_row.is_none() {
                    first_on_row = Some((k, x));
                }
                if c <= phone_column && best.is_none_or(|(_, _, bc)| c >= bc) {
                    best = Some((k, x, c));
                }
            }
            let (k, x) = best.map(|(k, x, _)| (k, x)).or(first_on_row).unwrap_or((0, 0));
            return Some((rows.len().saturating_sub(first.saturating_add(k)), x));
        }
        below = below.saturating_add(taken);
        end = first;
    }
    None
}
