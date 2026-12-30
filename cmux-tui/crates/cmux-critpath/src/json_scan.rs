//! Zero-DOM RFC 8259 JSON byte scanner for span and event NDJSON streams.

use std::borrow::Cow;

const MAX_DEPTH: usize = 128;

/// Returns true if any byte in `word` is `"`, `\`, or a control byte `< 0x20`.
#[inline(always)]
fn has_str_special_swar(word: u64) -> bool {
    const LO: u64 = 0x0101_0101_0101_0101;
    const HI: u64 = 0x8080_8080_8080_8080;
    let q = word ^ 0x2222_2222_2222_2222;
    let has_quote = q.wrapping_sub(LO) & !q & HI;
    let bs = word ^ 0x5C5C_5C5C_5C5C_5C5C;
    let has_bs = bs.wrapping_sub(LO) & !bs & HI;
    // Control bytes (< 0x20): high bit clear and subtracting 0x20 borrows into bit 7.
    let has_ctrl = word.wrapping_sub(0x2020_2020_2020_2020) & !word & HI;
    (has_quote | has_bs | has_ctrl) != 0
}

#[inline(always)]
fn skip_plain_str_bytes(bytes: &[u8], mut pos: usize) -> usize {
    while let Some(chunk) = bytes.get(pos..pos.saturating_add(8)) {
        let Ok(arr): Result<[u8; 8], _> = chunk.try_into() else { break };
        if has_str_special_swar(u64::from_ne_bytes(arr)) {
            break;
        }
        pos = pos.saturating_add(8);
    }
    pos
}

pub(crate) struct Scanner<'a> {
    src: &'a str,
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Scanner<'a> {
    #[inline]
    pub(crate) fn new(src: &'a str) -> Self {
        Self { src, bytes: src.as_bytes(), pos: 0 }
    }

    #[inline]
    pub(crate) fn skip_ws(&mut self) {
        while let Some(&b) = self.bytes.get(self.pos) {
            if matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
                self.pos = self.pos.saturating_add(1);
            } else {
                break;
            }
        }
    }

    #[inline]
    pub(crate) fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    #[inline]
    pub(crate) fn is_eof(&mut self) -> bool {
        self.skip_ws();
        self.pos == self.bytes.len()
    }

    #[inline]
    fn eat(&mut self, expected: u8) -> bool {
        if self.bytes.get(self.pos) == Some(&expected) {
            self.pos = self.pos.saturating_add(1);
            true
        } else {
            false
        }
    }

    /// Parses a JSON string, borrowing directly when unescaped and falling back to
    /// `serde_json::from_str::<String>` only when backslash escapes are present.
    pub(crate) fn parse_str(&mut self) -> Option<Cow<'a, str>> {
        self.skip_ws();
        if !self.eat(b'"') {
            return None;
        }
        let start = self.pos;
        let mut has_escape = false;
        self.pos = skip_plain_str_bytes(self.bytes, self.pos);
        while let Some(&b) = self.bytes.get(self.pos) {
            if b == b'"' {
                let end = self.pos;
                self.pos = self.pos.saturating_add(1);
                if !has_escape {
                    return self.src.get(start..end).map(Cow::Borrowed);
                }
                let raw = self.src.get(start.saturating_sub(1)..self.pos)?;
                let unescaped: String = serde_json::from_str(raw).ok()?;
                return Some(Cow::Owned(unescaped));
            }
            if b == b'\\' {
                has_escape = true;
                self.pos = self.pos.saturating_add(2);
                if self.pos > self.bytes.len() {
                    return None;
                }
                self.pos = skip_plain_str_bytes(self.bytes, self.pos);
                continue;
            }
            if b < 0x20 {
                return None;
            }
            self.pos = self.pos.saturating_add(1);
        }
        None
    }

    /// Skips a JSON string while validating quotes, escapes, and control characters.
    pub(crate) fn skip_str(&mut self) -> bool {
        self.skip_ws();
        if !self.eat(b'"') {
            return false;
        }
        let start = self.pos;
        let mut has_escape = false;
        self.pos = skip_plain_str_bytes(self.bytes, self.pos);
        while let Some(&b) = self.bytes.get(self.pos) {
            if b == b'"' {
                self.pos = self.pos.saturating_add(1);
                if !has_escape {
                    return true;
                }
                return self
                    .src
                    .get(start.saturating_sub(1)..self.pos)
                    .is_some_and(|raw| serde_json::from_str::<String>(raw).is_ok());
            }
            if b == b'\\' {
                has_escape = true;
                self.pos = self.pos.saturating_add(2);
                if self.pos > self.bytes.len() {
                    return false;
                }
                self.pos = skip_plain_str_bytes(self.bytes, self.pos);
                continue;
            }
            if b < 0x20 {
                return false;
            }
            self.pos = self.pos.saturating_add(1);
        }
        false
    }

    /// Parses a JSON number as `f64`, or returns `Err(false)` on syntax error and `Ok(None)` if
    /// the current token is a valid non-number JSON value (which is skipped).
    pub(crate) fn parse_opt_ms(&mut self, scale_s: bool, depth: usize) -> Result<Option<i64>, ()> {
        self.skip_ws();
        let Some(first) = self.peek() else {
            return Err(());
        };
        if first != b'-' && !first.is_ascii_digit() {
            if self.skip_value(depth) {
                return Ok(None);
            }
            return Err(());
        }
        let start = self.pos;
        let neg = self.eat(b'-');
        let int_start = self.pos;
        let Some(d0) = self.peek() else {
            return Err(());
        };
        let mut int_val: i64 = 0;
        let mut digits: usize = 0;
        if d0 == b'0' {
            self.pos = self.pos.saturating_add(1);
            digits = 1;
            if self.peek().is_some_and(|b| b.is_ascii_digit()) {
                return Err(());
            }
        } else if d0.is_ascii_digit() {
            while let Some(&b) = self.bytes.get(self.pos) {
                if !b.is_ascii_digit() {
                    break;
                }
                if digits < 15 {
                    int_val = int_val
                        .saturating_mul(10)
                        .saturating_add(i64::from(b.saturating_sub(b'0')));
                }
                digits = digits.saturating_add(1);
                self.pos = self.pos.saturating_add(1);
            }
        } else {
            return Err(());
        }
        let _ = int_start;
        let mut is_float = false;
        if self.eat(b'.') {
            is_float = true;
            let frac_start = self.pos;
            while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                self.pos = self.pos.saturating_add(1);
            }
            if self.pos == frac_start {
                return Err(());
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            is_float = true;
            self.pos = self.pos.saturating_add(1);
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos = self.pos.saturating_add(1);
            }
            let exp_start = self.pos;
            while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                self.pos = self.pos.saturating_add(1);
            }
            if self.pos == exp_start {
                return Err(());
            }
        }
        // Fast exact integer path: <= 15 digits is guaranteed < 10^15 < 2^53, so f64 is exact.
        if !is_float && !scale_s && digits <= 15 {
            return Ok(Some(if neg { int_val.saturating_neg() } else { int_val }));
        }
        let raw = self.src.get(start..self.pos).ok_or(())?;
        let f: f64 = raw.parse().map_err(|_| ())?;
        if !f.is_finite() {
            return Err(());
        }
        let ms = if scale_s { (f * 1000.0) as i64 } else { f as i64 };
        Ok(Some(ms))
    }

    fn skip_number(&mut self) -> bool {
        let start = self.pos;
        let _ = self.eat(b'-');
        let Some(d0) = self.peek() else {
            return false;
        };
        if d0 == b'0' {
            self.pos = self.pos.saturating_add(1);
            if self.peek().is_some_and(|b| b.is_ascii_digit()) {
                return false;
            }
        } else if d0.is_ascii_digit() {
            while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                self.pos = self.pos.saturating_add(1);
            }
        } else {
            return false;
        }
        if self.eat(b'.') {
            let frac_start = self.pos;
            while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                self.pos = self.pos.saturating_add(1);
            }
            if self.pos == frac_start {
                return false;
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.pos = self.pos.saturating_add(1);
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos = self.pos.saturating_add(1);
            }
            let exp_start = self.pos;
            while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                self.pos = self.pos.saturating_add(1);
            }
            if self.pos == exp_start {
                return false;
            }
        }
        self.pos > start
    }

    pub(crate) fn skip_value(&mut self, depth: usize) -> bool {
        if depth >= MAX_DEPTH {
            return false;
        }
        self.skip_ws();
        let Some(b) = self.peek() else {
            return false;
        };
        match b {
            b'"' => self.skip_str(),
            b'-' | b'0'..=b'9' => self.skip_number(),
            b't' => self.eat_literal(b"true"),
            b'f' => self.eat_literal(b"false"),
            b'n' => self.eat_literal(b"null"),
            b'[' => {
                self.scan_array(depth.saturating_add(1), |s| s.skip_value(depth.saturating_add(1)))
            }
            b'{' => self.scan_object_skip(depth.saturating_add(1)),
            _ => false,
        }
    }

    fn eat_literal(&mut self, lit: &[u8]) -> bool {
        let end = self.pos.saturating_add(lit.len());
        if self.bytes.get(self.pos..end) == Some(lit) {
            self.pos = end;
            true
        } else {
            false
        }
    }

    fn scan_object_skip(&mut self, depth: usize) -> bool {
        if depth >= MAX_DEPTH || !self.eat(b'{') {
            return false;
        }
        self.skip_ws();
        if self.eat(b'}') {
            return true;
        }
        loop {
            if !self.skip_str() {
                return false;
            }
            self.skip_ws();
            if !self.eat(b':') {
                return false;
            }
            if !self.skip_value(depth) {
                return false;
            }
            self.skip_ws();
            if self.eat(b',') {
                continue;
            }
            return self.eat(b'}');
        }
    }

    pub(crate) fn scan_object(
        &mut self,
        depth: usize,
        mut on_field: impl FnMut(&mut Self, Cow<'a, str>) -> bool,
    ) -> bool {
        if depth >= MAX_DEPTH {
            return false;
        }
        self.skip_ws();
        if !self.eat(b'{') {
            return false;
        }
        self.skip_ws();
        if self.eat(b'}') {
            return true;
        }
        loop {
            let Some(key) = self.parse_str() else {
                return false;
            };
            self.skip_ws();
            if !self.eat(b':') {
                return false;
            }
            if !on_field(self, key) {
                return false;
            }
            self.skip_ws();
            if self.eat(b',') {
                continue;
            }
            return self.eat(b'}');
        }
    }

    pub(crate) fn scan_array(
        &mut self,
        depth: usize,
        mut on_elem: impl FnMut(&mut Self) -> bool,
    ) -> bool {
        if depth >= MAX_DEPTH {
            return false;
        }
        self.skip_ws();
        if !self.eat(b'[') {
            return false;
        }
        self.skip_ws();
        if self.eat(b']') {
            return true;
        }
        loop {
            if !on_elem(self) {
                return false;
            }
            self.skip_ws();
            if self.eat(b',') {
                continue;
            }
            return self.eat(b']');
        }
    }

    /// Parses an optional JSON string value: if the next token is `"..."`, returns `Ok(Some(s))`;
    /// if it is another valid JSON value, skips it and returns `Ok(None)`; on syntax error returns `Err(())`.
    pub(crate) fn parse_opt_str(&mut self, depth: usize) -> Result<Option<Cow<'a, str>>, ()> {
        self.skip_ws();
        if self.peek() == Some(b'"') {
            self.parse_str().map(Some).ok_or(())
        } else if self.skip_value(depth) {
            Ok(None)
        } else {
            Err(())
        }
    }
}
