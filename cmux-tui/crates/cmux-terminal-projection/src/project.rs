//! The phone's view: the host's logical lines (soft-wrapped rows joined)
//! re-wrapped at the phone's columns, written as VT bytes for a terminal of
//! the phone's grid, and kept up to date by repainting only from the first
//! row that changed.

use crate::csi::push_u64_dec;
use crate::line_runs::LineRuns;
use crate::relayout;
use crate::style::{Color, Style};
use crate::terminal::{Cell, Row, Terminal, WIDE};

/// One row of the phone's view.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ProjectedRow {
    /// Glyph cells only (a wide glyph is one cell of width 2).
    pub cells: Vec<Cell>,
    /// The row's logical line goes on in the next row.
    pub wrapped: bool,
}

impl ProjectedRow {
    pub fn width(&self) -> usize {
        self.cells.iter().map(|c| c.width()).sum()
    }
}

/// A logical line re-wrapped: its rows, and where the host cursor lands.
pub struct Wrapped {
    pub rows: Vec<ProjectedRow>,
    /// (row in `rows`, column) of the cursor, when it is in this line.
    pub cursor: Option<(usize, usize)>,
    /// The line has no glyph and no cursor.
    pub empty: bool,
}

pub use compact::{Located, host_cell, locate, wrap_line_cells};
use compact::{MIN_PAD_RUN, compact_anchored, is_blank, is_right_edge};
pub use wrap::wrap_line;
use wrap::{WrapScratch, encode_line_with, wrap_line_into};

/// Phone screens of scrollback a reset paints above the host's screen
/// (the reader's first flick up); older rows come on demand.
pub const TAIL_SCREENS: usize = 2;

/// Host row `i`, the scrollback's rows then the screen's.
fn host_row(term: &Terminal, i: usize) -> Option<&Row> {
    let len = term.history.len();
    if i < len { term.history.get(i) } else { term.primary_rows().get(i.saturating_sub(len)) }
}

/// `next` goes on with the logical line `prev` is in: a soft wrap, or in
/// compact mode an inline app's word wrap ([`relayout::continues`]).
pub fn joins(term: &Terminal, prev: &Row, next: &Row, compact: bool) -> bool {
    prev.wrapped || (compact && relayout::continues(term, prev, next, term.cols))
}

/// Whether `rows[i]` joins `rows[i + 1]`; false when either is out of range.
pub(crate) fn joins_at(term: &Terminal, rows: &[&Row], i: usize, compact: bool) -> bool {
    match (rows.get(i), i.checked_add(1).and_then(|j| rows.get(j))) {
        (Some(prev), Some(next)) => joins(term, prev, next, compact),
        _ => false,
    }
}

/// The last row (an index in `term.history`) of the line starting at
/// `first`, once the line is whole in the scrollback. None: it may go on in
/// a row not in the scrollback yet.
fn settled_end(term: &Terminal, first: usize, compact: bool) -> Option<usize> {
    let mut last = first;
    loop {
        let row = term.history.get(last)?;
        match term.history.get(last.saturating_add(1)) {
            Some(next) if joins(term, row, next, compact) => last = last.saturating_add(1),
            Some(_) => return Some(last),
            None => {
                let open = row.wrapped || (compact && relayout::may_continue(term, row, term.cols));
                return (!open).then_some(last);
            }
        }
    }
}

/// The start (an index in `term.history`) of the logical line holding
/// history row `index` (`history.len()`: the screen's first line).
pub fn line_start(term: &Terminal, index: usize, compact: bool) -> usize {
    let mut i = index.min(term.history.len());
    while i > 0
        && term.history.get(i.saturating_sub(1)).is_some_and(|prev| {
            host_row(term, i).map_or(prev.wrapped, |next| joins(term, prev, next, compact))
        })
    {
        i = i.saturating_sub(1);
    }
    i
}

/// Walks back from history index `end` (exclusive, at a line start) over
/// whole logical lines until they fill `want` rows at `cols`; their start.
pub fn rows_back(term: &Terminal, end: usize, cols: usize, want: usize, compact: bool) -> usize {
    let mut start = line_start(term, end, compact);
    let mut rows = 0usize;
    while start > 0 && rows < want {
        let first = line_start(term, start.saturating_sub(1), compact);
        let line: Vec<&Row> = term.history.iter().take(start).skip(first).collect();
        rows =
            rows.saturating_add(wrap_line(term, &line, term.cols, cols, None, compact).rows.len());
        start = first;
    }
    start
}

/// What a feed gives the phone's terminal.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Paint {
    /// Bytes for the phone's terminal as it is.
    Update(Vec<u8>),
    /// The phone's terminal starts over (`ESC c`, sent by the caller), then these bytes.
    Reset(Vec<u8>),
}

/// The phone's view of the primary screen.
pub struct View {
    pub cols: usize,
    pub rows: usize,
    /// Projected rows of settled lines (whole in the scrollback), counted
    /// from the last reset.
    settled_end: u64,
    /// Host scrollback rows (absolute, counting dropped ones) settled so far.
    settled_host: u64,
    /// Rows written after the settled ones, as the phone's terminal has them.
    shown: Vec<ProjectedRow>,
    /// Where the phone's cursor is: (absolute row, column, pending wrap).
    phone_cursor: (u64, usize),
    phone_style: Option<Style>,
    phone_cursor_visible: bool,
    needs_reset: bool,
    /// The oldest host row (absolute) a reset must paint (rows the reader
    /// is on, or asked for by scrolling up); nil: only the tail window.
    pub keep_from: Option<u64>,
    /// [`Terminal::history_pushed`] at the last paint: a reset also paints
    /// every row pushed since, so a phone painted once per frame holds the
    /// rows a paint per chunk would have streamed to it.
    pub pushed_at_paint: Option<u64>,
    /// The first host row (absolute) the last reset painted: older rows are
    /// in the model, not on the phone, until [`View::load_older`].
    window_from: u64,
    /// Settled lines as a reset writes them at this view's width, by the
    /// host row they start at: a reset from older rows (the reader scrolling
    /// up) re-wraps only the rows it has not written before, and copies the
    /// rest a run at a time.
    line_cache: LineRuns,
    /// Bytes painted since creation (for benches).
    pub bytes_out: u64,
    pub resets: u64,
    /// Steps the last reset's walk over settled lines took: a line encoded
    /// or a cached run copied. Constant per scroll-up step at any history
    /// length (the CI gate on `load_older`'s cost, counted, not timed).
    pub reset_walk: u64,
    /// Right-anchored rows wider than the phone are laid out at its width
    /// ([`compact_anchored`]). Set before the first paint.
    pub compact: bool,
    /// Blank rows the phone's grid has below its content (the last line
    /// with something in it, or the cursor's row), as of the last paint.
    pub rows_below: usize,
    /// The grid's rows as a resize leaves them
    /// ([`crate::resize_rows::rows_below_after_resize`]): a reset keeps the
    /// blank rows below the content it had, and new output takes them before
    /// the grid grows. None: the host's screen decides.
    grid_below: Option<usize>,
    /// No paint yet: the grid's rows were set for this host state.
    fresh: bool,
    /// [`Terminal::screen_cleared`] when the grid's rows were set: a clear
    /// or a switch of screens since gives the rows back to the host's screen.
    cleared_at: Option<u64>,
    /// Reusable buffers across paints to avoid per-line heap churn.
    scratch: WrapScratch,
}

impl View {
    pub fn new(cols: usize, rows: usize) -> View {
        View {
            cols: cols.max(2),
            rows: rows.max(1),
            settled_end: 0,
            settled_host: 0,
            shown: Vec::new(),
            phone_cursor: (0, 0),
            phone_style: None,
            phone_cursor_visible: true,
            needs_reset: true,
            keep_from: None,
            pushed_at_paint: None,
            window_from: 0,
            line_cache: LineRuns::default(),
            bytes_out: 0,
            resets: 0,
            reset_walk: 0,
            compact: true,
            rows_below: 0,
            grid_below: None,
            fresh: true,
            cleared_at: None,
            scratch: WrapScratch::default(),
        }
    }

    /// The blank rows below the content the phone's grid starts with (a
    /// resize's, [`crate::resize_rows::rows_below_after_resize`]). Set before
    /// the first paint. `cleared`: the host's [`Terminal::screen_cleared`]
    /// now (a view made on the alternate screen first paints after the
    /// switch back).
    pub fn set_rows_below(&mut self, rows: Option<usize>, cleared: u64) {
        self.grid_below = rows;
        self.cleared_at = Some(cleared);
    }

    pub fn request_reset(&mut self) {
        self.needs_reset = true;
    }

    /// Host scrollback rows older than what the phone's terminal holds.
    pub fn older_rows(&self, term: &Terminal) -> usize {
        usize::try_from(self.window_from.saturating_sub(term.history_dropped))
            .unwrap_or(usize::MAX)
            .min(term.history.len())
    }

    /// The phone's terminal takes `host_rows` more of the older scrollback
    /// (a reset painted at the next paint). False: it has all of it.
    pub fn load_older(&mut self, term: &Terminal, host_rows: usize) -> bool {
        let older = self.older_rows(term);
        if older == 0 {
            return false;
        }
        let from = line_start(term, older.saturating_sub(host_rows.max(1)), self.compact);
        self.keep_from =
            Some(term.history_dropped.saturating_add(u64::try_from(from).unwrap_or(u64::MAX)));
        self.needs_reset = true;
        true
    }

    /// Where a reset starts painting (an index in `term.history`, at a
    /// logical line's start): the scrollback lines that fill
    /// [`TAIL_SCREENS`] of the phone's screens above the host's screen, or
    /// older ones kept by [`View::keep_from`]. A width change costs this
    /// window, not the whole scrollback.
    fn window_start(&self, term: &Terminal) -> usize {
        let mut tail = rows_back(
            term,
            term.history.len(),
            self.cols,
            TAIL_SCREENS.saturating_mul(self.rows),
            self.compact,
        );
        if let Some(at) = self.pushed_at_paint {
            // Rows pushed since the last paint (all of them past a clear,
            // which empties the history).
            let new = usize::try_from(term.history_pushed.saturating_sub(at)).unwrap_or(usize::MAX);
            let len = term.history.len();
            tail = tail.min(line_start(term, len.saturating_sub(new.min(len)), self.compact));
        }
        match self.keep_from {
            Some(keep) => {
                let keep = usize::try_from(keep.saturating_sub(term.history_dropped))
                    .unwrap_or(usize::MAX);
                line_start(term, keep.min(tail), self.compact)
            }
            None => tail,
        }
    }

    /// Rows of the live part (the unsettled lines and the screen) shown.
    pub fn live_rows(&self) -> usize {
        self.shown.len()
    }

    fn shown_end(&self) -> u64 {
        self.settled_end.saturating_add(u64::try_from(self.shown.len()).unwrap_or(u64::MAX))
    }

    /// The first absolute row on the phone's screen (rows above it are in its scrollback).
    fn top(&self) -> u64 {
        self.shown_end().saturating_sub(u64::try_from(self.rows).unwrap_or(u64::MAX))
    }

    /// Brings the phone's terminal to the host's primary screen now.
    pub fn paint(&mut self, term: &mut Terminal, passthrough: &[u8]) -> Option<Paint> {
        let paint = self.paint_now(term, passthrough);
        self.pushed_at_paint = Some(term.history_pushed);
        paint
    }

    fn paint_now(&mut self, term: &mut Terminal, passthrough: &[u8]) -> Option<Paint> {
        if term.reset_needed {
            // The scrollback was cleared or the host resized: rows are not
            // the ones cached under their numbers.
            term.reset_needed = false;
            self.needs_reset = true;
            self.line_cache.clear();
            if !self.fresh {
                // A full reset or a host resize: its screen decides again.
                self.grid_below = None;
            }
        }
        self.fresh = false;
        if self.cleared_at.is_some_and(|at| at != term.screen_cleared) {
            self.grid_below = None;
        }
        if self.settled_host < term.history_dropped {
            // An unsettled line longer than the scrollback lost its start.
            self.needs_reset = true;
        }
        let reset = self.needs_reset;
        if reset {
            self.needs_reset = false;
            self.settled_end = 0;
            let win_start = u64::try_from(self.window_start(term)).unwrap_or(u64::MAX);
            self.settled_host = term.history_dropped.saturating_add(win_start);
            self.window_from = self.settled_host;
            self.shown.clear();
            self.phone_cursor = (0, 0);
            self.phone_style = None;
            self.phone_cursor_visible = true;
            self.resets = self.resets.saturating_add(1);
        }
        let mut out = Vec::new();
        if reset {
            term.write_modes(&mut out);
        }
        out.extend_from_slice(passthrough);
        // 1. Lines that are now whole in the scrollback settle.
        let base = term.history_dropped;
        let history_len = term.history.len();
        let history_len_u64 = u64::try_from(history_len).unwrap_or(u64::MAX);
        let mut first =
            usize::try_from(self.settled_host.saturating_sub(base)).unwrap_or(usize::MAX);
        let mut tail: Vec<ProjectedRow> = Vec::new();
        let mut row_buf: Vec<&Row> = Vec::new();
        if reset {
            // Settled lines, each as it was written before at this width.
            self.line_cache.drop_before(base);
            self.phone_style = Some(Style::default());
            let cols = self.cols;
            let compact = self.compact;
            out.reserve(
                self.line_cache
                    .bytes_from(base.saturating_add(u64::try_from(first).unwrap_or(u64::MAX))),
            );
            let mut count = 0u64;
            self.reset_walk = 0;
            loop {
                self.reset_walk = self.reset_walk.saturating_add(1);
                let at = base.saturating_add(u64::try_from(first).unwrap_or(u64::MAX));
                if let Some(cached) = self.line_cache.find(at)
                    && cached.to.saturating_sub(base) <= history_len_u64
                {
                    // Lines written before, to the end of their run, in one copy.
                    out.extend_from_slice(cached.bytes);
                    count = count.saturating_add(cached.rows);
                    first = usize::try_from(cached.to.saturating_sub(base)).unwrap_or(usize::MAX);
                    continue;
                }
                let Some(last) = settled_end(term, first, compact) else { break };
                let (bytes, rows) = if first == last {
                    if let Some(row) = term.history.get(first) {
                        encode_line_with(term, &[row], cols, compact, &mut self.scratch)
                    } else {
                        break;
                    }
                } else {
                    row_buf.clear();
                    for idx in first..=last {
                        if let Some(row) = term.history.get(idx) {
                            row_buf.push(row);
                        }
                    }
                    encode_line_with(term, &row_buf, cols, compact, &mut self.scratch)
                };
                let next_at =
                    base.saturating_add(u64::try_from(last).unwrap_or(u64::MAX)).saturating_add(1);
                self.line_cache.push(at, next_at, &bytes, rows);
                out.extend_from_slice(&bytes);
                count = count.saturating_add(rows);
                first = last.saturating_add(1);
            }
            self.settled_end = count;
            self.phone_cursor = (count, 0);
        }
        // Otherwise they settle as rows the phone's terminal already has.
        while !reset && first < history_len {
            let Some(last) = settled_end(term, first, self.compact) else { break };
            if first == last {
                if let Some(row) = term.history.get(first) {
                    wrap_line_into(
                        term,
                        &[row],
                        term.cols,
                        self.cols,
                        None,
                        self.compact,
                        &mut self.scratch,
                        &mut tail,
                    );
                }
            } else {
                row_buf.clear();
                for idx in first..=last {
                    if let Some(row) = term.history.get(idx) {
                        row_buf.push(row);
                    }
                }
                wrap_line_into(
                    term,
                    &row_buf,
                    term.cols,
                    self.cols,
                    None,
                    self.compact,
                    &mut self.scratch,
                    &mut tail,
                );
            }
            first = last.saturating_add(1);
        }
        let settled_rows = tail.len();
        // 2. The live lines: the unsettled scrollback tail and the screen.
        let (cursor_x, cursor_y) = term.primary_cursor();
        let screen = term.primary_rows();
        row_buf.clear();
        row_buf.reserve(history_len.saturating_sub(first).saturating_add(screen.len()));
        for idx in first..history_len {
            if let Some(row) = term.history.get(idx) {
                row_buf.push(row);
            }
        }
        row_buf.extend(screen.iter());
        let cursor_row = row_buf.len().saturating_sub(screen.len()).saturating_add(cursor_y);
        let mut cursor: Option<(usize, usize)> = None;
        // Rows of the live part up to its last line with something in it.
        let mut keep = 0usize;
        let mut start = 0usize;
        while start < row_buf.len() {
            let mut end = start;
            while end.saturating_add(1) < row_buf.len()
                && joins_at(term, &row_buf, end, self.compact)
            {
                end = end.saturating_add(1);
            }
            let in_line = (start..=end)
                .contains(&cursor_row)
                .then(|| (cursor_row.saturating_sub(start), cursor_x));
            let line = row_buf.get(start..=end).unwrap_or_default();
            let before = tail.len().saturating_sub(settled_rows);
            let (wrapped_cursor, empty) = wrap_line_into(
                term,
                line,
                term.cols,
                self.cols,
                in_line,
                self.compact,
                &mut self.scratch,
                &mut tail,
            );
            if let Some((row, col)) = wrapped_cursor {
                cursor = Some((before.saturating_add(row), col));
            }
            if !empty {
                keep = tail.len().saturating_sub(settled_rows);
            }
            start = end.saturating_add(1);
        }
        let raw_live_len = tail.len().saturating_sub(settled_rows);
        let cursor_end = cursor.map_or(0, |(row, _)| row.saturating_add(1));
        // The host's screen is a screen: at least the phone's rows of it, so a
        // cleared screen keeps its prompt at the top as on the host.
        let screen_floor = self.rows.min(raw_live_len);
        let content_end = keep.max(cursor_end);
        let mut live_len = match self.grid_below {
            // A reset keeps the grid's blank rows; output takes them first.
            Some(below) if reset => content_end.saturating_add(below),
            Some(_) => content_end,
            None => content_end.max(screen_floor),
        };
        // The phone's terminal never takes rows back: what it shows stays as long.
        let shown_end = self.shown_end();
        let new_settled_end =
            self.settled_end.saturating_add(u64::try_from(settled_rows).unwrap_or(u64::MAX));
        let min_len =
            usize::try_from(shown_end.saturating_sub(new_settled_end)).unwrap_or(usize::MAX);
        if !reset && live_len < min_len {
            live_len = min_len;
        }
        let target_tail_len = settled_rows.saturating_add(live_len);
        if tail.len() > target_tail_len {
            for row in tail.drain(target_tail_len..) {
                self.scratch.recycle_row(row);
            }
        } else if tail.len() < target_tail_len {
            tail.resize(target_tail_len, ProjectedRow::default());
        }
        self.rows_below = live_len.saturating_sub(content_end);
        if self.grid_below.is_some() {
            self.grid_below = Some(self.rows_below);
        }
        // 3. Rows from the old settled end: the newly settled ones, then the live ones.
        let from = self.settled_end;
        let mut first_changed: Option<(u64, usize)> = None;
        for (i, row) in tail.iter().enumerate() {
            let row_abs = from.saturating_add(u64::try_from(i).unwrap_or(u64::MAX));
            match self.shown.get(i) {
                Some(old) => {
                    let common =
                        old.cells.iter().zip(&row.cells).take_while(|(a, b)| a == b).count();
                    if common != old.cells.len()
                        || common != row.cells.len()
                        || old.wrapped != row.wrapped
                    {
                        first_changed = Some((row_abs, common));
                        break;
                    }
                }
                None => {
                    first_changed = Some((row_abs, 0));
                    break;
                }
            }
        }
        if first_changed.is_none() && self.shown.len() > tail.len() {
            first_changed =
                Some((from.saturating_add(u64::try_from(tail.len()).unwrap_or(u64::MAX)), 0));
        }
        if let Some((row, _)) = first_changed
            && row < self.top()
            && !reset
        {
            // A change in rows the phone's terminal scrolled away: start over.
            for r in tail {
                self.scratch.recycle_row(r);
            }
            self.needs_reset = true;
            term.reset_needed = false;
            return self.paint_now(term, passthrough);
        }
        let old_shown_end = shown_end;
        if let Some((row, 0)) = first_changed {
            // A new row of a soft-wrapped line: write it by the phone's own
            // autowrap, from the previous row's last glyph, so its wrap flag
            // (copy, its own reflow) is the host's.
            let i = usize::try_from(row.saturating_sub(from)).unwrap_or(usize::MAX);
            // (Only when that row is still on the phone's screen.)
            if i > 0
                && i <= self.shown.len()
                && row > self.top()
                && let Some(previous) = tail.get(i.saturating_sub(1))
                && previous.wrapped
                && previous.width().saturating_add(1) >= self.cols
                && !previous.cells.is_empty()
                && tail.get(i).is_some_and(|r| !r.cells.is_empty())
            {
                first_changed =
                    Some((row.saturating_sub(1), previous.cells.len().saturating_sub(1)));
            }
        }
        if let Some((row, common)) = first_changed {
            // Only the wrap flag changed: the last glyph again, so the next
            // row comes by the phone's autowrap (wrapped), or after its own
            // line break (a full row no longer wrapped: the phone's cursor
            // cannot sit past its last column).
            let i = usize::try_from(row.saturating_sub(from)).unwrap_or(usize::MAX);
            if let Some(new_row) = tail.get(i)
                && common >= new_row.cells.len()
                && (new_row.wrapped || new_row.width() >= self.cols)
                && !new_row.cells.is_empty()
            {
                first_changed = Some((row, new_row.cells.len().saturating_sub(1)));
            }
        }
        if let Some((row, common)) = first_changed {
            let i = usize::try_from(row.saturating_sub(from)).unwrap_or(usize::MAX);
            let old_row = self.shown.get(i);
            let mut common = common;
            let mut unit_col: usize =
                tail.get(i).map_or(0, |r| r.cells.iter().take(common).map(|c| c.width()).sum());
            // Blank cells up to where the phone's cursor already is (the
            // space after a prompt) need not be written: an echo is the key.
            if let (Some(new_row), true) =
                (tail.get(i), old_row.is_none_or(|r| r.cells.len() <= common))
            {
                while self.phone_cursor == (row, self.phone_cursor.1)
                    && unit_col < self.phone_cursor.1
                    && new_row
                        .cells
                        .get(common)
                        .is_some_and(|c| c.is_empty_or_space() && c.style == 0 && c.kind != WIDE)
                {
                    common = common.saturating_add(1);
                    unit_col = unit_col.saturating_add(1);
                }
            }
            let rows_below_drawn = self
                .shown
                .get(i.saturating_add(1)..)
                .is_some_and(|rows| rows.iter().any(|r| !r.cells.is_empty()));
            let had_after = old_row.is_some_and(|r| r.cells.len() > common) || rows_below_drawn;
            let erase_rows_below = rows_below_drawn;
            // The phone's terminal rows: old ones in place; new ones are added at the bottom.
            self.move_to(&mut out, row, unit_col, old_shown_end);
            if had_after {
                if self.phone_style != Some(Style::default()) {
                    Style::default().write_sgr(&mut out);
                    self.phone_style = Some(Style::default());
                }
                out.extend_from_slice(if erase_rows_below { b"\x1b[J" } else { b"\x1b[K" });
            }
            let mut abs = row;
            let mut col = unit_col;
            // Blank rows the phone's screen already has (erased above) are
            // not written; rows past its bottom are, so it scrolls.
            let physical_end = old_shown_end.max(u64::try_from(self.rows).unwrap_or(u64::MAX));
            let new_end = from.saturating_add(u64::try_from(tail.len()).unwrap_or(u64::MAX));
            debug_assert!(i < tail.len(), "paint row {i} past the tail ({})", tail.len());
            let last = if new_end > physical_end {
                tail.len().saturating_sub(1).saturating_sub(i)
            } else {
                tail.get(i..).and_then(|t| t.iter().rposition(|r| !r.cells.is_empty())).unwrap_or(0)
            };
            let emit_slice = tail.get(i..=i.saturating_add(last)).unwrap_or_default();
            let est_bytes: usize = emit_slice.iter().map(|r| r.cells.len().saturating_add(2)).sum();
            out.reserve(est_bytes);
            let mut phone_style_id: Option<u16> = None;
            let mut ascii_buf = [0u8; 64];
            for (k, projected) in emit_slice.iter().enumerate() {
                let skip = if k == 0 { common.min(projected.cells.len()) } else { 0 };
                let prev_wrapped = k > 0
                    && tail.get(i.saturating_add(k).saturating_sub(1)).is_some_and(|r| r.wrapped);
                if k > 0 {
                    // A soft wrap is the phone's own autowrap (a wrapped row
                    // is full, or one short of a wide glyph that follows).
                    if !prev_wrapped {
                        // A line feed that scrolls fills the new row with the
                        // current background (BCE): the default one, as the
                        // host's own empty rows have.
                        if let Some(style) = self.phone_style.filter(|s| s.bg != Color::Default) {
                            self.phone_style = Some(plain_keeping_link(&mut out, style));
                            phone_style_id = None;
                        }
                        out.extend_from_slice(b"\r\n");
                    }
                    abs = abs.saturating_add(1);
                    col = 0;
                }
                let cells = projected.cells.get(skip..).unwrap_or_default();
                let mut ci = 0usize;
                while let Some(&cell) = cells.get(ci) {
                    if phone_style_id != Some(cell.style) {
                        let style = term.styles.get(cell.style);
                        if self.phone_style != Some(style) {
                            write_style(term, &mut out, self.phone_style, style);
                            self.phone_style = Some(style);
                        }
                        phone_style_id = Some(cell.style);
                    }
                    if cell.ch < 0x80 {
                        let sid = cell.style;
                        let mut n = 0usize;
                        while n < ascii_buf.len()
                            && let Some(&c) = cells.get(ci)
                            && c.style == sid
                            && c.ch < 0x80
                        {
                            let [b, ..] = c.ch.to_le_bytes();
                            if let Some(slot) = ascii_buf.get_mut(n) {
                                *slot = if b == 0 { b' ' } else { b };
                            }
                            n = n.saturating_add(1);
                            ci = ci.saturating_add(1);
                        }
                        if let Some(run) = ascii_buf.get(..n) {
                            out.extend_from_slice(run);
                        }
                        col = col.saturating_add(n);
                    } else {
                        term.write_cell(cell, &mut out);
                        col = col.saturating_add(cell.width());
                        ci = ci.saturating_add(1);
                    }
                }
                if prev_wrapped {
                    let entered = projected.cells.first().map(|c| term.styles.get(c.style));
                    if let Some(style) = self.phone_style
                        && end_after_autowrap(projected, entered, self.cols)
                    {
                        self.phone_style = Some(plain_keeping_link(&mut out, style));
                        phone_style_id = None;
                        out.extend_from_slice(b"\x1b[K");
                    }
                }
            }
            // A soft wrap left pending lands on the next row when written.
            self.phone_cursor = (abs, col);
        }
        self.settled_end = new_settled_end;
        self.settled_host = base.saturating_add(u64::try_from(first).unwrap_or(u64::MAX));
        for old_row in self.shown.drain(..) {
            self.scratch.recycle_row(old_row);
        }
        let mut tail_iter = tail.into_iter();
        for settled in tail_iter.by_ref().take(settled_rows) {
            self.scratch.recycle_row(settled);
        }
        self.shown.extend(tail_iter);
        // 4. The cursor.
        let visible_row = cursor
            .map(|(row, col)| {
                (self.settled_end.saturating_add(u64::try_from(row).unwrap_or(u64::MAX)), col)
            })
            .filter(|(row, _)| *row >= self.top());
        let want_visible = term.cursor_visible && visible_row.is_some();
        if let Some((row, col)) = visible_row {
            let shown_end = self.shown_end();
            let col = col.min(self.cols.saturating_sub(1));
            let (at_row, at_col) = self.phone_cursor;
            let row_width = row
                .checked_sub(self.settled_end)
                .and_then(|i| usize::try_from(i).ok())
                .and_then(|i| self.shown.get(i))
                .map_or(0, ProjectedRow::width);
            if at_row == row
                && col > at_col
                && at_col >= row_width
                && col.saturating_sub(at_col) <= 8
                && self
                    .phone_style
                    .is_some_and(|style| style.is_invisible_when_blank() && style.link == 0)
            {
                // Past the row's end, as the host's own echo of a space does.
                // (Not in a link: a space written in one is a linked cell,
                // and the host's blanks there are not.)
                out.extend(std::iter::repeat_n(b' ', col.saturating_sub(at_col)));
                self.phone_cursor = (row, col);
            } else if at_row == row && at_col == col.saturating_add(1) && at_col < self.cols {
                // One cell back (onto a blank just written past the line's
                // end, the cursor's own): a backspace, not a CUP.
                out.push(0x08);
                self.phone_cursor = (row, col);
            } else if self.phone_cursor != (row, col) {
                self.move_to(&mut out, row, col, shown_end);
            }
        }
        if want_visible != self.phone_cursor_visible {
            out.extend_from_slice(if want_visible { b"\x1b[?25h" } else { b"\x1b[?25l" });
            self.phone_cursor_visible = want_visible;
        }
        // The program's own style again, for anything the phone draws itself.
        let out_len = u64::try_from(out.len()).unwrap_or(u64::MAX);
        if reset {
            self.bytes_out = self.bytes_out.saturating_add(out_len);
            return Some(Paint::Reset(out));
        }
        if out.is_empty() {
            return None;
        }
        self.bytes_out = self.bytes_out.saturating_add(out_len);
        Some(Paint::Update(out))
    }

    /// Moves the phone's cursor to absolute row `row`, column `col`, given
    /// the rows its terminal holds (`end`). A row past the end is reached
    /// with line feeds, which scroll the phone's terminal as the host's would.
    fn move_to(&mut self, out: &mut Vec<u8>, row: u64, col: usize, end: u64) {
        let col = col.min(self.cols.saturating_sub(1));
        if self.phone_cursor == (row, col) && col < self.cols {
            return;
        }
        let top = end.saturating_sub(u64::try_from(self.rows).unwrap_or(u64::MAX));
        let last = end.max(1).saturating_sub(1);
        if row <= last.max(top) && row >= top {
            let screen_row = row.saturating_sub(top);
            out.extend_from_slice(b"\x1b[");
            push_u64_dec(out, screen_row.saturating_add(1));
            out.push(b';');
            push_u64_dec(out, u64::try_from(col.saturating_add(1)).unwrap_or(u64::MAX));
            out.push(b'H');
        } else {
            // Below the rows written so far: to the last one, then down.
            let from = if end == 0 { 0 } else { last };
            let screen_row = from.saturating_sub(top);
            out.extend_from_slice(b"\x1b[");
            push_u64_dec(out, screen_row.saturating_add(1));
            out.extend_from_slice(b";1H");
            if let Some(style) = self.phone_style.filter(|s| s.bg != Color::Default) {
                // Rows a line feed scrolls in take the current background.
                self.phone_style = Some(plain_keeping_link(out, style));
            }
            for _ in from..row {
                out.push(b'\n');
            }
            if col > 0 {
                out.extend_from_slice(b"\x1b[");
                push_u64_dec(out, u64::try_from(col.saturating_add(1)).unwrap_or(u64::MAX));
                out.push(b'G');
            } else {
                out.push(b'\r');
            }
        }
        self.phone_cursor = (row, col);
    }
}

/// Whether the rest of `row` must be erased in the default style once its
/// cells are written: the last row of a line, not full, entered by the
/// phone's autowrap in `entered` (its first glyph's style) with a
/// background. An autowrap that scrolls fills the new row with that
/// background (BCE), where the host has none past the line's end.
fn end_after_autowrap(row: &ProjectedRow, entered: Option<Style>, cols: usize) -> bool {
    !row.wrapped && row.width() < cols && entered.is_some_and(|s| s.bg != Color::Default)
}

/// Writes the default SGR, keeping the open link (an SGR reset does not
/// close one); the style the phone's terminal then has.
fn plain_keeping_link(out: &mut Vec<u8>, style: Style) -> Style {
    let plain = Style { link: style.link, ..Style::default() };
    plain.write_sgr(out);
    plain
}

pub(crate) fn write_style(
    term: &Terminal,
    out: &mut Vec<u8>,
    previous: Option<Style>,
    style: Style,
) {
    if previous.map(|p| p.link) != Some(style.link) {
        if style.link == 0 {
            out.extend_from_slice(b"\x1b]8;;\x1b\\");
        } else {
            out.extend_from_slice(b"\x1b]8;");
            out.extend_from_slice(term.links.get(style.link).as_bytes());
            out.extend_from_slice(b"\x1b\\");
        }
    }
    let without_link = Style { link: 0, ..style };
    if previous.map(|p| Style { link: 0, ..p }) != Some(without_link) {
        without_link.write_sgr(out);
    }
}

#[path = "project_compact.rs"]
mod compact;

#[path = "project_wrap.rs"]
mod wrap;

#[cfg(test)]
#[path = "project_tests.rs"]
mod tests;
