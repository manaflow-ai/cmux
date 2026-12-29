//! The strict duplicate-key check for page frames, a port of CmuxNextAgentPane
//! `AcpmuxJSONKeys` (AcpmuxJSONKeys.swift, ad349 round 7). A parser keeps one
//! of two duplicate keys without an error (Foundation one, serde_json the
//! last), so a frame with a duplicate could be checked as one value and acted
//! on as the other: such a frame is refused before any parse.
//!
//! It reads the whole JSON grammar (RFC 8259) without recursion. Keys are
//! decoded and compared after NFC normalization, as Swift compares strings
//! (canonical equivalence), so a composed and a decomposed accent are one key
//! here too.

use std::borrow::Cow;
use std::collections::HashSet;
use unicode_normalization::UnicodeNormalization;

/// Max keys kept inline in the shared flat stack before promoting an object to a `HashSet`.
const SMALL_OBJECT_LIMIT: usize = 12;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Verdict {
    Clean,
    Malformed,
    Duplicate,
}

/// The verdict on `text`: not one well-formed JSON text, an object with two
/// keys that are equal strings, or clean.
pub fn verdict(text: &str) -> Verdict {
    let bytes = text.as_bytes();
    if bytes.is_empty() {
        return Verdict::Malformed;
    }
    let mut reader = Reader {
        text,
        bytes,
        i: 0,
        stack: Vec::with_capacity(8),
        small_keys: Vec::with_capacity(16),
        duplicate: false,
    };
    let well_formed = reader.well_formed_without_duplicates();
    if reader.duplicate {
        Verdict::Duplicate
    } else if well_formed {
        Verdict::Clean
    } else {
        Verdict::Malformed
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Expect {
    Value,
    ValueOrEnd,
    Key,
    KeyOrEnd,
    CommaOrEnd,
}

enum Container<'a> {
    Array,
    /// Object keys stored in `Reader::small_keys[start..]`.
    SmallObject {
        start: usize,
    },
    /// Promoted object with > `SMALL_OBJECT_LIMIT` keys.
    LargeObject(HashSet<Cow<'a, str>>),
}

struct Reader<'a> {
    text: &'a str,
    bytes: &'a [u8],
    i: usize,
    stack: Vec<Container<'a>>,
    small_keys: Vec<Cow<'a, str>>,
    duplicate: bool,
}

/// Returns true if any byte in `word` is `< 0x20`, `>= 0x80`, `"` (0x22), or `\` (0x5c).
#[inline]
fn swar_has_special_json_byte(word: u64) -> bool {
    const HIGH: u64 = 0x8080_8080_8080_8080;
    const LO: u64 = 0x0101_0101_0101_0101;
    let non_ascii = word & HIGH;
    // Given all bytes < 0x80, wrapping_sub(0x20) sets the high bit iff byte < 0x20.
    let ctrl = word.wrapping_sub(0x2020_2020_2020_2020) & !word & HIGH;
    let q = word ^ 0x2222_2222_2222_2222;
    let has_quote = q.wrapping_sub(LO) & !q & HIGH;
    let b = word ^ 0x5c5c_5c5c_5c5c_5c5c;
    let has_backslash = b.wrapping_sub(LO) & !b & HIGH;
    (non_ascii | ctrl | has_quote | has_backslash) != 0
}

#[inline]
fn hex_nibble(b: u8) -> Option<u32> {
    match b {
        b'0'..=b'9' => Some(u32::from(b - b'0')),
        b'a'..=b'f' => Some(u32::from(b - b'a' + 10)),
        b'A'..=b'F' => Some(u32::from(b - b'A' + 10)),
        _ => None,
    }
}

impl<'a> Reader<'a> {
    #[inline]
    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.i).copied()
    }

    #[inline]
    fn pop_container(&mut self) {
        if let Some(Container::SmallObject { start }) = self.stack.pop() {
            self.small_keys.truncate(start);
        }
    }

    #[inline]
    fn insert_key(&mut self, key: Cow<'a, str>) -> bool {
        match self.stack.last_mut() {
            Some(Container::SmallObject { start }) => {
                let slice = self.small_keys.get(*start..).unwrap_or_default();
                if slice.iter().any(|existing| existing.as_ref() == key.as_ref()) {
                    self.duplicate = true;
                    return false;
                }
                if slice.len() >= SMALL_OBJECT_LIMIT {
                    let start_idx = *start;
                    let mut set = HashSet::with_capacity(slice.len() + 4);
                    for existing in self.small_keys.drain(start_idx..) {
                        set.insert(existing);
                    }
                    set.insert(key);
                    if let Some(top) = self.stack.last_mut() {
                        *top = Container::LargeObject(set);
                    }
                } else {
                    self.small_keys.push(key);
                }
                true
            }
            Some(Container::LargeObject(keys)) => {
                if !keys.insert(key) {
                    self.duplicate = true;
                    return false;
                }
                true
            }
            _ => false,
        }
    }

    fn well_formed_without_duplicates(&mut self) -> bool {
        let mut expect = Expect::Value;
        self.space();
        while let Some(byte) = self.peek() {
            match expect {
                Expect::Value | Expect::ValueOrEnd => {
                    if expect == Expect::ValueOrEnd && byte == b']' {
                        self.i += 1;
                        self.pop_container();
                        expect = Expect::CommaOrEnd;
                    } else {
                        match byte {
                            b'{' => {
                                let start = self.small_keys.len();
                                self.stack.push(Container::SmallObject { start });
                                self.i += 1;
                                expect = Expect::KeyOrEnd;
                            }
                            b'[' => {
                                self.stack.push(Container::Array);
                                self.i += 1;
                                expect = Expect::ValueOrEnd;
                            }
                            b'"' => {
                                if !self.skip_string() {
                                    return false;
                                }
                                expect = Expect::CommaOrEnd;
                            }
                            b't' | b'f' | b'n' => {
                                if !self.literal() {
                                    return false;
                                }
                                expect = Expect::CommaOrEnd;
                            }
                            b'-' | b'0'..=b'9' => {
                                if !self.number() {
                                    return false;
                                }
                                expect = Expect::CommaOrEnd;
                            }
                            _ => return false,
                        }
                    }
                }
                Expect::Key | Expect::KeyOrEnd => {
                    if expect == Expect::KeyOrEnd && byte == b'}' {
                        self.i += 1;
                        self.pop_container();
                        expect = Expect::CommaOrEnd;
                    } else {
                        if byte != b'"' {
                            return false;
                        }
                        let Some(key) = self.decode_key() else { return false };
                        if !self.insert_key(key) {
                            return false;
                        }
                        self.space();
                        if self.peek() != Some(b':') {
                            return false;
                        }
                        self.i += 1;
                        expect = Expect::Value;
                    }
                }
                Expect::CommaOrEnd => {
                    let Some(top) = self.stack.last() else { return false };
                    let array = matches!(top, Container::Array);
                    match (byte, array) {
                        (b',', false) => expect = Expect::Key,
                        (b',', true) => expect = Expect::Value,
                        (b'}', false) | (b']', true) => {
                            self.pop_container();
                            expect = Expect::CommaOrEnd;
                        }
                        _ => return false,
                    }
                    self.i += 1;
                }
            }
            self.space();
        }
        expect == Expect::CommaOrEnd && self.stack.is_empty()
    }

    #[inline]
    fn space(&mut self) {
        while let Some(&b) = self.bytes.get(self.i) {
            if matches!(b, b' ' | b'\n' | b'\r' | b'\t') {
                self.i += 1;
            } else {
                break;
            }
        }
    }

    fn literal(&mut self) -> bool {
        let rest = self.bytes.get(self.i..).unwrap_or_default();
        for word in [&b"true"[..], b"false", b"null"] {
            if rest.starts_with(word) {
                self.i += word.len();
                return true;
            }
        }
        false
    }

    #[inline]
    fn digits(&mut self) -> bool {
        let start = self.i;
        while self.bytes.get(self.i).is_some_and(u8::is_ascii_digit) {
            self.i += 1;
        }
        self.i > start
    }

    fn number(&mut self) -> bool {
        if self.peek() == Some(b'-') {
            self.i += 1;
        }
        match self.peek() {
            Some(b'0') => self.i += 1,
            Some(b'1'..=b'9') => {
                self.digits();
            }
            _ => return false,
        }
        if self.peek() == Some(b'.') {
            self.i += 1;
            if !self.digits() {
                return false;
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.i += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.i += 1;
            }
            if !self.digits() {
                return false;
            }
        }
        true
    }

    #[inline]
    fn hex4(&self, at: usize) -> Option<u32> {
        let digits = self.bytes.get(at..at + 4)?;
        let [d0, d1, d2, d3] = *digits else { return None };
        Some(
            (hex_nibble(d0)? << 12)
                | (hex_nibble(d1)? << 8)
                | (hex_nibble(d2)? << 4)
                | hex_nibble(d3)?,
        )
    }

    /// Advance `self.i` over a run of unescaped printable ASCII bytes (`0x20..=0x7f` excluding `"` and `\`).
    #[inline]
    fn skip_plain_ascii(&mut self) {
        let bytes = self.bytes;
        let len = bytes.len();
        while self.i + 8 <= len {
            let Some(chunk) = bytes.get(self.i..self.i + 8) else { break };
            let Ok(arr) = <[u8; 8]>::try_from(chunk) else { break };
            if swar_has_special_json_byte(u64::from_ne_bytes(arr)) {
                break;
            }
            self.i += 8;
        }
        while let Some(&b) = bytes.get(self.i) {
            if (0x20..0x80).contains(&b) && b != b'"' && b != b'\\' {
                self.i += 1;
            } else {
                break;
            }
        }
    }

    /// Advance over an escape sequence starting at `self.i` (which points at `\`).
    /// When `out` is `Some`, appends the decoded UTF-8 bytes.
    fn consume_escape(&mut self, out: Option<&mut Vec<u8>>) -> bool {
        let Some(&escape) = self.bytes.get(self.i + 1) else { return false };
        let escaped = match escape {
            b'"' | b'\\' | b'/' => escape,
            b'b' => 0x08,
            b'f' => 0x0C,
            b'n' => b'\n',
            b'r' => b'\r',
            b't' => b'\t',
            b'u' => {
                let Some(mut scalar) = self.hex4(self.i + 2) else { return false };
                self.i += 6;
                if (0xD800..=0xDBFF).contains(&scalar) {
                    if self.bytes.get(self.i) != Some(&b'\\')
                        || self.bytes.get(self.i + 1) != Some(&b'u')
                    {
                        return false;
                    }
                    let Some(low) = self.hex4(self.i + 2) else { return false };
                    if !(0xDC00..=0xDFFF).contains(&low) {
                        return false;
                    }
                    self.i += 6;
                    scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00);
                } else if (0xDC00..=0xDFFF).contains(&scalar) {
                    return false;
                }
                let Some(c) = char::from_u32(scalar) else { return false };
                if let Some(buf) = out {
                    let mut tmp = [0u8; 4];
                    buf.extend_from_slice(c.encode_utf8(&mut tmp).as_bytes());
                }
                return true;
            }
            _ => return false,
        };
        if let Some(buf) = out {
            buf.push(escaped);
        }
        self.i += 2;
        true
    }

    /// Skip a JSON string value starting at `"` without allocating.
    fn skip_string(&mut self) -> bool {
        self.i += 1;
        while self.i < self.bytes.len() {
            self.skip_plain_ascii();
            let Some(&byte) = self.bytes.get(self.i) else { return false };
            if byte == b'"' {
                self.i += 1;
                return true;
            }
            if byte < 0x20 {
                return false;
            }
            if byte == b'\\' {
                if !self.consume_escape(None) {
                    return false;
                }
                continue;
            }
            // Input is `&str`, so any non-ASCII byte starts a valid UTF-8 scalar.
            let Some(ch) = self.text.get(self.i..).and_then(|s| s.chars().next()) else {
                return false;
            };
            self.i += ch.len_utf8();
        }
        false
    }

    /// Decode and NFC-normalize a JSON object key starting at `"`.
    /// Borrows directly from `self.text` for unescaped ASCII keys (zero allocations).
    fn decode_key(&mut self) -> Option<Cow<'a, str>> {
        self.i += 1;
        let start = self.i;
        self.skip_plain_ascii();
        if self.bytes.get(self.i) == Some(&b'"') {
            // Fast path: unescaped ASCII key (already in NFC form).
            let key = self.text.get(start..self.i)?;
            self.i += 1;
            return Some(Cow::Borrowed(key));
        }
        // Slow path: non-ASCII or escaped key.
        let mut out: Option<Vec<u8>> = None;
        let mut run_start = start;
        while self.i < self.bytes.len() {
            let byte = *self.bytes.get(self.i)?;
            if byte == b'"' {
                let end = self.i;
                self.i += 1;
                return match out {
                    None => {
                        let raw = self.text.get(start..end)?;
                        if raw.is_ascii() {
                            Some(Cow::Borrowed(raw))
                        } else {
                            Some(Cow::Owned(raw.nfc().collect()))
                        }
                    }
                    Some(mut buf) => {
                        if let Some(tail) = self.bytes.get(run_start..end) {
                            buf.extend_from_slice(tail);
                        }
                        let decoded = String::from_utf8(buf).ok()?;
                        if decoded.is_ascii() {
                            Some(Cow::Owned(decoded))
                        } else {
                            Some(Cow::Owned(decoded.nfc().collect()))
                        }
                    }
                };
            }
            if byte < 0x20 {
                return None;
            }
            if byte == b'\\' {
                let buf = out.get_or_insert_with(|| {
                    let mut v = Vec::with_capacity(self.i.saturating_sub(start) + 16);
                    if let Some(prefix) = self.bytes.get(start..self.i) {
                        v.extend_from_slice(prefix);
                    }
                    v
                });
                if run_start < self.i
                    && run_start != start
                    && let Some(chunk) = self.bytes.get(run_start..self.i)
                {
                    buf.extend_from_slice(chunk);
                }
                if !self.consume_escape(Some(buf)) {
                    return None;
                }
                run_start = self.i;
                continue;
            }
            if byte < 0x80 {
                self.skip_plain_ascii();
            } else {
                let ch = self.text.get(self.i..)?.chars().next()?;
                self.i += ch.len_utf8();
            }
        }
        None
    }
}
