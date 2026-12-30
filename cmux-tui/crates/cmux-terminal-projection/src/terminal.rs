//! The host-width VT model: the screen and scrollback the PTY's bytes draw,
//! with the soft-wrap flag of every row. Only what a reflow needs is kept:
//! cells, styles, wraps, the cursor and the modes the phone's own terminal
//! must follow (key encoding, mouse, bracketed paste), which are passed on.

use std::collections::{BTreeMap, VecDeque};

use crate::held::HeldRows;
use crate::style::{Interner, Style, StyleTable};
use crate::unicode;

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
            scroll_bottom: rows.saturating_sub(1),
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
        let row = |r: &Row| {
            size_of::<Row>().saturating_add(r.cells.capacity().saturating_mul(size_of::<Cell>()))
        };
        size_of::<Terminal>()
            .saturating_add(self.history.iter().map(row).sum::<usize>())
            .saturating_add(
                self.history
                    .capacity()
                    .saturating_sub(self.history.len())
                    .saturating_mul(size_of::<Row>()),
            )
            .saturating_add(self.primary.iter().map(row).sum::<usize>())
            .saturating_add(self.alt.iter().map(row).sum::<usize>())
            .saturating_add(self.graphemes.footprint())
    }

    pub fn is_alternate(&self) -> bool {
        self.alt_active
    }

    /// The window title the program set last (OSC 0 or 2), as text: the
    /// fit policy's program name (`fit_policy::program_key`).
    pub fn title_text(&self) -> Option<String> {
        let seq = self.title.as_deref()?;
        let end = if seq.ends_with(b"\x07") {
            seq.len().saturating_sub(1)
        } else {
            seq.len().saturating_sub(2)
        };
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
        (self.scroll_top, self.scroll_bottom.min(self.rows.saturating_sub(1)))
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
        out.extend_from_slice(
            format!("\x1b[{};{}H", y.saturating_add(1), self.cursor.x.saturating_add(1)).as_bytes(),
        );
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
        let push = primary_cursor_y.saturating_add(1).saturating_sub(rows);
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
        self.scroll_bottom = rows.saturating_sub(1);
        if self.alt_active {
            self.primary_cursor.y = self.primary_cursor.y.saturating_sub(push);
        } else {
            self.cursor.y = self.cursor.y.saturating_sub(push);
        }
        for cursor in [&mut self.cursor, &mut self.primary_cursor] {
            cursor.x = cursor.x.min(cols.saturating_sub(1));
            cursor.y = cursor.y.min(rows.saturating_sub(1));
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
                self.utf8_len = self.utf8_len.saturating_add(1);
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
                    self.cursor.x = self.cursor.x.saturating_sub(1);
                }
            }
            0x09 => {
                self.cursor.pending_wrap = false;
                self.cursor.x = (self.cursor.x / 8)
                    .saturating_add(1)
                    .saturating_mul(8)
                    .min(self.cols.saturating_sub(1));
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

    // MARK: Cursor

    fn report_position(&self) -> (usize, usize) {
        let row =
            if self.origin { self.cursor.y.saturating_sub(self.scroll_top) } else { self.cursor.y };
        (row.saturating_add(1), self.cursor.x.saturating_add(1))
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
        let bottom = if self.cursor.y <= self.scroll_bottom {
            self.scroll_bottom
        } else {
            self.rows.saturating_sub(1)
        };
        self.cursor.y = self.cursor.y.saturating_add(n).min(bottom);
        self.cursor.pending_wrap = false;
    }

    fn cursor_forward(&mut self, n: usize) {
        self.cursor.x = self.cursor.x.saturating_add(n).min(self.cols.saturating_sub(1));
        self.cursor.pending_wrap = false;
    }

    fn cursor_back(&mut self, n: usize) {
        self.cursor.x = self.cursor.x.saturating_sub(n);
        self.cursor.pending_wrap = false;
    }

    fn set_column(&mut self, x: usize) {
        self.cursor.x = x.min(self.cols.saturating_sub(1));
        self.cursor.pending_wrap = false;
    }

    fn cursor_position(&mut self, row: usize, col: usize) {
        let (top, bottom) = if self.origin {
            (self.scroll_top, self.scroll_bottom)
        } else {
            (0, self.rows.saturating_sub(1))
        };
        self.cursor.y = top.saturating_add(row).min(bottom);
        self.cursor.x = col.min(self.cols.saturating_sub(1));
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
        self.cursor.x = saved.x.min(self.cols.saturating_sub(1));
        self.cursor.y = saved.y.min(self.rows.saturating_sub(1));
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
        if width == 2 && self.cursor.x == cols.saturating_sub(1) {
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
                && let Some(prev) = row.cells.get_mut(x.saturating_sub(1))
            {
                *prev = Cell::blank(prev.style);
            }
            let last_x = x.saturating_add(width).saturating_sub(1);
            if last_x.saturating_add(1) < cols
                && row.cells.get(last_x).is_some_and(|c| c.kind == WIDE)
                && let Some(next_cell) = row.cells.get_mut(last_x.saturating_add(1))
            {
                *next_cell = Cell::blank(next_cell.style);
            }
            if let Some(cell) = row.cells.get_mut(x) {
                *cell =
                    Cell { ch: u32::from(ch), style, kind: if width == 2 { WIDE } else { NARROW } };
            }
            if width == 2
                && let Some(cell) = row.cells.get_mut(x.saturating_add(1))
            {
                *cell = Cell { ch: 0, style, kind: WIDE_TAIL };
            }
        }
        self.last_printed = Some((u32::from(ch), width));
        let next = x.saturating_add(width);
        if next >= cols {
            self.cursor.x = cols.saturating_sub(1);
            self.cursor.pending_wrap = self.autowrap;
        } else {
            self.cursor.x = next;
        }
    }

    /// A cell's UTF-8 bytes, appended without allocating.
    pub fn write_cell(&self, cell: Cell, out: &mut Vec<u8>) {
        if cell.ch & GRAPHEME != 0 {
            out.extend_from_slice(self.graphemes.get(cell.ch & !GRAPHEME).as_bytes());
        } else if cell.ch < 0x80 {
            let [b, ..] = cell.ch.to_le_bytes();
            out.push(b);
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
            WIDE_TAIL if x > 0 => row.cells.get_mut(x.saturating_sub(1)),
            WIDE if x.saturating_add(1) < cols => row.cells.get_mut(x.saturating_add(1)),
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
        } else if self.cursor.y < self.rows.saturating_sub(1) {
            self.cursor.y = self.cursor.y.saturating_add(1);
        }
    }

    fn reverse_index(&mut self) {
        self.cursor.pending_wrap = false;
        if self.cursor.y == self.scroll_top {
            self.scroll_down(1);
        } else if self.cursor.y > 0 {
            self.cursor.y = self.cursor.y.saturating_sub(1);
        }
    }

    fn push_history(&mut self, mut row: Row) {
        let keep = row
            .cells
            .iter()
            .rposition(|c| *c != Cell::default())
            .map_or(0, |i| i.saturating_add(1));
        row.cells.truncate(keep);
        row.cells.shrink_to_fit();
        self.history.push_back(row);
        self.history_pushed = self.history_pushed.saturating_add(1);
        while self.history.len() > self.history_limit {
            self.history.pop_front();
            self.history_dropped = self.history_dropped.saturating_add(1);
        }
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

#[path = "terminal_ops.rs"]
mod ops;

#[cfg(test)]
#[path = "terminal_tests.rs"]
mod tests;

#[cfg(any(test, feature = "reference"))]
#[path = "terminal_reference.rs"]
pub mod reference;
