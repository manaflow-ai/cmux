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
use unicode_normalization::{IsNormalized, UnicodeNormalization, is_nfc_quick};

/// Max keys kept inline in the shared `small_keys` arena per open object
/// before spilling that object to a `HashSet`. Covers almost all JSON-RPC
/// envelopes and parameter objects with zero per-object `HashSet` allocations.
const SMALL_OBJECT_MAX: usize = 12;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Verdict {
    Clean,
    Malformed,
    Duplicate,
}

/// The verdict on `text`: not one well-formed JSON text, an object with two
/// keys that are equal strings, or clean.
pub fn verdict(text: &str) -> Verdict {
    if text.is_empty() {
        return Verdict::Malformed;
    }
    let mut reader = Reader {
        text,
        bytes: text.as_bytes(),
        i: 0,
        stack: Vec::new(),
        small_keys: Vec::new(),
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
    SmallObject { start: usize },
    LargeObject(HashSet<Cow<'a, str>>),
}

struct Reader<'a> {
    text: &'a str,
    bytes: &'a [u8],
    i: usize,
    /// Open containers: arrays or objects (small inline arena slice, or spilled `HashSet`).
    stack: Vec<Container<'a>>,
    /// Contiguous key storage for all currently open `SmallObject` containers.
    small_keys: Vec<Cow<'a, str>>,
    duplicate: bool,
}

impl<'a> Reader<'a> {
    #[inline]
    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.i).copied()
    }

    #[inline]
    fn advance(&mut self, n: usize) {
        self.i = self.i.saturating_add(n);
    }

    fn pop_container(&mut self) {
        if let Some(Container::SmallObject { start }) = self.stack.pop() {
            self.small_keys.truncate(start);
        }
    }

    fn insert_key(&mut self, key: Cow<'a, str>) -> bool {
        let Some(top) = self.stack.last_mut() else {
            return false;
        };
        match top {
            Container::Array => false,
            Container::SmallObject { start } => {
                let start = *start;
                let existing = self.small_keys.get(start..).unwrap_or_default();
                if existing.iter().any(|k| k.as_ref() == key.as_ref()) {
                    self.duplicate = true;
                    return false;
                }
                if existing.len() < SMALL_OBJECT_MAX {
                    self.small_keys.push(key);
                } else {
                    let mut set = HashSet::with_capacity(SMALL_OBJECT_MAX.saturating_add(4));
                    for prev in self.small_keys.drain(start..) {
                        set.insert(prev);
                    }
                    set.insert(key);
                    *top = Container::LargeObject(set);
                }
                true
            }
            Container::LargeObject(keys) => {
                if !keys.insert(key) {
                    self.duplicate = true;
                    return false;
                }
                true
            }
        }
    }

    fn well_formed_without_duplicates(&mut self) -> bool {
        let mut expect = Expect::Value;
        self.space();
        while let Some(byte) = self.peek() {
            match expect {
                Expect::Value | Expect::ValueOrEnd => {
                    if expect == Expect::ValueOrEnd && byte == b']' {
                        self.advance(1);
                        self.pop_container();
                        expect = Expect::CommaOrEnd;
                    } else {
                        match byte {
                            b'{' => {
                                self.stack
                                    .push(Container::SmallObject { start: self.small_keys.len() });
                                self.advance(1);
                                expect = Expect::KeyOrEnd;
                            }
                            b'[' => {
                                self.stack.push(Container::Array);
                                self.advance(1);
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
                        self.advance(1);
                        self.pop_container();
                        expect = Expect::CommaOrEnd;
                    } else {
                        if byte != b'"' {
                            return false;
                        }
                        let Some(key) = self.decode_key() else {
                            return false;
                        };
                        if !self.insert_key(key) {
                            return false;
                        }
                        self.space();
                        if self.peek() != Some(b':') {
                            return false;
                        }
                        self.advance(1);
                        expect = Expect::Value;
                    }
                }
                Expect::CommaOrEnd => {
                    let Some(top) = self.stack.last() else {
                        return false;
                    };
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
                    self.advance(1);
                }
            }
            self.space();
        }
        expect == Expect::CommaOrEnd && self.stack.is_empty()
    }

    fn space(&mut self) {
        while let Some(b) = self.peek() {
            if matches!(b, b' ' | b'\n' | b'\r' | b'\t') {
                self.advance(1);
            } else {
                break;
            }
        }
    }

    fn literal(&mut self) -> bool {
        let Some(rest) = self.bytes.get(self.i..) else {
            return false;
        };
        for word in [&b"true"[..], b"false", b"null"] {
            if rest.starts_with(word) {
                self.advance(word.len());
                return true;
            }
        }
        false
    }

    fn digits(&mut self) -> bool {
        let start = self.i;
        while self.peek().is_some_and(|b| b.is_ascii_digit()) {
            self.advance(1);
        }
        self.i > start
    }

    fn number(&mut self) -> bool {
        if self.peek() == Some(b'-') {
            self.advance(1);
        }
        match self.peek() {
            Some(b'0') => self.advance(1),
            Some(b'1'..=b'9') => {
                self.digits();
            }
            _ => return false,
        }
        if self.peek() == Some(b'.') {
            self.advance(1);
            if !self.digits() {
                return false;
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.advance(1);
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.advance(1);
            }
            if !self.digits() {
                return false;
            }
        }
        true
    }

    fn hex4(&self, at: usize) -> Option<u32> {
        let end = at.checked_add(4)?;
        let digits = self.bytes.get(at..end)?;
        let mut value = 0u32;
        for &b in digits {
            value = value << 4 | (b as char).to_digit(16)?;
        }
        Some(value)
    }

    /// Consumes a JSON escape sequence starting at `self.i` (pointing at `b'\\'`).
    /// When `out` is `Some`, appends the decoded UTF-8 bytes.
    fn consume_escape(&mut self, mut out: Option<&mut Vec<u8>>) -> bool {
        let Some(escape_idx) = self.i.checked_add(1) else {
            return false;
        };
        let Some(&escape) = self.bytes.get(escape_idx) else {
            return false;
        };
        let escaped = match escape {
            b'"' | b'\\' | b'/' => escape,
            b'b' => 0x08,
            b'f' => 0x0C,
            b'n' => b'\n',
            b'r' => b'\r',
            b't' => b'\t',
            b'u' => {
                let Some(hex_at) = self.i.checked_add(2) else {
                    return false;
                };
                let Some(mut scalar) = self.hex4(hex_at) else {
                    return false;
                };
                self.advance(6);
                if (0xD800..=0xDBFF).contains(&scalar) {
                    let Some(u_idx) = self.i.checked_add(1) else {
                        return false;
                    };
                    if self.bytes.get(self.i) != Some(&b'\\')
                        || self.bytes.get(u_idx) != Some(&b'u')
                    {
                        return false;
                    }
                    let Some(low_at) = self.i.checked_add(2) else {
                        return false;
                    };
                    let Some(low) = self.hex4(low_at) else {
                        return false;
                    };
                    if !(0xDC00..=0xDFFF).contains(&low) {
                        return false;
                    }
                    self.advance(6);
                    scalar = 0x10000u32
                        .saturating_add(scalar.saturating_sub(0xD800) << 10)
                        .saturating_add(low.saturating_sub(0xDC00));
                } else if (0xDC00..=0xDFFF).contains(&scalar) {
                    return false;
                }
                let Some(c) = char::from_u32(scalar) else {
                    return false;
                };
                if let Some(buf_out) = out.as_deref_mut() {
                    let mut buf = [0u8; 4];
                    buf_out.extend_from_slice(c.encode_utf8(&mut buf).as_bytes());
                }
                return true;
            }
            _ => return false,
        };
        if let Some(buf_out) = out {
            buf_out.push(escaped);
        }
        self.advance(2);
        true
    }

    /// Validates and skips a JSON string value starting at `self.i` (`b'"'`),
    /// with zero allocations and without re-validating `&str` UTF-8.
    fn skip_string(&mut self) -> bool {
        self.advance(1);
        while let Some(rest) = self.bytes.get(self.i..) {
            let mut offset = 0usize;
            for &b in rest {
                if b == b'"' {
                    self.advance(offset.saturating_add(1));
                    return true;
                }
                if b < 0x20 {
                    return false;
                }
                if b == b'\\' {
                    self.advance(offset);
                    if !self.consume_escape(None) {
                        return false;
                    }
                    break;
                }
                offset = offset.saturating_add(1);
            }
            if offset == rest.len() {
                return false;
            }
        }
        false
    }

    /// Decodes and NFC-normalizes a JSON object key starting at `self.i` (`b'"'`).
    /// Borrows directly from `self.text` whenever the key has no escapes and is
    /// already ASCII or NFC (zero heap allocation on the common path).
    fn decode_key(&mut self) -> Option<Cow<'a, str>> {
        self.advance(1);
        let start = self.i;
        let rest = self.bytes.get(start..)?;
        let mut offset = 0usize;
        let mut has_non_ascii = false;
        let mut hit_escape = false;
        for &b in rest {
            if b == b'"' {
                let end = start.checked_add(offset)?;
                self.i = end.checked_add(1)?;
                let raw = self.text.get(start..end)?;
                if !has_non_ascii || is_nfc_quick(raw.chars()) == IsNormalized::Yes {
                    return Some(Cow::Borrowed(raw));
                }
                return Some(Cow::Owned(raw.nfc().collect()));
            }
            if b < 0x20 {
                return None;
            }
            if b == b'\\' {
                hit_escape = true;
                break;
            }
            if b >= 0x80 {
                has_non_ascii = true;
            }
            offset = offset.saturating_add(1);
        }
        if !hit_escape {
            return None;
        }
        let esc_at = start.checked_add(offset)?;
        let mut out = Vec::with_capacity(offset.saturating_add(16));
        out.extend_from_slice(self.bytes.get(start..esc_at)?);
        self.i = esc_at;
        if !self.consume_escape(Some(&mut out)) {
            return None;
        }
        while let Some(tail) = self.bytes.get(self.i..) {
            let chunk_start = self.i;
            let mut chunk_len = 0usize;
            for &b in tail {
                if b == b'"' {
                    let end = chunk_start.checked_add(chunk_len)?;
                    out.extend_from_slice(self.bytes.get(chunk_start..end)?);
                    self.i = end.checked_add(1)?;
                    let decoded = String::from_utf8(out).ok()?;
                    if decoded.is_ascii() || is_nfc_quick(decoded.chars()) == IsNormalized::Yes {
                        return Some(Cow::Owned(decoded));
                    }
                    return Some(Cow::Owned(decoded.nfc().collect()));
                }
                if b < 0x20 {
                    return None;
                }
                if b == b'\\' {
                    let end = chunk_start.checked_add(chunk_len)?;
                    out.extend_from_slice(self.bytes.get(chunk_start..end)?);
                    self.i = end;
                    if !self.consume_escape(Some(&mut out)) {
                        return None;
                    }
                    break;
                }
                chunk_len = chunk_len.saturating_add(1);
            }
            if chunk_len == tail.len() {
                return None;
            }
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::{SMALL_OBJECT_MAX, Verdict, verdict};
    use std::fmt::Write;

    #[test]
    fn verdict_handles_escapes_surrogates_and_nfc_duplicates() {
        assert_eq!(
            verdict(r#"{"jsonrpc":"2.0","id":1,"method":"ping","params":{}}"#),
            Verdict::Clean
        );
        assert_eq!(verdict(r#"{"a":1,"\u0061":2}"#), Verdict::Duplicate);
        // Composed U+00E9 vs decomposed e + U+0301 (raw UTF-8 and \u-escaped).
        assert_eq!(verdict("{\"caf\u{00e9}\":1,\"cafe\u{0301}\":2}"), Verdict::Duplicate);
        assert_eq!(verdict(r#"{"caf\u00e9":1,"cafe\u0301":2}"#), Verdict::Duplicate);
        // Surrogate pair U+1F600 == raw UTF-8 emoji.
        assert_eq!(verdict("{\"\\uD83D\\uDE00\":1,\"\u{1F600}\":2}"), Verdict::Duplicate);
        assert_eq!(verdict(r#"{"k":"\uD83D\uDE00","ok":"😀"}"#), Verdict::Clean);
        // Lone surrogates and unescaped control characters are malformed.
        assert_eq!(verdict(r#"{"k":"\uD800"}"#), Verdict::Malformed);
        assert_eq!(verdict(r#"{"k":"\uDC00"}"#), Verdict::Malformed);
        assert_eq!(verdict("{\"k\":\"a\nb\"}"), Verdict::Malformed);
        assert_eq!(verdict(""), Verdict::Malformed);
        assert_eq!(verdict(r#"{"a":1} trailing"#), Verdict::Malformed);
    }

    #[test]
    fn verdict_spills_small_object_to_hashset_and_detects_late_duplicates() {
        let mut clean = String::from("{");
        let total = SMALL_OBJECT_MAX + 8;
        for i in 0..total {
            if i > 0 {
                clean.push(',');
            }
            let _ = write!(clean, "\"k{i}\":{i}");
        }
        let mut dup = clean.clone();
        clean.push('}');
        let _ = write!(dup, ",\"k0\":999}}");
        assert_eq!(verdict(&clean), Verdict::Clean);
        assert_eq!(verdict(&dup), Verdict::Duplicate);
    }
}
