//! Byte primitives shared by the v1 delta and v2 lean frame encodings.

use crate::{Color, Style};

const TEXT: u8 = 1;

pub(super) fn put(out: &mut Vec<u8>, mut value: u64) {
    if value < 0x80 {
        out.push(value as u8);
        return;
    }
    loop {
        let byte = (value & 0x7f) as u8;
        value >>= 7;
        if value == 0 {
            out.push(byte);
            return;
        }
        out.push(byte | 0x80);
    }
}

/// Zigzag keeps small scrolls in either direction in one byte.
pub(super) fn put_shift(out: &mut Vec<u8>, shift: i16) {
    let shift = i32::from(shift);
    put(out, ((shift << 1) ^ (shift >> 31)) as u64);
}

fn put_color(out: &mut Vec<u8>, color: Color) {
    match color {
        Color::Default => out.push(0),
        Color::Palette(index) => out.extend_from_slice(&[1, index]),
        Color::Rgb(r, g, b) => out.extend_from_slice(&[2, r, g, b]),
    }
}

pub(super) fn put_style(out: &mut Vec<u8>, style: Style) {
    put_color(out, style.fg);
    put_color(out, style.bg);
    put(out, u64::from(style.attrs));
}

/// The two formats reserve different bytes for the empty half of a wide glyph.
pub(super) fn put_text(out: &mut Vec<u8>, text: &str, empty: u8) {
    match text.as_bytes() {
        [byte @ 0x20..=0x7e] => out.push(*byte),
        [] => out.push(empty),
        bytes => {
            out.push(TEXT);
            put(out, bytes.len() as u64);
            out.extend_from_slice(bytes);
        }
    }
}

pub(super) struct Reader<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    pub(super) fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, pos: 0 }
    }

    pub(super) fn is_at_end(&self) -> bool {
        self.pos == self.bytes.len()
    }

    pub(super) fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    pub(super) fn byte(&mut self) -> Option<u8> {
        let byte = self.peek()?;
        self.pos += 1;
        Some(byte)
    }

    pub(super) fn take(&mut self, len: usize) -> Option<&'a [u8]> {
        let end = self.pos.checked_add(len)?;
        let bytes = self.bytes.get(self.pos..end)?;
        self.pos = end;
        Some(bytes)
    }

    /// An unsigned LEB128 value; `None` when the bytes end first or it does not fit 64 bits.
    /// The tenth byte holds bit 63 alone: anything more (a higher bit, or an eleventh byte) is a
    /// value past 64 bits, which the shift would drop and read as a smaller one.
    pub(super) fn varint(&mut self) -> Option<u64> {
        let first = self.byte()?;
        if first < 0x80 {
            return Some(u64::from(first));
        }
        let mut value = u64::from(first & 0x7f);
        let mut shift = 7;
        loop {
            let byte = self.byte()?;
            if shift == 63 && byte > 1 {
                return None;
            }
            value |= u64::from(byte & 0x7f).checked_shl(shift)?;
            if byte & 0x80 == 0 {
                return Some(value);
            }
            shift += 7;
        }
    }

    pub(super) fn u16(&mut self) -> Option<u16> {
        u16::try_from(self.varint()?).ok()
    }

    pub(super) fn shift(&mut self) -> Option<i16> {
        let zigzag = self.u16()?;
        Some(((zigzag >> 1) as i16) ^ -((zigzag & 1) as i16))
    }

    fn color(&mut self) -> Option<Color> {
        Some(match self.byte()? {
            0 => Color::Default,
            1 => Color::Palette(self.byte()?),
            2 => Color::Rgb(self.byte()?, self.byte()?, self.byte()?),
            _ => return None,
        })
    }

    pub(super) fn style(&mut self) -> Option<Style> {
        Some(Style { fg: self.color()?, bg: self.color()?, attrs: self.u16()? })
    }

    /// Zero-allocation cell text decode borrowing directly from the wire buffer.
    pub(super) fn text_slice(&mut self, empty: u8) -> Option<&'a str> {
        let start = self.pos;
        match self.byte()? {
            0x20..=0x7e => std::str::from_utf8(self.bytes.get(start..start + 1)?).ok(),
            byte if byte == empty => Some(""),
            TEXT => {
                let len = usize::try_from(self.varint()?).ok()?;
                std::str::from_utf8(self.take(len)?).ok()
            }
            _ => None,
        }
    }

    pub(super) fn text(&mut self, empty: u8) -> Option<String> {
        self.text_slice(empty).map(str::to_owned)
    }
}
