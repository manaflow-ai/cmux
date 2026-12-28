//! Zero-allocation, 100% safe JSON object envelope scanner for `ui` and `view`
//! FFI dispatch (`cmux_rd_ui_call` and `cmux_rd_view_call`).
//!
//! Scans top-level JSON objects directly over `&[u8]` without building a
//! `serde_json::Value` DOM or serde `Content` AST. On any non-trivial edge case
//! (escaped key/op strings, duplicate keys, non-object input, deep nesting, or
//! invalid JSON syntax) every scanner returns `None`, so callers fall back to
//! `serde_json` and preserve exact error parity.

const MAX_NESTING: usize = 128;
const LO_BITS: u64 = 0x0101_0101_0101_0101;
const HI_BITS: u64 = 0x8080_8080_8080_8080;

/// Borrowed top-level fields of a `cmux_rd_ui_call` request:
/// `{"op": "<area>.<name>", "args": <raw json value>}`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct UiEnvelope<'a> {
    pub op: &'a str,
    pub args: Option<&'a [u8]>,
}

/// Scans a complete JSON object `{"op": "...", "args": ...}` in one pass.
///
/// Returns `None` if `input` is not a valid RFC 8259 JSON object with a single
/// unescaped `"op"` string and at most one `"args"` field (in which case the
/// caller falls back to `serde_json::from_slice::<Value>`).
pub(crate) fn scan_ui_envelope(input: &[u8]) -> Option<UiEnvelope<'_>> {
    let mut pos = skip_ws(input, 0);
    if input.get(pos) != Some(&b'{') {
        return None;
    }
    pos += 1;
    pos = skip_ws(input, pos);
    if input.get(pos) == Some(&b'}') {
        // Empty object has no "op"; let fallback produce exact {"err": "no op"}.
        return None;
    }

    let mut op: Option<&str> = None;
    let mut args: Option<&[u8]> = None;

    loop {
        let (key, next_pos) = scan_plain_string(input, pos)?;
        pos = skip_ws(input, next_pos);
        if input.get(pos) != Some(&b':') {
            return None;
        }
        pos = skip_ws(input, pos + 1);
        let val_start = pos;

        if key == b"op" {
            if op.is_some() {
                return None;
            }
            let (op_bytes, after_op) = scan_plain_string(input, pos)?;
            op = Some(std::str::from_utf8(op_bytes).ok()?);
            pos = after_op;
        } else {
            pos = skip_value(input, pos, 0)?;
            if key == b"args" {
                if args.is_some() {
                    return None;
                }
                args = Some(input.get(val_start..pos)?);
            }
        }

        pos = skip_ws(input, pos);
        match input.get(pos) {
            Some(&b',') => {
                pos = skip_ws(input, pos + 1);
            }
            Some(&b'}') => {
                pos += 1;
                break;
            }
            _ => return None,
        }
    }

    if skip_ws(input, pos) != input.len() {
        return None;
    }
    Some(UiEnvelope { op: op?, args })
}

/// Peeks the top-level `"op"` string value of a `view` JSON object request
/// without parsing the rest of the object.
///
/// The caller still runs full `serde_json::from_slice` on the entire `input`
/// for the matched op struct (with `deny_unknown_fields`), so invalid JSON,
/// unknown fields, or duplicate `"op"` fields are always rejected identically.
/// Returns `None` on any escaped key/value or non-object input so the caller
/// falls back to the enum parser.
pub(crate) fn peek_op(input: &[u8]) -> Option<&str> {
    let mut pos = skip_ws(input, 0);
    if input.get(pos) != Some(&b'{') {
        return None;
    }
    pos = skip_ws(input, pos + 1);
    if input.get(pos) == Some(&b'}') {
        return None;
    }

    loop {
        let (key, next_pos) = scan_plain_string(input, pos)?;
        pos = skip_ws(input, next_pos);
        if input.get(pos) != Some(&b':') {
            return None;
        }
        pos = skip_ws(input, pos + 1);
        if key == b"op" {
            let (val_bytes, _) = scan_plain_string(input, pos)?;
            return std::str::from_utf8(val_bytes).ok();
        }
        pos = skip_value(input, pos, 0)?;
        pos = skip_ws(input, pos);
        match input.get(pos) {
            Some(&b',') => {
                pos = skip_ws(input, pos + 1);
            }
            Some(&b'}') => return None,
            _ => return None,
        }
    }
}

#[inline]
fn skip_ws(input: &[u8], mut pos: usize) -> usize {
    while let Some(&b) = input.get(pos) {
        if matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
            pos += 1;
        } else {
            break;
        }
    }
    pos
}

/// Scans a JSON string containing no backslash escapes and no control chars,
/// returning `(inner_bytes, pos_after_closing_quote)`.
#[inline]
fn scan_plain_string(input: &[u8], start: usize) -> Option<(&[u8], usize)> {
    if input.get(start) != Some(&b'"') {
        return None;
    }
    let mut i = start + 1;
    while let Some(chunk) = input.get(i..i + 8) {
        let Ok(arr) = <[u8; 8]>::try_from(chunk) else { break };
        let w = u64::from_le_bytes(arr);
        // Any byte >= 0x80 or < 0x20 or == '"' or == '\\' stops the SWAR fast-skip.
        let high = w & HI_BITS;
        let ctrl = w.wrapping_sub(LO_BITS * 0x20) & !w & HI_BITS;
        let q = w ^ (LO_BITS * u64::from(b'"'));
        let has_q = q.wrapping_sub(LO_BITS) & !q & HI_BITS;
        let bs = w ^ (LO_BITS * u64::from(b'\\'));
        let has_bs = bs.wrapping_sub(LO_BITS) & !bs & HI_BITS;
        let stop = high | ctrl | has_q | has_bs;
        if stop == 0 {
            i += 8;
            continue;
        }
        i += (stop.trailing_zeros() >> 3) as usize;
        break;
    }
    while let Some(&b) = input.get(i) {
        if b == b'"' {
            let inner = input.get(start + 1..i)?;
            return Some((inner, i + 1));
        }
        if b == b'\\' || b < 0x20 {
            return None;
        }
        i += 1;
    }
    None
}

/// Validates and skips any JSON string (including escapes and UTF-8).
/// Falls back (`None`) on `\uD800`..`\uDFFF` surrogates so `serde_json`
/// validates surrogate pairs identically.
fn skip_string(input: &[u8], start: usize) -> Option<usize> {
    if input.get(start) != Some(&b'"') {
        return None;
    }
    let mut i = start + 1;
    let mut non_ascii = false;
    loop {
        while let Some(chunk) = input.get(i..i + 8) {
            let Ok(arr) = <[u8; 8]>::try_from(chunk) else { break };
            let w = u64::from_le_bytes(arr);
            let high = w & HI_BITS;
            let ctrl = w.wrapping_sub(LO_BITS * 0x20) & !w & HI_BITS;
            let q = w ^ (LO_BITS * u64::from(b'"'));
            let has_q = q.wrapping_sub(LO_BITS) & !q & HI_BITS;
            let bs = w ^ (LO_BITS * u64::from(b'\\'));
            let has_bs = bs.wrapping_sub(LO_BITS) & !bs & HI_BITS;
            let stop = high | ctrl | has_q | has_bs;
            if stop == 0 {
                i += 8;
                continue;
            }
            i += (stop.trailing_zeros() >> 3) as usize;
            break;
        }
        let &b = input.get(i)?;
        if b == b'"' {
            if non_ascii {
                let inner = input.get(start + 1..i)?;
                std::str::from_utf8(inner).ok()?;
            }
            return Some(i + 1);
        }
        if b == b'\\' {
            let &esc = input.get(i + 1)?;
            match esc {
                b'"' | b'\\' | b'/' | b'b' | b'f' | b'n' | b'r' | b't' => {
                    i += 2;
                }
                b'u' => {
                    let hex = input.get(i + 2..i + 6)?;
                    let mut val = 0u16;
                    for &h in hex {
                        let d = match h {
                            b'0'..=b'9' => h - b'0',
                            b'a'..=b'f' => h - b'a' + 10,
                            b'A'..=b'F' => h - b'A' + 10,
                            _ => return None,
                        };
                        val = (val << 4) | u16::from(d);
                    }
                    // Defer surrogate validation to serde_json fallback.
                    if (0xD800..=0xDFFF).contains(&val) {
                        return None;
                    }
                    i += 6;
                }
                _ => return None,
            }
        } else if b < 0x20 {
            return None;
        } else {
            if b >= 0x80 {
                non_ascii = true;
            }
            i += 1;
        }
    }
}

/// Validates and skips a strict RFC 8259 JSON number.
fn skip_number(input: &[u8], mut i: usize) -> Option<usize> {
    if input.get(i) == Some(&b'-') {
        i += 1;
    }
    match input.get(i)? {
        b'0' => i += 1,
        b'1'..=b'9' => {
            i += 1;
            while input.get(i).is_some_and(u8::is_ascii_digit) {
                i += 1;
            }
        }
        _ => return None,
    }
    if input.get(i) == Some(&b'.') {
        i += 1;
        if !input.get(i).is_some_and(u8::is_ascii_digit) {
            return None;
        }
        while input.get(i).is_some_and(u8::is_ascii_digit) {
            i += 1;
        }
    }
    if matches!(input.get(i), Some(b'e' | b'E')) {
        i += 1;
        if matches!(input.get(i), Some(b'+' | b'-')) {
            i += 1;
        }
        let exp_start = i;
        if !input.get(i).is_some_and(u8::is_ascii_digit) {
            return None;
        }
        while input.get(i).is_some_and(u8::is_ascii_digit) {
            i += 1;
        }
        // Defer large exponents (could overflow f64) to serde_json fallback.
        if i.saturating_sub(exp_start) >= 3 {
            return None;
        }
    }
    Some(i)
}

/// Strictly validates and skips one JSON value starting at `pos`.
fn skip_value(input: &[u8], pos: usize, depth: usize) -> Option<usize> {
    if depth >= MAX_NESTING {
        return None;
    }
    match *input.get(pos)? {
        b'"' => skip_string(input, pos),
        b'{' => {
            let mut i = skip_ws(input, pos + 1);
            if input.get(i) == Some(&b'}') {
                return Some(i + 1);
            }
            loop {
                i = skip_string(input, i)?;
                i = skip_ws(input, i);
                if input.get(i) != Some(&b':') {
                    return None;
                }
                i = skip_ws(input, i + 1);
                i = skip_value(input, i, depth + 1)?;
                i = skip_ws(input, i);
                match input.get(i) {
                    Some(&b',') => i = skip_ws(input, i + 1),
                    Some(&b'}') => return Some(i + 1),
                    _ => return None,
                }
            }
        }
        b'[' => {
            let mut i = skip_ws(input, pos + 1);
            if input.get(i) == Some(&b']') {
                return Some(i + 1);
            }
            loop {
                i = skip_value(input, i, depth + 1)?;
                i = skip_ws(input, i);
                match input.get(i) {
                    Some(&b',') => i = skip_ws(input, i + 1),
                    Some(&b']') => return Some(i + 1),
                    _ => return None,
                }
            }
        }
        b't' => (input.get(pos..pos + 4) == Some(b"true")).then_some(pos + 4),
        b'f' => (input.get(pos..pos + 5) == Some(b"false")).then_some(pos + 5),
        b'n' => (input.get(pos..pos + 4) == Some(b"null")).then_some(pos + 4),
        b'-' | b'0'..=b'9' => skip_number(input, pos),
        _ => None,
    }
}
