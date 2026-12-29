//! Streaming zero-DOM RFC 8259 JSON scanner with 8-byte SWAR plain-string scanning.
//!
//! Lets browser importers (`arc`, `chromium`, `firefox`) extract only the fields they need
//! while blasting past megabytes of ignored fields (`cookies`, `formdata`, `storage`,
//! `meta_info`, unpinned sidebar data) without allocating `serde_json::Value` trees.

use std::borrow::Cow;

const MAX_DEPTH: usize = 128;

#[derive(Debug)]
pub(crate) struct ScanError(&'static str);

impl ScanError {
    pub(crate) fn message(&self) -> &'static str {
        self.0
    }
}

pub(crate) struct Cursor<'a> {
    bytes: &'a [u8],
    pos: usize,
    depth: usize,
}

impl<'a> Cursor<'a> {
    pub(crate) fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, pos: 0, depth: 0 }
    }

    #[inline]
    pub(crate) fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    #[inline]
    fn next_byte(&mut self) -> Option<u8> {
        let b = self.bytes.get(self.pos).copied()?;
        self.pos = self.pos.saturating_add(1);
        Some(b)
    }

    #[inline]
    pub(crate) fn skip_ws(&mut self) {
        while let Some(&b) = self.bytes.get(self.pos) {
            if matches!(b, b' ' | b'\n' | b'\r' | b'\t') {
                self.pos = self.pos.saturating_add(1);
            } else {
                break;
            }
        }
    }

    pub(crate) fn expect_eof(&mut self) -> Result<(), ScanError> {
        self.skip_ws();
        if self.pos == self.bytes.len() { Ok(()) } else { Err(ScanError("trailing characters")) }
    }

    #[inline]
    fn enter_container(&mut self) -> Result<(), ScanError> {
        if self.depth >= MAX_DEPTH {
            return Err(ScanError("recursion limit exceeded"));
        }
        self.depth = self.depth.saturating_add(1);
        Ok(())
    }

    #[inline]
    fn leave_container(&mut self) {
        self.depth = self.depth.saturating_sub(1);
    }

    /// Advances `pos` across a run of bytes containing no `"`, `\`, or `< 0x20` control byte,
    /// using 8-byte SWAR probes.
    #[inline]
    fn scan_plain_string_run(&mut self) {
        const LO: u64 = 0x0101_0101_0101_0101;
        const HI: u64 = 0x8080_8080_8080_8080;
        const CTRL: u64 = 0x2020_2020_2020_2020;
        const QUOTE: u64 = 0x2222_2222_2222_2222;
        const BSLASH: u64 = 0x5c5c_5c5c_5c5c_5c5c;

        if let Some(rest) = self.bytes.get(self.pos..) {
            let mut offset = 0usize;
            for chunk in rest.chunks_exact(8) {
                let Ok(arr): Result<[u8; 8], _> = chunk.try_into() else { break };
                let w = u64::from_ne_bytes(arr);
                let has_ctrl = w.wrapping_sub(CTRL) & !w & HI;
                let xq = w ^ QUOTE;
                let has_quote = xq.wrapping_sub(LO) & !xq & HI;
                let xb = w ^ BSLASH;
                let has_bslash = xb.wrapping_sub(LO) & !xb & HI;
                if (has_ctrl | has_quote | has_bslash) != 0 {
                    break;
                }
                offset = offset.saturating_add(8);
            }
            self.pos = self.pos.saturating_add(offset);
        }

        while let Some(&b) = self.bytes.get(self.pos) {
            if b == b'"' || b == b'\\' || b < 0x20 {
                break;
            }
            self.pos = self.pos.saturating_add(1);
        }
    }

    fn read_hex4(&mut self) -> Result<u16, ScanError> {
        let Some(slice) = self.bytes.get(self.pos..self.pos.saturating_add(4)) else {
            return Err(ScanError("eof in unicode escape"));
        };
        let mut val = 0u16;
        for &b in slice {
            let d = match b {
                b'0'..=b'9' => u16::from(b - b'0'),
                b'a'..=b'f' => u16::from(b - b'a' + 10),
                b'A'..=b'F' => u16::from(b - b'A' + 10),
                _ => return Err(ScanError("invalid hex escape")),
            };
            val = (val << 4) | d;
        }
        self.pos = self.pos.saturating_add(4);
        Ok(val)
    }

    fn decode_escape(&mut self) -> Result<char, ScanError> {
        let esc = self.next_byte().ok_or(ScanError("eof in escape"))?;
        match esc {
            b'"' => Ok('"'),
            b'\\' => Ok('\\'),
            b'/' => Ok('/'),
            b'b' => Ok('\u{0008}'),
            b'f' => Ok('\u{000C}'),
            b'n' => Ok('\n'),
            b'r' => Ok('\r'),
            b't' => Ok('\t'),
            b'u' => {
                let code = self.read_hex4()?;
                if (0xD800..=0xDBFF).contains(&code) {
                    if self.next_byte() != Some(b'\\') || self.next_byte() != Some(b'u') {
                        return Err(ScanError("lone leading surrogate"));
                    }
                    let low = self.read_hex4()?;
                    if !(0xDC00..=0xDFFF).contains(&low) {
                        return Err(ScanError("invalid trailing surrogate"));
                    }
                    let combined =
                        0x1_0000u32 + ((u32::from(code - 0xD800) << 10) | u32::from(low - 0xDC00));
                    char::from_u32(combined).ok_or(ScanError("invalid unicode scalar"))
                } else if (0xDC00..=0xDFFF).contains(&code) {
                    Err(ScanError("lone trailing surrogate"))
                } else {
                    char::from_u32(u32::from(code)).ok_or(ScanError("invalid unicode scalar"))
                }
            }
            _ => Err(ScanError("invalid escape")),
        }
    }

    /// Reads a JSON string, borrowing directly when unescaped.
    pub(crate) fn read_str(&mut self) -> Result<Cow<'a, str>, ScanError> {
        self.skip_ws();
        if self.next_byte() != Some(b'"') {
            return Err(ScanError("expected string"));
        }
        let start = self.pos;
        self.scan_plain_string_run();
        match self.peek() {
            Some(b'"') => {
                let slice = self.bytes.get(start..self.pos).ok_or(ScanError("eof"))?;
                let s = std::str::from_utf8(slice).map_err(|_| ScanError("invalid utf-8"))?;
                self.pos = self.pos.saturating_add(1);
                Ok(Cow::Borrowed(s))
            }
            Some(b'\\') => {
                let first = self.bytes.get(start..self.pos).ok_or(ScanError("eof"))?;
                let first_str =
                    std::str::from_utf8(first).map_err(|_| ScanError("invalid utf-8"))?;
                let mut out = String::with_capacity(first_str.len().saturating_add(16));
                out.push_str(first_str);
                loop {
                    match self.peek() {
                        Some(b'"') => {
                            self.pos = self.pos.saturating_add(1);
                            return Ok(Cow::Owned(out));
                        }
                        Some(b'\\') => {
                            self.pos = self.pos.saturating_add(1);
                            out.push(self.decode_escape()?);
                            let seg_start = self.pos;
                            self.scan_plain_string_run();
                            if self.pos > seg_start {
                                let seg =
                                    self.bytes.get(seg_start..self.pos).ok_or(ScanError("eof"))?;
                                let seg_str = std::str::from_utf8(seg)
                                    .map_err(|_| ScanError("invalid utf-8"))?;
                                out.push_str(seg_str);
                            }
                        }
                        Some(_) => return Err(ScanError("control character in string")),
                        None => return Err(ScanError("eof in string")),
                    }
                }
            }
            Some(_) => Err(ScanError("control character in string")),
            None => Err(ScanError("eof in string")),
        }
    }

    /// Reads an optional JSON string: returns `Some(s)` if the next token is a string,
    /// otherwise skips the value and returns `None`.
    pub(crate) fn read_opt_str(&mut self) -> Result<Option<Cow<'a, str>>, ScanError> {
        self.skip_ws();
        if self.peek() == Some(b'"') {
            Ok(Some(self.read_str()?))
        } else {
            self.skip_value()?;
            Ok(None)
        }
    }

    /// Skips a JSON string without allocating, validating UTF-8 and escape sequences.
    pub(crate) fn skip_string(&mut self) -> Result<(), ScanError> {
        self.skip_ws();
        if self.next_byte() != Some(b'"') {
            return Err(ScanError("expected string"));
        }
        loop {
            let seg_start = self.pos;
            self.scan_plain_string_run();
            if self.pos > seg_start {
                let seg = self.bytes.get(seg_start..self.pos).ok_or(ScanError("eof"))?;
                if std::str::from_utf8(seg).is_err() {
                    return Err(ScanError("invalid utf-8"));
                }
            }
            match self.peek() {
                Some(b'"') => {
                    self.pos = self.pos.saturating_add(1);
                    return Ok(());
                }
                Some(b'\\') => {
                    self.pos = self.pos.saturating_add(1);
                    let _ = self.decode_escape()?;
                }
                Some(_) => return Err(ScanError("control character in string")),
                None => return Err(ScanError("eof in string")),
            }
        }
    }

    fn scan_number(&mut self) -> Result<(&'a str, bool), ScanError> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos = self.pos.saturating_add(1);
        }
        match self.next_byte() {
            Some(b'0') => {}
            Some(b'1'..=b'9') => {
                while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                    self.pos = self.pos.saturating_add(1);
                }
            }
            _ => return Err(ScanError("invalid number")),
        }
        let mut is_float = false;
        if self.peek() == Some(b'.') {
            is_float = true;
            self.pos = self.pos.saturating_add(1);
            if !self.peek().is_some_and(|b| b.is_ascii_digit()) {
                return Err(ScanError("invalid fraction"));
            }
            while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                self.pos = self.pos.saturating_add(1);
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            is_float = true;
            self.pos = self.pos.saturating_add(1);
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos = self.pos.saturating_add(1);
            }
            if !self.peek().is_some_and(|b| b.is_ascii_digit()) {
                return Err(ScanError("invalid exponent"));
            }
            while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                self.pos = self.pos.saturating_add(1);
            }
        }
        let raw = self.bytes.get(start..self.pos).ok_or(ScanError("eof"))?;
        let text = std::str::from_utf8(raw).map_err(|_| ScanError("invalid number utf-8"))?;
        // Match serde_json: out-of-range floats (overflowing to infinity) are syntax errors.
        if is_float {
            let f = text.parse::<f64>().map_err(|_| ScanError("invalid float"))?;
            if !f.is_finite() {
                return Err(ScanError("number out of range"));
            }
        } else if text.len() > 20 {
            let f = text.parse::<f64>().map_err(|_| ScanError("invalid number"))?;
            if !f.is_finite() {
                return Err(ScanError("number out of range"));
            }
        }
        Ok((text, is_float))
    }

    fn expect_literal(&mut self, lit: &[u8]) -> Result<(), ScanError> {
        let end = self.pos.saturating_add(lit.len());
        if self.bytes.get(self.pos..end) == Some(lit) {
            self.pos = end;
            Ok(())
        } else {
            Err(ScanError("invalid literal"))
        }
    }

    /// Reads a Swift-style double (`json::double`): bool as 1.0/0.0, number as f64, else None.
    pub(crate) fn read_swift_double(&mut self) -> Result<Option<f64>, ScanError> {
        self.skip_ws();
        match self.peek() {
            Some(b't') => {
                self.expect_literal(b"true")?;
                Ok(Some(1.0))
            }
            Some(b'f') => {
                self.expect_literal(b"false")?;
                Ok(Some(0.0))
            }
            Some(b'-' | b'0'..=b'9') => {
                let (raw, _) = self.scan_number()?;
                Ok(raw.parse::<f64>().ok().filter(|f| f.is_finite()))
            }
            _ => {
                self.skip_value()?;
                Ok(None)
            }
        }
    }

    /// Reads a Swift-style int (`json::int`): bool as 1/0, exact integral number in i64 range.
    #[cfg(feature = "full")]
    pub(crate) fn read_swift_int(&mut self) -> Result<Option<i64>, ScanError> {
        self.skip_ws();
        match self.peek() {
            Some(b't') => {
                self.expect_literal(b"true")?;
                Ok(Some(1))
            }
            Some(b'f') => {
                self.expect_literal(b"false")?;
                Ok(Some(0))
            }
            Some(b'-' | b'0'..=b'9') => {
                let (raw, is_float) = self.scan_number()?;
                if !is_float {
                    if let Ok(i) = raw.parse::<i64>() {
                        return Ok(Some(i));
                    }
                    if raw.parse::<u64>().is_ok() {
                        return Ok(None);
                    }
                }
                let Ok(float) = raw.parse::<f64>() else { return Ok(None) };
                #[allow(
                    clippy::cast_possible_truncation,
                    reason = "the value is integral and inside i64 range, checked first"
                )]
                let whole = (float.is_finite()
                    && float.fract() == 0.0
                    && (-9_223_372_036_854_775_808.0..9_223_372_036_854_775_808.0)
                        .contains(&float))
                .then_some(float as i64);
                Ok(whole)
            }
            _ => {
                self.skip_value()?;
                Ok(None)
            }
        }
    }

    /// Reads a Swift-style bool (`json::boolean`): bool, or numeric 0.0 / 1.0, else None.
    #[cfg(feature = "full")]
    pub(crate) fn read_swift_bool(&mut self) -> Result<Option<bool>, ScanError> {
        self.skip_ws();
        match self.peek() {
            Some(b't') => {
                self.expect_literal(b"true")?;
                Ok(Some(true))
            }
            Some(b'f') => {
                self.expect_literal(b"false")?;
                Ok(Some(false))
            }
            Some(b'-' | b'0'..=b'9') => {
                let (raw, _) = self.scan_number()?;
                let Ok(num) = raw.parse::<f64>() else { return Ok(None) };
                if num == 0.0 {
                    Ok(Some(false))
                } else if num == 1.0 {
                    Ok(Some(true))
                } else {
                    Ok(None)
                }
            }
            _ => {
                self.skip_value()?;
                Ok(None)
            }
        }
    }

    /// Skips any valid JSON value without allocating.
    pub(crate) fn skip_value(&mut self) -> Result<(), ScanError> {
        self.skip_ws();
        match self.peek() {
            Some(b'"') => self.skip_string(),
            Some(b'-' | b'0'..=b'9') => self.scan_number().map(|_| ()),
            Some(b't') => self.expect_literal(b"true"),
            Some(b'f') => self.expect_literal(b"false"),
            Some(b'n') => self.expect_literal(b"null"),
            Some(b'{') => self.skip_object(),
            Some(b'[') => self.skip_array(),
            Some(_) => Err(ScanError("unexpected byte")),
            None => Err(ScanError("unexpected eof")),
        }
    }

    fn skip_object(&mut self) -> Result<(), ScanError> {
        self.enter_container()?;
        self.pos = self.pos.saturating_add(1); // '{'
        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.pos = self.pos.saturating_add(1);
            self.leave_container();
            return Ok(());
        }
        loop {
            self.skip_string()?;
            self.skip_ws();
            if self.next_byte() != Some(b':') {
                return Err(ScanError("expected colon"));
            }
            self.skip_value()?;
            self.skip_ws();
            match self.next_byte() {
                Some(b',') => {
                    self.skip_ws();
                }
                Some(b'}') => {
                    self.leave_container();
                    return Ok(());
                }
                _ => return Err(ScanError("expected comma or closing brace")),
            }
        }
    }

    fn skip_array(&mut self) -> Result<(), ScanError> {
        self.enter_container()?;
        self.pos = self.pos.saturating_add(1); // '['
        self.skip_ws();
        if self.peek() == Some(b']') {
            self.pos = self.pos.saturating_add(1);
            self.leave_container();
            return Ok(());
        }
        loop {
            self.skip_value()?;
            self.skip_ws();
            match self.next_byte() {
                Some(b',') => {}
                Some(b']') => {
                    self.leave_container();
                    return Ok(());
                }
                _ => return Err(ScanError("expected comma or closing bracket")),
            }
        }
    }

    /// Iterates every `(key, value)` pair of a JSON object; caller must consume each value.
    pub(crate) fn for_each_object_entry(
        &mut self,
        mut f: impl FnMut(&mut Self, Cow<'a, str>) -> Result<(), ScanError>,
    ) -> Result<(), ScanError> {
        self.skip_ws();
        if self.next_byte() != Some(b'{') {
            return Err(ScanError("expected object"));
        }
        self.enter_container()?;
        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.pos = self.pos.saturating_add(1);
            self.leave_container();
            return Ok(());
        }
        loop {
            let key = self.read_str()?;
            self.skip_ws();
            if self.next_byte() != Some(b':') {
                return Err(ScanError("expected colon"));
            }
            f(self, key)?;
            self.skip_ws();
            match self.next_byte() {
                Some(b',') => {}
                Some(b'}') => {
                    self.leave_container();
                    return Ok(());
                }
                _ => return Err(ScanError("expected comma or closing brace")),
            }
        }
    }

    /// Iterates every element of a JSON array; caller must consume each element.
    pub(crate) fn for_each_array_elem(
        &mut self,
        mut f: impl FnMut(&mut Self) -> Result<(), ScanError>,
    ) -> Result<(), ScanError> {
        self.skip_ws();
        if self.next_byte() != Some(b'[') {
            return Err(ScanError("expected array"));
        }
        self.enter_container()?;
        self.skip_ws();
        if self.peek() == Some(b']') {
            self.pos = self.pos.saturating_add(1);
            self.leave_container();
            return Ok(());
        }
        loop {
            f(self)?;
            self.skip_ws();
            match self.next_byte() {
                Some(b',') => {}
                Some(b']') => {
                    self.leave_container();
                    return Ok(());
                }
                _ => return Err(ScanError("expected comma or closing bracket")),
            }
        }
    }
}
