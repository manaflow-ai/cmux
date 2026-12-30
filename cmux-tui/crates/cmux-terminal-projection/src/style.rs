//! Cell styles (SGR) and the tables cells point into.

use std::collections::HashMap;

use crate::csi::{CsiParams, push_u8_dec};

/// A color as the program set it.
#[derive(Clone, Copy, Debug, Default, Eq)]
pub enum Color {
    #[default]
    Default,
    Indexed(u8),
    Rgb(u8, u8, u8),
}

impl Color {
    /// Lossless 32-bit encoding (`Default => 0`, `Indexed => [1, n, 0, 0]`, `Rgb => [2, r, g, b]`).
    #[inline(always)]
    pub(crate) fn pack_u32(self) -> u32 {
        match self {
            Color::Default => 0,
            Color::Indexed(n) => u32::from_le_bytes([1, n, 0, 0]),
            Color::Rgb(r, g, b) => u32::from_le_bytes([2, r, g, b]),
        }
    }
}

impl PartialEq for Color {
    #[inline(always)]
    fn eq(&self, other: &Self) -> bool {
        self.pack_u32() == other.pack_u32()
    }
}

impl std::hash::Hash for Color {
    #[inline(always)]
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        state.write_u32(self.pack_u32());
    }
}

pub const BOLD: u16 = 1;
pub const FAINT: u16 = 1 << 1;
pub const ITALIC: u16 = 1 << 2;
pub const BLINK: u16 = 1 << 3;
pub const INVERSE: u16 = 1 << 4;
pub const INVISIBLE: u16 = 1 << 5;
pub const STRIKE: u16 = 1 << 6;
pub const OVERLINE: u16 = 1 << 7;

/// The style of a cell: SGR attributes and the hyperlink (OSC 8) it is in.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct Style {
    pub fg: Color,
    pub bg: Color,
    pub underline_color: Color,
    pub flags: u16,
    /// 0 none, 1 single, 2 double, 3 curly, 4 dotted, 5 dashed.
    pub underline: u8,
    /// Index into the link table (0: no link).
    pub link: u32,
}

impl Style {
    /// What an erase leaves: the background only (BCE).
    pub fn erased(self) -> Style {
        Style { bg: self.bg, ..Style::default() }
    }

    /// A blank cell in this style looks like no cell at all.
    pub fn is_invisible_when_blank(self) -> bool {
        self.bg == Color::Default
            && self.flags & (INVERSE | STRIKE | OVERLINE) == 0
            && self.underline == 0
    }

    /// Applies one SGR sequence (its parameters, `:` sub-parameters kept).
    pub fn apply_sgr(&mut self, params: &[Vec<u16>]) {
        if params.is_empty() {
            *self = Style { link: self.link, ..Style::default() };
            return;
        }
        let mut i = 0;
        while let Some(group) = params.get(i) {
            let code = group.first().copied().unwrap_or(0);
            match code {
                0 => *self = Style { link: self.link, ..Style::default() },
                1 => self.flags |= BOLD,
                2 => self.flags |= FAINT,
                3 => self.flags |= ITALIC,
                4 => {
                    self.underline = match group.get(1) {
                        Some(&kind) => u8::try_from(kind.min(5)).unwrap_or(5),
                        None => 1,
                    }
                }
                5 | 6 => self.flags |= BLINK,
                7 => self.flags |= INVERSE,
                8 => self.flags |= INVISIBLE,
                9 => self.flags |= STRIKE,
                21 => self.underline = 2,
                22 => self.flags &= !(BOLD | FAINT),
                23 => self.flags &= !ITALIC,
                24 => self.underline = 0,
                25 => self.flags &= !BLINK,
                27 => self.flags &= !INVERSE,
                28 => self.flags &= !INVISIBLE,
                29 => self.flags &= !STRIKE,
                30..=37 => {
                    self.fg = Color::Indexed(u8::try_from(code.saturating_sub(30)).unwrap_or(0));
                }
                39 => self.fg = Color::Default,
                40..=47 => {
                    self.bg = Color::Indexed(u8::try_from(code.saturating_sub(40)).unwrap_or(0));
                }
                49 => self.bg = Color::Default,
                53 => self.flags |= OVERLINE,
                55 => self.flags &= !OVERLINE,
                59 => self.underline_color = Color::Default,
                90..=97 => {
                    self.fg = Color::Indexed(
                        u8::try_from(code.saturating_sub(90).saturating_add(8)).unwrap_or(15),
                    );
                }
                100..=107 => {
                    self.bg = Color::Indexed(
                        u8::try_from(code.saturating_sub(100).saturating_add(8)).unwrap_or(15),
                    );
                }
                38 | 48 | 58 => {
                    let (color, used) = if group.len() > 1 {
                        (extended_color(group.get(1..).unwrap_or_default(), true), 0)
                    } else {
                        let rem = params.len().saturating_sub(i.saturating_add(1));
                        let p1 = params
                            .get(i.saturating_add(1))
                            .and_then(|g| g.first())
                            .copied()
                            .unwrap_or(0);
                        let (color, want) = match p1 {
                            5 if rem >= 2 => {
                                let idx = params
                                    .get(i.saturating_add(2))
                                    .and_then(|g| g.first())
                                    .copied()
                                    .unwrap_or(0);
                                (Some(Color::Indexed(u8::try_from(idx.min(255)).unwrap_or(255))), 2)
                            }
                            5 => (None, 2),
                            2 if rem >= 4 => {
                                let r = params
                                    .get(i.saturating_add(2))
                                    .and_then(|g| g.first())
                                    .copied()
                                    .unwrap_or(0);
                                let g = params
                                    .get(i.saturating_add(3))
                                    .and_then(|g| g.first())
                                    .copied()
                                    .unwrap_or(0);
                                let b = params
                                    .get(i.saturating_add(4))
                                    .and_then(|g| g.first())
                                    .copied()
                                    .unwrap_or(0);
                                (
                                    Some(Color::Rgb(
                                        u8::try_from(r.min(255)).unwrap_or(255),
                                        u8::try_from(g.min(255)).unwrap_or(255),
                                        u8::try_from(b.min(255)).unwrap_or(255),
                                    )),
                                    4,
                                )
                            }
                            2 => (None, 4),
                            _ => (None, rem),
                        };
                        (color, want.min(rem))
                    };
                    if let Some(color) = color {
                        match code {
                            38 => self.fg = color,
                            48 => self.bg = color,
                            _ => self.underline_color = color,
                        }
                    }
                    i = i.saturating_add(used);
                }
                _ => {}
            }
            i = i.saturating_add(1);
        }
    }

    /// Zero-allocation SGR application directly from stack-parsed [`CsiParams`].
    pub(crate) fn apply_sgr_params(&mut self, params: &CsiParams) {
        let total = params.len();
        if total == 0 {
            *self = Style { link: self.link, ..Style::default() };
            return;
        }
        let mut i = 0;
        while i < total {
            let group = params.group(i);
            let code = group.first().copied().unwrap_or(0);
            match code {
                0 => *self = Style { link: self.link, ..Style::default() },
                1 => self.flags |= BOLD,
                2 => self.flags |= FAINT,
                3 => self.flags |= ITALIC,
                4 => {
                    self.underline = match group.get(1) {
                        Some(&kind) => u8::try_from(kind.min(5)).unwrap_or(5),
                        None => 1,
                    }
                }
                5 | 6 => self.flags |= BLINK,
                7 => self.flags |= INVERSE,
                8 => self.flags |= INVISIBLE,
                9 => self.flags |= STRIKE,
                21 => self.underline = 2,
                22 => self.flags &= !(BOLD | FAINT),
                23 => self.flags &= !ITALIC,
                24 => self.underline = 0,
                25 => self.flags &= !BLINK,
                27 => self.flags &= !INVERSE,
                28 => self.flags &= !INVISIBLE,
                29 => self.flags &= !STRIKE,
                30..=37 => {
                    self.fg = Color::Indexed(u8::try_from(code.saturating_sub(30)).unwrap_or(0));
                }
                39 => self.fg = Color::Default,
                40..=47 => {
                    self.bg = Color::Indexed(u8::try_from(code.saturating_sub(40)).unwrap_or(0));
                }
                49 => self.bg = Color::Default,
                53 => self.flags |= OVERLINE,
                55 => self.flags &= !OVERLINE,
                59 => self.underline_color = Color::Default,
                90..=97 => {
                    self.fg = Color::Indexed(
                        u8::try_from(code.saturating_sub(90).saturating_add(8)).unwrap_or(15),
                    );
                }
                100..=107 => {
                    self.bg = Color::Indexed(
                        u8::try_from(code.saturating_sub(100).saturating_add(8)).unwrap_or(15),
                    );
                }
                38 | 48 | 58 => {
                    let (color, used) = if group.len() > 1 {
                        (extended_color(group.get(1..).unwrap_or_default(), true), 0)
                    } else {
                        let rem = total.saturating_sub(i.saturating_add(1));
                        let p1 = if rem >= 1 { params.first(i.saturating_add(1)) } else { 0 };
                        let (color, want) = match p1 {
                            5 if rem >= 2 => {
                                let idx = params.first(i.saturating_add(2));
                                (Some(Color::Indexed(u8::try_from(idx.min(255)).unwrap_or(255))), 2)
                            }
                            5 => (None, 2),
                            2 if rem >= 4 => {
                                let r = params.first(i.saturating_add(2));
                                let g = params.first(i.saturating_add(3));
                                let b = params.first(i.saturating_add(4));
                                (
                                    Some(Color::Rgb(
                                        u8::try_from(r.min(255)).unwrap_or(255),
                                        u8::try_from(g.min(255)).unwrap_or(255),
                                        u8::try_from(b.min(255)).unwrap_or(255),
                                    )),
                                    4,
                                )
                            }
                            2 => (None, 4),
                            _ => (None, rem),
                        };
                        (color, want.min(rem))
                    };
                    if let Some(color) = color {
                        match code {
                            38 => self.fg = color,
                            48 => self.bg = color,
                            _ => self.underline_color = color,
                        }
                    }
                    i = i.saturating_add(used);
                }
                _ => {}
            }
            i = i.saturating_add(1);
        }
    }

    /// The SGR that sets exactly this style from any state (`ESC[0;...m`).
    pub fn write_sgr(self, out: &mut Vec<u8>) {
        out.extend_from_slice(b"\x1b[0");
        if self.flags != 0 {
            if self.flags & BOLD != 0 {
                out.extend_from_slice(b";1");
            }
            if self.flags & FAINT != 0 {
                out.extend_from_slice(b";2");
            }
            if self.flags & ITALIC != 0 {
                out.extend_from_slice(b";3");
            }
        }
        match self.underline {
            0 => {}
            1 => out.extend_from_slice(b";4"),
            kind => {
                out.extend_from_slice(b";4:");
                push_u8_dec(out, kind);
            }
        }
        if self.flags != 0 {
            if self.flags & BLINK != 0 {
                out.extend_from_slice(b";5");
            }
            if self.flags & INVERSE != 0 {
                out.extend_from_slice(b";7");
            }
            if self.flags & INVISIBLE != 0 {
                out.extend_from_slice(b";8");
            }
            if self.flags & STRIKE != 0 {
                out.extend_from_slice(b";9");
            }
            if self.flags & OVERLINE != 0 {
                out.extend_from_slice(b";53");
            }
        }
        write_color(out, self.fg, 30, 90, 38);
        write_color(out, self.bg, 40, 100, 48);
        match self.underline_color {
            Color::Default => {}
            Color::Indexed(n) => {
                out.extend_from_slice(b";58:5:");
                push_u8_dec(out, n);
            }
            Color::Rgb(r, g, b) => {
                out.extend_from_slice(b";58:2::");
                push_u8_dec(out, r);
                out.push(b':');
                push_u8_dec(out, g);
                out.push(b':');
                push_u8_dec(out, b);
            }
        }
        out.push(b'm');
    }
}

#[inline]
fn write_color(out: &mut Vec<u8>, color: Color, base: u8, bright: u8, extended: u8) {
    match color {
        Color::Default => {}
        Color::Indexed(n) if n < 8 => {
            out.push(b';');
            push_u8_dec(out, base.saturating_add(n));
        }
        Color::Indexed(n) if n < 16 => {
            out.push(b';');
            push_u8_dec(out, bright.saturating_add(n.saturating_sub(8)));
        }
        Color::Indexed(n) => {
            out.push(b';');
            push_u8_dec(out, extended);
            out.extend_from_slice(b";5;");
            push_u8_dec(out, n);
        }
        Color::Rgb(r, g, b) => {
            out.push(b';');
            push_u8_dec(out, extended);
            out.extend_from_slice(b";2;");
            push_u8_dec(out, r);
            out.push(b';');
            push_u8_dec(out, g);
            out.push(b';');
            push_u8_dec(out, b);
        }
    }
}

/// `5;n` or `2;r;g;b` (with `colon`, `2::r:g:b` or `2:r:g:b` too).
fn extended_color(rest: &[u16], colon: bool) -> Option<Color> {
    match rest.first()? {
        5 => Some(Color::Indexed(u8::try_from((*rest.get(1)?).min(255)).unwrap_or(255))),
        2 => {
            // `38:2::r:g:b` carries a color space id first.
            let rgb = if colon && rest.len() >= 5 { rest.get(2..5)? } else { rest.get(1..4)? };
            let c = |v: u16| u8::try_from(v.min(255)).unwrap_or(255);
            let &[r, g, b] = rgb else { return None };
            Some(Color::Rgb(c(r), c(g), c(b)))
        }
        _ => None,
    }
}

/// Styles, interned: a cell holds a `u16` id. Id 0 is the default style.
#[derive(Debug)]
pub struct StyleTable {
    styles: Vec<Style>,
    ids: HashMap<Style, u16>,
    /// Small cache of recently resolved non-default styles so hot logs and
    /// TUI frames skip hashing `Style` on every span.
    recent: [(Style, u16); 4],
    recent_next: u8,
}

impl Default for StyleTable {
    fn default() -> Self {
        let mut ids = HashMap::new();
        ids.insert(Style::default(), 0);
        Self {
            styles: vec![Style::default()],
            ids,
            recent: [(Style::default(), 0); 4],
            recent_next: 0,
        }
    }
}

impl StyleTable {
    #[inline]
    pub fn id(&mut self, style: Style) -> u16 {
        if style == Style::default() {
            return 0;
        }
        for &(cached, id) in &self.recent {
            if id != 0 && cached == style {
                return id;
            }
        }
        if let Some(&id) = self.ids.get(&style) {
            self.remember(style, id);
            return id;
        }
        // Past u16 ids a style draws as the default one: never seen in practice.
        let Ok(id) = u16::try_from(self.styles.len()) else { return 0 };
        self.styles.push(style);
        self.ids.insert(style, id);
        self.remember(style, id);
        id
    }

    #[inline]
    fn remember(&mut self, style: Style, id: u16) {
        let slot = usize::from(self.recent_next & 3);
        if let Some(entry) = self.recent.get_mut(slot) {
            *entry = (style, id);
        }
        self.recent_next = self.recent_next.wrapping_add(1);
    }

    #[inline]
    pub(crate) fn len(&self) -> usize {
        self.styles.len()
    }

    #[inline]
    pub fn get(&self, id: u16) -> Style {
        self.styles.get(usize::from(id)).copied().unwrap_or_default()
    }
}

/// Strings interned by index: graphemes (a base and its combining marks) and
/// hyperlinks. Index 0 is never handed out.
#[derive(Debug, Default)]
pub struct Interner {
    items: Vec<Box<str>>,
    ids: HashMap<Box<str>, u32>,
}

impl Interner {
    /// About how many bytes the table holds.
    pub fn footprint(&self) -> usize {
        self.items.iter().fold(0usize, |acc, i| {
            acc.saturating_add(
                i.len()
                    .saturating_add(size_of::<Box<str>>())
                    .saturating_mul(2)
                    .saturating_add(size_of::<u32>()),
            )
        })
    }

    pub fn id(&mut self, item: &str) -> u32 {
        if self.items.is_empty() {
            self.items.push("".into());
        }
        if let Some(&id) = self.ids.get(item) {
            return id;
        }
        let id = u32::try_from(self.items.len()).unwrap_or(0);
        self.items.push(item.into());
        self.ids.insert(item.into(), id);
        id
    }

    /// Interns `base` followed by `ch` without heap allocation on cache hit.
    pub(crate) fn id_joined_char(&mut self, base: char, ch: char) -> u32 {
        let mut buf = [0u8; 8];
        let base_len = base.encode_utf8(&mut buf).len();
        let ch_len = buf.get_mut(base_len..).map_or(0, |tail| ch.encode_utf8(tail).len());
        let total = base_len.saturating_add(ch_len);
        if let Some(joined) = buf.get(..total).and_then(|s| std::str::from_utf8(s).ok()) {
            return self.id(joined);
        }
        let mut s = String::with_capacity(total);
        s.push(base);
        s.push(ch);
        self.id(&s)
    }

    /// Interns `self.get(prefix_id)` followed by `ch` without heap allocation on
    /// cache hit when the combined cluster fits in 64 bytes.
    pub(crate) fn id_joined_existing(&mut self, prefix_id: u32, ch: char) -> u32 {
        let mut ch_buf = [0u8; 4];
        let ch_bytes = ch.encode_utf8(&mut ch_buf).as_bytes();
        let prefix_len = self.get(prefix_id).len();
        let total = prefix_len.saturating_add(ch_bytes.len());
        if total <= 64 {
            let mut buf = [0u8; 64];
            if let Some(head) = buf.get_mut(..prefix_len) {
                head.copy_from_slice(self.get(prefix_id).as_bytes());
            }
            if let Some(tail) = buf.get_mut(prefix_len..total) {
                tail.copy_from_slice(ch_bytes);
            }
            if let Some(joined) = buf.get(..total).and_then(|s| std::str::from_utf8(s).ok()) {
                return self.id(joined);
            }
        }
        let mut s = String::with_capacity(total);
        s.push_str(self.get(prefix_id));
        s.push(ch);
        self.id(&s)
    }

    pub fn get(&self, id: u32) -> &str {
        self.items.get(id as usize).map_or("", |s| s)
    }
}

#[cfg(test)]
#[path = "style_tests.rs"]
mod tests;
