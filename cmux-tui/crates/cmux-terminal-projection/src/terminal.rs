//! The host-width VT model: the screen and scrollback the PTY's bytes draw,
//! with the soft-wrap flag of every row. Only what a reflow needs is kept:
//! cells, styles, wraps, the cursor and the modes the phone's own terminal
//! must follow (key encoding, mouse, bracketed paste), which are passed on.

use std::collections::{BTreeMap, VecDeque};

use crate::csi::{CsiParams, ascii_printable_len};
use crate::held::HeldRows;
use crate::style::{Interner, Style, StyleTable};
use crate::unicode::{self, WidthEffect};

/// A cell holding one narrow glyph (or nothing).
pub const NARROW: u8 = 0;
/// The first cell of a wide glyph.
pub const WIDE: u8 = 1;
/// The second cell of a wide glyph (no glyph of its own).
pub const WIDE_TAIL: u8 = 2;
/// The last cell of a row whose wide glyph went on to the next row.
pub const SPACER_HEAD: u8 = 3;

/// `Cell::ch` with this bit is a grapheme (an index into the grapheme table).
pub const GRAPHEME: u32 = 0x8000_0000;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Cell {
    /// The code point (0: empty), or `GRAPHEME | index`.
    pub ch: u32,
    pub style: u16,
    pub kind: u8,
}

impl Cell {
    pub fn blank(style: u16) -> Cell {
        Cell { ch: 0, style, kind: NARROW }
    }

    pub fn is_empty_or_space(self) -> bool {
        self.ch == 0 || self.ch == u32::from(b' ')
    }

    pub fn width(self) -> usize {
        if self.kind == WIDE { 2 } else { 1 }
    }
}

/// One row: its cells (a history row drops its trailing empty cells) and
/// whether it soft-wraps into the next row.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Row {
    pub cells: Vec<Cell>,
    pub wrapped: bool,
    /// A shell prompt (or its continuation) is on this row, by OSC 133
    /// marks: `ED 2` here moves the screen into the scrollback, as Ghostty does.
    pub prompt: bool,
}

/// What the cursor writes, by OSC 133 (shell integration) marks.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum Semantic {
    #[default]
    Output,
    Prompt,
    Input,
}

#[derive(Clone, Copy, Debug, Default)]
struct Cursor {
    x: usize,
    y: usize,
    pending_wrap: bool,
    style: Style,
}

#[derive(Clone, Copy, Debug, Default)]
struct Saved {
    x: usize,
    y: usize,
    pending_wrap: bool,
    style: Style,
    origin: bool,
    charsets: [bool; 2],
    shift_out: bool,
}

/// DEC private modes the model follows itself; every other one is passed on
/// to the phone's terminal (and repeated after its reset).
const OWN_MODES: &[u16] = &[3, 6, 7, 25, 47, 69, 1047, 1048, 1049, 2026];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum State {
    Ground,
    Escape,
    Csi,
    Osc,
    OscEscape,
    Dcs,
    DcsEscape,
    /// SOS, PM, APC: dropped.
    Ignore,
    IgnoreEscape,
}

/// The longest escape sequence kept; longer ones are dropped (a stray image).
const MAX_SEQUENCE: usize = 64 * 1024;

pub struct Terminal {
    pub cols: usize,
    pub rows: usize,
    primary: Vec<Row>,
    alt: Vec<Row>,
    alt_active: bool,
    /// Primary-screen rows that scrolled off the top, oldest first.
    pub history: VecDeque<Row>,
    /// Rows dropped from the front of `history` (its limit) since the last reset.
    pub history_dropped: u64,
    /// Rows ever pushed to `history`, never reset (a clear or `ESC c`
    /// keeps counting): what a view has not painted yet is the difference.
    pub history_pushed: u64,
    history_limit: usize,
    cursor: Cursor,
    /// The primary screen's cursor while the alternate screen is up.
    primary_cursor: Cursor,
    saved: [Saved; 2],
    scroll_top: usize,
    scroll_bottom: usize,
    autowrap: bool,
    origin: bool,
    insert: bool,
    newline_mode: bool,
    pub cursor_visible: bool,
    /// G0 and G1 are DEC special graphics.
    charsets: [bool; 2],
    shift_out: bool,
    last_printed: Option<(u32, usize)>,
    pub styles: StyleTable,
    pub graphemes: Interner,
    /// Hyperlinks: `params;uri` of OSC 8.
    pub links: Interner,
    // Passed on to the phone's terminal.
    modes: BTreeMap<u16, bool>,
    /// Cached DEC mode 2027 (grapheme clustering, on by default).
    grapheme_clustering: bool,
    keypad_application: bool,
    cursor_shape: Option<Vec<u8>>,
    kitty_flags: VecDeque<u32>,
    title: Option<Vec<u8>>,
    /// Sequences for the phone's terminal as they came (modes, titles, bells).
    pub passthrough: Vec<u8>,
    /// Answers for the program (cursor and size reports in host cells).
    pub replies: Vec<u8>,
    /// The private mode the alternate screen was entered with (47, 1047 or
    /// 1049), for the phone's terminal to enter it the same way.
    pub alt_mode: u16,
    /// What the alternate screen's app moved off its screen
    /// ([`crate::held`]), for a pan the phone paints itself.
    pub held: HeldRows,
    /// The scrollback or every row changed in a way a diff cannot follow
    /// (RIS, ED 3, a host resize): the view starts over.
    pub reset_needed: bool,
    /// Counts the primary screen's clears and switches between screens:
    /// after one, the host's screen lays out the rows again.
    pub screen_cleared: u64,
    /// An OSC 133 prompt or input mark was seen (Ghostty's `semantic_prompt.seen`).
    prompt_seen: bool,
    semantic: Semantic,
    /// Input ends at the end of its line (OSC 133;I).
    semantic_clear_eol: bool,
    // Parser.
    state: State,
    seq: Vec<u8>,
    utf8: [u8; 4],
    utf8_len: usize,
    utf8_need: usize,
}

impl Terminal {
    pub fn new(cols: usize, rows: usize, history_limit: usize) -> Terminal {
        let cols = cols.max(1);
        let rows = rows.max(1);
        Terminal {
            cols,
            rows,
            primary: blank_rows(cols, rows),
            alt: blank_rows(cols, rows),
            alt_active: false,
            history: VecDeque::new(),
            history_dropped: 0,
            history_pushed: 0,
            history_limit,
            cursor: Cursor::default(),
            primary_cursor: Cursor::default(),
            saved: [Saved::default(); 2],
            scroll_top: 0,
            scroll_bottom: rows - 1,
            autowrap: true,
            origin: false,
            insert: false,
            newline_mode: false,
            cursor_visible: true,
            charsets: [false; 2],
            shift_out: false,
            last_printed: None,
            styles: StyleTable::default(),
            graphemes: Interner::default(),
            links: Interner::default(),
            modes: BTreeMap::new(),
            grapheme_clustering: true,
            keypad_application: false,
            cursor_shape: None,
            kitty_flags: VecDeque::new(),
            title: None,
            passthrough: Vec::new(),
            replies: Vec::new(),
            alt_mode: 1049,
            held: HeldRows::default(),
            reset_needed: true,
            screen_cleared: 0,
            prompt_seen: false,
            semantic: Semantic::Output,
            semantic_clear_eol: false,
            state: State::Ground,
            seq: Vec::new(),
            utf8: [0; 4],
            utf8_len: 0,
            utf8_need: 0,
        }
    }

    /// About how many bytes the model holds: its rows' cells (history,
    /// both screens) and the grapheme table. A warm terminal keeps one
    /// of these per phone page (Aziz, cmux#42219, "Memory"); the bound is
    /// pinned by `tests/projection.rs` `a_full_history_stays_within_its_memory_bound`.
    pub fn footprint(&self) -> usize {
        let row = |r: &Row| size_of::<Row>() + r.cells.capacity() * size_of::<Cell>();
        size_of::<Terminal>()
            + self.history.iter().map(row).sum::<usize>()
            + self.history.capacity().saturating_sub(self.history.len()) * size_of::<Row>()
            + self.primary.iter().map(row).sum::<usize>()
            + self.alt.iter().map(row).sum::<usize>()
            + self.graphemes.footprint()
    }

    pub fn is_alternate(&self) -> bool {
        self.alt_active
    }

    /// The window title the program set last (OSC 0 or 2), as text: the
    /// fit policy's program name (`fit_policy::program_key`).
    pub fn title_text(&self) -> Option<String> {
        let seq = self.title.as_deref()?;
        let end = if seq.ends_with(b"\x07") { seq.len() - 1 } else { seq.len().saturating_sub(2) };
        let body = seq.get(2..end.max(2)).unwrap_or_default();
        let text = body.splitn(2, |&b| b == b';').nth(1).unwrap_or_default();
        Some(String::from_utf8_lossy(text).into_owned())
    }

    /// The primary screen's rows.
    pub fn primary_rows(&self) -> &[Row] {
        &self.primary
    }

    /// The primary screen's cursor (column, row), also while the alternate
    /// screen is up.
    pub fn primary_cursor(&self) -> (usize, usize) {
        let cursor = if self.alt_active { self.primary_cursor } else { self.cursor };
        (cursor.x, cursor.y)
    }

    /// The rows of the screen in use (the alternate one while it is up).
    pub fn screen_rows(&self) -> &[Row] {
        if self.alt_active { &self.alt } else { &self.primary }
    }

    /// The end of a batch of bytes on the alternate screen: the held rows
    /// infer what a repaint moved ([`HeldRows::observe`]), unless the app
    /// marks its frames (then only a whole frame is compared).
    pub fn observe_held(&mut self) {
        if self.alt_active && !self.held.framed() {
            self.held.observe(&self.alt);
        }
    }

    /// The scroll region's first and last rows (0-based, inclusive).
    pub fn scroll_region(&self) -> (usize, usize) {
        (self.scroll_top, self.scroll_bottom.min(self.rows - 1))
    }

    /// The app asked for mouse reports (X10, normal, button or any motion):
    /// a wheel is its own, so a pan goes to it as a wheel.
    pub fn mouse_reporting(&self) -> bool {
        [9, 1000, 1002, 1003].iter().any(|mode| self.modes.get(mode).copied().unwrap_or(false))
    }

    /// Sequences that put a terminal whose cells match this one in the same
    /// drawing state: origin mode, the cursor, its pen, character sets and
    /// visibility (a pending wrap is not restored).
    pub fn write_pen(&self, out: &mut Vec<u8>) {
        let mut y = self.cursor.y;
        if self.origin {
            out.extend_from_slice(b"\x1b[?6h");
            y = y.saturating_sub(self.scroll_top);
        }
        out.extend_from_slice(format!("\x1b[{};{}H", y + 1, self.cursor.x + 1).as_bytes());
        crate::project::write_style(self, out, None, self.cursor.style);
        if self.charsets[0] {
            out.extend_from_slice(b"\x1b(0");
        }
        if self.charsets[1] {
            out.extend_from_slice(b"\x1b)0");
        }
        if self.shift_out {
            out.push(0x0e);
        }
        if self.cursor_visible {
            out.extend_from_slice(b"\x1b[?25h");
        }
    }

    /// The cursor (column, row) on the screen in use.
    pub fn cursor(&self) -> (usize, usize) {
        (self.cursor.x, self.cursor.y)
    }

    /// The host's grid changed (its PTY was resized). Rows are cut or added
    /// without a reflow: the host's own replay follows a resize.
    pub fn resize(&mut self, cols: usize, rows: usize) {
        let cols = cols.max(1);
        let rows = rows.max(1);
        if cols == self.cols && rows == self.rows {
            return;
        }
        let primary_cursor_y = if self.alt_active { self.primary_cursor.y } else { self.cursor.y };
        // Rows above a cursor that no longer fits go to the scrollback.
        let push = (primary_cursor_y + 1).saturating_sub(rows);
        let overflow: Vec<_> = self.primary.drain(..push).collect();
        for row in overflow {
            self.push_history(row);
        }
        for (screen, keep) in [(&mut self.primary, true), (&mut self.alt, false)] {
            let _ = keep;
            screen.truncate(rows);
            while screen.len() < rows {
                screen.push(Row::default());
            }
            for row in screen.iter_mut() {
                fit(row, cols);
            }
        }
        self.held.clear();
        self.cols = cols;
        self.rows = rows;
        self.scroll_top = 0;
        self.scroll_bottom = rows - 1;
        if self.alt_active {
            self.primary_cursor.y = self.primary_cursor.y.saturating_sub(push);
        } else {
            self.cursor.y = self.cursor.y.saturating_sub(push);
        }
        for cursor in [&mut self.cursor, &mut self.primary_cursor] {
            cursor.x = cursor.x.min(cols - 1);
            cursor.y = cursor.y.min(rows - 1);
            cursor.pending_wrap = false;
        }
        self.reset_needed = true;
    }

    /// Sequences that bring a reset terminal to this one's passed-on modes.
    pub fn write_modes(&self, out: &mut Vec<u8>) {
        for (mode, on) in &self.modes {
            out.extend_from_slice(
                format!("\x1b[?{mode}{}", if *on { 'h' } else { 'l' }).as_bytes(),
            );
        }
        if self.keypad_application {
            out.extend_from_slice(b"\x1b=");
        }
        if let Some(shape) = &self.cursor_shape {
            out.extend_from_slice(shape);
        }
        if let Some(&flags) = self.kitty_flags.back() {
            out.extend_from_slice(format!("\x1b[>{flags}u").as_bytes());
        }
        if let Some(title) = &self.title {
            out.extend_from_slice(title);
        }
    }

    // MARK: Parser

    /// Parses one byte.
    pub fn advance(&mut self, byte: u8) {
        match self.state {
            State::Ground => self.ground(byte),
            State::Escape => self.escape(byte),
            State::Csi => {
                self.seq.push(byte);
                if (0x40..=0x7e).contains(&byte) {
                    self.state = State::Ground;
                    let seq = std::mem::take(&mut self.seq);
                    self.csi(&seq);
                    self.seq = seq;
                    self.seq.clear();
                } else if byte == 0x1b {
                    // An ESC inside a CSI starts over.
                    self.seq.clear();
                    self.seq.push(0x1b);
                    self.state = State::Escape;
                } else if byte < 0x20 {
                    // C0 controls inside CSI act at once.
                    self.seq.pop();
                    self.execute(byte);
                } else if self.seq.len() > 256 {
                    self.seq.clear();
                    self.state = State::Ground;
                }
            }
            State::Osc => match byte {
                0x07 => {
                    self.seq.push(byte);
                    self.finish_osc();
                }
                0x1b => self.state = State::OscEscape,
                _ => self.push_seq(byte),
            },
            State::OscEscape => {
                if byte == b'\\' {
                    self.seq.extend_from_slice(b"\x1b\\");
                    self.finish_osc();
                } else {
                    self.seq.clear();
                    self.state = State::Escape;
                    self.seq.push(0x1b);
                    self.escape(byte);
                }
            }
            State::Dcs => match byte {
                0x1b => self.state = State::DcsEscape,
                _ => self.push_seq(byte),
            },
            State::DcsEscape => {
                if byte == b'\\' {
                    self.seq.extend_from_slice(b"\x1b\\");
                    // DCS queries (XTGETTCAP, DECRQSS) are answered by the phone's terminal.
                    let seq = std::mem::take(&mut self.seq);
                    self.passthrough.extend_from_slice(&seq);
                    self.seq = seq;
                    self.seq.clear();
                    self.state = State::Ground;
                } else {
                    self.seq.clear();
                    self.seq.push(0x1b);
                    self.state = State::Escape;
                    self.escape(byte);
                }
            }
            State::Ignore => {
                if byte == 0x1b {
                    self.state = State::IgnoreEscape;
                } else if byte == 0x07 {
                    self.state = State::Ground;
                }
            }
            State::IgnoreEscape => {
                if byte == b'\\' {
                    self.state = State::Ground;
                } else {
                    self.state = State::Ignore;
                }
            }
        }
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
            let end = x + take;
            if let Some(row) = self.screen().get_mut(y) {
                // Only wide glyphs straddling the overwritten slice boundaries
                // can have an untouched other half; interior pairs are overwritten whole.
                if x > 0
                    && row.cells.get(x).is_some_and(|c| c.kind == WIDE_TAIL)
                    && let Some(prev) = row.cells.get_mut(x - 1)
                {
                    *prev = Cell::blank(prev.style);
                }
                if end < cols
                    && row.cells.get(end - 1).is_some_and(|c| c.kind == WIDE)
                    && let Some(next_cell) = row.cells.get_mut(end)
                {
                    *next_cell = Cell::blank(next_cell.style);
                }
                if let (Some(dst), Some(src)) = (row.cells.get_mut(x..end), rest.get(..take)) {
                    for (cell, &byte) in dst.iter_mut().zip(src) {
                        *cell = Cell { ch: u32::from(byte), style, kind: NARROW };
                    }
                }
            }
            if end >= cols {
                self.cursor.x = cols - 1;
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

    fn push_seq(&mut self, byte: u8) {
        if self.seq.len() < MAX_SEQUENCE {
            self.seq.push(byte);
        } else {
            self.seq.clear();
            self.state = State::Ignore;
        }
    }

    fn ground(&mut self, byte: u8) {
        if self.utf8_need > 0 {
            if byte & 0xc0 == 0x80 {
                if let Some(slot) = self.utf8.get_mut(self.utf8_len) {
                    *slot = byte;
                }
                self.utf8_len += 1;
                if self.utf8_len == self.utf8_need {
                    let ch =
                        std::str::from_utf8(self.utf8.get(..self.utf8_len).unwrap_or_default())
                            .ok()
                            .and_then(|s| s.chars().next())
                            .unwrap_or('\u{fffd}');
                    self.utf8_need = 0;
                    self.utf8_len = 0;
                    self.print(ch);
                }
                return;
            }
            self.utf8_need = 0;
            self.utf8_len = 0;
            self.print('\u{fffd}');
        }
        match byte {
            0x1b => {
                self.seq.clear();
                self.seq.push(0x1b);
                self.state = State::Escape;
            }
            0x00..=0x1f | 0x7f => self.execute(byte),
            0x20..=0x7e => self.print(char::from(byte)),
            _ => {
                let need = match byte {
                    0xc2..=0xdf => 2,
                    0xe0..=0xef => 3,
                    0xf0..=0xf4 => 4,
                    _ => 0,
                };
                if need == 0 {
                    self.print('\u{fffd}');
                } else {
                    self.utf8[0] = byte;
                    self.utf8_len = 1;
                    self.utf8_need = need;
                }
            }
        }
    }

    fn escape(&mut self, byte: u8) {
        self.seq.push(byte);
        match byte {
            b'[' => {
                self.state = State::Csi;
                return;
            }
            b']' => {
                self.state = State::Osc;
                return;
            }
            b'P' => {
                self.state = State::Dcs;
                return;
            }
            b'X' | b'^' | b'_' => {
                self.state = State::Ignore;
                return;
            }
            0x20..=0x2f => return, // intermediates
            0x18 | 0x1a => {
                self.state = State::Ground;
                return;
            }
            0x00..=0x1f => {
                self.seq.pop();
                self.execute(byte);
                return;
            }
            _ => {}
        }
        self.state = State::Ground;
        let intermediate =
            if self.seq.len() > 2 { self.seq.get(1).copied().unwrap_or(0) } else { 0 };
        match (intermediate, byte) {
            (b'(', b'0') => self.charsets[0] = true,
            (b'(', _) => self.charsets[0] = false,
            (b')', b'0') => self.charsets[1] = true,
            (b')', _) => self.charsets[1] = false,
            (0, b'7') => self.save_cursor(),
            (0, b'8') => self.restore_cursor(),
            (0, b'D') => self.linefeed(),
            (0, b'E') => {
                self.carriage_return();
                self.linefeed();
            }
            (0, b'M') => self.reverse_index(),
            (0, b'c') => self.full_reset(),
            (0, b'=') => {
                self.keypad_application = true;
                self.passthrough.extend_from_slice(b"\x1b=");
            }
            (0, b'>') => {
                self.keypad_application = false;
                self.passthrough.extend_from_slice(b"\x1b>");
            }
            _ => {}
        }
        self.seq.clear();
    }

    fn execute(&mut self, byte: u8) {
        match byte {
            0x07 => self.passthrough.push(0x07),
            0x08 => {
                if self.cursor.pending_wrap {
                    self.cursor.pending_wrap = false;
                } else if self.cursor.x > 0 {
                    self.cursor.x -= 1;
                }
            }
            0x09 => {
                self.cursor.pending_wrap = false;
                self.cursor.x = ((self.cursor.x / 8 + 1) * 8).min(self.cols - 1);
            }
            0x0a..=0x0c => {
                if self.newline_mode {
                    self.carriage_return();
                }
                self.linefeed();
                self.semantic_next_row(false);
            }
            0x0d => self.carriage_return(),
            0x0e => self.shift_out = true,
            0x0f => self.shift_out = false,
            _ => {}
        }
    }

    fn finish_osc(&mut self) {
        self.state = State::Ground;
        let seq = std::mem::take(&mut self.seq);
        // `ESC ]` .. body .. (BEL | ESC \)
        let end = if seq.ends_with(b"\x07") { seq.len() - 1 } else { seq.len() - 2 };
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

    fn csi(&mut self, seq: &[u8]) {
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
        while end > start && head.get(end - 1).is_some_and(|b| (0x20..=0x2f).contains(b)) {
            end -= 1;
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
            (0, 0, b'G' | b'`') => self.set_column(n(0) - 1),
            (0, 0, b'H' | b'f') => self.cursor_position(n(0) - 1, n(1) - 1),
            (0, 0, b'd') => {
                let x = self.cursor.x;
                self.cursor_position(n(0) - 1, x);
            }
            (0, 0, b'I') => {
                for _ in 0..n(0) {
                    self.execute(0x09);
                }
            }
            (0, 0, b'Z') => {
                self.cursor.pending_wrap = false;
                for _ in 0..n(0) {
                    self.cursor.x =
                        if self.cursor.x == 0 { 0 } else { (self.cursor.x - 1) / 8 * 8 };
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
                    for _ in 0..n(0).min(self.cols * self.rows) {
                        self.print(ch);
                    }
                }
            }
            (0, 0, b'r') => {
                let top = n(0) - 1;
                let bottom = if p(1) == 0 { self.rows - 1 } else { usize::from(p(1)) - 1 };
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
        self.screen_cleared += 1;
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
        self.scroll_bottom = self.rows - 1;
    }

    fn full_reset(&mut self) {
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

    // MARK: Cursor

    fn report_position(&self) -> (usize, usize) {
        let row = if self.origin { self.cursor.y - self.scroll_top } else { self.cursor.y };
        (row + 1, self.cursor.x + 1)
    }

    fn carriage_return(&mut self) {
        self.cursor.x = 0;
        self.cursor.pending_wrap = false;
    }

    fn cursor_up(&mut self, n: usize) {
        let top = if self.cursor.y >= self.scroll_top { self.scroll_top } else { 0 };
        self.cursor.y = self.cursor.y.saturating_sub(n).max(top);
        self.cursor.pending_wrap = false;
    }

    fn cursor_down(&mut self, n: usize) {
        let bottom =
            if self.cursor.y <= self.scroll_bottom { self.scroll_bottom } else { self.rows - 1 };
        self.cursor.y = (self.cursor.y + n).min(bottom);
        self.cursor.pending_wrap = false;
    }

    fn cursor_forward(&mut self, n: usize) {
        self.cursor.x = (self.cursor.x + n).min(self.cols - 1);
        self.cursor.pending_wrap = false;
    }

    fn cursor_back(&mut self, n: usize) {
        self.cursor.x = self.cursor.x.saturating_sub(n);
        self.cursor.pending_wrap = false;
    }

    fn set_column(&mut self, x: usize) {
        self.cursor.x = x.min(self.cols - 1);
        self.cursor.pending_wrap = false;
    }

    fn cursor_position(&mut self, row: usize, col: usize) {
        let (top, bottom) =
            if self.origin { (self.scroll_top, self.scroll_bottom) } else { (0, self.rows - 1) };
        self.cursor.y = (top + row).min(bottom);
        self.cursor.x = col.min(self.cols - 1);
        self.cursor.pending_wrap = false;
    }

    fn save_cursor(&mut self) {
        let slot = usize::from(self.alt_active);
        let saved = Saved {
            x: self.cursor.x,
            y: self.cursor.y,
            pending_wrap: self.cursor.pending_wrap,
            style: self.cursor.style,
            origin: self.origin,
            charsets: self.charsets,
            shift_out: self.shift_out,
        };
        if let Some(slot) = self.saved.get_mut(slot) {
            *slot = saved;
        }
    }

    fn restore_cursor(&mut self) {
        let saved = self.saved.get(usize::from(self.alt_active)).copied().unwrap_or_default();
        self.cursor.x = saved.x.min(self.cols - 1);
        self.cursor.y = saved.y.min(self.rows - 1);
        self.cursor.pending_wrap = saved.pending_wrap;
        self.cursor.style = saved.style;
        self.origin = saved.origin;
        self.charsets = saved.charsets;
        self.shift_out = saved.shift_out;
    }

    // MARK: Drawing

    fn screen(&mut self) -> &mut Vec<Row> {
        if self.alt_active { &mut self.alt } else { &mut self.primary }
    }

    fn erased_id(&mut self) -> u16 {
        let style = self.cursor.style.erased();
        self.styles.id(style)
    }

    fn print(&mut self, ch: char) {
        let special = self.charsets.get(usize::from(self.shift_out)).copied().unwrap_or(false);
        let ch = if special { dec_special(ch) } else { ch };
        // Grapheme clustering (mode 2027, on by default as in Ghostty): a
        // code point that does not start a cluster joins the glyph before
        // the cursor, whatever its width, as Ghostty's `print` does. Only
        // code points past U+00FF are checked, as there.
        let clustering = self.grapheme_clustering;
        if clustering && u32::from(ch) > 0xFF && self.cursor.x > 0 && self.cluster(ch) {
            return;
        }
        let width = unicode::width(ch);
        if width == 0 {
            if !clustering {
                self.combine(ch);
            }
            return;
        }
        let cols = self.cols;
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
        if width == 2 && cols < 2 {
            return;
        }
        if width == 2 && self.cursor.x == cols - 1 {
            if !self.autowrap {
                return;
            }
            let (x, y) = (self.cursor.x, self.cursor.y);
            let erased = self.erased_id();
            self.clear_wide(y, x);
            if let Some(row) = self.screen().get_mut(y) {
                if let Some(cell) = row.cells.get_mut(x) {
                    *cell = Cell { ch: 0, style: erased, kind: SPACER_HEAD };
                }
                row.wrapped = true;
            }
            self.linefeed();
            self.cursor.x = 0;
        }
        let style = self.styles.id(self.cursor.style);
        let (x, y) = (self.cursor.x, self.cursor.y);
        if self.insert
            && let Some(row) = self.screen().get_mut(y)
        {
            for _ in 0..width {
                row.cells.insert(x, Cell::blank(0));
            }
            row.cells.truncate(cols);
        }
        if let Some(row) = self.screen().get_mut(y) {
            // Clear partner of any wide glyph straddling the overwritten cell(s).
            if x > 0
                && row.cells.get(x).is_some_and(|c| c.kind == WIDE_TAIL)
                && let Some(prev) = row.cells.get_mut(x - 1)
            {
                *prev = Cell::blank(prev.style);
            }
            let last_x = x + width - 1;
            if last_x + 1 < cols
                && row.cells.get(last_x).is_some_and(|c| c.kind == WIDE)
                && let Some(next_cell) = row.cells.get_mut(last_x + 1)
            {
                *next_cell = Cell::blank(next_cell.style);
            }
            if let Some(cell) = row.cells.get_mut(x) {
                *cell =
                    Cell { ch: u32::from(ch), style, kind: if width == 2 { WIDE } else { NARROW } };
            }
            if width == 2
                && let Some(cell) = row.cells.get_mut(x + 1)
            {
                *cell = Cell { ch: 0, style, kind: WIDE_TAIL };
            }
        }
        self.last_printed = Some((u32::from(ch), width));
        let next = x + width;
        if next >= cols {
            self.cursor.x = cols - 1;
            self.cursor.pending_wrap = self.autowrap;
        } else {
            self.cursor.x = next;
        }
    }

    /// Joins `ch` to the glyph before the cursor when it continues that
    /// glyph's grapheme cluster (Ghostty's `print` with mode 2027): a
    /// variation selector or a code point that widens the cluster makes
    /// the glyph wide (wrapping it when it sits in the last column) or
    /// narrow. False: `ch` starts a glyph of its own.
    fn cluster(&mut self, ch: char) -> bool {
        let (y, cursor_x, pending, cols, autowrap) =
            (self.cursor.y, self.cursor.x, self.cursor.pending_wrap, self.cols, self.autowrap);
        let Some(row) = self.screen().get(y) else { return false };
        let left = if autowrap {
            usize::from(!pending)
        } else if cursor_x != cols - 1 {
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
                    if x == cols - 1 {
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
                    if x + 1 < cols {
                        self.clear_wide(y, x + 1);
                        if let Some(c) =
                            self.screen().get_mut(y).and_then(|r| r.cells.get_mut(x + 1))
                        {
                            *c = Cell { ch: 0, style, kind: WIDE_TAIL };
                        }
                    }
                    if x + 1 >= cols - 1 {
                        self.cursor.x = cols - 1;
                        self.cursor.pending_wrap = true;
                    } else {
                        self.cursor.x = x + 2;
                        self.cursor.pending_wrap = false;
                    }
                }
                WidthEffect::Narrow if cell.kind != WIDE => {}
                WidthEffect::Narrow => {
                    if let Some(row) = self.screen().get_mut(y) {
                        if let Some(c) = row.cells.get_mut(x) {
                            c.kind = NARROW;
                        }
                        if let Some(c) = row.cells.get_mut(x + 1) {
                            c.kind = NARROW;
                        }
                    }
                    self.cursor.pending_wrap = false;
                    self.cursor.x = (x + 1).min(cols - 1);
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
    fn combine(&mut self, ch: char) {
        let (y, cursor_x, pending) = (self.cursor.y, self.cursor.x, self.cursor.pending_wrap);
        let mut x = if pending {
            cursor_x
        } else if cursor_x > 0 {
            cursor_x - 1
        } else {
            return;
        };
        let Some(row) = self.screen().get(y) else { return };
        if row.cells.get(x).is_some_and(|c| c.kind == WIDE_TAIL) && x > 0 {
            x -= 1;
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

    /// A cell's UTF-8 bytes, appended without allocating.
    pub fn write_cell(&self, cell: Cell, out: &mut Vec<u8>) {
        if cell.ch & GRAPHEME != 0 {
            out.extend_from_slice(self.graphemes.get(cell.ch & !GRAPHEME).as_bytes());
        } else if cell.ch < 0x80 {
            out.push(cell.ch as u8);
        } else if let Some(c) = char::from_u32(cell.ch) {
            let mut buf = [0; 4];
            out.extend_from_slice(c.encode_utf8(&mut buf).as_bytes());
        }
    }

    pub fn cell_text(&self, cell: Cell) -> String {
        if cell.ch & GRAPHEME != 0 {
            self.graphemes.get(cell.ch & !GRAPHEME).to_string()
        } else {
            char::from_u32(cell.ch).map_or_else(String::new, String::from)
        }
    }

    /// Writing over half of a wide glyph clears its other half.
    fn clear_wide(&mut self, y: usize, x: usize) {
        let cols = self.cols;
        let Some(row) = self.screen().get_mut(y) else { return };
        let Some(kind) = row.cells.get(x).map(|c| c.kind) else { return };
        let other = match kind {
            WIDE_TAIL if x > 0 => row.cells.get_mut(x - 1),
            WIDE if x + 1 < cols => row.cells.get_mut(x + 1),
            _ => None,
        };
        if let Some(cell) = other {
            *cell = Cell::blank(cell.style);
        }
    }

    fn linefeed(&mut self) {
        self.cursor.pending_wrap = false;
        if self.cursor.y == self.scroll_bottom {
            self.scroll_up(1);
        } else if self.cursor.y < self.rows - 1 {
            self.cursor.y += 1;
        }
    }

    fn reverse_index(&mut self) {
        self.cursor.pending_wrap = false;
        if self.cursor.y == self.scroll_top {
            self.scroll_down(1);
        } else if self.cursor.y > 0 {
            self.cursor.y -= 1;
        }
    }

    /// Rows of the scroll region move up `n`; on the primary screen, rows
    /// leaving a region that starts at the top go to the scrollback.
    fn scroll_up(&mut self, n: usize) {
        let (top, bottom, cols) = (self.scroll_top, self.scroll_bottom, self.cols);
        let n = n.min(bottom - top + 1);
        let erased = self.erased_id();
        let to_history = !self.alt_active && top == 0;
        let blank = Cell::blank(erased);
        if to_history {
            for i in 0..n {
                if let Some(row) = self.primary.get_mut(i) {
                    let keep =
                        row.cells.iter().rposition(|c| *c != Cell::default()).map_or(0, |k| k + 1);
                    let wrapped = row.wrapped;
                    let prompt = row.prompt;
                    self.history_pushed += 1;
                    if self.history_limit == 0 {
                        self.history_dropped += 1;
                    } else {
                        let mut reused = None;
                        if self.history.len() >= self.history_limit {
                            while self.history.len() > self.history_limit {
                                self.history.pop_front();
                                self.history_dropped += 1;
                            }
                            if let Some(mut front) = self.history.pop_front() {
                                self.history_dropped += 1;
                                if front.cells.capacity() == keep {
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

    fn scroll_down(&mut self, n: usize) {
        let (top, bottom) = (self.scroll_top, self.scroll_bottom);
        let n = n.min(bottom - top + 1);
        let erased = self.erased_id();
        let blank = Cell::blank(erased);
        if let Some(region) = self.screen().get_mut(top..=bottom) {
            let len = region.len();
            for row in region.iter_mut().skip(len - n) {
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

    fn push_history(&mut self, mut row: Row) {
        let keep = row.cells.iter().rposition(|c| *c != Cell::default()).map_or(0, |i| i + 1);
        row.cells.truncate(keep);
        row.cells.shrink_to_fit();
        self.history.push_back(row);
        self.history_pushed += 1;
        while self.history.len() > self.history_limit {
            self.history.pop_front();
            self.history_dropped += 1;
        }
    }

    fn erase_display(&mut self, mode: u16) {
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
                for row in self.screen().get_mut(y + 1..rows).unwrap_or_default() {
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
                    self.screen_cleared += 1;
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
    fn semantic_next_row(&mut self, wrap: bool) {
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

    fn erase_line(&mut self, mode: u16) {
        let erased = self.erased_id();
        let (x, y, cols) = (self.cursor.x, self.cursor.y, self.cols);
        let range = match mode {
            0 => x..cols,
            1 => 0..x + 1,
            2 => 0..cols,
            _ => return,
        };
        self.clear_wide(y, range.start);
        self.clear_wide(y, range.end - 1);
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
        let end = (x + n).min(cols);
        self.clear_wide(y, x);
        self.clear_wide(y, end - 1);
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
        for _ in 0..n.min(cols - x) {
            row.cells.insert(x, Cell::blank(erased));
        }
        row.cells.truncate(cols);
        if let Some(cell) = row.cells.get_mut(cols - 1)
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
        let n = n.min(cols - x);
        let Some(row) = self.screen().get_mut(y) else { return };
        row.cells.drain(x..x + n);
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
        let n = n.min(bottom - y + 1);
        if let Some(region) = self.screen().get_mut(y..=bottom) {
            let len = region.len();
            for row in region.iter_mut().skip(len - n) {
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
        let n = n.min(bottom - y + 1);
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
}

fn blank_row(cols: usize, style: u16) -> Row {
    Row { cells: vec![Cell::blank(style); cols], wrapped: false, prompt: false }
}

fn blank_rows(cols: usize, rows: usize) -> Vec<Row> {
    (0..rows).map(|_| blank_row(cols, 0)).collect()
}

fn fit(row: &mut Row, cols: usize) {
    row.cells.resize(cols, Cell::default());
    if let Some(last) = row.cells.last_mut()
        && last.kind == WIDE
    {
        *last = Cell::default();
    }
    if row.cells.len() < cols || cols == 0 {
        row.wrapped = false;
    }
}

/// DEC special graphics (`ESC ( 0`): line drawing for ASCII.
fn dec_special(ch: char) -> char {
    match ch {
        '`' => '◆',
        'a' => '▒',
        'f' => '°',
        'g' => '±',
        'j' => '┘',
        'k' => '┐',
        'l' => '┌',
        'm' => '└',
        'n' => '┼',
        'o' => '⎺',
        'p' => '⎻',
        'q' => '─',
        'r' => '⎼',
        's' => '⎽',
        't' => '├',
        'u' => '┤',
        'v' => '┴',
        'w' => '┬',
        'x' => '│',
        'y' => '≤',
        'z' => '≥',
        '{' => 'π',
        '|' => '≠',
        '}' => '£',
        '~' => '·',
        _ => ch,
    }
}

#[path = "terminal_fast.rs"]
mod fast;

#[cfg(test)]
#[path = "terminal_tests.rs"]
mod tests;

#[cfg(any(test, feature = "reference"))]
#[path = "terminal_reference.rs"]
pub mod reference;
