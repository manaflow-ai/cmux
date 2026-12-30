//! CSI/OSC dispatch, mode switching, and screen/line editing operations for [`Terminal`].

use super::{
    Cell, GRAPHEME, NARROW, SPACER_HEAD, Semantic, State, Terminal, WIDE, WIDE_TAIL, blank_row,
    blank_rows,
};
use crate::csi::CsiParams;
use crate::unicode::{self, WidthEffect};

/// DEC private modes the model follows itself; every other one is passed on
/// to the phone's terminal (and repeated after its reset).
const OWN_MODES: &[u16] = &[3, 6, 7, 25, 47, 69, 1047, 1048, 1049, 2026];

impl Terminal {
    pub(super) fn finish_osc(&mut self) {
        self.state = State::Ground;
        let seq = std::mem::take(&mut self.seq);
        // `ESC ]` .. body .. (BEL | ESC \)
        let end = if seq.ends_with(b"\x07") {
            seq.len().saturating_sub(1)
        } else {
            seq.len().saturating_sub(2)
        };
        let body = seq.get(2..end.max(2)).unwrap_or_default();
        let mut parts = body.splitn(2, |&b| b == b';');
        let number = parts.next().unwrap_or_default();
        let rest = parts.next().unwrap_or_default();
        if number == b"133" {
            self.semantic_prompt(rest);
        }
        match number {
            b"8" => {
                // `8;params;uri`: the link the next cells are in.
                let text = String::from_utf8_lossy(rest);
                let uri = text.split_once(';').map_or("", |(_, uri)| uri);
                self.cursor.style.link = if uri.is_empty() { 0 } else { self.links.id(&text) };
            }
            _ => {
                if number == b"0" || number == b"2" {
                    self.title = Some(seq.clone());
                }
                self.passthrough.extend_from_slice(&seq);
            }
        }
        self.seq = seq;
        self.seq.clear();
    }

    pub(super) fn csi(&mut self, seq: &[u8]) {
        // ESC [ (private marker) params (intermediates) final
        let Some(body) = seq.get(2..) else { return };
        let Some((&last, head)) = body.split_last() else { return };
        let mut start = 0;
        let private = match head.first() {
            Some(&b @ (b'?' | b'>' | b'<' | b'=')) => {
                start = 1;
                b
            }
            _ => 0,
        };
        let mut end = head.len();
        while end > start
            && head.get(end.saturating_sub(1)).is_some_and(|b| (0x20..=0x2f).contains(b))
        {
            end = end.saturating_sub(1);
        }
        let intermediate = head.get(end).copied().unwrap_or(0);
        let params = if end > start {
            CsiParams::parse(head.get(start..end).unwrap_or_default())
        } else {
            CsiParams::parse(&[])
        };
        let p = |i: usize| params.first(i);
        let n = |i: usize| usize::from(p(i).max(1));
        match (private, intermediate, last) {
            (0, 0, b'm') => self.cursor.style.apply_sgr_params(&params),
            (0, 0, b'A') => self.cursor_up(n(0)),
            (0, 0, b'B' | b'e') => self.cursor_down(n(0)),
            (0, 0, b'C' | b'a') => self.cursor_forward(n(0)),
            (0, 0, b'D') => self.cursor_back(n(0)),
            (0, 0, b'E') => {
                self.cursor_down(n(0));
                self.carriage_return();
            }
            (0, 0, b'F') => {
                self.cursor_up(n(0));
                self.carriage_return();
            }
            (0, 0, b'G' | b'`') => self.set_column(n(0).saturating_sub(1)),
            (0, 0, b'H' | b'f') => {
                self.cursor_position(n(0).saturating_sub(1), n(1).saturating_sub(1));
            }
            (0, 0, b'd') => {
                let x = self.cursor.x;
                self.cursor_position(n(0).saturating_sub(1), x);
            }
            (0, 0, b'I') => {
                for _ in 0..n(0) {
                    self.execute(0x09);
                }
            }
            (0, 0, b'Z') => {
                self.cursor.pending_wrap = false;
                for _ in 0..n(0) {
                    self.cursor.x = if self.cursor.x == 0 {
                        0
                    } else {
                        (self.cursor.x.saturating_sub(1) / 8).saturating_mul(8)
                    };
                }
            }
            (0 | b'?', 0, b'J') => self.erase_display(p(0)),
            (0 | b'?', 0, b'K') => self.erase_line(p(0)),
            (0, 0, b'@') => self.insert_chars(n(0)),
            (0, 0, b'P') => self.delete_chars(n(0)),
            (0, 0, b'X') => self.erase_chars(n(0)),
            (0, 0, b'L') => self.insert_lines(n(0)),
            (0, 0, b'M') => self.delete_lines(n(0)),
            (0, 0, b'S') => self.scroll_up(n(0)),
            (0, 0, b'T') => self.scroll_down(n(0)),
            (0, 0, b'b') => {
                if let Some((ch, _)) = self.last_printed
                    && let Some(ch) = char::from_u32(ch)
                {
                    for _ in 0..n(0).min(self.cols.saturating_mul(self.rows)) {
                        self.print(ch);
                    }
                }
            }
            (0, 0, b'r') => {
                let top = n(0).saturating_sub(1);
                let bottom = if p(1) == 0 {
                    self.rows.saturating_sub(1)
                } else {
                    usize::from(p(1)).saturating_sub(1)
                };
                if top < bottom && bottom < self.rows {
                    self.scroll_top = top;
                    self.scroll_bottom = bottom;
                    self.cursor_position(0, 0);
                }
            }
            (0, 0, b's') => self.save_cursor(),
            (0, 0, b'u') => self.restore_cursor(),
            (b'?', 0, b'h' | b'l') => {
                let on = last == b'h';
                for i in 0..params.len() {
                    self.set_private_mode(params.first(i), on);
                }
            }
            (0, 0, b'h' | b'l') => {
                let on = last == b'h';
                for i in 0..params.len() {
                    match params.first(i) {
                        4 => self.insert = on,
                        20 => self.newline_mode = on,
                        _ => {}
                    }
                }
            }
            // On the alternate screen the program's bytes reach the phone's
            // terminal unchanged and it answers at the host's grid: one answer.
            (0, 0, b'n') if p(0) == 6 && !self.alt_active => {
                let (row, col) = self.report_position();
                self.replies.extend_from_slice(format!("\x1b[{row};{col}R").as_bytes());
            }
            (b'?', 0, b'n') if p(0) == 6 && !self.alt_active => {
                let (row, col) = self.report_position();
                self.replies.extend_from_slice(format!("\x1b[?{row};{col}R").as_bytes());
            }
            (0, 0, b't') if p(0) == 18 && !self.alt_active => {
                self.replies
                    .extend_from_slice(format!("\x1b[8;{};{}t", self.rows, self.cols).as_bytes());
            }
            (0, 0, b't') => {
                // Pixel sizes and the title stack: the phone's terminal answers.
                if matches!(p(0), 14 | 16 | 22 | 23) {
                    self.passthrough.extend_from_slice(seq);
                }
            }
            (0, b' ', b'q') => {
                self.cursor_shape = Some(seq.to_vec());
                self.passthrough.extend_from_slice(seq);
            }
            // Kitty keyboard flags: push, pop, set.
            (b'>', 0, b'u') => {
                if self.kitty_flags.len() > 64 {
                    self.kitty_flags.pop_front();
                }
                self.kitty_flags.push_back(u32::from(p(0)));
                self.passthrough.extend_from_slice(seq);
            }
            (b'<', 0, b'u') => {
                for _ in 0..n(0) {
                    self.kitty_flags.pop_back();
                }
                self.passthrough.extend_from_slice(seq);
            }
            (b'=', 0, b'u') => {
                let flags = u32::from(p(0));
                let current = self.kitty_flags.back().copied().unwrap_or(0);
                let next = match p(1) {
                    2 => current | flags,
                    3 => current & !flags,
                    _ => flags,
                };
                match self.kitty_flags.back_mut() {
                    Some(top) => *top = next,
                    None => self.kitty_flags.push_back(next),
                }
                self.passthrough.extend_from_slice(seq);
            }
            // Queries the phone's terminal answers the same at any width
            // (device attributes, mode reports, versions, key modifiers).
            (_, _, b'c')
            | (b'?', b'$', b'p')
            | (0, b'$', b'p')
            | (b'?', 0, b'u')
            | (b'>', 0, b'q')
            | (b'>', 0, b'm')
            | (b'?', 0, b'n')
            | (0, 0, b'n') => {
                self.passthrough.extend_from_slice(seq);
            }
            _ => {}
        }
    }

    fn set_private_mode(&mut self, mode: u16, on: bool) {
        match mode {
            6 => {
                self.origin = on;
                self.cursor_position(0, 0);
            }
            7 => self.autowrap = on,
            25 => {
                // Shown again after a hidden redraw: the app's frame is whole.
                let frame_end = on && !self.cursor_visible;
                self.cursor_visible = on;
                if frame_end && self.alt_active {
                    self.held.frame_end(&self.alt);
                }
            }
            2026 if !on && self.alt_active => self.held.frame_end(&self.alt),
            47 | 1047 | 1049 => {
                if on && !self.alt_active {
                    self.alt_mode = mode;
                }
                match mode {
                    1049 => self.set_alternate(on, true, true),
                    _ => self.set_alternate(on, false, mode == 1047),
                }
            }
            1048 => {
                if on {
                    self.save_cursor();
                } else {
                    self.restore_cursor();
                }
            }
            _ if OWN_MODES.contains(&mode) => {}
            _ => {
                if mode == 2027 {
                    self.grapheme_clustering = on;
                }
                self.modes.insert(mode, on);
                self.passthrough.extend_from_slice(
                    format!("\x1b[?{mode}{}", if on { 'h' } else { 'l' }).as_bytes(),
                );
            }
        }
    }

    fn set_alternate(&mut self, on: bool, save_cursor: bool, clear: bool) {
        if on == self.alt_active {
            return;
        }
        self.held.clear();
        self.screen_cleared = self.screen_cleared.saturating_add(1);
        if on {
            if save_cursor {
                self.save_cursor();
            }
            self.primary_cursor = self.cursor;
            self.alt_active = true;
            if clear {
                self.alt = blank_rows(self.cols, self.rows);
            }
        } else {
            if clear {
                self.alt = blank_rows(self.cols, self.rows);
            }
            self.alt_active = false;
            self.cursor = self.primary_cursor;
            if save_cursor {
                self.restore_cursor();
            }
        }
        self.scroll_top = 0;
        self.scroll_bottom = self.rows.saturating_sub(1);
    }

    pub(super) fn full_reset(&mut self) {
        let (cols, rows, limit) = (self.cols, self.rows, self.history_limit);
        let styles = std::mem::take(&mut self.styles);
        let graphemes = std::mem::take(&mut self.graphemes);
        let links = std::mem::take(&mut self.links);
        let passthrough = std::mem::take(&mut self.passthrough);
        let replies = std::mem::take(&mut self.replies);
        let pushed = self.history_pushed;
        *self = Terminal::new(cols, rows, limit);
        self.history_pushed = pushed;
        // Interned strings stay valid for cells still on the phone.
        self.styles = styles;
        self.graphemes = graphemes;
        self.links = links;
        self.passthrough = passthrough;
        self.replies = replies;
        self.reset_needed = true;
    }

    pub(super) fn erase_display(&mut self, mode: u16) {
        let erased = self.erased_id();
        let (x, y, rows, cols) = (self.cursor.x, self.cursor.y, self.rows, self.cols);
        // A full-screen app clearing its page to draw the next one without
        // scrolling: the page it clears is held as a screen.
        if self.alt_active && (matches!(mode, 2 | 22) || (mode == 0 && x == 0 && y == 0)) {
            let (top, bottom) = self.scroll_region();
            if let Some(region) = self.alt.get(top..=bottom) {
                self.held.push_frame(region);
            }
        }
        match mode {
            0 => {
                self.erase_line(0);
                for row in self.screen().get_mut(y.saturating_add(1)..rows).unwrap_or_default() {
                    *row = blank_row(cols, erased);
                }
            }
            1 => {
                for row in self.screen().iter_mut().take(y) {
                    *row = blank_row(cols, erased);
                }
                self.clear_wide(y, x);
                if let Some(row) = self.screen().get_mut(y) {
                    for cell in row.cells.get_mut(..=x).unwrap_or_default() {
                        *cell = Cell::blank(erased);
                    }
                }
            }
            2 | 22 => {
                // As Ghostty: `ED 2` clears the screen in place, unless the
                // last row with something on it is a shell prompt (OSC 133
                // marks; Ctrl+L at a prompt), and `ED 22` (Kitty's
                // scroll-clear) always: then the screen's rows up to its
                // last non-blank one go to the scrollback first.
                if !self.alt_active {
                    self.screen_cleared = self.screen_cleared.saturating_add(1);
                }
                if !self.alt_active && (mode == 22 || self.at_prompt()) {
                    let last = self.primary.iter().rposition(|row| {
                        row.cells.iter().any(|c| !c.is_empty_or_space() || c.style != 0)
                    });
                    if let Some(last) = last {
                        for i in 0..=last {
                            if let Some(row) = self.primary.get_mut(i) {
                                let row = std::mem::take(row);
                                self.push_history(row);
                            }
                        }
                    }
                }
                for row in self.screen().iter_mut() {
                    *row = blank_row(cols, erased);
                }
            }
            3 if !self.alt_active => {
                self.history.clear();
                self.history_dropped = 0;
                self.reset_needed = true;
            }
            _ => {}
        }
        self.cursor.pending_wrap = false;
    }

    /// Ghostty's "clearing at a prompt": with OSC 133 marks seen, the last
    /// row of the primary screen with text (blank rows below it skipped) is
    /// a prompt row.
    fn at_prompt(&self) -> bool {
        if !self.prompt_seen {
            return false;
        }
        for row in self.primary.iter().rev() {
            if row.prompt {
                return true;
            }
            if row.cells.iter().any(|c| !c.is_empty_or_space()) {
                return false;
            }
        }
        false
    }

    /// OSC 133 (`A`, `N`, `P`: a prompt starts; `B`, `I`: input; `C`, `D`:
    /// output), as Ghostty marks rows. Only the marks a clear reads.
    fn semantic_prompt(&mut self, body: &[u8]) {
        if self.alt_active {
            return;
        }
        match body.first() {
            Some(b'A' | b'N' | b'P') => {
                self.prompt_seen = true;
                self.semantic = Semantic::Prompt;
                self.semantic_clear_eol = false;
                let y = self.cursor.y;
                if let Some(row) = self.primary.get_mut(y) {
                    row.prompt = true;
                }
            }
            Some(b'B' | b'I') => {
                self.prompt_seen = true;
                self.semantic = Semantic::Input;
                self.semantic_clear_eol = body.first() == Some(&b'I');
            }
            Some(b'C') => {
                self.semantic = Semantic::Output;
                self.semantic_clear_eol = false;
                let (x, y) = (self.cursor.x, self.cursor.y);
                if x == 0
                    && let Some(row) = self.primary.get_mut(y)
                {
                    row.prompt = false;
                }
            }
            Some(b'D') => {
                self.semantic = Semantic::Output;
                self.semantic_clear_eol = false;
            }
            _ => {}
        }
    }

    /// The cursor went to the next row inside a prompt or its input: that
    /// row continues the prompt (input marked to end at its line's end
    /// ends at a line feed instead).
    pub(super) fn semantic_next_row(&mut self, wrap: bool) {
        if self.alt_active || self.semantic == Semantic::Output {
            return;
        }
        if !wrap && self.semantic_clear_eol {
            self.semantic = Semantic::Output;
            self.semantic_clear_eol = false;
            return;
        }
        let y = self.cursor.y;
        if let Some(row) = self.primary.get_mut(y) {
            row.prompt = true;
        }
    }

    pub(super) fn erase_line(&mut self, mode: u16) {
        let erased = self.erased_id();
        let (x, y, cols) = (self.cursor.x, self.cursor.y, self.cols);
        let range = match mode {
            0 => x..cols,
            1 => 0..x.saturating_add(1),
            2 => 0..cols,
            _ => return,
        };
        self.clear_wide(y, range.start);
        self.clear_wide(y, range.end.saturating_sub(1));
        if let Some(row) = self.screen().get_mut(y) {
            for cell in row.cells.get_mut(range).unwrap_or_default() {
                *cell = Cell::blank(erased);
            }
            if mode != 1 {
                row.wrapped = false;
            }
        }
        self.cursor.pending_wrap = false;
    }

    fn erase_chars(&mut self, n: usize) {
        let erased = self.erased_id();
        let (x, y, cols) = (self.cursor.x, self.cursor.y, self.cols);
        let end = x.saturating_add(n).min(cols);
        self.clear_wide(y, x);
        self.clear_wide(y, end.saturating_sub(1));
        if let Some(cells) = self.screen().get_mut(y).and_then(|r| r.cells.get_mut(x..end)) {
            for cell in cells {
                *cell = Cell::blank(erased);
            }
        }
        self.cursor.pending_wrap = false;
    }

    fn insert_chars(&mut self, n: usize) {
        let erased = self.erased_id();
        let (x, y, cols) = (self.cursor.x, self.cursor.y, self.cols);
        self.clear_wide(y, x);
        let Some(row) = self.screen().get_mut(y) else { return };
        for _ in 0..n.min(cols.saturating_sub(x)) {
            row.cells.insert(x, Cell::blank(erased));
        }
        row.cells.truncate(cols);
        if let Some(cell) = row.cells.get_mut(cols.saturating_sub(1))
            && cell.kind == WIDE
        {
            *cell = Cell::blank(erased);
        }
        self.cursor.pending_wrap = false;
    }

    fn delete_chars(&mut self, n: usize) {
        let erased = self.erased_id();
        let (x, y, cols) = (self.cursor.x, self.cursor.y, self.cols);
        self.clear_wide(y, x);
        let n = n.min(cols.saturating_sub(x));
        let Some(row) = self.screen().get_mut(y) else { return };
        row.cells.drain(x..x.saturating_add(n));
        while row.cells.len() < cols {
            row.cells.push(Cell::blank(erased));
        }
        if let Some(cell) = row.cells.get_mut(x)
            && cell.kind == WIDE_TAIL
        {
            *cell = Cell::blank(erased);
        }
        self.cursor.pending_wrap = false;
    }

    fn insert_lines(&mut self, n: usize) {
        let (y, top, bottom) = (self.cursor.y, self.scroll_top, self.scroll_bottom);
        if y < top || y > bottom {
            return;
        }
        let erased = self.erased_id();
        let blank = Cell::blank(erased);
        let n = n.min(bottom.saturating_sub(y).saturating_add(1));
        if let Some(region) = self.screen().get_mut(y..=bottom) {
            let len = region.len();
            for row in region.iter_mut().skip(len.saturating_sub(n)) {
                row.cells.fill(blank);
                row.wrapped = false;
                row.prompt = false;
            }
            region.rotate_right(n);
        }
        self.cursor.x = 0;
        self.cursor.pending_wrap = false;
    }

    fn delete_lines(&mut self, n: usize) {
        let (y, top, bottom) = (self.cursor.y, self.scroll_top, self.scroll_bottom);
        if y < top || y > bottom {
            return;
        }
        let erased = self.erased_id();
        let blank = Cell::blank(erased);
        let n = n.min(bottom.saturating_sub(y).saturating_add(1));
        if let Some(region) = self.screen().get_mut(y..=bottom) {
            for row in region.iter_mut().take(n) {
                row.cells.fill(blank);
                row.wrapped = false;
                row.prompt = false;
            }
            region.rotate_left(n);
        }
        self.cursor.x = 0;
        self.cursor.pending_wrap = false;
    }

    /// Joins `ch` to the glyph before the cursor when it continues that
    /// glyph's grapheme cluster (Ghostty's `print` with mode 2027): a
    /// variation selector or a code point that widens the cluster makes
    /// the glyph wide (wrapping it when it sits in the last column) or
    /// narrow. False: `ch` starts a glyph of its own.
    pub(super) fn cluster(&mut self, ch: char) -> bool {
        let (y, cursor_x, pending, cols, autowrap) =
            (self.cursor.y, self.cursor.x, self.cursor.pending_wrap, self.cols, self.autowrap);
        let Some(row) = self.screen().get(y) else { return false };
        let left = if autowrap {
            usize::from(!pending)
        } else if cursor_x != cols.saturating_sub(1) {
            1
        } else {
            usize::from(row.cells.get(cursor_x).is_none_or(|c| c.ch == 0))
        };
        let Some(mut x) = cursor_x.checked_sub(left) else { return false };
        if row.cells.get(x).is_some_and(|c| c.kind == WIDE_TAIL) {
            let Some(before) = x.checked_sub(1) else { return false };
            x = before;
        }
        let Some(&cell) = row.cells.get(x) else { return false };
        if cell.ch == 0 {
            return false;
        }
        let is_grapheme = cell.ch & GRAPHEME != 0;
        let is_break = if is_grapheme {
            unicode::is_break(self.graphemes.get(cell.ch & !GRAPHEME), ch)
        } else {
            unicode::is_break_char(char::from_u32(cell.ch).unwrap_or(' '), ch)
        };
        if !is_break {
            let prev = if is_grapheme {
                self.graphemes.get(cell.ch & !GRAPHEME).chars().next_back().unwrap_or(' ')
            } else {
                char::from_u32(cell.ch).unwrap_or(' ')
            };
            let mut at = (y, x);
            match unicode::width_effect(prev, ch) {
                WidthEffect::Ignore => return true,
                WidthEffect::NoChange => {}
                WidthEffect::Wide if cell.kind == WIDE => {}
                WidthEffect::Wide => {
                    let style = self.styles.id(self.cursor.style);
                    self.cursor.x = x;
                    if x == cols.saturating_sub(1) {
                        if !autowrap {
                            return true;
                        }
                        // No room for a wide glyph: a spacer head, and the
                        // glyph again at the next row's start.
                        if let Some(row) = self.screen().get_mut(y) {
                            row.wrapped = true;
                            if let Some(c) = row.cells.get_mut(x) {
                                *c = Cell { ch: 0, style, kind: SPACER_HEAD };
                            }
                        }
                        self.linefeed();
                        self.cursor.x = 0;
                        let y = self.cursor.y;
                        self.clear_wide(y, 0);
                        if let Some(c) = self.screen().get_mut(y).and_then(|r| r.cells.get_mut(0)) {
                            *c = Cell { ch: cell.ch, style, kind: WIDE };
                        }
                        at = (y, 0);
                    } else if let Some(c) =
                        self.screen().get_mut(y).and_then(|r| r.cells.get_mut(x))
                    {
                        c.kind = WIDE;
                    }
                    let (y, x) = at;
                    if x.saturating_add(1) < cols {
                        self.clear_wide(y, x.saturating_add(1));
                        if let Some(c) = self
                            .screen()
                            .get_mut(y)
                            .and_then(|r| r.cells.get_mut(x.saturating_add(1)))
                        {
                            *c = Cell { ch: 0, style, kind: WIDE_TAIL };
                        }
                    }
                    if x.saturating_add(1) >= cols.saturating_sub(1) {
                        self.cursor.x = cols.saturating_sub(1);
                        self.cursor.pending_wrap = true;
                    } else {
                        self.cursor.x = x.saturating_add(2);
                        self.cursor.pending_wrap = false;
                    }
                }
                WidthEffect::Narrow if cell.kind != WIDE => {}
                WidthEffect::Narrow => {
                    if let Some(row) = self.screen().get_mut(y) {
                        if let Some(c) = row.cells.get_mut(x) {
                            c.kind = NARROW;
                        }
                        if let Some(c) = row.cells.get_mut(x.saturating_add(1)) {
                            c.kind = NARROW;
                        }
                    }
                    self.cursor.pending_wrap = false;
                    self.cursor.x = x.saturating_add(1).min(cols.saturating_sub(1));
                }
            }
            let id = if is_grapheme {
                self.graphemes.id_joined_existing(cell.ch & !GRAPHEME, ch)
            } else {
                self.graphemes.id_joined_char(prev, ch)
            };
            let (y, x) = at;
            if let Some(c) = self.screen().get_mut(y).and_then(|r| r.cells.get_mut(x)) {
                c.ch = GRAPHEME | id;
            }
            return true;
        }
        false
    }

    /// With grapheme clustering off (mode 2027 reset): a zero-width code
    /// point joins the glyph before the cursor.
    pub(super) fn combine(&mut self, ch: char) {
        let (y, cursor_x, pending) = (self.cursor.y, self.cursor.x, self.cursor.pending_wrap);
        let mut x = if pending {
            cursor_x
        } else if cursor_x > 0 {
            cursor_x.saturating_sub(1)
        } else {
            return;
        };
        let Some(row) = self.screen().get(y) else { return };
        if row.cells.get(x).is_some_and(|c| c.kind == WIDE_TAIL) && x > 0 {
            x = x.saturating_sub(1);
        }
        let Some(&cell) = row.cells.get(x) else { return };
        if cell.ch == 0 {
            return;
        }
        let id = if cell.ch & GRAPHEME != 0 {
            self.graphemes.id_joined_existing(cell.ch & !GRAPHEME, ch)
        } else {
            self.graphemes.id_joined_char(char::from_u32(cell.ch).unwrap_or(' '), ch)
        };
        if let Some(cell) = self.screen().get_mut(y).and_then(|r| r.cells.get_mut(x)) {
            cell.ch = GRAPHEME | id;
        }
    }
}
