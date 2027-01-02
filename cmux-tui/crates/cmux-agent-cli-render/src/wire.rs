//! Byte primitives shared by the v1 delta and v2 lean frame encodings.

use crate::{Color, Style};

const TEXT: u8 = 1;

/// All 95 printable ASCII bytes (`0x20..=0x7e`) in order, used for zero-validation borrowed
/// single-byte `&str` slices in [`Reader::text_slice`].
const ASCII_PRINTABLE: &str = " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~";

#[inline]
pub(super) fn put(out: &mut Vec<u8>, mut value: u64) {
    if value < 0x80 {
        out.push(u8::try_from(value).unwrap_or(0));
        return;
    }
    if value < 0x4000 {
        let lo = u8::try_from(value & 0x7f).unwrap_or(0) | 0x80;
        let hi = u8::try_from(value >> 7).unwrap_or(0);
        out.extend_from_slice(&[lo, hi]);
        return;
    }
    let mut buf = [0u8; 10];
    let mut len = 0usize;
    loop {
        let byte = u8::try_from(value & 0x7f).unwrap_or(0);
        value >>= 7;
        if let Some(slot) = buf.get_mut(len) {
            *slot = if value == 0 { byte } else { byte | 0x80 };
            len = len.saturating_add(1);
        }
        if value == 0 {
            break;
        }
    }
    out.extend_from_slice(buf.get(..len).unwrap_or_default());
}

/// Zigzag keeps small scrolls in either direction in one byte.
#[inline]
pub(super) fn put_shift(out: &mut Vec<u8>, shift: i16) {
    let shift = i32::from(shift);
    let encoded = u32::from_ne_bytes(((shift << 1) ^ (shift >> 31)).to_ne_bytes());
    put(out, u64::from(encoded));
}

#[inline]
fn put_color(out: &mut Vec<u8>, color: Color) {
    match color {
        Color::Default => out.push(0),
        Color::Palette(index) => out.extend_from_slice(&[1, index]),
        Color::Rgb(r, g, b) => out.extend_from_slice(&[2, r, g, b]),
    }
}

#[inline]
pub(super) fn put_style(out: &mut Vec<u8>, style: Style) {
    put_color(out, style.fg);
    put_color(out, style.bg);
    put(out, u64::from(style.attrs));
}

/// The two formats reserve different bytes for the empty half of a wide glyph.
#[inline]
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

/// Returns `true` iff every byte in `w` is in `0x20..=0x7e` (printable ASCII).
/// Uses borrow-free, carry-free 8-byte SWAR arithmetic.
#[inline]
fn all_printable_ascii_u64(w: u64) -> bool {
    const HI: u64 = 0x8080_8080_8080_8080;
    const ADD_LO: u64 = 0x6060_6060_6060_6060;
    const ONE: u64 = 0x0101_0101_0101_0101;
    (w & HI) == 0 && (w.wrapping_add(ADD_LO) & HI) == HI && (w.wrapping_add(ONE) & HI) == 0
}

pub(super) struct Reader<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    #[inline]
    pub(super) fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, pos: 0 }
    }

    #[inline]
    pub(super) fn is_at_end(&self) -> bool {
        self.pos == self.bytes.len()
    }

    #[inline]
    pub(super) fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    #[inline]
    pub(super) fn byte(&mut self) -> Option<u8> {
        let byte = self.peek()?;
        self.pos = self.pos.saturating_add(1);
        Some(byte)
    }

    #[inline]
    pub(super) fn take(&mut self, len: usize) -> Option<&'a [u8]> {
        let end = self.pos.checked_add(len)?;
        let bytes = self.bytes.get(self.pos..end)?;
        self.pos = end;
        Some(bytes)
    }

    /// Consumes up to `max` consecutive printable ASCII (`0x20..=0x7e`) bytes from the wire
    /// buffer in one SWAR-accelerated pass.
    #[inline]
    pub(super) fn take_ascii_run(&mut self, max: usize) -> &'a [u8] {
        let avail = self.bytes.get(self.pos..).unwrap_or_default();
        let limit = avail.len().min(max);
        let slice = avail.get(..limit).unwrap_or_default();
        let mut n = 0usize;
        while let Some(chunk) = slice.get(n..n.saturating_add(8)) {
            let Ok(arr) = <[u8; 8]>::try_from(chunk) else { break };
            if !all_printable_ascii_u64(u64::from_ne_bytes(arr)) {
                break;
            }
            n = n.saturating_add(8);
        }
        while let Some(&b) = slice.get(n) {
            if !(0x20..=0x7e).contains(&b) {
                break;
            }
            n = n.saturating_add(1);
        }
        self.pos = self.pos.saturating_add(n);
        slice.get(..n).unwrap_or_default()
    }

    /// An unsigned LEB128 value; `None` when the bytes end first or it does not fit 64 bits.
    /// The tenth byte holds bit 63 alone: anything more (a higher bit, or an eleventh byte) is a
    /// value past 64 bits, which the shift would drop and read as a smaller one.
    #[inline]
    pub(super) fn varint(&mut self) -> Option<u64> {
        let first = self.byte()?;
        if first < 0x80 {
            return Some(u64::from(first));
        }
        let second = self.byte()?;
        let low = u64::from(first & 0x7f) | (u64::from(second & 0x7f) << 7);
        if second < 0x80 {
            return Some(low);
        }
        let mut value = low;
        let mut shift = 14u32;
        loop {
            let byte = self.byte()?;
            if shift == 63 && byte > 1 {
                return None;
            }
            value |= u64::from(byte & 0x7f).checked_shl(shift)?;
            if byte & 0x80 == 0 {
                return Some(value);
            }
            shift = shift.saturating_add(7);
        }
    }

    #[inline]
    pub(super) fn u16(&mut self) -> Option<u16> {
        u16::try_from(self.varint()?).ok()
    }

    #[inline]
    pub(super) fn shift(&mut self) -> Option<i16> {
        let zigzag = self.u16()?;
        let half = i16::from_ne_bytes((zigzag >> 1).to_ne_bytes());
        let mask = i16::from_ne_bytes((zigzag & 1).to_ne_bytes()).wrapping_neg();
        Some(half ^ mask)
    }

    #[inline]
    fn color(&mut self) -> Option<Color> {
        Some(match self.byte()? {
            0 => Color::Default,
            1 => Color::Palette(self.byte()?),
            2 => Color::Rgb(self.byte()?, self.byte()?, self.byte()?),
            _ => return None,
        })
    }

    #[inline]
    pub(super) fn style(&mut self) -> Option<Style> {
        Some(Style { fg: self.color()?, bg: self.color()?, attrs: self.u16()? })
    }

    /// Zero-allocation cell text decode borrowing directly from the wire buffer (or static ASCII
    /// lookup table for printable single-byte cells, avoiding per-cell UTF-8 validation).
    #[inline]
    pub(super) fn text_slice(&mut self, empty: u8) -> Option<&'a str> {
        match self.byte()? {
            b @ 0x20..=0x7e => {
                let idx = usize::from(b.wrapping_sub(0x20));
                ASCII_PRINTABLE.get(idx..idx.saturating_add(1))
            }
            byte if byte == empty => Some(""),
            TEXT => {
                let len = usize::try_from(self.varint()?).ok()?;
                std::str::from_utf8(self.take(len)?).ok()
            }
            _ => None,
        }
    }

    #[inline]
    pub(super) fn text(&mut self, empty: u8) -> Option<String> {
        self.text_slice(empty).map(str::to_owned)
    }
}
