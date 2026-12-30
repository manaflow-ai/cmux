//! Batch fast-path ingestion for [`Terminal`]: dispatches printable ASCII runs,
//! complete CSI sequences, common C0 controls, and valid multi-byte UTF-8 code
//! points without per-byte parser bounce.

use super::{Cell, NARROW, Row, State, Terminal, WIDE, WIDE_TAIL, blank_row};
use crate::csi::{CsiParams, ascii_printable_len};
use crate::style::Style;

impl Terminal {
    /// Feeds `bytes` in batches (printable ASCII runs, complete CSI sequences,
    /// C0 controls, and valid multi-byte UTF-8 code points) until `bytes` ends
    /// or `alt_active` switches, returning the number of bytes consumed.
    pub(crate) fn advance_until_alt_switch(&mut self, bytes: &[u8]) -> usize {
        let was_alt = self.alt_active;
        let mut next = 0usize;
        let total = bytes.len();
        while next < total {
            let rest = bytes.get(next..).unwrap_or_default();
            if self.state == State::Ground && self.utf8_need == 0 {
                let first = rest.first().copied().unwrap_or(0);
                // 1. Printable ASCII run (most terminal output).
                if (0x20..=0x7e).contains(&first)
                    && !self.insert
                    && !self.charsets.get(usize::from(self.shift_out)).copied().unwrap_or(false)
                {
                    let run = self.print_ascii(rest);
                    if run > 0 {
                        next = next.saturating_add(run);
                        continue;
                    }
                }
                // 2. Complete CSI sequence (`ESC [` params final) directly from slice.
                if first == 0x1b && rest.get(1) == Some(&b'[') {
                    // Single-pass parse for simple `;`-separated numeric CSI (`ESC [ <digits;> <final>`),
                    // covering SGR (`m`), CUP (`H`/`f`), EL (`K`), ED (`J`), and cursor moves without
                    // re-scanning the slice. Falls back to `self.csi(seq)` for private markers,
                    // intermediates, colon sub-parameters, or >16 params.
                    let scan_limit = rest.len().min(257);
                    let mut pos = 2usize;
                    let mut simple = true;
                    let mut vals = [0u16; 16];
                    let mut len = 0usize;
                    let mut cur: u32 = 0;
                    let mut has_param = false;
                    let mut bad_token = false;
                    while pos < scan_limit {
                        let b = rest.get(pos).copied().unwrap_or(0);
                        if (0x40..=0x7e).contains(&b) {
                            if simple && has_param {
                                if let Some(slot) = vals.get_mut(len) {
                                    *slot = if bad_token {
                                        0
                                    } else {
                                        u16::try_from(cur).unwrap_or(u16::MAX)
                                    };
                                    len = len.saturating_add(1);
                                } else {
                                    simple = false;
                                }
                            }
                            if simple {
                                match b {
                                    b'm' => {
                                        if len == 0 || (len == 1 && vals[0] == 0) {
                                            self.cursor.style = Style {
                                                link: self.cursor.style.link,
                                                ..Style::default()
                                            };
                                        } else {
                                            let params = CsiParams::Inline { vals, len };
                                            self.cursor.style.apply_sgr_params(&params);
                                        }
                                    }
                                    b'H' | b'f' => {
                                        let r = usize::from(vals[0].max(1)).saturating_sub(1);
                                        let c = usize::from(vals[1].max(1)).saturating_sub(1);
                                        self.cursor_position(r, c);
                                    }
                                    b'K' => self.erase_line(vals[0]),
                                    b'J' => self.erase_display(vals[0]),
                                    b'G' | b'`' => {
                                        self.set_column(
                                            usize::from(vals[0].max(1)).saturating_sub(1),
                                        );
                                    }
                                    b'A' => self.cursor_up(usize::from(vals[0].max(1))),
                                    b'B' | b'e' => self.cursor_down(usize::from(vals[0].max(1))),
                                    b'C' | b'a' => self.cursor_forward(usize::from(vals[0].max(1))),
                                    b'D' => self.cursor_back(usize::from(vals[0].max(1))),
                                    _ => {
                                        self.seq.clear();
                                        if let Some(seq) = rest.get(..=pos) {
                                            self.csi(seq);
                                        }
                                    }
                                }
                            } else {
                                self.seq.clear();
                                if let Some(seq) = rest.get(..=pos) {
                                    self.csi(seq);
                                }
                            }
                            next = next.saturating_add(pos).saturating_add(1);
                            if self.alt_active != was_alt {
                                return next;
                            }
                            pos = usize::MAX;
                            break;
                        }
                        if !(0x20..=0x3f).contains(&b) {
                            break;
                        }
                        if simple {
                            if b.is_ascii_digit() {
                                has_param = true;
                                if !bad_token {
                                    let d = u32::from(b.wrapping_sub(b'0'));
                                    if let Some(nv) =
                                        cur.checked_mul(10).and_then(|x| x.checked_add(d))
                                    {
                                        cur = nv;
                                    } else {
                                        bad_token = true;
                                    }
                                }
                            } else if b == b';' {
                                has_param = true;
                                if let Some(slot) = vals.get_mut(len) {
                                    *slot = if bad_token {
                                        0
                                    } else {
                                        u16::try_from(cur).unwrap_or(u16::MAX)
                                    };
                                    len = len.saturating_add(1);
                                    cur = 0;
                                    bad_token = false;
                                } else {
                                    simple = false;
                                }
                            } else {
                                simple = false;
                            }
                        }
                        pos = pos.saturating_add(1);
                    }
                    if pos == usize::MAX {
                        continue;
                    }
                }
                // 3. Common C0 controls (CR, LF, TAB, BS, BEL, VT, FF).
                if matches!(first, 0x07..=0x0d) {
                    self.execute(first);
                    next = next.saturating_add(1);
                    continue;
                }
                // 4. Complete multi-byte UTF-8 character directly from slice.
                if first >= 0xc2 {
                    if first <= 0xdf {
                        if let Some(&[b0, b1]) = rest.get(..2)
                            && b1 & 0xc0 == 0x80
                        {
                            self.utf8[0] = b0;
                            self.utf8[1] = b1;
                            let cp = (u32::from(b0 & 0x1f) << 6) | u32::from(b1 & 0x3f);
                            self.print(char::from_u32(cp).unwrap_or('\u{fffd}'));
                            next = next.saturating_add(2);
                            continue;
                        }
                    } else if first <= 0xef {
                        if let Some(&[b0, b1, b2]) = rest.get(..3)
                            && b1 & 0xc0 == 0x80
                            && b2 & 0xc0 == 0x80
                        {
                            self.utf8[0] = b0;
                            self.utf8[1] = b1;
                            self.utf8[2] = b2;
                            let cp = (u32::from(b0 & 0x0f) << 12)
                                | (u32::from(b1 & 0x3f) << 6)
                                | u32::from(b2 & 0x3f);
                            let ch = if cp >= 0x800 {
                                char::from_u32(cp).unwrap_or('\u{fffd}')
                            } else {
                                '\u{fffd}'
                            };
                            self.print(ch);
                            next = next.saturating_add(3);
                            continue;
                        }
                    } else if first <= 0xf4
                        && let Some(&[b0, b1, b2, b3]) = rest.get(..4)
                        && b1 & 0xc0 == 0x80
                        && b2 & 0xc0 == 0x80
                        && b3 & 0xc0 == 0x80
                    {
                        self.utf8 = [b0, b1, b2, b3];
                        let cp = (u32::from(b0 & 0x07) << 18)
                            | (u32::from(b1 & 0x3f) << 12)
                            | (u32::from(b2 & 0x3f) << 6)
                            | u32::from(b3 & 0x3f);
                        let ch = if cp >= 0x10000 {
                            char::from_u32(cp).unwrap_or('\u{fffd}')
                        } else {
                            '\u{fffd}'
                        };
                        self.print(ch);
                        next = next.saturating_add(4);
                        continue;
                    }
                }
            }
            let byte = rest.first().copied().unwrap_or(0);
            next = next.saturating_add(1);
            self.advance(byte);
            if self.alt_active != was_alt {
                return next;
            }
        }
        next
    }

    /// Prints the run of printable ASCII (`0x20..=0x7e`) that `bytes`
    /// starts with and returns its length: the cells, cursor, wraps and
    /// scrolls [`Terminal::advance`] makes of it byte by byte, written a
    /// row at a time. 0, nothing done: the parser is inside a sequence or
    /// a UTF-8 code point, or insert mode or DEC special graphics is on,
    /// which take each glyph's own path.
    pub fn print_ascii(&mut self, bytes: &[u8]) -> usize {
        if self.state != State::Ground || self.utf8_need > 0 || self.insert {
            return 0;
        }
        if self.charsets.get(usize::from(self.shift_out)).copied().unwrap_or(false) {
            return 0;
        }
        let len = ascii_printable_len(bytes);
        if len == 0 {
            return 0;
        }
        let run = bytes.get(..len).unwrap_or_default();
        let cols = self.cols;
        let mut style_id: Option<u16> = None;
        let mut rest = run;
        while !rest.is_empty() {
            // `print`'s steps for a narrow glyph, for each row the run reaches.
            if self.cursor.pending_wrap && self.autowrap {
                let y = self.cursor.y;
                if let Some(row) = self.screen().get_mut(y) {
                    row.wrapped = true;
                }
                self.linefeed();
                self.semantic_next_row(true);
                self.cursor.x = 0;
            }
            self.cursor.pending_wrap = false;
            let style = *style_id.get_or_insert_with(|| self.styles.id(self.cursor.style));
            let (x, y) = (self.cursor.x, self.cursor.y);
            let take = rest.len().min(cols.saturating_sub(x)).max(1);
            let end = x.saturating_add(take);
            if let Some(row) = self.screen().get_mut(y) {
                // Only wide glyphs straddling the overwritten slice boundaries
                // can have an untouched other half; interior pairs are overwritten whole.
                if x > 0
                    && row.cells.get(x).is_some_and(|c| c.kind == WIDE_TAIL)
                    && let Some(prev) = row.cells.get_mut(x.saturating_sub(1))
                {
                    *prev = Cell::blank(prev.style);
                }
                if end < cols
                    && row.cells.get(end.saturating_sub(1)).is_some_and(|c| c.kind == WIDE)
                    && let Some(next_cell) = row.cells.get_mut(end)
                {
                    *next_cell = Cell::blank(next_cell.style);
                }
                if let (Some(dst), Some(src)) = (row.cells.get_mut(x..end), rest.get(..take)) {
                    let (dst4, dst_rem) = dst.as_chunks_mut::<4>();
                    let (src4, src_rem) = src.as_chunks::<4>();
                    for (dc, &[b0, b1, b2, b3]) in dst4.iter_mut().zip(src4) {
                        *dc = [
                            Cell { ch: u32::from(b0), style, kind: NARROW },
                            Cell { ch: u32::from(b1), style, kind: NARROW },
                            Cell { ch: u32::from(b2), style, kind: NARROW },
                            Cell { ch: u32::from(b3), style, kind: NARROW },
                        ];
                    }
                    for (cell, &byte) in dst_rem.iter_mut().zip(src_rem) {
                        *cell = Cell { ch: u32::from(byte), style, kind: NARROW };
                    }
                }
            }
            if end >= cols {
                self.cursor.x = cols.saturating_sub(1);
                self.cursor.pending_wrap = self.autowrap;
            } else {
                self.cursor.x = end;
            }
            rest = rest.get(take..).unwrap_or_default();
        }
        if let Some(&last) = run.last() {
            self.last_printed = Some((u32::from(last), 1));
        }
        len
    }

    /// Rows of the scroll region move up `n`; on the primary screen, rows
    /// leaving a region that starts at the top go to the scrollback.
    pub(super) fn scroll_up(&mut self, n: usize) {
        let (top, bottom, cols) = (self.scroll_top, self.scroll_bottom, self.cols);
        let n = n.min(bottom.saturating_sub(top).saturating_add(1));
        let erased = self.erased_id();
        let to_history = !self.alt_active && top == 0;
        let blank = Cell::blank(erased);
        if to_history {
            let max_reuse_cap = cols.max(1);
            for i in 0..n {
                if let Some(row) = self.primary.get_mut(i) {
                    let keep = row
                        .cells
                        .iter()
                        .rposition(|c| *c != Cell::default())
                        .map_or(0, |k| k.saturating_add(1));
                    let wrapped = row.wrapped;
                    let prompt = row.prompt;
                    self.history_pushed = self.history_pushed.saturating_add(1);
                    if self.history_limit == 0 {
                        self.history_dropped = self.history_dropped.saturating_add(1);
                    } else {
                        let mut reused = None;
                        if self.history.len() >= self.history_limit {
                            while self.history.len() > self.history_limit {
                                self.history.pop_front();
                                self.history_dropped = self.history_dropped.saturating_add(1);
                            }
                            if let Some(mut front) = self.history.pop_front() {
                                self.history_dropped = self.history_dropped.saturating_add(1);
                                let cap = front.cells.capacity();
                                if cap >= keep && cap <= keep.saturating_add(24).min(max_reuse_cap)
                                {
                                    front.cells.clear();
                                    front.cells.extend_from_slice(
                                        row.cells.get(..keep).unwrap_or_default(),
                                    );
                                    front.wrapped = wrapped;
                                    front.prompt = prompt;
                                    reused = Some(front);
                                }
                            }
                        }
                        let hist_row = reused.unwrap_or_else(|| Row {
                            cells: row.cells.get(..keep).unwrap_or_default().to_vec(),
                            wrapped,
                            prompt,
                        });
                        self.history.push_back(hist_row);
                    }
                    row.cells.fill(blank);
                    row.wrapped = false;
                    row.prompt = false;
                }
            }
            if let Some(region) = self.primary.get_mut(0..=bottom) {
                region.rotate_left(n);
            }
        } else if self.alt_active {
            for _ in 0..n {
                let row = self.alt.remove(top);
                self.alt.insert(bottom, blank_row(cols, erased));
                self.held.push(row);
            }
        } else if let Some(region) = self.primary.get_mut(top..=bottom) {
            for row in region.iter_mut().take(n) {
                row.cells.fill(blank);
                row.wrapped = false;
                row.prompt = false;
            }
            region.rotate_left(n);
        }
    }

    pub(super) fn scroll_down(&mut self, n: usize) {
        let (top, bottom) = (self.scroll_top, self.scroll_bottom);
        let n = n.min(bottom.saturating_sub(top).saturating_add(1));
        let erased = self.erased_id();
        let blank = Cell::blank(erased);
        if let Some(region) = self.screen().get_mut(top..=bottom) {
            let len = region.len();
            for row in region.iter_mut().skip(len.saturating_sub(n)) {
                row.cells.fill(blank);
                row.wrapped = false;
                row.prompt = false;
            }
            region.rotate_right(n);
        }
        if self.alt_active {
            self.held.pop(n);
        }
    }
}
