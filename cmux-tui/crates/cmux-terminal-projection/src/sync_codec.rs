//! Binary diff encoder/decoder for [`ScreenState`].

use std::collections::HashMap;

use crate::style::Color;
use crate::terminal::{NARROW, SPACER_HEAD, WIDE, WIDE_TAIL};

use super::{
    MAX_CELLS, ScreenState, SyncCell, SyncError, SyncStyle, VERSION, VERSION_V2, usize_to_u64,
};

const FLAG_FROM_BLANK: u8 = 1;
const FLAG_CURSOR_VISIBLE: u8 = 1 << 1;
const FLAG_ALTERNATE: u8 = 1 << 2;
// Version 3: which header fields follow.
/// A zigzag varint: the cursor column minus the base's.
const FLAG_CURSOR_X: u8 = 1 << 3;
/// A zigzag varint: the cursor row minus the base's.
const FLAG_CURSOR_Y: u8 = 1 << 4;
/// The cursor shape byte and the modes varint.
const FLAG_SHAPE_MODES: u8 = 1 << 5;
/// The style table.
const FLAG_STYLES: u8 = 1 << 6;
/// The move runs.
const FLAG_MOVES: u8 = 1 << 7;

// Cell stream tokens. A byte >= 0x20 starts a UTF-8 char: a narrow cell of
// that one char.
/// A narrow cell, empty.
const T_EMPTY: u8 = 0x00;
/// A narrow cell: varint length, then its text.
const T_TEXT: u8 = 0x01;
/// The next text token is a wide cell.
const T_WIDE: u8 = 0x02;
/// An empty wide tail.
const T_TAIL: u8 = 0x03;
/// The next text token is a spacer head.
const T_SPACER_HEAD: u8 = 0x04;
/// Varint n: the previous cell n more times.
const T_REPEAT: u8 = 0x05;
/// Varint index into the payload's style table (0 = default).
const T_STYLE: u8 = 0x06;
/// The next text token is a wide tail (one with text).
const T_TAIL_TEXT: u8 = 0x07;

/// A compact payload turning `base` (None: nothing held) into `latest`.
/// A base of another grid is ignored (the payload starts from a blank screen).
pub fn diff(base: Option<&ScreenState>, latest: &ScreenState) -> Vec<u8> {
    let mut out = Vec::new();
    diff_into(base, latest, &mut out);
    out
}

/// [`diff`] into `out` (cleared first), so a sender reuses one buffer. Only the changed spans
/// are written; the base is read in place (a scroll's moved rows are not copied).
pub fn diff_into(base: Option<&ScreenState>, latest: &ScreenState, out: &mut Vec<u8>) {
    out.clear();
    let base = base.filter(|b| b.cols == latest.cols && b.rows == latest.rows);
    let from_blank = base.is_none();
    let cols = usize::from(latest.cols);

    // Changed spans: (row, first col, end col), plus moved rows when diffing from a base.
    let (moves, spans) = match base {
        Some(base_state) => {
            let (moves, dirty_rows) = row_moves_and_dirty(base_state, latest);
            let mut spans = Vec::with_capacity(dirty_rows.len());
            for y in dirty_rows {
                let a_row = base_state.row(y);
                let b_row = latest.row(y);
                let limit = cols.min(a_row.len()).min(b_row.len());
                let a_slice = a_row.get(..limit).unwrap_or_default();
                let b_slice = b_row.get(..limit).unwrap_or_default();
                let mut first = a_slice.iter().zip(b_slice.iter()).position(|(a, b)| a != b);
                if first.is_none() && limit < cols {
                    for x in limit..cols {
                        if a_row.get(x) != b_row.get(x) {
                            first = Some(x);
                            break;
                        }
                    }
                }
                if let Some(f) = first {
                    let mut last = f;
                    if limit == cols {
                        if let Some(rev_pos) = a_slice
                            .get(f..)
                            .unwrap_or_default()
                            .iter()
                            .zip(b_slice.get(f..).unwrap_or_default().iter())
                            .rposition(|(a, b)| a != b)
                        {
                            last = f.saturating_add(rev_pos);
                        }
                    } else {
                        for x in (f..cols).rev() {
                            if a_row.get(x) != b_row.get(x) {
                                last = x;
                                break;
                            }
                        }
                    }
                    spans.push((y, f, last.saturating_add(1)));
                }
            }
            (moves, spans)
        }
        None => {
            let mut spans = Vec::new();
            for y in 0..latest.rows {
                let b_row = latest.row(y);
                let limit = cols.min(b_row.len());
                let slice = b_row.get(..limit).unwrap_or_default();
                if let Some(f) = slice.iter().position(|c| !c.is_default_cell()) {
                    let last = slice
                        .get(f..)
                        .unwrap_or_default()
                        .iter()
                        .rposition(|c| !c.is_default_cell())
                        .map_or(f, |off| f.saturating_add(off));
                    spans.push((y, f, last.saturating_add(1)));
                }
            }
            (Vec::new(), spans)
        }
    };

    // The styles the spans use. Cache the previous non-default style to avoid
    // hashing identical adjacent styles across runs.
    let mut table: Vec<&SyncStyle> = Vec::new();
    let mut index: HashMap<&SyncStyle, u64> = HashMap::new();
    let mut prev_seen: Option<&SyncStyle> = None;
    for &(y, a, b) in &spans {
        for cell in latest.row(y).get(a..b).unwrap_or_default() {
            if cell.style.is_default() || prev_seen == Some(&cell.style) {
                continue;
            }
            if !index.contains_key(&cell.style) {
                table.push(&cell.style);
                index.insert(&cell.style, usize_to_u64(table.len()));
            }
            prev_seen = Some(&cell.style);
        }
    }

    out.reserve(64usize.saturating_add(spans.len().saturating_mul(32)));
    out.push(VERSION);
    let mut flags = 0u8;
    if from_blank {
        flags |= FLAG_FROM_BLANK;
    }
    if latest.cursor_visible {
        flags |= FLAG_CURSOR_VISIBLE;
    }
    if latest.alternate {
        flags |= FLAG_ALTERNATE;
    }
    let (base_cursor, base_shape_modes) = match base {
        Some(b) => (b.cursor, Some((b.cursor_shape, b.modes))),
        None => ((0, 0), None),
    };
    let dx = i64::from(latest.cursor.0).saturating_sub(i64::from(base_cursor.0));
    let dy = i64::from(latest.cursor.1).saturating_sub(i64::from(base_cursor.1));
    let shape_modes = (latest.cursor_shape, latest.modes);
    if dx != 0 {
        flags |= FLAG_CURSOR_X;
    }
    if dy != 0 {
        flags |= FLAG_CURSOR_Y;
    }
    if base_shape_modes != Some(shape_modes) {
        flags |= FLAG_SHAPE_MODES;
    }
    if !table.is_empty() {
        flags |= FLAG_STYLES;
    }
    if !moves.is_empty() {
        flags |= FLAG_MOVES;
    }
    out.push(flags);
    if from_blank {
        put_varint(out, u64::from(latest.cols));
        put_varint(out, u64::from(latest.rows));
    }
    if dx != 0 {
        put_varint(out, zigzag(dx));
    }
    if dy != 0 {
        put_varint(out, zigzag(dy));
    }
    if flags & FLAG_SHAPE_MODES != 0 {
        out.push(latest.cursor_shape);
        put_varint(out, u64::from(latest.modes));
    }
    out.extend_from_slice(&latest.digest().to_le_bytes());
    if !table.is_empty() {
        put_varint(out, usize_to_u64(table.len()));
        for style in &table {
            put_style(out, style);
        }
    }
    // Moves as runs: (rows skipped, first base row, rows).
    if !moves.is_empty() {
        let mut runs: Vec<(u16, u16, u16)> = Vec::new();
        for &(dst, src) in &moves {
            match runs.last_mut() {
                Some((d, s, n)) if d.saturating_add(*n) == dst && s.saturating_add(*n) == src => {
                    *n = n.saturating_add(1);
                }
                _ => runs.push((dst, src, 1)),
            }
        }
        put_varint(out, usize_to_u64(runs.len()));
        let mut next_row = 0u64;
        for &(dst, src, n) in &runs {
            put_varint(out, u64::from(dst).saturating_sub(next_row));
            next_row = u64::from(dst).saturating_add(u64::from(n));
            put_varint(out, u64::from(src));
            put_varint(out, u64::from(n));
        }
    }
    // The spans run to the payload's end.
    let mut next_row = 0u64;
    for &(y, a, b) in &spans {
        put_varint(out, u64::from(y).saturating_sub(next_row));
        next_row = u64::from(y).saturating_add(1);
        put_varint(out, usize_to_u64(a));
        put_varint(out, usize_to_u64(b.saturating_sub(a)));
        let cells = latest.row(y).get(a..b).unwrap_or_default();
        let mut style = 0u64;
        let mut last_style_ref: Option<&SyncStyle> = None;
        let mut i = 0usize;
        while let Some(cell) = cells.get(i) {
            let id = if cell.style.is_default() {
                0
            } else if last_style_ref == Some(&cell.style) {
                style
            } else {
                index.get(&cell.style).copied().unwrap_or(0)
            };
            last_style_ref = if id == 0 { None } else { Some(&cell.style) };
            if id != style {
                out.push(T_STYLE);
                put_varint(out, id);
                style = id;
            }
            let start = out.len();
            put_cell(out, cell);
            let token = out.len().saturating_sub(start);
            let mut same = 1usize;
            while cells.get(i.saturating_add(same)) == Some(cell) {
                same = same.saturating_add(1);
            }
            let more = same.saturating_sub(1);
            if more > 0 {
                let more_u64 = usize_to_u64(more);
                if more.saturating_mul(token) > 1usize.saturating_add(varint_len(more_u64)) {
                    out.push(T_REPEAT);
                    put_varint(out, more_u64);
                } else {
                    for _ in 0..more {
                        put_cell(out, cell);
                    }
                }
            }
            i = i.saturating_add(same);
        }
    }
}

#[inline]
fn is_blank_row(row: &[SyncCell]) -> bool {
    row.iter().all(SyncCell::is_default_cell)
}

#[inline]
fn fx_mix(h: u64, word: u64) -> u64 {
    (h.rotate_left(5) ^ word).wrapping_mul(0x517c_c1b7_2722_0a95)
}

#[inline]
fn color_word(c: Color) -> u64 {
    match c {
        Color::Default => 0,
        Color::Indexed(n) => 1 | (u64::from(n) << 8),
        Color::Rgb(r, g, b) => {
            2 | (u64::from(r) << 8) | (u64::from(g) << 16) | (u64::from(b) << 24)
        }
    }
}

/// Fast word-level FxHash64 for matching identical rows across a screen.
fn hash_row_fx64(row: &[SyncCell]) -> u64 {
    let mut h = 0u64;
    for cell in row {
        let bytes = cell.text.as_bytes();
        let text_word = match bytes {
            [] => 0u64,
            &[b] => 1u64 | (u64::from(b) << 8),
            _ => {
                let mut th = usize_to_u64(bytes.len());
                for &b in bytes {
                    th = fx_mix(th, u64::from(b));
                }
                th
            }
        };
        let style = &cell.style;
        let w1 = text_word
            ^ (u64::from(cell.width) << 16)
            ^ (u64::from(style.flags) << 24)
            ^ (u64::from(style.underline) << 40);
        let w2 = color_word(style.fg) ^ (color_word(style.bg) << 32);
        h = fx_mix(h, w1);
        h = fx_mix(h, w2);
        if style.underline_color != Color::Default || !style.link.is_empty() {
            h = fx_mix(h, color_word(style.underline_color));
            for &b in style.link.as_bytes() {
                h = fx_mix(h, u64::from(b));
            }
        }
    }
    h
}

/// Finds `(latest_row, base_row)` scroll moves AND returns the remaining changed
/// rows whose spans still need to be emitted, in a single pass over the screen.
///
/// Exact tie-breaking matches scanning base rows in ascending `src` order by
/// minimum `|(src - y) - shift|`:
/// - When `shift != 0` and `src = y + shift` matches `row`, `dist == 0` is the
///   unique global minimum — zero hashing needed.
/// - When `shift == 0` (and `base.row(y) != row`), `dist == 0` is impossible,
///   so `y - 1` (preferred on tie) or `y + 1` (when `y - 1` does not match) has
///   `dist == 1`, the unique minimum — zero hashing needed for 1-line scrolls.
/// - Otherwise a flat sorted `(hash, src)` table is built lazily once.
fn row_moves_and_dirty(base: &ScreenState, latest: &ScreenState) -> (Vec<(u16, u16)>, Vec<u16>) {
    let mut moves: Vec<(u16, u16)> = Vec::new();
    let mut dirty: Vec<u16> = Vec::new();
    let mut base_hashes: Option<Vec<(u64, u16)>> = None;
    let mut shift = 0i64;
    let rows = latest.rows;

    for y in 0..rows {
        let row = latest.row(y);
        if base.row(y) == row {
            continue;
        }
        if is_blank_row(row) {
            dirty.push(y);
            continue;
        }

        // Fast path 1: predicted shift gives dist == 0 (unique global minimum).
        if shift != 0
            && let Ok(cand) = u16::try_from(i64::from(y).saturating_add(shift))
            && cand < base.rows
            && base.row(cand) == row
        {
            moves.push((y, cand));
            continue;
        }

        // Fast path 2: when shift == 0, dist == 0 is impossible (since base.row(y) != row).
        // dist == 1 is only possible at y - 1 (smaller src wins tie) or y + 1.
        if shift == 0 {
            if let Some(prev) = y.checked_sub(1)
                && base.row(prev) == row
            {
                shift = -1;
                moves.push((y, prev));
                continue;
            }
            let next = y.saturating_add(1);
            if next < base.rows && base.row(next) == row {
                shift = 1;
                moves.push((y, next));
                continue;
            }
        }

        // Fast path 3: if this is the last row or very few rows remain and we
        // haven't built the hash table yet, check remaining base rows directly
        // with first-cell + last-nonempty quick rejection when only 1-2 misses occur.
        if base_hashes.is_none() && y.saturating_add(1) >= rows {
            let first = row.first();
            let mid = row.get(row.len() >> 1);
            let mut best: Option<(i64, u16)> = None;
            for src in 0..base.rows {
                let candidate = base.row(src);
                if candidate.first() == first
                    && candidate.get(candidate.len() >> 1) == mid
                    && candidate == row
                {
                    let dist = i64::from(src)
                        .saturating_sub(i64::from(y))
                        .saturating_sub(shift)
                        .saturating_abs();
                    if best.is_none_or(|(best_dist, _)| dist < best_dist) {
                        best = Some((dist, src));
                    }
                }
            }
            if let Some((_, src)) = best {
                shift = i64::from(src).saturating_sub(i64::from(y));
                moves.push((y, src));
            } else {
                dirty.push(y);
            }
            continue;
        }

        // General path: lazily build flat sorted `(hash, src)` table once.
        let table = base_hashes.get_or_insert_with(|| {
            let mut tbl: Vec<(u64, u16)> = Vec::with_capacity(usize::from(base.rows));
            for src in 0..base.rows {
                let brow = base.row(src);
                if !is_blank_row(brow) {
                    tbl.push((hash_row_fx64(brow), src));
                }
            }
            // Sorting by `(hash, src)` preserves ascending `src` tie-breaking.
            tbl.sort_unstable();
            tbl
        });
        if table.is_empty() {
            dirty.push(y);
            continue;
        }
        let target = hash_row_fx64(row);
        let start = table.partition_point(|&(h, _)| h < target);
        let mut best: Option<(i64, u16)> = None;
        for &(h, src) in table.get(start..).unwrap_or_default() {
            if h != target {
                break;
            }
            if base.row(src) == row {
                let dist = i64::from(src)
                    .saturating_sub(i64::from(y))
                    .saturating_sub(shift)
                    .saturating_abs();
                if best.is_none_or(|(best_dist, _)| dist < best_dist) {
                    best = Some((dist, src));
                }
            }
        }
        if let Some((_, src)) = best {
            shift = i64::from(src).saturating_sub(i64::from(y));
            moves.push((y, src));
        } else {
            dirty.push(y);
        }
    }
    (moves, dirty)
}

#[inline]
fn put_cell(out: &mut Vec<u8>, cell: &SyncCell) {
    let bytes = cell.text.as_bytes();
    if cell.width == NARROW {
        if let &[b] = bytes
            && (0x20..0x80).contains(&b)
        {
            out.push(b);
            return;
        }
        if bytes.is_empty() {
            out.push(T_EMPTY);
            return;
        }
    }
    match cell.width {
        WIDE => out.push(T_WIDE),
        WIDE_TAIL if bytes.is_empty() => {
            out.push(T_TAIL);
            return;
        }
        WIDE_TAIL => out.push(T_TAIL_TEXT),
        SPACER_HEAD => out.push(T_SPACER_HEAD),
        _ => {}
    }
    let mut chars = cell.text.chars();
    match (chars.next(), chars.next()) {
        (None, _) => out.push(T_EMPTY),
        (Some(c), None) if u32::from(c) >= 0x20 => {
            out.extend_from_slice(bytes);
        }
        _ => {
            out.push(T_TEXT);
            put_varint(out, usize_to_u64(bytes.len()));
            out.extend_from_slice(bytes);
        }
    }
}

#[inline]
fn put_color(out: &mut Vec<u8>, color: Color) {
    match color {
        Color::Default => out.push(0),
        Color::Indexed(n) => {
            out.push(1);
            out.push(n);
        }
        Color::Rgb(r, g, b) => {
            out.push(2);
            out.extend_from_slice(&[r, g, b]);
        }
    }
}

fn put_style(out: &mut Vec<u8>, s: &SyncStyle) {
    let mut mask = 0u8;
    if s.fg != Color::Default {
        mask |= 1;
    }
    if s.bg != Color::Default {
        mask |= 2;
    }
    if s.underline_color != Color::Default {
        mask |= 4;
    }
    if s.flags != 0 {
        mask |= 8;
    }
    if s.underline != 0 {
        mask |= 16;
    }
    if !s.link.is_empty() {
        mask |= 32;
    }
    out.push(mask);
    if mask & 1 != 0 {
        put_color(out, s.fg);
    }
    if mask & 2 != 0 {
        put_color(out, s.bg);
    }
    if mask & 4 != 0 {
        put_color(out, s.underline_color);
    }
    if mask & 8 != 0 {
        put_varint(out, u64::from(s.flags));
    }
    if mask & 16 != 0 {
        out.push(s.underline);
    }
    if mask & 32 != 0 {
        put_varint(out, usize_to_u64(s.link.len()));
        out.extend_from_slice(s.link.as_bytes());
    }
}

/// Applies a payload from [`diff`] to `base` (None: nothing held).
pub fn apply(base: Option<&ScreenState>, payload: &[u8]) -> Result<ScreenState, SyncError> {
    let mut r = Reader::new(payload);
    let version = r.u8()?;
    if version != VERSION && version != VERSION_V2 {
        return Err(SyncError::Version(version));
    }
    let v3 = version == VERSION;
    let flags = r.u8()?;
    let from_blank = flags & FLAG_FROM_BLANK != 0;
    let (cols, rows) = if v3 && !from_blank {
        let base = base.ok_or(SyncError::NoBase)?;
        (base.cols, base.rows)
    } else {
        let cols_v = r.small(u64::from(u16::MAX), "cols")?;
        let rows_v = r.small(u64::from(u16::MAX), "rows")?;
        if cols_v == 0 || rows_v == 0 || cols_v.saturating_mul(rows_v) > MAX_CELLS {
            return Err(SyncError::Malformed("grid"));
        }
        let cols = u16::try_from(cols_v).map_err(|_| SyncError::Malformed("cols"))?;
        let rows = u16::try_from(rows_v).map_err(|_| SyncError::Malformed("rows"))?;
        (cols, rows)
    };
    let base = if from_blank {
        None
    } else {
        let base = base.ok_or(SyncError::NoBase)?;
        if base.cols != cols || base.rows != rows {
            return Err(SyncError::GridMismatch);
        }
        Some(base)
    };
    let mut state = match base {
        Some(b) => b.clone(),
        None => ScreenState::blank(cols, rows),
    };
    if v3 {
        let (bx, by) = base.map_or((0, 0), |b| b.cursor);
        let mut axis = |flag: u8, from: u16| -> Result<u16, SyncError> {
            if flags & flag == 0 {
                return Ok(from);
            }
            let delta = unzigzag(r.varint()?);
            let v = i64::from(from).checked_add(delta).ok_or(SyncError::Malformed("cursor"))?;
            u16::try_from(v).map_err(|_| SyncError::Malformed("cursor"))
        };
        let cx = axis(FLAG_CURSOR_X, bx)?;
        let cy = axis(FLAG_CURSOR_Y, by)?;
        state.cursor = (cx, cy);
        if flags & FLAG_SHAPE_MODES != 0 {
            state.cursor_shape = r.u8()?;
            let modes = r.small(u64::from(u32::MAX), "modes")?;
            state.modes = u32::try_from(modes).map_err(|_| SyncError::Malformed("modes"))?;
        } else if base.is_none() {
            return Err(SyncError::Malformed("modes from blank"));
        }
    } else {
        let cx = r.small(u64::from(u16::MAX), "cursor")?;
        let cy = r.small(u64::from(u16::MAX), "cursor")?;
        state.cursor = (
            u16::try_from(cx).map_err(|_| SyncError::Malformed("cursor"))?,
            u16::try_from(cy).map_err(|_| SyncError::Malformed("cursor"))?,
        );
        state.cursor_shape = r.u8()?;
        let modes = r.small(u64::from(u32::MAX), "modes")?;
        state.modes = u32::try_from(modes).map_err(|_| SyncError::Malformed("modes"))?;
    }
    state.cursor_visible = flags & FLAG_CURSOR_VISIBLE != 0;
    state.alternate = flags & FLAG_ALTERNATE != 0;
    let digest = u32::from_le_bytes(r.array::<4>()?);
    let count = if !v3 || flags & FLAG_STYLES != 0 { r.small(MAX_CELLS, "styles")? } else { 0 };
    let count_usize = usize::try_from(count).map_err(|_| SyncError::Malformed("styles"))?;
    let mut table = Vec::with_capacity(count_usize.saturating_add(1).min(1024));
    table.push(SyncStyle::default());
    for _ in 0..count {
        table.push(r.style()?);
    }
    let moves = if !v3 || flags & FLAG_MOVES != 0 { r.small(u64::from(rows), "moves")? } else { 0 };
    let mut dst = 0u64;
    let width = usize::from(cols);
    for _ in 0..moves {
        dst = dst.saturating_add(r.varint()?);
        if dst >= u64::from(rows) {
            return Err(SyncError::Malformed("move"));
        }
        let src = r.small(u64::from(rows).saturating_sub(1), "move")?;
        let n_rows = r.small(u64::from(rows).saturating_sub(dst.max(src)), "move")?;
        let from = base.ok_or(SyncError::Malformed("move from blank"))?;
        let dst_usize = usize::try_from(dst).map_err(|_| SyncError::Malformed("move"))?;
        let src_usize = usize::try_from(src).map_err(|_| SyncError::Malformed("move"))?;
        let n_usize = usize::try_from(n_rows).map_err(|_| SyncError::Malformed("move"))?;
        let d = dst_usize.checked_mul(width).ok_or(SyncError::Malformed("move"))?;
        let s = src_usize.checked_mul(width).ok_or(SyncError::Malformed("move"))?;
        let n_cells = n_usize.checked_mul(width).ok_or(SyncError::Malformed("move"))?;
        let d_end = d.checked_add(n_cells).ok_or(SyncError::Malformed("move"))?;
        let s_end = s.checked_add(n_cells).ok_or(SyncError::Malformed("move"))?;
        let to = state.cells.get_mut(d..d_end).ok_or(SyncError::Malformed("move"))?;
        let src_slice = from.cells.get(s..s_end).ok_or(SyncError::Malformed("move"))?;
        to.clone_from_slice(src_slice);
        dst = dst.saturating_add(n_rows);
    }
    // Version 2 counts its spans; version 3's run to the payload's end.
    let mut spans = if v3 { u64::MAX } else { r.small(u64::from(rows), "spans")? };
    let mut y = 0u64;
    let cols_u = u64::from(cols);
    let max_style_id = usize_to_u64(table.len().saturating_sub(1));
    while spans > 0 && !(v3 && r.remaining() == 0) {
        spans = spans.saturating_sub(1);
        // The delta counts from the row after the previous span.
        y = y.saturating_add(r.varint()?);
        if y >= u64::from(rows) {
            return Err(SyncError::Malformed("row"));
        }
        let start = r.small(cols_u, "col")?;
        let len = r.small(cols_u.saturating_sub(start), "span")?;
        let row_start_u64 = y.saturating_mul(cols_u).saturating_add(start);
        let row_start = usize::try_from(row_start_u64).map_err(|_| SyncError::Malformed("row"))?;
        let mut style = 0usize;
        let mut done = 0u64;
        let mut prev_idx: Option<usize> = None;
        while done < len {
            let token = r.peek()?;
            match token {
                T_STYLE => {
                    r.u8()?;
                    let id = r.small(max_style_id, "style")?;
                    style = usize::try_from(id).map_err(|_| SyncError::Malformed("style"))?;
                    continue;
                }
                T_REPEAT => {
                    r.u8()?;
                    let n = r.small(len.saturating_sub(done), "repeat")?;
                    let src_idx = prev_idx.ok_or(SyncError::Malformed("repeat"))?;
                    let Some(cell) = state.cells.get(src_idx).cloned() else {
                        return Err(SyncError::Malformed("repeat"));
                    };
                    let done_usize =
                        usize::try_from(done).map_err(|_| SyncError::Malformed("repeat"))?;
                    let n_usize = usize::try_from(n).map_err(|_| SyncError::Malformed("repeat"))?;
                    if n_usize > 0 {
                        let dst_start = row_start.saturating_add(done_usize);
                        let dst_end = dst_start.saturating_add(n_usize);
                        if let Some(slice) = state.cells.get_mut(dst_start..dst_end)
                            && let Some((last, init)) = slice.split_last_mut()
                        {
                            for slot in init {
                                *slot = cell.clone();
                            }
                            *last = cell;
                        }
                    }
                    done = done.saturating_add(n);
                    continue;
                }
                _ => {}
            }
            let (width, text) = r.cell()?;
            let cell =
                SyncCell { text, width, style: table.get(style).cloned().unwrap_or_default() };
            let done_usize = usize::try_from(done).map_err(|_| SyncError::Malformed("span"))?;
            let dst_idx = row_start.saturating_add(done_usize);
            if let Some(slot) = state.cells.get_mut(dst_idx) {
                *slot = cell;
                prev_idx = Some(dst_idx);
            }
            done = done.saturating_add(1);
        }
        y = y.saturating_add(1);
    }
    if r.remaining() != 0 {
        return Err(SyncError::Malformed("trailing bytes"));
    }
    if state.digest() != digest {
        return Err(SyncError::Digest);
    }
    Ok(state)
}

pub(super) struct Reader<'a> {
    buf: &'a [u8],
    pub(super) pos: usize,
}

impl<'a> Reader<'a> {
    #[inline]
    pub(super) fn new(buf: &'a [u8]) -> Self {
        Reader { buf, pos: 0 }
    }

    #[inline]
    pub(super) fn remaining(&self) -> usize {
        self.buf.len().saturating_sub(self.pos)
    }

    #[inline]
    fn peek(&self) -> Result<u8, SyncError> {
        self.buf.get(self.pos).copied().ok_or(SyncError::Truncated)
    }

    #[inline]
    pub(super) fn u8(&mut self) -> Result<u8, SyncError> {
        let b = self.peek()?;
        self.pos = self.pos.saturating_add(1);
        Ok(b)
    }

    #[inline]
    fn take(&mut self, n: usize) -> Result<&'a [u8], SyncError> {
        let end = self.pos.checked_add(n).ok_or(SyncError::Truncated)?;
        let out = self.buf.get(self.pos..end).ok_or(SyncError::Truncated)?;
        self.pos = end;
        Ok(out)
    }

    #[inline]
    pub(super) fn array<const N: usize>(&mut self) -> Result<[u8; N], SyncError> {
        let bytes = self.take(N)?;
        let mut out = [0; N];
        out.copy_from_slice(bytes);
        Ok(out)
    }

    #[inline]
    pub(super) fn varint(&mut self) -> Result<u64, SyncError> {
        let first = self.u8()?;
        if first & 0x80 == 0 {
            return Ok(u64::from(first));
        }
        let mut value = u64::from(first & 0x7f);
        for shift in (7..64).step_by(7) {
            let b = self.u8()?;
            value |= u64::from(b & 0x7f) << shift;
            if b & 0x80 == 0 {
                return Ok(value);
            }
        }
        Err(SyncError::Malformed("varint"))
    }

    /// A varint no larger than `max`.
    #[inline]
    fn small(&mut self, max: u64, what: &'static str) -> Result<u64, SyncError> {
        let v = self.varint()?;
        if v > max {
            return Err(SyncError::Malformed(what));
        }
        Ok(v)
    }

    fn string(&mut self) -> Result<String, SyncError> {
        let len_u64 = self.small(usize_to_u64(self.remaining()), "length")?;
        let len = usize::try_from(len_u64).map_err(|_| SyncError::Malformed("length"))?;
        let bytes = self.take(len)?;
        String::from_utf8(bytes.to_vec()).map_err(|_| SyncError::Malformed("utf-8"))
    }

    fn color(&mut self) -> Result<Color, SyncError> {
        match self.u8()? {
            0 => Ok(Color::Default),
            1 => Ok(Color::Indexed(self.u8()?)),
            2 => {
                let [r, g, b] = self.array::<3>()?;
                Ok(Color::Rgb(r, g, b))
            }
            _ => Err(SyncError::Malformed("color")),
        }
    }

    fn style(&mut self) -> Result<SyncStyle, SyncError> {
        let mask = self.u8()?;
        let mut s = SyncStyle::default();
        if mask & 1 != 0 {
            s.fg = self.color()?;
        }
        if mask & 2 != 0 {
            s.bg = self.color()?;
        }
        if mask & 4 != 0 {
            s.underline_color = self.color()?;
        }
        if mask & 8 != 0 {
            let flags = self.small(u64::from(u16::MAX), "flags")?;
            s.flags = u16::try_from(flags).map_err(|_| SyncError::Malformed("flags"))?;
        }
        if mask & 16 != 0 {
            s.underline = self.u8()?;
        }
        if mask & 32 != 0 {
            s.link = self.string()?;
        }
        Ok(s)
    }

    /// One cell token (a kind prefix, then its text).
    #[inline]
    fn cell(&mut self) -> Result<(u8, String), SyncError> {
        let first = self.peek()?;
        // Hot path: narrow printable single-byte ASCII cell (disjoint from 0x00..=0x07).
        if (0x20..0x80).contains(&first) {
            self.pos = self.pos.saturating_add(1);
            return Ok((NARROW, String::from(char::from(first))));
        }
        let width = match first {
            T_WIDE => WIDE,
            T_TAIL => {
                self.pos = self.pos.saturating_add(1);
                return Ok((WIDE_TAIL, String::new()));
            }
            T_TAIL_TEXT => WIDE_TAIL,
            T_SPACER_HEAD => SPACER_HEAD,
            _ => NARROW,
        };
        if width != NARROW {
            self.pos = self.pos.saturating_add(1);
        }
        let text = match self.peek()? {
            T_EMPTY => {
                self.pos = self.pos.saturating_add(1);
                String::new()
            }
            T_TEXT => {
                self.pos = self.pos.saturating_add(1);
                self.string()?
            }
            b if (0x20..0x80).contains(&b) => {
                self.pos = self.pos.saturating_add(1);
                String::from(char::from(b))
            }
            b if b >= 0x80 => {
                let len = match b {
                    0xc0..=0xdf => 2,
                    0xe0..=0xef => 3,
                    0xf0..=0xf7 => 4,
                    _ => return Err(SyncError::Malformed("utf-8")),
                };
                let bytes = self.take(len)?;
                std::str::from_utf8(bytes).map_err(|_| SyncError::Malformed("utf-8"))?.to_string()
            }
            _ => return Err(SyncError::Malformed("cell token")),
        };
        Ok((width, text))
    }
}

#[inline]
fn zigzag(v: i64) -> u64 {
    ((v << 1) ^ (v >> 63)).cast_unsigned()
}

#[inline]
fn unzigzag(v: u64) -> i64 {
    (v >> 1).cast_signed() ^ 0i64.wrapping_sub((v & 1).cast_signed())
}

#[inline]
pub(super) fn put_varint(out: &mut Vec<u8>, mut v: u64) {
    if v < 0x80 {
        out.push(u8::try_from(v).unwrap_or(0));
        return;
    }
    loop {
        let b = u8::try_from(v & 0x7f).unwrap_or(0);
        v >>= 7;
        if v == 0 {
            out.push(b);
            return;
        }
        out.push(b | 0x80);
    }
}

#[inline]
pub(super) fn varint_len(v: u64) -> usize {
    if v < 0x80 {
        return 1;
    }
    let bits = 64u32.saturating_sub(v.leading_zeros());
    usize::try_from(bits.div_ceil(7)).unwrap_or(10)
}
