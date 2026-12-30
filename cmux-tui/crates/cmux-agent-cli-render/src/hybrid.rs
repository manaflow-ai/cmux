//! Hybrid: draw the transcript from records, and send only the cells that drawing gets wrong.
//!
//! The records draw most of an agent CLI's screen ([`crate::claude::render`]), but not what
//! only the CLI's screen holds: its permission dialog, the spinner's verb, time and tokens, the
//! finished-turn line, the draft being typed, and whatever the transcript has not caught up
//! with yet. The Mac has both the real screen (the PTY through the terminal) and what the phone
//! draws from the same records, so it can send just the difference. An [`Overlay`] is the
//! phone's set of cells shown over the drawn screen; a [`Delta`] changes it, per row: spans of
//! cells to show as the real ones, and spans whose override goes because the records now draw
//! them right. Each delta names the record seq it was computed against.

use crate::wire::{Reader, put, put_shift, put_style, put_text};
use crate::{Cell, Color, Grid, INVERSE, Style};

// The v1 empty cell marker is the v2 run marker.
const EMPTY: u8 = 2;

/// One change to an [`Overlay`] row.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Span {
    /// Show these cells, all of one style, from `col` on, over what the records draw.
    Set { row: u16, col: u16, cells: Vec<Cell> },
    /// Drop the overrides on `len` cells from `col` on: the records draw them right.
    Clear { row: u16, col: u16, len: u16 },
}

/// One frame of changes, computed against the records up to `seq`, `at_ms` into the session.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Delta {
    pub seq: u64,
    pub at_ms: u64,
    /// Rows the shown screen scrolls up before the spans apply (down when negative), the way
    /// the terminal scrolled: a CLI that prints a line moves every row, and a plain cell diff
    /// would resend them all.
    pub shift: i16,
    pub spans: Vec<Span>,
}

/// The cells shown over the drawn screen. The Mac keeps the same overlay the phone has, so it
/// knows what the phone shows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Overlay {
    cols: u16,
    rows: u16,
    cells: Vec<Vec<Option<Cell>>>,
}

#[derive(Clone, Copy)]
enum CellChange {
    Keep,
    Clear,
    Set,
    SetRightHalf,
}

fn cell_at(grid: &Grid, y: usize, x: usize) -> Option<&Cell> {
    grid.cells.get(y).and_then(|row| row.get(x))
}

impl Overlay {
    pub fn new(cols: u16, rows: u16) -> Overlay {
        Overlay { cols, rows, cells: vec![vec![None; usize::from(cols)]; usize::from(rows)] }
    }

    /// How many cells the overlay overrides.
    pub fn overrides(&self) -> usize {
        self.cells.iter().flatten().filter(|cell| cell.is_some()).count()
    }

    /// What the phone shows: each override, else the drawn cell.
    pub fn compose(&self, drawn: &Grid) -> Grid {
        let blank = Cell::default();
        let cells = self
            .cells
            .iter()
            .enumerate()
            .map(|(y, row)| {
                row.iter()
                    .enumerate()
                    .map(|(x, over)| {
                        over.as_ref().or_else(|| cell_at(drawn, y, x)).unwrap_or(&blank).clone()
                    })
                    .collect()
            })
            .collect();
        Grid { cols: self.cols, rows: self.rows, cells }
    }

    /// The spans that make the shown screen look like `real`: a cell that already looks right
    /// stays as it is, one the records draw right loses its override, and any other is set to
    /// the real cell.
    pub fn diff(&self, drawn: &Grid, real: &Grid) -> Vec<Span> {
        let mut spans = Vec::new();
        let mut changes = Vec::with_capacity(usize::from(self.cols));
        for (y, row) in self.cells.iter().enumerate() {
            let Ok(row_no) = u16::try_from(y) else { break };
            changes.clear();
            for (x, over) in row.iter().enumerate() {
                let want = cell_at(real, y, x).unwrap_or(&BLANK);
                let under = cell_at(drawn, y, x).unwrap_or(&BLANK);
                let shown = over.as_ref().unwrap_or(under);
                let change = if shown.looks_same(want) {
                    CellChange::Keep
                } else if under.looks_same(want) {
                    CellChange::Clear
                } else {
                    CellChange::Set
                };
                changes.push(change);
            }
            row_spans(|x| cell_at(real, y, x), row_no, &mut changes, &mut spans);
        }
        spans
    }

    /// Keyframe delta of this overlay over a blank drawn screen (shift is always 0, since
    /// scrolling a blank overlay over a blank screen is a no-op).
    pub(crate) fn keyframe_delta_over_blank(&self, seq: u64, at_ms: u64) -> Delta {
        let mut spans = Vec::new();
        let mut changes = Vec::with_capacity(usize::from(self.cols));
        for (y, row) in self.cells.iter().enumerate() {
            let Ok(row_no) = u16::try_from(y) else { break };
            changes.clear();
            let mut any_change = false;
            for over in row {
                let want = over.as_ref().unwrap_or(&BLANK);
                if BLANK.looks_same(want) {
                    changes.push(CellChange::Keep);
                } else {
                    changes.push(CellChange::Set);
                    any_change = true;
                }
            }
            if any_change {
                row_spans(
                    |x| row.get(x).map(|slot| slot.as_ref().unwrap_or(&BLANK)),
                    row_no,
                    &mut changes,
                    &mut spans,
                );
            }
        }
        Delta { seq, at_ms, shift: 0, spans }
    }

    /// Scroll the shown screen up by `by` rows (down when negative), blank rows coming in. A
    /// moved cell that the records draw the same at its new place needs no override.
    pub fn scroll(&mut self, drawn: &Grid, by: i16) {
        if by == 0 {
            return;
        }
        let shown = self.compose(drawn);
        let rows = usize::from(self.rows);
        let n = usize::from(by.unsigned_abs());
        let blank = Cell::default();
        for (y, row) in self.cells.iter_mut().enumerate() {
            let from = if by > 0 {
                y.checked_add(n).filter(|from| *from < rows)
            } else {
                y.checked_sub(n)
            };
            for (x, slot) in row.iter_mut().enumerate() {
                let moved = from.and_then(|from| cell_at(&shown, from, x)).unwrap_or(&blank);
                let under = cell_at(drawn, y, x).unwrap_or(&blank);
                *slot = (!moved.looks_same(under)).then(|| moved.clone());
            }
        }
    }

    /// The smallest delta that makes the shown screen look like `real`: the plain diff, or a
    /// scroll and the diff after it, whichever takes fewer bytes.
    pub fn delta(&self, drawn: &Grid, real: &Grid, seq: u64, at_ms: u64) -> Delta {
        let mut best = Delta { seq, at_ms, shift: 0, spans: self.diff(drawn, real) };
        let mut best_len = best.encode().len();
        if best.spans.is_empty() {
            return best;
        }
        let rows = i16::try_from(self.rows).unwrap_or(i16::MAX);
        for by in ((rows / 4).wrapping_neg()..rows).filter(|by| *by != 0) {
            let mut moved = self.clone();
            moved.scroll(drawn, by);
            let candidate = Delta { seq, at_ms, shift: by, spans: moved.diff(drawn, real) };
            let len = candidate.encode().len();
            if len < best_len {
                (best, best_len) = (candidate, len);
            }
        }
        best
    }

    /// [`Overlay::scroll`] over a blank drawn screen. An override there never looks blank (a
    /// diff over blank sets only cells that do not), so the rows just move: no compose, no
    /// clone of a cell.
    pub fn scroll_over_blank(&mut self, by: i16) {
        let rows = self.cells.len();
        let n = usize::from(by.unsigned_abs()).min(rows);
        if n == 0 {
            return;
        }
        let incoming = if by > 0 {
            self.cells.rotate_left(n);
            rows.saturating_sub(n)..rows
        } else {
            self.cells.rotate_right(n);
            0..n
        };
        for row in self.cells.get_mut(incoming).into_iter().flatten() {
            row.fill(None);
        }
    }

    /// [`Overlay::apply_delta`] over a blank drawn screen.
    pub fn apply_delta_over_blank(&mut self, delta: &Delta) {
        self.scroll_over_blank(delta.shift);
        self.apply(&delta.spans);
    }

    /// Each row's [`row_hash`] as shown over a blank drawn screen, into `out`.
    pub fn row_hashes_over_blank(&self, out: &mut Vec<u64>) {
        let blank = Cell::default();
        out.clear();
        out.extend(
            self.cells
                .iter()
                .map(|row| row_hash(row.iter().map(|over| over.as_ref().unwrap_or(&blank)))),
        );
    }

    /// [`Overlay::delta`] over a blank drawn screen, from the rows that changed. `shown` are the
    /// overlay's row hashes, `real` `real`'s ([`row_hash`]); a row whose hash matches after a
    /// shift is not diffed. Shifts are ranked by how many rows they line up, and only the best
    /// `SHIFT_TRIES` are diffed and encoded, against no shift; the smallest wins, as in
    /// [`Overlay::delta`]. `None`: the screen already shows `real`.
    pub fn delta_over_blank(
        &self,
        real: &Grid,
        shown: &[u64],
        real_hashes: &[u64],
        seq: u64,
        at_ms: u64,
        scratch: &mut Vec<u8>,
    ) -> Option<Delta> {
        self.delta_over_blank_encoded(real, shown, real_hashes, seq, at_ms, scratch)
            .map(|(delta, _)| delta)
    }

    /// Like [`Overlay::delta_over_blank`], also returning the winning delta's encoded bytes so
    /// [`crate::stream::HybridStream::update`] does not encode it a second time.
    pub(crate) fn delta_over_blank_encoded(
        &self,
        real: &Grid,
        shown: &[u64],
        real_hashes: &[u64],
        seq: u64,
        at_ms: u64,
        scratch: &mut Vec<u8>,
    ) -> Option<(Delta, Vec<u8>)> {
        if shown == real_hashes {
            return None;
        }
        let rows = shown.len();
        let blank_row = blank_row_hash(self.cols);
        let from = |by: i16, y: usize| -> Option<usize> {
            let n = usize::from(by.unsigned_abs());
            if by >= 0 { y.checked_add(n).filter(|from| *from < rows) } else { y.checked_sub(n) }
        };
        let shifted = |by: i16, y: usize| from(by, y).and_then(|y| shown.get(y)).copied();
        let lined_up = |by: i16| -> usize {
            let n = usize::from(by.unsigned_abs());
            let mut matched = 0usize;
            if by >= 0 {
                let overlap = rows.saturating_sub(n).min(real_hashes.len());
                let src = shown.get(n..n.saturating_add(overlap)).unwrap_or_default();
                let dst = real_hashes.get(..overlap).unwrap_or_default();
                for (&a, &b) in src.iter().zip(dst.iter()) {
                    matched = matched.saturating_add(usize::from(a == b));
                }
                for &want in real_hashes.get(overlap..).unwrap_or_default() {
                    matched = matched.saturating_add(usize::from(want == blank_row));
                }
            } else {
                let head = n.min(real_hashes.len());
                for &want in real_hashes.get(..head).unwrap_or_default() {
                    matched = matched.saturating_add(usize::from(want == blank_row));
                }
                let rem = real_hashes.len().saturating_sub(head);
                let overlap = rem.min(rows);
                let src = shown.get(..overlap).unwrap_or_default();
                let dst = real_hashes.get(head..head.saturating_add(overlap)).unwrap_or_default();
                for (&a, &b) in src.iter().zip(dst.iter()) {
                    matched = matched.saturating_add(usize::from(a == b));
                }
                for &want in real_hashes.get(head.saturating_add(overlap)..).unwrap_or_default() {
                    matched = matched.saturating_add(usize::from(want == blank_row));
                }
            }
            matched
        };
        let base_score = lined_up(0);
        let mut tries = [(0i16, base_score); SHIFT_TRIES + 1];
        let limit = i16::try_from(self.rows).unwrap_or(i16::MAX);
        for by in ((limit / 4).wrapping_neg()..limit).filter(|by| *by != 0) {
            let score = lined_up(by);
            // Kept best first; a later shift needs strictly more rows to displace one.
            let Some((_, kept)) = tries.split_first_mut() else { continue };
            let Some(at) = kept.iter().position(|(_, best)| score > *best) else { continue };
            if let Some(tail) = kept.get_mut(at..) {
                tail.rotate_right(1);
                if let Some(slot) = tail.first_mut() {
                    *slot = (by, score);
                }
            }
        }
        let mut best: Option<(Delta, Vec<u8>)> = None;
        let mut changes = Vec::with_capacity(usize::from(self.cols));
        for (by, score) in tries {
            if best.is_some() && score <= base_score {
                continue;
            }
            let mut spans = Vec::new();
            for (y, want) in real_hashes.iter().enumerate() {
                if shifted(by, y).unwrap_or(blank_row) == *want {
                    continue;
                }
                let source = from(by, y).and_then(|y| self.cells.get(y));
                self.diff_row_over_blank(y, source, real, &mut changes, &mut spans);
            }
            let candidate = Delta { seq, at_ms, shift: by, spans };
            scratch.clear();
            candidate.encode_into(scratch);
            if best.as_ref().is_none_or(|(_, bytes)| scratch.len() < bytes.len()) {
                let mut encoded = Vec::with_capacity(scratch.len());
                encoded.extend_from_slice(scratch);
                best = Some((candidate, encoded));
            }
        }
        best
    }

    /// [`Overlay::diff`]'s spans for row `y`, its overrides `source` (a shifted row, `None`
    /// for a row scrolled in blank), over a blank drawn screen.
    fn diff_row_over_blank(
        &self,
        y: usize,
        source: Option<&Vec<Option<Cell>>>,
        real: &Grid,
        changes: &mut Vec<CellChange>,
        spans: &mut Vec<Span>,
    ) {
        let Ok(row_no) = u16::try_from(y) else { return };
        let real_row = real.cells.get(y).map(Vec::as_slice).unwrap_or_default();
        let src_row = source.map(Vec::as_slice).unwrap_or_default();
        changes.clear();
        for x in 0..usize::from(self.cols) {
            let want = real_row.get(x).unwrap_or(&BLANK);
            let shown = src_row.get(x).and_then(Option::as_ref).unwrap_or(&BLANK);
            let change = if shown.looks_same(want) {
                CellChange::Keep
            } else if BLANK.looks_same(want) {
                CellChange::Clear
            } else {
                CellChange::Set
            };
            changes.push(change);
        }
        row_spans(|x| real_row.get(x), row_no, changes, spans);
    }

    /// Apply a delta: its scroll, then its spans.
    pub fn apply_delta(&mut self, delta: &Delta, drawn: &Grid) {
        self.scroll(drawn, delta.shift);
        self.apply(&delta.spans);
    }

    /// Apply spans.
    pub fn apply(&mut self, spans: &[Span]) {
        for span in spans {
            match span {
                Span::Set { row, col, cells } => {
                    if let Some(slots) = self.cells.get_mut(usize::from(*row)) {
                        for (slot, cell) in slots.iter_mut().skip(usize::from(*col)).zip(cells) {
                            *slot = Some(cell.clone());
                        }
                    }
                }
                Span::Clear { row, col, len } => {
                    if let Some(slots) = self.cells.get_mut(usize::from(*row)) {
                        for slot in slots.iter_mut().skip(usize::from(*col)).take(usize::from(*len))
                        {
                            *slot = None;
                        }
                    }
                }
            }
        }
    }
}

/// One row's spans from its per-cell `changes` against `cell_fn`: a wide glyph's right half
/// that changes goes as its own set, ahead of the glyph's, and runs of one style are one span.
fn row_spans<'a>(
    cell_fn: impl Fn(usize) -> Option<&'a Cell>,
    row_no: u16,
    changes: &mut [CellChange],
    spans: &mut Vec<Span>,
) {
    // A glyph that is not one ASCII character and the empty cell right of it (the right
    // half of a wide glyph): a blank written or erased over the right half erases the
    // glyph in the viewer's terminal (a right half that looks blank, as one with only a
    // foreground does, would otherwise go as a clear). So a right half that changes goes
    // as a set, and its glyph is set with it. A glyph set over a right half that already
    // looks right needs nothing more.
    // The right half of a wide glyph has the glyph's style when the daemon's grid gives
    // it, so the two go in one span. A right half of another style (a blank right of a
    // narrow glyph, or a wide glyph's spacer the grid left plain) goes as its own span
    // before the glyph's, so the glyph is written over it and stays.
    for x in 0..changes.len().saturating_sub(1) {
        let (Some(glyph), Some(right)) = (cell_fn(x), cell_fn(x.saturating_add(1))) else {
            break;
        };
        let paired = right.text.is_empty()
            && !glyph.text.is_empty()
            && !matches!(glyph.text.as_bytes(), [b] if (0x20..=0x7e).contains(b));
        if paired
            && let [this, next, ..] = changes.get_mut(x..).unwrap_or_default()
            && !matches!(next, CellChange::Keep)
        {
            *this = CellChange::Set;
            *next = CellChange::SetRightHalf;
        }
    }
    let mut open: Option<Span> = None;
    for (x, &change) in changes.iter().enumerate() {
        let Ok(col) = u16::try_from(x) else { break };
        if matches!(change, CellChange::SetRightHalf)
            && let Some(Span::Set { cells, .. }) = &mut open
        {
            let cell = cell_fn(x).unwrap_or(&BLANK);
            if cells.first().is_some_and(|first| first.style != cell.style) {
                let glyph: Vec<Cell> = cells.pop().into_iter().collect();
                if cells.is_empty() {
                    // The glyph was the span's only cell: nothing is left of it to send.
                    open = None;
                } else {
                    spans.extend(open.take());
                }
                spans.push(Span::Set { row: row_no, col, cells: vec![cell.clone()] });
                // The glyph's span ends here: it starts left of this cell, so the next cell
                // cannot join it.
                spans.push(Span::Set { row: row_no, col: col.saturating_sub(1), cells: glyph });
                continue;
            }
        }
        match (change, &mut open) {
            (CellChange::Clear, Some(Span::Clear { len, .. })) => *len = len.saturating_add(1),
            (CellChange::Set | CellChange::SetRightHalf, Some(Span::Set { cells, .. }))
                if cells
                    .first()
                    .is_some_and(|first| first.style == cell_fn(x).unwrap_or(&BLANK).style) =>
            {
                cells.push(cell_fn(x).unwrap_or(&BLANK).clone());
            }
            (change, open) => {
                spans.extend(open.take());
                *open = match change {
                    CellChange::Keep => None,
                    CellChange::Clear => Some(Span::Clear { row: row_no, col, len: 1 }),
                    CellChange::Set | CellChange::SetRightHalf => Some(Span::Set {
                        row: row_no,
                        col,
                        cells: vec![cell_fn(x).unwrap_or(&BLANK).clone()],
                    }),
                };
            }
        }
    }
    spans.extend(open);
}

/// How many shifts besides none [`Overlay::delta_over_blank`] diffs and encodes.
const SHIFT_TRIES: usize = 2;

static BLANK: Cell = Cell { text: String::new(), style: Style::PLAIN };

#[inline]
fn pack_color(color: Color) -> u32 {
    match color {
        Color::Default => 0,
        Color::Palette(i) => (1 << 24) | u32::from(i),
        Color::Rgb(r, g, b) => {
            (2 << 24) | (u32::from(r) << 16) | (u32::from(g) << 8) | u32::from(b)
        }
    }
}

#[inline]
fn fx_mix(h: u64, v: u64) -> u64 {
    (h.rotate_left(5) ^ v).wrapping_mul(0x517c_c1b7_2722_0a95)
}

/// A row's hash, equal for rows whose cells [`Cell::looks_same`]: a cell that draws no glyph
/// hashes as one blank, its foreground only under inverse.
pub fn row_hash<'a>(cells: impl Iterator<Item = &'a Cell>) -> u64 {
    let mut h = 0x9e37_79b9_7f4a_7c15u64;
    for cell in cells {
        let style = cell.style;
        let bg = pack_color(style.bg);
        let attrs = u64::from(style.attrs);
        if cell.is_blank() {
            let fg = if style.attrs & INVERSE != 0 { pack_color(style.fg) } else { 0 };
            h = fx_mix(h, (u64::from(fg) << 32) | u64::from(bg));
            h = fx_mix(h, attrs);
        } else {
            let fg = pack_color(style.fg);
            h = fx_mix(h, (u64::from(fg) << 32) | u64::from(bg));
            let bytes = cell.text.as_bytes();
            match bytes {
                [b] => {
                    h = fx_mix(h, (1u64 << 63) | (attrs << 8) | u64::from(*b));
                }
                _ => {
                    h = fx_mix(h, (1u64 << 62) | (attrs << 16) | (bytes.len() as u64));
                    let mut chunks = bytes.chunks_exact(8);
                    for chunk in &mut chunks {
                        let word = u64::from_le_bytes([
                            chunk.first().copied().unwrap_or(0),
                            chunk.get(1).copied().unwrap_or(0),
                            chunk.get(2).copied().unwrap_or(0),
                            chunk.get(3).copied().unwrap_or(0),
                            chunk.get(4).copied().unwrap_or(0),
                            chunk.get(5).copied().unwrap_or(0),
                            chunk.get(6).copied().unwrap_or(0),
                            chunk.get(7).copied().unwrap_or(0),
                        ]);
                        h = fx_mix(h, word);
                    }
                    let rem = chunks.remainder();
                    if !rem.is_empty() {
                        let mut tail = 0u64;
                        for (idx, &b) in rem.iter().enumerate() {
                            tail |= u64::from(b) << idx.saturating_mul(8);
                        }
                        h = fx_mix(h, tail);
                    }
                }
            }
        }
    }
    // SplitMix64 final avalanche.
    h ^= h >> 30;
    h = h.wrapping_mul(0xbf58_476d_1ce4_e5b9);
    h ^= h >> 27;
    h = h.wrapping_mul(0x94d0_49bb_1331_11eb);
    h ^ (h >> 31)
}

/// Hash of a row of `cols` completely blank plain cells (identical to `row_hash` over `cols`
/// copies of `&BLANK`, without per-cell style/text checks).
#[inline]
pub(crate) fn blank_row_hash(cols: u16) -> u64 {
    let mut h = 0x9e37_79b9_7f4a_7c15u64;
    for _ in 0..cols {
        h = fx_mix(h, 0);
        h = fx_mix(h, 0);
    }
    h ^= h >> 30;
    h = h.wrapping_mul(0xbf58_476d_1ce4_e5b9);
    h ^= h >> 27;
    h = h.wrapping_mul(0x94d0_49bb_1331_11eb);
    h ^ (h >> 31)
}

/// [`row_hash`] of each of `grid`'s rows, `cols` cells each (a missing cell is blank), into `out`.
pub fn grid_row_hashes(grid: &Grid, cols: u16, rows: u16, out: &mut Vec<u64>) {
    out.clear();
    let cols_usize = usize::from(cols);
    let rows_usize = usize::from(rows);
    out.reserve(rows_usize);
    let blank_hash = blank_row_hash(cols);
    for y in 0..rows_usize {
        if let Some(row) = grid.cells.get(y) {
            if row.len() >= cols_usize {
                out.push(row_hash(row.get(..cols_usize).unwrap_or_default().iter()));
            } else {
                let pad = cols_usize.saturating_sub(row.len());
                out.push(row_hash(row.iter().chain(std::iter::repeat_n(&BLANK, pad))));
            }
        } else {
            out.push(blank_hash);
        }
    }
}

impl Delta {
    /// The delta on the wire: varints for numbers, a span's style once, then its cells' text.
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::new();
        self.encode_into(&mut out);
        out
    }

    /// [`Delta::encode`], appended to `out`.
    pub fn encode_into(&self, out: &mut Vec<u8>) {
        put(out, self.seq);
        put(out, self.at_ms);
        put_shift(out, self.shift);
        put(out, self.spans.len() as u64);
        for span in &self.spans {
            match span {
                Span::Set { row, col, cells } => {
                    put(out, u64::from(*row));
                    put(out, u64::from(*col));
                    put(out, ((cells.len() as u64) << 1) | 1);
                    let style = cells.first().map(|cell| cell.style).unwrap_or_default();
                    put_style(out, style);
                    for cell in cells {
                        put_text(out, &cell.text, EMPTY);
                    }
                }
                Span::Clear { row, col, len } => {
                    put(out, u64::from(*row));
                    put(out, u64::from(*col));
                    put(out, u64::from(*len) << 1);
                }
            }
        }
    }

    /// A delta [`Delta::encode`] wrote, or `None` when the bytes aren't one.
    pub fn decode(bytes: &[u8]) -> Option<Delta> {
        let mut r = Reader::new(bytes);
        let seq = r.varint()?;
        let at_ms = r.varint()?;
        let shift = r.shift()?;
        let count = r.varint()?;
        let mut spans = Vec::with_capacity(usize::try_from(count).unwrap_or(0).min(1024));
        for _ in 0..count {
            let row = r.u16()?;
            let col = r.u16()?;
            let len = r.varint()?;
            let n = u16::try_from(len >> 1).ok()?;
            if len & 1 == 0 {
                spans.push(Span::Clear { row, col, len: n });
                continue;
            }
            let style = r.style()?;
            let cells = (0..n)
                .map(|_| Some(Cell { text: r.text(EMPTY)?, style }))
                .collect::<Option<_>>()?;
            spans.push(Span::Set { row, col, cells });
        }
        r.is_at_end().then_some(Delta { seq, at_ms, shift, spans })
    }
}

#[cfg(test)]
#[path = "hybrid_tests.rs"]
mod tests;
