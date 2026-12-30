//! Zero-allocation 8-byte SWAR RFC 8259 JSON scanner for daemon envelopes.

use super::{Envelope, Fields, LineType};
use std::ops::Range;

pub(super) enum FastOutcome {
    Done(Option<Envelope>),
    UseSerde,
}

pub(super) fn scan_fast(line: &[u8]) -> FastOutcome {
    FastScanner::new(line).scan_top()
}

const SWAR_LO: u64 = 0x0101_0101_0101_0101;
const SWAR_HI: u64 = 0x8080_8080_8080_8080;
const SWAR_QUOTE: u64 = 0x2222_2222_2222_2222;
const SWAR_BSLASH: u64 = 0x5c5c_5c5c_5c5c_5c5c;
const SWAR_CTRL: u64 = 0x2020_2020_2020_2020;
const MAX_JSON_DEPTH: usize = 128;

#[inline]
fn string_special_mask(w: u64) -> u64 {
    let q = w ^ SWAR_QUOTE;
    let b = w ^ SWAR_BSLASH;
    let m_quote = q.wrapping_sub(SWAR_LO) & !q;
    let m_bslash = b.wrapping_sub(SWAR_LO) & !b;
    let m_ctrl = w.wrapping_sub(SWAR_CTRL) & !w;
    (m_quote | m_bslash | m_ctrl) & SWAR_HI
}

#[inline]
fn hex4(bytes: &[u8]) -> Option<u16> {
    let (chunk, _) = bytes.split_first_chunk::<4>()?;
    let &[a, b, c, d] = chunk;
    let nibble = |x: u8| -> Option<u16> {
        match x {
            b'0'..=b'9' => Some(u16::from(x - b'0')),
            b'a'..=b'f' => Some(u16::from(x - b'a' + 10)),
            b'A'..=b'F' => Some(u16::from(x - b'A' + 10)),
            _ => None,
        }
    };
    Some((nibble(a)? << 12) | (nibble(b)? << 8) | (nibble(c)? << 4) | nibble(d)?)
}

enum RawStr {
    Plain(Range<usize>),
    Escaped,
}

enum NumKind {
    U64(u64),
    NegI64,
    FloatOrOverflow,
}

struct FastScanner<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> FastScanner<'a> {
    #[inline]
    fn new(buf: &'a [u8]) -> Self {
        Self { buf, pos: 0 }
    }

    #[inline]
    fn peek(&self) -> Option<u8> {
        self.buf.get(self.pos).copied()
    }

    #[inline]
    fn skip_ws(&mut self) {
        while let Some(&b) = self.buf.get(self.pos) {
            if matches!(b, b' ' | b'\n' | b'\r' | b'\t') {
                self.pos += 1;
            } else {
                break;
            }
        }
    }

    #[inline]
    fn eat(&mut self, expected: u8) -> bool {
        if self.peek() == Some(expected) {
            self.pos += 1;
            true
        } else {
            false
        }
    }

    #[inline]
    fn scan_string(&mut self) -> Option<RawStr> {
        if !self.eat(b'"') {
            return None;
        }
        let start = self.pos;
        let mut pos = start;
        let mut escaped = false;
        let mut non_ascii: u64 = 0;
        let buf = self.buf;
        loop {
            let rest = buf.get(pos..)?;
            let mut advanced = 0usize;
            for chunk in rest.chunks_exact(8) {
                let Ok(arr) = <[u8; 8]>::try_from(chunk) else { break };
                let w = u64::from_le_bytes(arr);
                let mask = string_special_mask(w);
                if mask != 0 {
                    let hit = (mask.trailing_zeros() >> 3) as usize;
                    // Only accumulate bytes strictly before the special byte into non_ascii.
                    let shift = hit.saturating_mul(8);
                    if shift > 0 {
                        let prefix_mask = (1u64 << shift).wrapping_sub(1);
                        non_ascii |= w & prefix_mask;
                    }
                    advanced += hit;
                    break;
                }
                non_ascii |= w;
                advanced += 8;
            }
            pos += advanced;
            loop {
                let &b = buf.get(pos)?;
                if b == b'"' {
                    let end = pos;
                    self.pos = pos + 1;
                    if non_ascii & SWAR_HI != 0 {
                        std::str::from_utf8(buf.get(start..end)?).ok()?;
                    }
                    return Some(if escaped { RawStr::Escaped } else { RawStr::Plain(start..end) });
                }
                if b == b'\\' {
                    escaped = true;
                    pos += 1;
                    let &esc = buf.get(pos)?;
                    pos += 1;
                    match esc {
                        b'"' | b'\\' | b'/' | b'b' | b'f' | b'n' | b'r' | b't' => {}
                        b'u' => {
                            let code = hex4(buf.get(pos..)?)?;
                            pos += 4;
                            if (0xD800..=0xDBFF).contains(&code) {
                                if buf.get(pos..pos + 2) != Some(b"\\u") {
                                    return None;
                                }
                                pos += 2;
                                let low = hex4(buf.get(pos..)?)?;
                                if !(0xDC00..=0xDFFF).contains(&low) {
                                    return None;
                                }
                                pos += 4;
                            } else if (0xDC00..=0xDFFF).contains(&code) {
                                return None;
                            }
                        }
                        _ => return None,
                    }
                    break;
                }
                if b < 0x20 {
                    return None;
                }
                non_ascii |= u64::from(b);
                pos += 1;
            }
        }
    }

    fn scan_number(&mut self) -> Option<NumKind> {
        let start = self.pos;
        let neg = self.eat(b'-');
        let &first = self.buf.get(self.pos)?;
        if first == b'0' {
            self.pos += 1;
        } else if first.is_ascii_digit() {
            self.pos += 1;
            while self.buf.get(self.pos).is_some_and(u8::is_ascii_digit) {
                self.pos += 1;
            }
        } else {
            return None;
        }
        let int_end = self.pos;
        let mut is_float = false;
        if self.eat(b'.') {
            is_float = true;
            if !self.buf.get(self.pos).is_some_and(u8::is_ascii_digit) {
                return None;
            }
            self.pos += 1;
            while self.buf.get(self.pos).is_some_and(u8::is_ascii_digit) {
                self.pos += 1;
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            is_float = true;
            self.pos += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos += 1;
            }
            if !self.buf.get(self.pos).is_some_and(u8::is_ascii_digit) {
                return None;
            }
            self.pos += 1;
            while self.buf.get(self.pos).is_some_and(u8::is_ascii_digit) {
                self.pos += 1;
            }
        }
        if is_float {
            return Some(NumKind::FloatOrOverflow);
        }
        let digits = self.buf.get(start..int_end)?;
        if neg {
            let s = std::str::from_utf8(digits).ok()?;
            return Some(if s.parse::<i64>().is_ok() {
                NumKind::NegI64
            } else {
                NumKind::FloatOrOverflow
            });
        }
        let mut acc = 0u64;
        for &d in digits {
            let Some(next) = acc.checked_mul(10).and_then(|v| v.checked_add(u64::from(d - b'0')))
            else {
                return Some(NumKind::FloatOrOverflow);
            };
            acc = next;
        }
        Some(NumKind::U64(acc))
    }

    fn skip_literal(&mut self, lit: &[u8]) -> bool {
        if self.buf.get(self.pos..self.pos + lit.len()) == Some(lit) {
            self.pos += lit.len();
            true
        } else {
            false
        }
    }

    fn skip_value(&mut self, depth: usize) -> Option<()> {
        if depth > MAX_JSON_DEPTH {
            return None;
        }
        self.skip_ws();
        match self.peek()? {
            b'"' => {
                self.scan_string()?;
                Some(())
            }
            b'{' => {
                self.pos += 1;
                self.skip_ws();
                if self.eat(b'}') {
                    return Some(());
                }
                loop {
                    self.skip_ws();
                    self.scan_string()?;
                    self.skip_ws();
                    if !self.eat(b':') {
                        return None;
                    }
                    self.skip_value(depth + 1)?;
                    self.skip_ws();
                    if self.eat(b',') {
                        continue;
                    }
                    return self.eat(b'}').then_some(());
                }
            }
            b'[' => {
                self.pos += 1;
                self.skip_ws();
                if self.eat(b']') {
                    return Some(());
                }
                loop {
                    self.skip_value(depth + 1)?;
                    self.skip_ws();
                    if self.eat(b',') {
                        continue;
                    }
                    return self.eat(b']').then_some(());
                }
            }
            b't' => self.skip_literal(b"true").then_some(()),
            b'f' => self.skip_literal(b"false").then_some(()),
            b'n' => self.skip_literal(b"null").then_some(()),
            b'-' | b'0'..=b'9' => {
                self.scan_number()?;
                Some(())
            }
            _ => None,
        }
    }

    fn read_id(&mut self) -> FastOutcomeResult<Option<u64>> {
        self.skip_ws();
        match self.peek() {
            Some(b'"') => match self.scan_string() {
                Some(RawStr::Plain(r)) => {
                    let bytes = match self.buf.get(r) {
                        Some(b) => b,
                        None => return FastOutcomeResult::Reject,
                    };
                    if bytes.is_empty() {
                        return FastOutcomeResult::Reject;
                    }
                    let mut acc = 0u64;
                    for &d in bytes {
                        if !d.is_ascii_digit() {
                            return FastOutcomeResult::Reject;
                        }
                        match acc.checked_mul(10).and_then(|v| v.checked_add(u64::from(d - b'0'))) {
                            Some(v) => acc = v,
                            None => return FastOutcomeResult::Reject,
                        }
                    }
                    FastOutcomeResult::Ok(Some(acc))
                }
                Some(RawStr::Escaped) => FastOutcomeResult::UseSerde,
                None => FastOutcomeResult::Reject,
            },
            Some(b'-' | b'0'..=b'9') => match self.scan_number() {
                Some(NumKind::U64(v)) => FastOutcomeResult::Ok(Some(v)),
                _ => FastOutcomeResult::Reject,
            },
            Some(_) => match self.skip_value(1) {
                Some(()) => FastOutcomeResult::Ok(None),
                None => FastOutcomeResult::Reject,
            },
            None => FastOutcomeResult::Reject,
        }
    }

    fn read_ok(&mut self) -> Option<Option<bool>> {
        self.skip_ws();
        match self.peek()? {
            b't' => self.skip_literal(b"true").then_some(Some(true)),
            b'f' => self.skip_literal(b"false").then_some(Some(false)),
            _ => self.skip_value(1).map(|()| None),
        }
    }

    fn read_plain_str(&mut self) -> Option<Option<Range<usize>>> {
        self.skip_ws();
        match self.peek()? {
            b'"' => match self.scan_string()? {
                RawStr::Plain(r) => Some(Some(r)),
                RawStr::Escaped => None,
            },
            _ => self.skip_value(1).map(|()| None),
        }
    }

    fn read_type(&mut self) -> FastOutcomeResult<LineType> {
        self.skip_ws();
        match self.peek() {
            Some(b'"') => match self.scan_string() {
                Some(RawStr::Plain(r)) => {
                    let kind = match self.buf.get(r) {
                        Some(b"stream_item") => LineType::StreamItem,
                        Some(b"stream_end") => LineType::StreamEnd,
                        Some(b"refused") => LineType::Refused,
                        Some(_) => LineType::Other,
                        None => return FastOutcomeResult::Reject,
                    };
                    FastOutcomeResult::Ok(kind)
                }
                Some(RawStr::Escaped) => FastOutcomeResult::UseSerde,
                None => FastOutcomeResult::Reject,
            },
            Some(_) => match self.skip_value(1) {
                Some(()) => FastOutcomeResult::Ok(LineType::None),
                None => FastOutcomeResult::Reject,
            },
            None => FastOutcomeResult::Reject,
        }
    }

    fn read_data(&mut self) -> FastOutcomeResult<Option<u64>> {
        self.skip_ws();
        if self.peek() != Some(b'{') {
            return match self.skip_value(1) {
                Some(()) => FastOutcomeResult::Ok(None),
                None => FastOutcomeResult::Reject,
            };
        }
        self.pos += 1;
        self.skip_ws();
        if self.eat(b'}') {
            return FastOutcomeResult::Ok(None);
        }
        let mut lines: Option<Option<u64>> = None;
        let mut valid = true;
        loop {
            self.skip_ws();
            let key_range = match self.scan_string() {
                Some(RawStr::Plain(r)) => r,
                Some(RawStr::Escaped) => return FastOutcomeResult::UseSerde,
                None => return FastOutcomeResult::Reject,
            };
            self.skip_ws();
            if !self.eat(b':') {
                return FastOutcomeResult::Reject;
            }
            if self.buf.get(key_range) == Some(b"lines_written_before_read") {
                if lines.is_some() {
                    return FastOutcomeResult::Reject;
                }
                self.skip_ws();
                let val = match self.peek() {
                    Some(b'n') => {
                        if !self.skip_literal(b"null") {
                            return FastOutcomeResult::Reject;
                        }
                        Ok(None)
                    }
                    Some(b'-' | b'0'..=b'9') => match self.scan_number() {
                        Some(NumKind::U64(n)) => Ok(Some(n)),
                        Some(NumKind::NegI64) => Err(()),
                        Some(NumKind::FloatOrOverflow) | None => return FastOutcomeResult::Reject,
                    },
                    Some(_) => {
                        if self.skip_value(2).is_none() {
                            return FastOutcomeResult::Reject;
                        }
                        Err(())
                    }
                    None => return FastOutcomeResult::Reject,
                };
                valid &= val.is_ok();
                lines = Some(val.unwrap_or(None));
            } else if self.skip_value(2).is_none() {
                return FastOutcomeResult::Reject;
            }
            self.skip_ws();
            if self.eat(b',') {
                continue;
            }
            if !self.eat(b'}') {
                return FastOutcomeResult::Reject;
            }
            break;
        }
        FastOutcomeResult::Ok(if valid { lines.flatten() } else { None })
    }

    fn scan_top(&mut self) -> FastOutcome {
        self.skip_ws();
        if !self.eat(b'{') {
            return FastOutcome::Done(None);
        }
        self.skip_ws();
        let mut fields = Fields::default();
        let mut seen = 0u8;
        if !self.eat(b'}') {
            loop {
                self.skip_ws();
                let key_range = match self.scan_string() {
                    Some(RawStr::Plain(r)) => r,
                    Some(RawStr::Escaped) => return FastOutcome::UseSerde,
                    None => return FastOutcome::Done(None),
                };
                self.skip_ws();
                if !self.eat(b':') {
                    return FastOutcome::Done(None);
                }
                let Some(key_bytes) = self.buf.get(key_range) else {
                    return FastOutcome::Done(None);
                };
                match key_bytes {
                    b"id" => {
                        if seen & 1 != 0 {
                            return FastOutcome::Done(None);
                        }
                        seen |= 1;
                        match self.read_id() {
                            FastOutcomeResult::Ok(v) => fields.id = v,
                            FastOutcomeResult::Reject => return FastOutcome::Done(None),
                            FastOutcomeResult::UseSerde => return FastOutcome::UseSerde,
                        }
                    }
                    b"ok" => {
                        if seen & 2 != 0 {
                            return FastOutcome::Done(None);
                        }
                        seen |= 2;
                        let Some(v) = self.read_ok() else {
                            return FastOutcome::Done(None);
                        };
                        fields.ok = v;
                    }
                    b"event" => {
                        if seen & 4 != 0 {
                            return FastOutcome::Done(None);
                        }
                        seen |= 4;
                        let Some(v) = self.read_plain_str() else {
                            return FastOutcome::Done(None);
                        };
                        fields.event = v;
                    }
                    b"stream_id" => {
                        if seen & 8 != 0 {
                            return FastOutcome::Done(None);
                        }
                        seen |= 8;
                        let Some(v) = self.read_plain_str() else {
                            return FastOutcome::Done(None);
                        };
                        fields.stream_id = v;
                    }
                    b"type" => {
                        if seen & 16 != 0 {
                            return FastOutcome::Done(None);
                        }
                        seen |= 16;
                        match self.read_type() {
                            FastOutcomeResult::Ok(v) => fields.line_type = v,
                            FastOutcomeResult::Reject => return FastOutcome::Done(None),
                            FastOutcomeResult::UseSerde => return FastOutcome::UseSerde,
                        }
                    }
                    b"data" => {
                        if seen & 32 != 0 {
                            return FastOutcome::Done(None);
                        }
                        seen |= 32;
                        match self.read_data() {
                            FastOutcomeResult::Ok(v) => fields.data_lines = v,
                            FastOutcomeResult::Reject => return FastOutcome::Done(None),
                            FastOutcomeResult::UseSerde => return FastOutcome::UseSerde,
                        }
                    }
                    b"error" | b"error_code" => return FastOutcome::Done(None),
                    _ => {
                        if self.skip_value(1).is_none() {
                            return FastOutcome::Done(None);
                        }
                    }
                }
                self.skip_ws();
                if self.eat(b',') {
                    continue;
                }
                if !self.eat(b'}') {
                    return FastOutcome::Done(None);
                }
                break;
            }
        }
        self.skip_ws();
        if self.pos != self.buf.len() {
            return FastOutcome::Done(None);
        }
        FastOutcome::Done(fields.finish())
    }
}

enum FastOutcomeResult<T> {
    Ok(T),
    Reject,
    UseSerde,
}
