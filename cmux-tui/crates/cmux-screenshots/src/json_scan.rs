//! Zero-DOM RFC 8259 streaming JSON scanner for [`crate::settings`] and [`crate::ffi`].

use std::borrow::Cow;

const MAX_DEPTH: usize = 128;

const SWAR_LO: u64 = 0x0101_0101_0101_0101;
const SWAR_HI: u64 = 0x8080_8080_8080_8080;
const SWAR_CTRL: u64 = 0x2020_2020_2020_2020;

/// 256-entry ASCII hex nibble decode LUT (`0..=15` valid, `0xff` invalid).
pub(crate) const HEX_DECODE: [u8; 256] = [
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
];

#[inline]
pub(crate) fn swar_has_json_special(w: u64) -> bool {
    let q = w ^ u64::from_ne_bytes([b'"'; 8]);
    let s = w ^ u64::from_ne_bytes([b'\\'; 8]);
    ((q.wrapping_sub(SWAR_LO) & !q)
        | (s.wrapping_sub(SWAR_LO) & !s)
        | (w.wrapping_sub(SWAR_CTRL) & !w))
        & SWAR_HI
        != 0
}

pub(crate) struct JsonCursor<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> JsonCursor<'a> {
    pub(crate) fn new(text: &'a str) -> Self {
        Self { bytes: text.as_bytes(), pos: 0 }
    }

    pub(crate) fn skip_ws(&mut self) {
        while let Some(&b) = self.bytes.get(self.pos) {
            if matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
                self.pos = self.pos.saturating_add(1);
            } else {
                break;
            }
        }
    }

    pub(crate) fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    pub(crate) fn bump(&mut self) -> Option<u8> {
        let b = self.bytes.get(self.pos).copied()?;
        self.pos = self.pos.saturating_add(1);
        Some(b)
    }

    pub(crate) fn expect_eof(&mut self) -> Result<(), ()> {
        self.skip_ws();
        if self.pos == self.bytes.len() { Ok(()) } else { Err(()) }
    }

    fn hex_quad(&mut self) -> Result<u16, ()> {
        let mut val: u16 = 0;
        for _ in 0..4 {
            let b = self.bump().ok_or(())?;
            let digit = HEX_DECODE.get(usize::from(b)).copied().unwrap_or(0xff);
            if digit >= 16 {
                return Err(());
            }
            val = (val << 4) | u16::from(digit);
        }
        Ok(val)
    }

    fn decode_escape(&mut self, out: &mut String) -> Result<(), ()> {
        match self.bump().ok_or(())? {
            b'"' => out.push('"'),
            b'\\' => out.push('\\'),
            b'/' => out.push('/'),
            b'b' => out.push('\u{08}'),
            b'f' => out.push('\u{0C}'),
            b'n' => out.push('\n'),
            b'r' => out.push('\r'),
            b't' => out.push('\t'),
            b'u' => {
                let first = self.hex_quad()?;
                if (0xD800..=0xDBFF).contains(&first) {
                    if self.bump() != Some(b'\\') || self.bump() != Some(b'u') {
                        return Err(());
                    }
                    let second = self.hex_quad()?;
                    if !(0xDC00..=0xDFFF).contains(&second) {
                        return Err(());
                    }
                    let code = 0x10000u32
                        .saturating_add(u32::from(first.saturating_sub(0xD800)) << 10)
                        .saturating_add(u32::from(second.saturating_sub(0xDC00)));
                    out.push(char::from_u32(code).ok_or(())?);
                } else if (0xDC00..=0xDFFF).contains(&first) {
                    return Err(());
                } else {
                    out.push(char::from_u32(u32::from(first)).ok_or(())?);
                }
            }
            _ => return Err(()),
        }
        Ok(())
    }

    pub(crate) fn parse_string(&mut self) -> Result<Cow<'a, str>, ()> {
        if self.bump() != Some(b'"') {
            return Err(());
        }
        let start = self.pos;
        while let Some(chunk) = self.bytes.get(self.pos..self.pos.saturating_add(8)) {
            let Ok(arr) = <[u8; 8]>::try_from(chunk) else { break };
            if swar_has_json_special(u64::from_ne_bytes(arr)) {
                break;
            }
            self.pos = self.pos.saturating_add(8);
        }
        while let Some(&b) = self.bytes.get(self.pos) {
            if b == b'"' {
                let slice = self.bytes.get(start..self.pos).ok_or(())?;
                self.pos = self.pos.saturating_add(1);
                return Ok(Cow::Borrowed(std::str::from_utf8(slice).map_err(|_| ())?));
            }
            if b == b'\\' {
                let prefix = self.bytes.get(start..self.pos).ok_or(())?;
                let mut out = String::from(std::str::from_utf8(prefix).map_err(|_| ())?);
                self.pos = self.pos.saturating_add(1);
                self.decode_escape(&mut out)?;
                let mut chunk = self.pos;
                loop {
                    while let Some(word) = self.bytes.get(self.pos..self.pos.saturating_add(8)) {
                        let Ok(arr) = <[u8; 8]>::try_from(word) else { break };
                        if swar_has_json_special(u64::from_ne_bytes(arr)) {
                            break;
                        }
                        self.pos = self.pos.saturating_add(8);
                    }
                    let Some(&c) = self.bytes.get(self.pos) else { break };
                    if c == b'"' {
                        let tail = self.bytes.get(chunk..self.pos).ok_or(())?;
                        out.push_str(std::str::from_utf8(tail).map_err(|_| ())?);
                        self.pos = self.pos.saturating_add(1);
                        return Ok(Cow::Owned(out));
                    }
                    if c == b'\\' {
                        let seg = self.bytes.get(chunk..self.pos).ok_or(())?;
                        out.push_str(std::str::from_utf8(seg).map_err(|_| ())?);
                        self.pos = self.pos.saturating_add(1);
                        self.decode_escape(&mut out)?;
                        chunk = self.pos;
                    } else if c < 0x20 {
                        return Err(());
                    } else {
                        self.pos = self.pos.saturating_add(1);
                    }
                }
                return Err(());
            }
            if b < 0x20 {
                return Err(());
            }
            self.pos = self.pos.saturating_add(1);
        }
        Err(())
    }

    pub(crate) fn skip_string(&mut self) -> Result<(), ()> {
        if self.bump() != Some(b'"') {
            return Err(());
        }
        loop {
            while let Some(chunk) = self.bytes.get(self.pos..self.pos.saturating_add(8)) {
                let Ok(arr) = <[u8; 8]>::try_from(chunk) else { break };
                if swar_has_json_special(u64::from_ne_bytes(arr)) {
                    break;
                }
                self.pos = self.pos.saturating_add(8);
            }
            let Some(&b) = self.bytes.get(self.pos) else { break };
            if b == b'"' {
                self.pos = self.pos.saturating_add(1);
                return Ok(());
            }
            if b == b'\\' {
                self.pos = self.pos.saturating_add(1);
                match self.bump().ok_or(())? {
                    b'"' | b'\\' | b'/' | b'b' | b'f' | b'n' | b'r' | b't' => {}
                    b'u' => {
                        let first = self.hex_quad()?;
                        if (0xD800..=0xDBFF).contains(&first) {
                            if self.bump() != Some(b'\\') || self.bump() != Some(b'u') {
                                return Err(());
                            }
                            let second = self.hex_quad()?;
                            if !(0xDC00..=0xDFFF).contains(&second) {
                                return Err(());
                            }
                        } else if (0xDC00..=0xDFFF).contains(&first) {
                            return Err(());
                        }
                    }
                    _ => return Err(()),
                }
            } else if b < 0x20 {
                return Err(());
            } else {
                self.pos = self.pos.saturating_add(1);
            }
        }
        Err(())
    }

    /// Parses and validates a JSON number, returning `Some(u64)` iff it is a
    /// non-negative integer without fraction or exponent that fits in `u64`.
    pub(crate) fn parse_number_u64(&mut self) -> Result<Option<u64>, ()> {
        let neg = self.peek() == Some(b'-');
        if neg {
            self.pos = self.pos.saturating_add(1);
        }
        let first = self.bump().ok_or(())?;
        let mut acc: Option<u64> = if neg { None } else { Some(0) };
        match first {
            b'0' => {}
            b'1'..=b'9' => {
                acc = acc.map(|_| u64::from(first.saturating_sub(b'0')));
                while let Some(&b) = self.bytes.get(self.pos) {
                    if b.is_ascii_digit() {
                        self.pos = self.pos.saturating_add(1);
                        acc = acc.and_then(|v| {
                            v.checked_mul(10)?.checked_add(u64::from(b.saturating_sub(b'0')))
                        });
                    } else {
                        break;
                    }
                }
            }
            _ => return Err(()),
        }
        if self.peek() == Some(b'.') {
            self.pos = self.pos.saturating_add(1);
            acc = None;
            let mut has_digit = false;
            while let Some(&b) = self.bytes.get(self.pos) {
                if b.is_ascii_digit() {
                    has_digit = true;
                    self.pos = self.pos.saturating_add(1);
                } else {
                    break;
                }
            }
            if !has_digit {
                return Err(());
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.pos = self.pos.saturating_add(1);
            acc = None;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos = self.pos.saturating_add(1);
            }
            let mut has_digit = false;
            while let Some(&b) = self.bytes.get(self.pos) {
                if b.is_ascii_digit() {
                    has_digit = true;
                    self.pos = self.pos.saturating_add(1);
                } else {
                    break;
                }
            }
            if !has_digit {
                return Err(());
            }
        }
        Ok(acc)
    }

    pub(crate) fn consume_literal(&mut self, lit: &[u8]) -> Result<(), ()> {
        let end = self.pos.checked_add(lit.len()).ok_or(())?;
        if self.bytes.get(self.pos..end) == Some(lit) {
            self.pos = end;
            Ok(())
        } else {
            Err(())
        }
    }

    pub(crate) fn skip_value(&mut self, depth: usize) -> Result<(), ()> {
        if depth > MAX_DEPTH {
            return Err(());
        }
        self.skip_ws();
        match self.peek().ok_or(())? {
            b'"' => self.skip_string(),
            b'{' => {
                self.pos = self.pos.saturating_add(1);
                self.skip_ws();
                if self.peek() == Some(b'}') {
                    self.pos = self.pos.saturating_add(1);
                    return Ok(());
                }
                loop {
                    self.skip_ws();
                    self.skip_string()?;
                    self.skip_ws();
                    if self.bump() != Some(b':') {
                        return Err(());
                    }
                    self.skip_value(depth.saturating_add(1))?;
                    self.skip_ws();
                    match self.bump() {
                        Some(b',') => continue,
                        Some(b'}') => return Ok(()),
                        _ => return Err(()),
                    }
                }
            }
            b'[' => {
                self.pos = self.pos.saturating_add(1);
                self.skip_ws();
                if self.peek() == Some(b']') {
                    self.pos = self.pos.saturating_add(1);
                    return Ok(());
                }
                loop {
                    self.skip_value(depth.saturating_add(1))?;
                    self.skip_ws();
                    match self.bump() {
                        Some(b',') => continue,
                        Some(b']') => return Ok(()),
                        _ => return Err(()),
                    }
                }
            }
            b't' => self.consume_literal(b"true"),
            b'f' => self.consume_literal(b"false"),
            b'n' => self.consume_literal(b"null"),
            b'-' | b'0'..=b'9' => self.parse_number_u64().map(|_| ()),
            _ => Err(()),
        }
    }

    pub(crate) fn for_each_object_entry(
        &mut self,
        mut on_entry: impl FnMut(&mut Self, Cow<'a, str>) -> Result<(), ()>,
    ) -> Result<(), ()> {
        self.skip_ws();
        if self.bump() != Some(b'{') {
            return Err(());
        }
        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.pos = self.pos.saturating_add(1);
            return Ok(());
        }
        loop {
            self.skip_ws();
            let key = self.parse_string()?;
            self.skip_ws();
            if self.bump() != Some(b':') {
                return Err(());
            }
            self.skip_ws();
            on_entry(self, key)?;
            self.skip_ws();
            match self.bump() {
                Some(b',') => continue,
                Some(b'}') => return Ok(()),
                _ => return Err(()),
            }
        }
    }

    pub(crate) fn for_each_array_item(
        &mut self,
        mut on_item: impl FnMut(&mut Self) -> Result<(), ()>,
    ) -> Result<(), ()> {
        self.skip_ws();
        if self.bump() != Some(b'[') {
            return Err(());
        }
        self.skip_ws();
        if self.peek() == Some(b']') {
            self.pos = self.pos.saturating_add(1);
            return Ok(());
        }
        loop {
            self.skip_ws();
            on_item(self)?;
            self.skip_ws();
            match self.bump() {
                Some(b',') => continue,
                Some(b']') => return Ok(()),
                _ => return Err(()),
            }
        }
    }
}
