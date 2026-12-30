//! Zero-DOM SWAR JSON scanner for extracting a sidebar document slice from a `sidebar.get` reply.

const MAX_SCAN_DEPTH: usize = 128;

/// Compares `n` against its decimal representation `text` without allocating.
#[inline]
pub(crate) fn u64_eq_str(mut n: u64, text: &str) -> bool {
    let mut buf = [0u8; 20];
    let mut pos = buf.len();
    loop {
        pos = pos.saturating_sub(1);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.saturating_add(u8::try_from(n % 10).unwrap_or(0));
        }
        n /= 10;
        if n == 0 {
            break;
        }
    }
    buf.get(pos..) == Some(text.as_bytes())
}

/// Extracts the raw JSON slice of the sidebar document from a `sidebar.get` reply:
/// `{"result": doc}` when `result` is an object containing top-level `"revision"`, else the
/// whole `input` slice. Returns `None` on invalid JSON, escaped top-level/result keys, or
/// nesting deeper than [`MAX_SCAN_DEPTH`], letting callers fall back to `serde_json`.
pub(crate) fn extract_document_slice(input: &[u8]) -> Option<&[u8]> {
    let mut s = Scanner { bytes: input, pos: 0 };
    s.skip_ws();
    if s.peek() != Some(b'{') {
        return None;
    }
    s.pos = s.pos.checked_add(1)?;
    s.skip_ws();

    let mut result_span: Option<(usize, usize)> = None;
    if s.peek() == Some(b'}') {
        s.pos = s.pos.checked_add(1)?;
    } else {
        loop {
            let key = s.scan_unescaped_str()?;
            s.skip_ws();
            s.eat_byte(b':')?;
            s.skip_ws();
            let val_start = s.pos;
            if key == b"result" && s.peek() == Some(b'{') {
                let (val_end, has_revision) = s.scan_object_check_revision(1)?;
                if has_revision {
                    result_span = Some((val_start, val_end));
                } else {
                    result_span = None;
                }
            } else {
                s.scan_value(1)?;
                if key == b"result" {
                    result_span = None;
                }
            }
            s.skip_ws();
            match s.peek() {
                Some(b',') => {
                    s.pos = s.pos.checked_add(1)?;
                    s.skip_ws();
                }
                Some(b'}') => {
                    s.pos = s.pos.checked_add(1)?;
                    break;
                }
                _ => return None,
            }
        }
    }
    s.skip_ws();
    if s.pos != input.len() {
        return None;
    }
    match result_span {
        Some((start, end)) => input.get(start..end),
        None => Some(input),
    }
}

struct Scanner<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Scanner<'a> {
    #[inline]
    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    #[inline]
    fn skip_ws(&mut self) {
        while let Some(b) = self.peek() {
            if matches!(b, b' ' | b'\n' | b'\r' | b'\t') {
                self.pos = self.pos.saturating_add(1);
            } else {
                break;
            }
        }
    }

    #[inline]
    fn eat_byte(&mut self, expected: u8) -> Option<()> {
        if self.peek() == Some(expected) {
            self.pos = self.pos.checked_add(1)?;
            Some(())
        } else {
            None
        }
    }

    /// Advances `self.pos` past 8-byte chunks of plain ASCII JSON string bytes
    /// (every byte in `0x20..=0x7F`, neither `"` nor `\\`).
    #[inline]
    fn skip_plain_ascii_str_swar(&mut self) {
        const LO: u64 = 0x0101_0101_0101_0101;
        const HI: u64 = 0x8080_8080_8080_8080;
        const QUOTE: u64 = u64::from_ne_bytes([b'"'; 8]);
        const SLASH: u64 = u64::from_ne_bytes([b'\\'; 8]);
        const CTRL_BIAS: u64 = u64::from_ne_bytes([0x60; 8]);
        while let Some(chunk) = self.bytes.get(self.pos..self.pos.saturating_add(8)) {
            let Ok(arr): Result<[u8; 8], _> = chunk.try_into() else { break };
            let w = u64::from_ne_bytes(arr);
            // Any byte >= 0x80 sets high bit; any byte < 0x20 fails `(w + 0x60) & 0x80 == 0x80`.
            // Since high bit is checked first, `(w & HI) == 0` guarantees every byte <= 0x7F,
            // so `b < 0x20` iff `(b + 0x60) < 0x80` iff `((w + 0x60) & HI) != HI`.
            let non_ascii = (w & HI) != 0;
            let has_ctrl = (w.wrapping_add(CTRL_BIAS) & HI) != HI;
            let xq = w ^ QUOTE;
            let xs = w ^ SLASH;
            let has_special = ((xq.wrapping_sub(LO) & !xq) | (xs.wrapping_sub(LO) & !xs)) & HI != 0;
            if non_ascii || has_ctrl || has_special {
                break;
            }
            self.pos = self.pos.saturating_add(8);
        }
    }

    /// Scans a JSON string that contains no backslash escapes, returning its raw inner bytes.
    /// Falls back (`None`) if any escape or invalid byte appears.
    #[inline]
    fn scan_unescaped_str(&mut self) -> Option<&'a [u8]> {
        self.eat_byte(b'"')?;
        let start = self.pos;
        let mut has_non_ascii = false;
        loop {
            self.skip_plain_ascii_str_swar();
            let b = self.peek()?;
            if b == b'"' {
                let slice = self.bytes.get(start..self.pos)?;
                if has_non_ascii && std::str::from_utf8(slice).is_err() {
                    return None;
                }
                self.pos = self.pos.checked_add(1)?;
                return Some(slice);
            }
            if b == b'\\' || b < 0x20 {
                return None;
            }
            if b >= 0x80 {
                has_non_ascii = true;
            }
            self.pos = self.pos.checked_add(1)?;
        }
    }

    /// Scans an object and reports `(end_pos, has_top_level_revision_key)`.
    fn scan_object_check_revision(&mut self, depth: usize) -> Option<(usize, bool)> {
        if depth > MAX_SCAN_DEPTH {
            return None;
        }
        self.eat_byte(b'{')?;
        self.skip_ws();
        let mut has_revision = false;
        if self.peek() == Some(b'}') {
            self.pos = self.pos.checked_add(1)?;
            return Some((self.pos, false));
        }
        loop {
            let key = self.scan_unescaped_str()?;
            if key == b"revision" {
                has_revision = true;
            }
            self.skip_ws();
            self.eat_byte(b':')?;
            self.skip_ws();
            self.scan_value(depth.checked_add(1)?)?;
            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.pos = self.pos.checked_add(1)?;
                    self.skip_ws();
                }
                Some(b'}') => {
                    self.pos = self.pos.checked_add(1)?;
                    return Some((self.pos, has_revision));
                }
                _ => return None,
            }
        }
    }

    fn scan_string(&mut self) -> Option<()> {
        self.eat_byte(b'"')?;
        let start = self.pos;
        let mut has_non_ascii = false;
        loop {
            self.skip_plain_ascii_str_swar();
            let b = self.peek()?;
            match b {
                b'"' => {
                    if has_non_ascii {
                        let slice = self.bytes.get(start..self.pos)?;
                        if std::str::from_utf8(slice).is_err() {
                            return None;
                        }
                    }
                    self.pos = self.pos.checked_add(1)?;
                    return Some(());
                }
                b'\\' => {
                    self.pos = self.pos.checked_add(1)?;
                    let esc = self.peek()?;
                    match esc {
                        b'"' | b'\\' | b'/' | b'b' | b'f' | b'n' | b'r' | b't' => {
                            self.pos = self.pos.checked_add(1)?;
                        }
                        b'u' => {
                            // Let serde_json validate Unicode escapes and surrogate pairs.
                            return None;
                        }
                        _ => return None,
                    }
                }
                0x00..=0x1F => return None,
                0x80..=0xFF => {
                    has_non_ascii = true;
                    self.pos = self.pos.checked_add(1)?;
                }
                _ => {
                    self.pos = self.pos.checked_add(1)?;
                }
            }
        }
    }

    fn scan_number(&mut self) -> Option<()> {
        if self.peek() == Some(b'-') {
            self.pos = self.pos.checked_add(1)?;
        }
        match self.peek()? {
            b'0' => {
                self.pos = self.pos.checked_add(1)?;
            }
            b'1'..=b'9' => {
                self.pos = self.pos.checked_add(1)?;
                while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                    self.pos = self.pos.checked_add(1)?;
                }
            }
            _ => return None,
        }
        if self.peek() == Some(b'.') {
            self.pos = self.pos.checked_add(1)?;
            if !self.peek().is_some_and(|b| b.is_ascii_digit()) {
                return None;
            }
            while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                self.pos = self.pos.checked_add(1)?;
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.pos = self.pos.checked_add(1)?;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos = self.pos.checked_add(1)?;
            }
            if !self.peek().is_some_and(|b| b.is_ascii_digit()) {
                return None;
            }
            while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                self.pos = self.pos.checked_add(1)?;
            }
        }
        Some(())
    }

    fn scan_literal(&mut self, lit: &[u8]) -> Option<()> {
        let end = self.pos.checked_add(lit.len())?;
        if self.bytes.get(self.pos..end) == Some(lit) {
            self.pos = end;
            Some(())
        } else {
            None
        }
    }

    fn scan_value(&mut self, depth: usize) -> Option<()> {
        if depth > MAX_SCAN_DEPTH {
            return None;
        }
        match self.peek()? {
            b'"' => self.scan_string(),
            b'{' => {
                self.pos = self.pos.checked_add(1)?;
                self.skip_ws();
                if self.peek() == Some(b'}') {
                    self.pos = self.pos.checked_add(1)?;
                    return Some(());
                }
                let next_depth = depth.checked_add(1)?;
                loop {
                    self.scan_string()?;
                    self.skip_ws();
                    self.eat_byte(b':')?;
                    self.skip_ws();
                    self.scan_value(next_depth)?;
                    self.skip_ws();
                    match self.peek() {
                        Some(b',') => {
                            self.pos = self.pos.checked_add(1)?;
                            self.skip_ws();
                        }
                        Some(b'}') => {
                            self.pos = self.pos.checked_add(1)?;
                            return Some(());
                        }
                        _ => return None,
                    }
                }
            }
            b'[' => {
                self.pos = self.pos.checked_add(1)?;
                self.skip_ws();
                if self.peek() == Some(b']') {
                    self.pos = self.pos.checked_add(1)?;
                    return Some(());
                }
                let next_depth = depth.checked_add(1)?;
                loop {
                    self.scan_value(next_depth)?;
                    self.skip_ws();
                    match self.peek() {
                        Some(b',') => {
                            self.pos = self.pos.checked_add(1)?;
                            self.skip_ws();
                        }
                        Some(b']') => {
                            self.pos = self.pos.checked_add(1)?;
                            return Some(());
                        }
                        _ => return None,
                    }
                }
            }
            b't' => self.scan_literal(b"true"),
            b'f' => self.scan_literal(b"false"),
            b'n' => self.scan_literal(b"null"),
            b'-' | b'0'..=b'9' => self.scan_number(),
            _ => None,
        }
    }
}
