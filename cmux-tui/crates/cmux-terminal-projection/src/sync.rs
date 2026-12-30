//! Viewport state sync over datagrams.
//!
//! Leo: "the scroll occurs or whatever on mac / then it delays on my
//! actual iphone display. thats the asinine part."
//!
//! The live viewport goes to the phone as newest-wins screen diffs in
//! unreliable datagrams instead of an ordered byte stream, so a lost or late
//! packet never holds back a newer screen:
//!
//! - The host captures the active screen ([`ScreenState::capture`]) and
//!   [`SyncSender`] numbers each new state (seq 1, 2, ...). Every send is a
//!   diff from the state the phone last ACKED (never the last sent), carrying
//!   its seq and its base seq; base 0 is a keyframe from nothing.
//! - [`SyncReceiver`] applies a diff only if it holds its base and the seq is
//!   newer than the one it holds, and acks the newest seq it holds. Nothing
//!   is waited for: a newer diff replaces an older one in flight.
//! - Diffs larger than a datagram are fragmented (header: seq, base, frag
//!   i/n); the receiver reassembles only the newest few seqs.
//! - Rows that scroll off into the scrollback go on the reliable stream as VT
//!   bytes ([`HistoryTracker`]), so the phone's history stays exact.
//!
//! Payloads work at row granularity: only the changed span of each changed
//! row, with a per-payload style table, run-length repeats and varints. A
//! typical redraw of a few rows fits one datagram.

#[path = "sync_codec.rs"]
mod sync_codec;
#[path = "sync_wire.rs"]
mod sync_wire;

use crate::style::{Color, Style};
use crate::terminal::{NARROW, Terminal};

pub use sync_codec::{apply, diff, diff_into};
pub use sync_wire::{
    Header, HistoryTracker, STAMP_OFFSET, SyncReceiver, SyncSender, ack_datagram,
    ack_datagram_stamped, parse_ack_datagram, parse_ack_stamp, parse_diff_datagram, stamp_datagram,
};

#[cfg(test)]
use crate::terminal::{Row, SPACER_HEAD, WIDE, WIDE_TAIL};
#[cfg(test)]
use std::collections::VecDeque;
#[cfg(test)]
use sync_wire::{diff_header, fragment};

/// First two bytes of every sync datagram.
pub const MAGIC: [u8; 2] = *b"VS";
/// A (fragment of a) diff, host to phone.
pub const KIND_DIFF: u8 = 1;
/// An ack, phone to host.
pub const KIND_ACK: u8 = 2;
/// The payload format version [`diff`] writes. Version 3 sends the grid only from blank, the
/// cursor as deltas from the base's and its shape and the modes only when they change, and
/// leaves out empty tables and the span count (spans run to the payload's end): a one-key
/// echo is 11 bytes, not 21. [`apply`] still reads version 2.
const VERSION: u8 = 3;
/// The version before (cols, rows, cursor, shape and modes in every payload).
const VERSION_V2: u8 = 2;
/// The most states sent and not yet acked that the sender keeps (to diff
/// from once acked). Acks trail by a round trip, so at 60 Hz this covers
/// about 17 s of them. Kept as the states themselves (shared, never
/// re-encoded: a keyframe encode per state cost the host milliseconds).
pub const SENT_RING: usize = 1024;
/// The most bytes of states the sender keeps (see [`ScreenState::footprint`]).
pub const SENT_RING_BYTES: usize = 64 << 20;
/// The most states the receiver keeps to apply a diff from: every state
/// newer than the newest base seen (the sender diffs from what it saw
/// acked, a round trip behind), as the states themselves.
pub const HELD_RING: usize = 512;
/// The most bytes of states the receiver keeps (see [`ScreenState::footprint`]).
pub const HELD_RING_BYTES: usize = 32 << 20;
/// Seqs the receiver reassembles fragments for at once.
pub const PARTIALS: usize = 4;
/// The most fragments one diff may have (a sanity bound for the receiver).
pub const MAX_FRAGMENTS: u64 = 4096;
/// The largest grid a payload may describe (a sanity bound for the receiver).
const MAX_CELLS: u64 = 1 << 22;

// Mode bits of [`ScreenState::modes`].
pub const MODE_ALTERNATE: u32 = 1;
/// DECCKM (`?1`).
pub const MODE_APP_CURSOR: u32 = 1 << 1;
/// DECKPAM (`ESC =`).
pub const MODE_KEYPAD_APP: u32 = 1 << 2;
/// `?2004`.
pub const MODE_BRACKETED_PASTE: u32 = 1 << 3;
/// `?1004`.
pub const MODE_FOCUS_EVENTS: u32 = 1 << 4;
/// `?9`.
pub const MODE_MOUSE_X10: u32 = 1 << 5;
/// `?1000`.
pub const MODE_MOUSE_NORMAL: u32 = 1 << 6;
/// `?1002`.
pub const MODE_MOUSE_BUTTON: u32 = 1 << 7;
/// `?1003`.
pub const MODE_MOUSE_ANY: u32 = 1 << 8;
/// `?1005`.
pub const MODE_MOUSE_UTF8: u32 = 1 << 9;
/// `?1006`.
pub const MODE_MOUSE_SGR: u32 = 1 << 10;
/// `?1007`.
pub const MODE_ALT_SCROLL: u32 = 1 << 11;
/// `?1015`.
pub const MODE_MOUSE_URXVT: u32 = 1 << 12;
/// `?1016`.
pub const MODE_MOUSE_SGR_PIXELS: u32 = 1 << 13;
/// `?12` (set explicitly).
pub const MODE_CURSOR_BLINK: u32 = 1 << 14;
/// `?5`.
pub const MODE_REVERSE_VIDEO: u32 = 1 << 15;
/// `?2027` (grapheme clustering; on unless the program turned it off).
pub const MODE_GRAPHEME_CLUSTER: u32 = 1 << 16;
/// The kitty keyboard flags in use (5 bits) start at this bit.
pub const KITTY_FLAGS_SHIFT: u32 = 24;

/// DEC private modes and their bits.
const PRIVATE_MODES: &[(u16, u32)] = &[
    (1, MODE_APP_CURSOR),
    (5, MODE_REVERSE_VIDEO),
    (9, MODE_MOUSE_X10),
    (12, MODE_CURSOR_BLINK),
    (1000, MODE_MOUSE_NORMAL),
    (1002, MODE_MOUSE_BUTTON),
    (1003, MODE_MOUSE_ANY),
    (1004, MODE_FOCUS_EVENTS),
    (1005, MODE_MOUSE_UTF8),
    (1006, MODE_MOUSE_SGR),
    (1007, MODE_ALT_SCROLL),
    (1015, MODE_MOUSE_URXVT),
    (1016, MODE_MOUSE_SGR_PIXELS),
    (2004, MODE_BRACKETED_PASTE),
];

/// A cell's style, self-contained (with the hyperlink's own text).
#[derive(Debug, Default, Eq)]
pub struct SyncStyle {
    pub fg: Color,
    pub bg: Color,
    pub underline_color: Color,
    pub flags: u16,
    /// 0 none, 1 single, 2 double, 3 curly, 4 dotted, 5 dashed.
    pub underline: u8,
    /// Empty: no hyperlink.
    pub link: String,
}

impl Clone for SyncStyle {
    #[inline]
    fn clone(&self) -> Self {
        SyncStyle {
            fg: self.fg,
            bg: self.bg,
            underline_color: self.underline_color,
            flags: self.flags,
            underline: self.underline,
            link: self.link.clone(),
        }
    }

    #[inline]
    fn clone_from(&mut self, source: &Self) {
        self.fg = source.fg;
        self.bg = source.bg;
        self.underline_color = source.underline_color;
        self.flags = source.flags;
        self.underline = source.underline;
        self.link.clone_from(&source.link);
    }
}

impl PartialEq for SyncStyle {
    #[inline(always)]
    fn eq(&self, other: &Self) -> bool {
        self.flags == other.flags
            && self.underline == other.underline
            && self.fg.pack_u32() == other.fg.pack_u32()
            && self.bg.pack_u32() == other.bg.pack_u32()
            && self.underline_color.pack_u32() == other.underline_color.pack_u32()
            && ((self.link.is_empty() && other.link.is_empty())
                || self.link.as_bytes() == other.link.as_bytes())
    }
}

impl std::hash::Hash for SyncStyle {
    #[inline]
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        state.write_u32(self.fg.pack_u32());
        state.write_u32(self.bg.pack_u32());
        state.write_u32(self.underline_color.pack_u32());
        state.write_u16(self.flags);
        state.write_u8(self.underline);
        std::hash::Hash::hash(&self.link, state);
    }
}

impl SyncStyle {
    #[inline]
    pub fn is_default(&self) -> bool {
        self.fg == Color::Default
            && self.bg == Color::Default
            && self.underline_color == Color::Default
            && self.flags == 0
            && self.underline == 0
            && self.link.is_empty()
    }

    pub fn sgr(&self) -> Style {
        Style {
            fg: self.fg,
            bg: self.bg,
            underline_color: self.underline_color,
            flags: self.flags,
            underline: self.underline,
            link: 0,
        }
    }
}

/// One cell of [`ScreenState`].
#[derive(Debug, Default, Eq)]
pub struct SyncCell {
    /// Empty: a blank cell.
    pub text: String,
    /// [`NARROW`], [`WIDE`], [`WIDE_TAIL`], or [`SPACER_HEAD`].
    pub width: u8,
    pub style: SyncStyle,
}

impl Clone for SyncCell {
    #[inline]
    fn clone(&self) -> Self {
        SyncCell { text: self.text.clone(), width: self.width, style: self.style.clone() }
    }

    #[inline]
    fn clone_from(&mut self, source: &Self) {
        self.text.clone_from(&source.text);
        self.width = source.width;
        self.style.clone_from(&source.style);
    }
}

impl PartialEq for SyncCell {
    #[inline(always)]
    fn eq(&self, other: &Self) -> bool {
        let a = self.text.as_bytes();
        let b = other.text.as_bytes();
        self.width == other.width
            && a.len() == b.len()
            && (a.is_empty() || (a.len() == 1 && a.first() == b.first()) || a == b)
            && self.style == other.style
    }
}

impl std::hash::Hash for SyncCell {
    #[inline]
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        std::hash::Hash::hash(&self.text, state);
        state.write_u8(self.width);
        std::hash::Hash::hash(&self.style, state);
    }
}

impl SyncCell {
    #[inline]
    pub(super) fn is_default_cell(&self) -> bool {
        self.text.is_empty() && self.width == NARROW && self.style.is_default()
    }
}

/// The active screen's state at one moment.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ScreenState {
    pub cols: u16,
    pub rows: u16,
    /// Row-major (`rows * cols` cells).
    pub cells: Vec<SyncCell>,
    /// 0-based `(col, row)`.
    pub cursor: (u16, u16),
    pub cursor_visible: bool,
    /// DECSCUSR parameter (0: default, 1..=6).
    pub cursor_shape: u8,
    /// `MODE_*` bits.
    pub modes: u32,
    pub alternate: bool,
}

#[inline]
fn to_u16(n: usize) -> u16 {
    u16::try_from(n).unwrap_or(u16::MAX)
}

#[inline]
pub(super) fn usize_to_u64(n: usize) -> u64 {
    u64::try_from(n).unwrap_or(u64::MAX)
}

impl ScreenState {
    /// The viewport of `term`'s active screen.
    pub fn capture(term: &Terminal) -> ScreenState {
        let (cols, rows) = (term.cols, term.rows);
        let mut cells = Vec::with_capacity(cols.saturating_mul(rows));
        // Small stack cache of recently resolved non-default styles avoids allocating
        // a `vec![None; term.styles.len()]` table on every frame in long sessions.
        const SMALL_STYLE_CACHE: usize = 8;
        let mut small_keys = [0u16; SMALL_STYLE_CACHE];
        let mut small_vals: [SyncStyle; SMALL_STYLE_CACHE] =
            std::array::from_fn(|_| SyncStyle::default());
        let mut small_len = 0usize;
        let mut overflow: Option<Vec<Option<SyncStyle>>> = None;
        let mut last_style_id = 0u16;
        let mut last_style = SyncStyle::default();
        let screen = term.screen_rows();
        for y in 0..rows {
            let row_cells = screen.get(y).map_or(&[][..], |r| r.cells.as_slice());
            let present = row_cells.len().min(cols);
            for &cell in row_cells.get(..present).unwrap_or_default() {
                if cell.ch == 0 && cell.kind == NARROW && cell.style == 0 {
                    cells.push(SyncCell::default());
                    continue;
                }
                if last_style_id != cell.style {
                    if cell.style == 0 {
                        last_style = SyncStyle::default();
                    } else if let Some(pos) = small_keys
                        .get(..small_len)
                        .and_then(|ks| ks.iter().position(|&k| k == cell.style))
                    {
                        if let Some(cached) = small_vals.get(pos) {
                            last_style.clone_from(cached);
                        }
                    } else if small_len < SMALL_STYLE_CACHE {
                        let resolved = sync_style(term, cell.style);
                        last_style.clone_from(&resolved);
                        if let Some(k) = small_keys.get_mut(small_len) {
                            *k = cell.style;
                        }
                        if let Some(v) = small_vals.get_mut(small_len) {
                            *v = resolved;
                        }
                        small_len = small_len.saturating_add(1);
                    } else {
                        let tbl = overflow.get_or_insert_with(|| vec![None; term.styles.len()]);
                        let idx = usize::from(cell.style);
                        if let Some(slot) = tbl.get_mut(idx) {
                            let cached = slot.get_or_insert_with(|| sync_style(term, cell.style));
                            last_style.clone_from(cached);
                        } else {
                            last_style = sync_style(term, cell.style);
                        }
                    }
                    last_style_id = cell.style;
                }
                let text = if cell.ch == 0 {
                    String::new()
                } else if cell.ch < 0x80 {
                    let b = u8::try_from(cell.ch).unwrap_or(0);
                    String::from(char::from(b))
                } else {
                    term.cell_text(cell)
                };
                cells.push(SyncCell { text, width: cell.kind, style: last_style.clone() });
            }
            if present < cols {
                cells.resize_with(
                    cells.len().saturating_add(cols.saturating_sub(present)),
                    SyncCell::default,
                );
            }
        }
        let (x, y) = term.cursor();
        let (mut modes, cursor_shape) = modes_of(term);
        if term.is_alternate() {
            modes |= MODE_ALTERNATE;
        }
        ScreenState {
            cols: to_u16(cols),
            rows: to_u16(rows),
            cells,
            cursor: (to_u16(x), to_u16(y)),
            cursor_visible: term.cursor_visible,
            cursor_shape,
            modes,
            alternate: term.is_alternate(),
        }
    }

    /// A blank screen: nothing written, cursor home, visible.
    pub fn blank(cols: u16, rows: u16) -> ScreenState {
        ScreenState {
            cols,
            rows,
            cells: vec![SyncCell::default(); usize::from(cols).saturating_mul(usize::from(rows))],
            cursor: (0, 0),
            cursor_visible: true,
            cursor_shape: 0,
            modes: MODE_GRAPHEME_CLUSTER,
            alternate: false,
        }
    }

    /// The cell at (col, row).
    pub fn cell(&self, col: u16, row: u16) -> Option<&SyncCell> {
        if col >= self.cols {
            return None;
        }
        let idx =
            usize::from(row).checked_mul(usize::from(self.cols))?.checked_add(usize::from(col))?;
        self.cells.get(idx)
    }

    /// About how many bytes the state holds in memory (what the rings count).
    pub fn footprint(&self) -> usize {
        let dyn_bytes: usize = self.cells.iter().fold(0usize, |acc, c| {
            acc.saturating_add(c.text.len()).saturating_add(c.style.link.len())
        });
        size_of::<ScreenState>()
            .saturating_add(self.cells.len().saturating_mul(size_of::<SyncCell>()))
            .saturating_add(dyn_bytes)
    }

    /// The cells of one row.
    #[inline]
    pub fn row(&self, row: u16) -> &[SyncCell] {
        let cols = usize::from(self.cols);
        let start = usize::from(row).saturating_mul(cols);
        self.cells.get(start..start.saturating_add(cols)).unwrap_or_default()
    }

    /// A stable 32-bit digest (FNV-1a) of everything in the state; a diff
    /// carries the digest of the state it makes, so applying it to a wrong
    /// base is caught.
    pub fn digest(&self) -> u32 {
        let mut h = Fnv::default();
        h.u64(u64::from(self.cols));
        h.u64(u64::from(self.rows));
        h.u64(u64::from(self.cursor.0));
        h.u64(u64::from(self.cursor.1));
        h.u64(u64::from(self.cursor_visible));
        h.u64(u64::from(self.cursor_shape));
        h.u64(u64::from(self.modes));
        h.u64(u64::from(self.alternate));
        h.u64(usize_to_u64(self.cells.len()));
        const FNV_PRIME: u32 = 0x0100_0193;
        const FNV_PRIME_SQ: u32 = FNV_PRIME.wrapping_mul(FNV_PRIME);
        // Keep hash state and last style packed in registers to avoid stack spills
        // and out-of-line enum/slice equality calls under `opt-level = "z"`.
        let mut acc = h.0;
        let mut prev_fg = u32::MAX;
        let mut prev_bg = 0u32;
        let mut prev_ul_color = 0u32;
        let mut prev_flags_ul = 0u32;
        let mut prev_link: &str = "";
        for cell in &self.cells {
            let text = cell.text.as_bytes();
            if cell.width == NARROW {
                match text {
                    [] => {
                        // Equivalent to h.byte(0); h.byte(0); since XOR with 0 is a no-op.
                        acc = acc.wrapping_mul(FNV_PRIME_SQ);
                    }
                    &[b] => {
                        // Equivalent to h.byte(1); h.byte(b); h.byte(0);
                        acc = ((acc ^ 1).wrapping_mul(FNV_PRIME) ^ u32::from(b))
                            .wrapping_mul(FNV_PRIME_SQ);
                    }
                    _ => {
                        let mut tmp = Fnv(acc);
                        tmp.bytes(text);
                        acc = tmp.0.wrapping_mul(FNV_PRIME);
                    }
                }
            } else {
                match text {
                    [] => acc = acc.wrapping_mul(FNV_PRIME),
                    &[b] => {
                        acc = ((acc ^ 1).wrapping_mul(FNV_PRIME) ^ u32::from(b))
                            .wrapping_mul(FNV_PRIME);
                    }
                    _ => {
                        let mut tmp = Fnv(acc);
                        tmp.bytes(text);
                        acc = tmp.0;
                    }
                }
                if cell.width < 0x80 {
                    acc = (acc ^ u32::from(cell.width)).wrapping_mul(FNV_PRIME);
                } else {
                    let mut tmp = Fnv(acc);
                    tmp.u64(u64::from(cell.width));
                    acc = tmp.0;
                }
            }
            let s = &cell.style;
            let fg = s.fg.pack_u32();
            let bg = s.bg.pack_u32();
            let ul_color = s.underline_color.pack_u32();
            let flags_ul = (u32::from(s.flags) << 8) | u32::from(s.underline);
            let same_style = prev_fg == fg
                && prev_bg == bg
                && prev_ul_color == ul_color
                && prev_flags_ul == flags_ul
                && ((prev_link.is_empty() && s.link.is_empty())
                    || prev_link.as_bytes() == s.link.as_bytes());
            if !same_style {
                let mut tmp = Fnv((acc ^ 0xFE).wrapping_mul(FNV_PRIME));
                tmp.color(s.fg);
                tmp.color(s.bg);
                tmp.color(s.underline_color);
                tmp.u64(u64::from(s.flags));
                if s.underline < 0x80 {
                    tmp.0 = (tmp.0 ^ u32::from(s.underline)).wrapping_mul(FNV_PRIME);
                } else {
                    tmp.u64(u64::from(s.underline));
                }
                if s.link.is_empty() {
                    tmp.0 = tmp.0.wrapping_mul(FNV_PRIME);
                } else {
                    tmp.bytes(s.link.as_bytes());
                }
                acc = tmp.0;
                prev_fg = fg;
                prev_bg = bg;
                prev_ul_color = ul_color;
                prev_flags_ul = flags_ul;
                prev_link = s.link.as_str();
            }
        }
        acc
    }
}

#[derive(Clone, Copy)]
struct Fnv(u32);

impl Default for Fnv {
    #[inline]
    fn default() -> Self {
        Fnv(0x811c_9dc5)
    }
}

impl Fnv {
    #[inline]
    fn byte(&mut self, b: u8) {
        self.0 ^= u32::from(b);
        self.0 = self.0.wrapping_mul(0x0100_0193);
    }

    #[inline]
    fn u64(&mut self, mut v: u64) {
        if v < 0x80 {
            self.byte(u8::try_from(v).unwrap_or(0));
            return;
        }
        loop {
            let b = u8::try_from(v & 0x7f).unwrap_or(0);
            v >>= 7;
            if v == 0 {
                self.byte(b);
                return;
            }
            self.byte(b | 0x80);
        }
    }

    #[inline]
    fn bytes(&mut self, b: &[u8]) {
        self.u64(usize_to_u64(b.len()));
        for &x in b {
            self.byte(x);
        }
    }

    #[inline]
    fn color(&mut self, c: Color) {
        match c {
            Color::Default => self.byte(0),
            Color::Indexed(n) => {
                self.byte(1);
                self.byte(n);
            }
            Color::Rgb(r, g, b) => {
                self.byte(2);
                self.byte(r);
                self.byte(g);
                self.byte(b);
            }
        }
    }
}

fn sync_style(term: &Terminal, id: u16) -> SyncStyle {
    let s = term.styles.get(id);
    SyncStyle {
        fg: s.fg,
        bg: s.bg,
        underline_color: s.underline_color,
        flags: s.flags,
        underline: s.underline,
        link: if s.link == 0 { String::new() } else { term.links.get(s.link).to_string() },
    }
}

#[inline]
fn parse_u32_ascii(digits: &[u8]) -> u32 {
    if digits.is_empty() {
        return 0;
    }
    let mut acc = 0u32;
    for &b in digits {
        let Some(d) = b.checked_sub(b'0').filter(|&d| d <= 9) else {
            return 0;
        };
        let Some(next) = acc.checked_mul(10).and_then(|x| x.checked_add(u32::from(d))) else {
            return 0;
        };
        acc = next;
    }
    acc
}

/// The passed-on modes and the DECSCUSR parameter, read back from what the
/// terminal would write to bring a reset terminal to them.
fn modes_of(term: &Terminal) -> (u32, u8) {
    let mut out = Vec::with_capacity(64);
    term.write_modes(&mut out);
    let mut modes = 0u32;
    let mut shape = 0u8;
    let mut clustering = true;
    let mut i = 0usize;
    while i < out.len() {
        if out.get(i) != Some(&0x1b) {
            i = i.saturating_add(1);
            continue;
        }
        match out.get(i.saturating_add(1)) {
            Some(b'=') => {
                modes |= MODE_KEYPAD_APP;
                i = i.saturating_add(2);
            }
            Some(b'[') => {
                // Parameters, intermediates, final.
                let start = i.saturating_add(2);
                let mut end = start;
                while out.get(end).is_some_and(|b| !(0x40..=0x7e).contains(b)) {
                    end = end.saturating_add(1);
                }
                let Some(&last) = out.get(end) else { break };
                let body = out.get(start..end).unwrap_or_default();
                match (body.first(), last) {
                    (Some(b'?'), b'h' | b'l') => {
                        let mode = parse_u32_ascii(body.get(1..).unwrap_or_default());
                        let on = last == b'h';
                        if mode == 2027 {
                            clustering = on;
                        }
                        if let Some(&(_, bit)) =
                            PRIVATE_MODES.iter().find(|(m, _)| u32::from(*m) == mode)
                        {
                            if on {
                                modes |= bit;
                            } else {
                                modes &= !bit;
                            }
                        }
                    }
                    (Some(b'>'), b'u') => {
                        let flags = parse_u32_ascii(body.get(1..).unwrap_or_default()) & 0x1f;
                        modes |= flags << KITTY_FLAGS_SHIFT;
                    }
                    (_, b'q') if body.last() == Some(&b' ') => {
                        let param = parse_u32_ascii(
                            body.get(..body.len().saturating_sub(1)).unwrap_or_default(),
                        );
                        shape = u8::try_from(param).unwrap_or(0);
                    }
                    _ => {}
                }
                i = end.saturating_add(1);
            }
            _ => i = i.saturating_add(1),
        }
    }
    if clustering {
        modes |= MODE_GRAPHEME_CLUSTER;
    }
    (modes, shape)
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SyncError {
    /// The payload ends early.
    Truncated,
    /// Not a payload of this version.
    Version(u8),
    /// A diff from a base, and no base given.
    NoBase,
    /// The base's grid is not the one the diff was made from.
    GridMismatch,
    /// Something in the payload is out of range.
    Malformed(&'static str),
    /// The result is not the state the diff was made for (a wrong base).
    Digest,
}

impl std::fmt::Display for SyncError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            SyncError::Truncated => write!(f, "sync payload truncated"),
            SyncError::Version(v) => write!(f, "sync payload version {v}"),
            SyncError::NoBase => write!(f, "sync diff needs a base"),
            SyncError::GridMismatch => write!(f, "sync diff base grid differs"),
            SyncError::Malformed(what) => write!(f, "sync payload malformed: {what}"),
            SyncError::Digest => write!(f, "sync diff applied to the wrong base"),
        }
    }
}

impl std::error::Error for SyncError {}

// ---------------------------------------------------------------------------

#[cfg(test)]
#[path = "sync_tests.rs"]
mod tests;
