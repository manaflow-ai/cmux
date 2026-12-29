//! Zero-alloc flat JSON object scanner and primitive writers shared by the
//! `screen_*` and `vnc_*` FFI fast paths.

pub(crate) enum FastOutcome {
    Written,
    Fallback,
    Err(i32),
}

pub(crate) struct ObjScanner<'a> {
    bytes: &'a [u8],
    pos: usize,
    first: bool,
    done: bool,
}

impl<'a> ObjScanner<'a> {
    #[inline]
    pub(crate) fn new(bytes: &'a [u8]) -> Option<Self> {
        let mut s = Self { bytes, pos: 0, first: true, done: false };
        s.skip_ws();
        if s.peek() != Some(b'{') {
            return None;
        }
        s.pos = s.pos.saturating_add(1);
        Some(s)
    }

    #[inline]
    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    #[inline]
    fn skip_ws(&mut self) {
        while let Some(b) = self.peek() {
            if matches!(b, b' ' | b'\t' | b'\r' | b'\n') {
                self.pos = self.pos.saturating_add(1);
            } else {
                break;
            }
        }
    }

    /// Scans an unescaped JSON string starting at `"`, returning the inner `&str`.
    /// Returns `None` if escaped (`\`), unterminated, or invalid UTF-8 (caller falls back).
    #[inline]
    fn scan_plain_str(&mut self) -> Option<&'a str> {
        if self.peek() != Some(b'"') {
            return None;
        }
        self.pos = self.pos.saturating_add(1);
        let start = self.pos;
        let rest = self.bytes.get(start..)?;
        for (offset, &b) in rest.iter().enumerate() {
            if b == b'"' {
                let slice = rest.get(..offset)?;
                let s = std::str::from_utf8(slice).ok()?;
                self.pos = start.saturating_add(offset).saturating_add(1);
                return Some(s);
            }
            if b == b'\\' || b < 0x20 {
                return None;
            }
        }
        None
    }

    /// Scans one JSON value starting at `self.pos` and returns its exact byte slice.
    fn scan_raw_value(&mut self) -> Option<&'a [u8]> {
        self.skip_ws();
        let start = self.pos;
        let first = self.peek()?;
        match first {
            b'"' => {
                self.pos = self.pos.saturating_add(1);
                while let Some(b) = self.peek() {
                    self.pos = self.pos.saturating_add(1);
                    if b == b'"' {
                        return self.bytes.get(start..self.pos);
                    }
                    if b == b'\\' {
                        self.peek()?;
                        self.pos = self.pos.saturating_add(1);
                    } else if b < 0x20 {
                        return None;
                    }
                }
                None
            }
            b'{' | b'[' => {
                let mut depth: usize = 0;
                let mut in_str = false;
                while let Some(b) = self.peek() {
                    self.pos = self.pos.saturating_add(1);
                    if in_str {
                        if b == b'"' {
                            in_str = false;
                        } else if b == b'\\' {
                            self.peek()?;
                            self.pos = self.pos.saturating_add(1);
                        }
                    } else {
                        match b {
                            b'"' => in_str = true,
                            b'{' | b'[' => depth = depth.saturating_add(1),
                            b'}' | b']' => {
                                depth = depth.checked_sub(1)?;
                                if depth == 0 {
                                    return self.bytes.get(start..self.pos);
                                }
                            }
                            _ => {}
                        }
                    }
                }
                None
            }
            _ => {
                while let Some(b) = self.peek() {
                    if matches!(b, b',' | b'}' | b']' | b' ' | b'\t' | b'\r' | b'\n') {
                        break;
                    }
                    self.pos = self.pos.saturating_add(1);
                }
                if self.pos == start {
                    return None;
                }
                self.bytes.get(start..self.pos)
            }
        }
    }

    /// Returns `Ok(Some((key, raw_value)))`, `Ok(None)` at clean end of object, or `Err(())` to
    /// signal fallback.
    pub(crate) fn next_field(&mut self) -> Result<Option<(&'a str, &'a [u8])>, ()> {
        if self.done {
            return Ok(None);
        }
        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.pos = self.pos.saturating_add(1);
            self.skip_ws();
            if self.pos != self.bytes.len() {
                return Err(());
            }
            self.done = true;
            return Ok(None);
        }
        if !self.first {
            if self.peek() != Some(b',') {
                return Err(());
            }
            self.pos = self.pos.saturating_add(1);
            self.skip_ws();
        }
        self.first = false;
        let key = self.scan_plain_str().ok_or(())?;
        self.skip_ws();
        if self.peek() != Some(b':') {
            return Err(());
        }
        self.pos = self.pos.saturating_add(1);
        let val = self.scan_raw_value().ok_or(())?;
        Ok(Some((key, val)))
    }
}

#[inline]
pub(crate) fn parse_plain_str(raw: &[u8]) -> Option<&str> {
    if raw.len() < 2 || raw.first() != Some(&b'"') || raw.last() != Some(&b'"') {
        return None;
    }
    let inner = raw.get(1..raw.len().saturating_sub(1))?;
    if inner.iter().any(|&b| b == b'\\' || b == b'"' || b < 0x20) {
        return None;
    }
    std::str::from_utf8(inner).ok()
}

#[inline]
pub(crate) fn parse_bool(raw: &[u8]) -> Option<bool> {
    match raw {
        b"true" => Some(true),
        b"false" => Some(false),
        _ => None,
    }
}

#[inline]
pub(crate) fn parse_i64(raw: &[u8]) -> Option<i64> {
    std::str::from_utf8(raw).ok()?.parse::<i64>().ok()
}

#[inline]
pub(crate) fn parse_u32(raw: &[u8]) -> Option<u32> {
    std::str::from_utf8(raw).ok()?.parse::<u32>().ok()
}

#[inline]
pub(crate) fn parse_f64(raw: &[u8]) -> Option<f64> {
    let v = std::str::from_utf8(raw).ok()?.parse::<f64>().ok()?;
    v.is_finite().then_some(v)
}

#[inline]
pub(crate) fn parse_opt_i64(raw: &[u8]) -> Option<Option<i64>> {
    if raw == b"null" { Some(None) } else { parse_i64(raw).map(Some) }
}

/// Parses a flat JSON array of `u8` (e.g. `[2,30]`) into a stack buffer.
pub(crate) fn parse_u8_array<const N: usize>(raw: &[u8], dst: &mut [u8; N]) -> Option<usize> {
    if raw.first() != Some(&b'[') || raw.last() != Some(&b']') {
        return None;
    }
    let mut inner = raw.get(1..raw.len().saturating_sub(1))?;
    let mut len = 0usize;
    loop {
        while let Some(&b) = inner.first() {
            if matches!(b, b' ' | b'\t' | b'\r' | b'\n') {
                inner = inner.get(1..)?;
            } else {
                break;
            }
        }
        if inner.is_empty() {
            return Some(len);
        }
        let mut digits_end = 0usize;
        while let Some(&b) = inner.get(digits_end) {
            if b.is_ascii_digit() {
                digits_end = digits_end.saturating_add(1);
            } else {
                break;
            }
        }
        if digits_end == 0 {
            return None;
        }
        let num_slice = inner.get(..digits_end)?;
        let val = std::str::from_utf8(num_slice).ok()?.parse::<u8>().ok()?;
        let slot = dst.get_mut(len)?;
        *slot = val;
        len = len.saturating_add(1);
        inner = inner.get(digits_end..)?;
        while let Some(&b) = inner.first() {
            if matches!(b, b' ' | b'\t' | b'\r' | b'\n') {
                inner = inner.get(1..)?;
            } else {
                break;
            }
        }
        if inner.is_empty() {
            return Some(len);
        }
        if inner.first() != Some(&b',') {
            return None;
        }
        inner = inner.get(1..)?;
        if inner.iter().all(|&b| matches!(b, b' ' | b'\t' | b'\r' | b'\n')) {
            return None;
        }
    }
}

#[inline]
pub(crate) fn push_u64(out: &mut Vec<u8>, mut value: u64) {
    if value == 0 {
        out.push(b'0');
        return;
    }
    let mut buf = [0u8; 20];
    let mut pos = buf.len();
    while value > 0 {
        pos = pos.saturating_sub(1);
        let digit = u8::try_from(value % 10).unwrap_or(0);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.saturating_add(digit);
        }
        value /= 10;
    }
    if let Some(slice) = buf.get(pos..) {
        out.extend_from_slice(slice);
    }
}

#[inline]
pub(crate) fn push_i64(out: &mut Vec<u8>, value: i64) {
    if value < 0 {
        out.push(b'-');
    }
    push_u64(out, value.unsigned_abs());
}

#[inline]
pub(crate) fn push_opt_i64(out: &mut Vec<u8>, value: Option<i64>) {
    match value {
        Some(v) => push_i64(out, v),
        None => out.extend_from_slice(b"null"),
    }
}

#[inline]
pub(crate) fn push_json_str(out: &mut Vec<u8>, s: &str) -> Result<(), ()> {
    if !s.bytes().any(|b| b == b'"' || b == b'\\' || b < 0x20) {
        out.push(b'"');
        out.extend_from_slice(s.as_bytes());
        out.push(b'"');
        return Ok(());
    }
    serde_json::to_writer(out, s).map_err(|_| ())
}

#[inline]
pub(crate) fn push_opt_json_str(out: &mut Vec<u8>, value: Option<&str>) -> Result<(), ()> {
    match value {
        Some(s) => push_json_str(out, s),
        None => {
            out.extend_from_slice(b"null");
            Ok(())
        }
    }
}

#[inline]
pub(crate) fn push_f64(out: &mut Vec<u8>, value: f64) -> Result<(), ()> {
    serde_json::to_writer(out, &value).map_err(|_| ())
}
