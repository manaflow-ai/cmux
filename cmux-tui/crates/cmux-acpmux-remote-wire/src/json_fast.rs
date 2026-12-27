//! Zero-DOM RFC 8259 / `serde_json`-exact JSON scanning and validation.
//!
//! All routines are 100% safe Rust with zero slice indexing and zero heap allocations on
//! validation and unescaped field extraction.

use serde_json::{Map, Value};
use std::borrow::Cow;

#[cfg(test)]
#[path = "json_fast_tests.rs"]
mod tests;

/// Matches `serde_json`'s default `remaining_depth = 128` (127 nested containers succeed, 128 fail).
const MAX_CONTAINER_DEPTH: u32 = 127;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum JsonKind {
    Object,
    Array,
    String { has_escape: bool },
    Bool(bool),
    Null,
    Number,
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct RawField<'a> {
    pub(crate) raw: &'a str,
    pub(crate) kind: JsonKind,
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct ObjectSummary {
    pub(crate) close_brace: usize,
    pub(crate) has_entries: bool,
}

#[inline(always)]
fn is_ws(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\n' | b'\r')
}

#[inline(always)]
fn skip_ws(bytes: &[u8], mut pos: usize) -> usize {
    while let Some(&b) = bytes.get(pos)
        && is_ws(b)
    {
        pos = pos.saturating_add(1);
    }
    pos
}

#[inline(always)]
fn hex_nibble(b: u8) -> Option<u16> {
    match b {
        b'0'..=b'9' => Some(u16::from(b.wrapping_sub(b'0'))),
        b'a'..=b'f' => Some(u16::from(b.wrapping_sub(b'a').wrapping_add(10))),
        b'A'..=b'F' => Some(u16::from(b.wrapping_sub(b'A').wrapping_add(10))),
        _ => None,
    }
}

#[inline]
fn parse_hex4(bytes: &[u8], pos: usize) -> Option<u16> {
    let b0 = hex_nibble(*bytes.get(pos)?)?;
    let b1 = hex_nibble(*bytes.get(pos.checked_add(1)?)?)?;
    let b2 = hex_nibble(*bytes.get(pos.checked_add(2)?)?)?;
    let b3 = hex_nibble(*bytes.get(pos.checked_add(3)?)?)?;
    Some((b0 << 12) | (b1 << 8) | (b2 << 4) | b3)
}

#[inline]
fn validate_escape(bytes: &[u8], backslash_pos: usize) -> Option<usize> {
    let esc = *bytes.get(backslash_pos.checked_add(1)?)?;
    match esc {
        b'"' | b'\\' | b'/' | b'b' | b'f' | b'n' | b'r' | b't' => backslash_pos.checked_add(2),
        b'u' => {
            let code = parse_hex4(bytes, backslash_pos.checked_add(2)?)?;
            if (0xD800..=0xDBFF).contains(&code) {
                let low_slash = backslash_pos.checked_add(6)?;
                if bytes.get(low_slash..low_slash.checked_add(2)?) != Some(b"\\u") {
                    return None;
                }
                let low = parse_hex4(bytes, low_slash.checked_add(2)?)?;
                if !(0xDC00..=0xDFFF).contains(&low) {
                    return None;
                }
                backslash_pos.checked_add(12)
            } else if (0xDC00..=0xDFFF).contains(&code) {
                None
            } else {
                backslash_pos.checked_add(6)
            }
        }
        _ => None,
    }
}

/// Computes an 8-byte SWAR mask whose bit `8*i + 7` is 1 for the first byte `i` in `w`
/// that is `< 0x20`, `'"'`, or `'\\'`.
#[inline(always)]
pub(crate) fn swar_special_str_mask(w: u64) -> u64 {
    let lt_20 = w.wrapping_sub(0x2020_2020_2020_2020) & !w & 0x8080_8080_8080_8080;
    let xq = w ^ 0x2222_2222_2222_2222;
    let eq_q = xq.wrapping_sub(0x0101_0101_0101_0101) & !xq & 0x8080_8080_8080_8080;
    let xb = w ^ 0x5c5c_5c5c_5c5c_5c5c;
    let eq_b = xb.wrapping_sub(0x0101_0101_0101_0101) & !xb & 0x8080_8080_8080_8080;
    lt_20 | eq_q | eq_b
}

/// Advances across plain JSON string bytes using 32-byte unrolled SWAR (4x8 bytes/iter)
/// followed by 8-byte SWAR, returning the offset of the first byte `< 0x20`, `'"'`, or `'\\'`,
/// or `bytes.len()` if none exist.
#[inline]
pub(crate) fn find_special_str_byte(bytes: &[u8], start: usize) -> usize {
    let Some(mut rem) = bytes.get(start..) else {
        return bytes.len();
    };
    while let Some((block, next)) = rem.split_first_chunk::<32>() {
        let mut iter = block.chunks_exact(8);
        let m0 = iter
            .next()
            .and_then(|s| <[u8; 8]>::try_from(s).ok())
            .map_or(0, |a| swar_special_str_mask(u64::from_le_bytes(a)));
        let m1 = iter
            .next()
            .and_then(|s| <[u8; 8]>::try_from(s).ok())
            .map_or(0, |a| swar_special_str_mask(u64::from_le_bytes(a)));
        let m2 = iter
            .next()
            .and_then(|s| <[u8; 8]>::try_from(s).ok())
            .map_or(0, |a| swar_special_str_mask(u64::from_le_bytes(a)));
        let m3 = iter
            .next()
            .and_then(|s| <[u8; 8]>::try_from(s).ok())
            .map_or(0, |a| swar_special_str_mask(u64::from_le_bytes(a)));
        if (m0 | m1 | m2 | m3) == 0 {
            rem = next;
            continue;
        }
        let base = bytes.len().saturating_sub(rem.len());
        if m0 != 0 {
            return base.saturating_add((m0.trailing_zeros() as usize) >> 3);
        }
        if m1 != 0 {
            return base.saturating_add(8).saturating_add((m1.trailing_zeros() as usize) >> 3);
        }
        if m2 != 0 {
            return base.saturating_add(16).saturating_add((m2.trailing_zeros() as usize) >> 3);
        }
        return base.saturating_add(24).saturating_add((m3.trailing_zeros() as usize) >> 3);
    }
    while let Some((chunk, next)) = rem.split_first_chunk::<8>() {
        let m = swar_special_str_mask(u64::from_le_bytes(*chunk));
        if m != 0 {
            let base = bytes.len().saturating_sub(rem.len());
            return base.saturating_add((m.trailing_zeros() as usize) >> 3);
        }
        rem = next;
    }
    let base = bytes.len().saturating_sub(rem.len());
    for (idx, &b) in rem.iter().enumerate() {
        if b < 0x20 || b == b'"' || b == b'\\' {
            return base.saturating_add(idx);
        }
    }
    bytes.len()
}

/// Scans a JSON string starting at the opening `"` and returns `(end_offset_after_quote, has_escape)`.
#[inline]
fn scan_string(bytes: &[u8], start: usize) -> Option<(usize, bool)> {
    if bytes.get(start) != Some(&b'"') {
        return None;
    }
    let mut pos = start.checked_add(1)?;
    let mut has_escape = false;
    loop {
        pos = find_special_str_byte(bytes, pos);
        let b = *bytes.get(pos)?;
        if b == b'"' {
            return Some((pos.checked_add(1)?, has_escape));
        }
        if b == b'\\' {
            has_escape = true;
            pos = validate_escape(bytes, pos)?;
            continue;
        }
        return None;
    }
}

/// Scans an RFC 8259 / `serde_json` number starting at `start` and returns the byte offset after it.
#[inline]
fn scan_number(bytes: &[u8], start: usize) -> Option<usize> {
    let mut pos = start;
    if bytes.get(pos) == Some(&b'-') {
        pos = pos.checked_add(1)?;
    }
    let first = *bytes.get(pos)?;
    if first == b'0' {
        pos = pos.checked_add(1)?;
    } else if first.is_ascii_digit() {
        pos = pos.checked_add(1)?;
        while bytes.get(pos).is_some_and(u8::is_ascii_digit) {
            pos = pos.checked_add(1)?;
        }
    } else {
        return None;
    }
    let int_end = pos;
    if bytes.get(pos) == Some(&b'.') {
        pos = pos.checked_add(1)?;
        if !bytes.get(pos).is_some_and(u8::is_ascii_digit) {
            return None;
        }
        pos = pos.checked_add(1)?;
        while bytes.get(pos).is_some_and(u8::is_ascii_digit) {
            pos = pos.checked_add(1)?;
        }
    }
    let mut has_exp = false;
    let mut exp_digits = 0usize;
    if matches!(bytes.get(pos), Some(b'e' | b'E')) {
        has_exp = true;
        pos = pos.checked_add(1)?;
        if matches!(bytes.get(pos), Some(b'+' | b'-')) {
            pos = pos.checked_add(1)?;
        }
        if !bytes.get(pos).is_some_and(u8::is_ascii_digit) {
            return None;
        }
        pos = pos.checked_add(1)?;
        exp_digits = 1;
        while bytes.get(pos).is_some_and(u8::is_ascii_digit) {
            pos = pos.checked_add(1)?;
            exp_digits = exp_digits.saturating_add(1);
        }
    }
    let int_len = int_end.saturating_sub(start);
    if (has_exp && (exp_digits >= 3 || int_len > 200)) || int_len > 300 {
        let num_str = std::str::from_utf8(bytes.get(start..pos)?).ok()?;
        serde_json::from_str::<serde_json::Number>(num_str).ok()?;
    }
    Some(pos)
}

/// Validates and skips one JSON value starting at `start` (must already be past leading whitespace),
/// using a single `u128` register bitset as the container stack (bit `i`: 0 = object, 1 = array).
fn skip_value(bytes: &[u8], start: usize, base_depth: u32) -> Option<usize> {
    let mut stack: u128 = 0;
    let mut sp: u32 = 0;
    let mut pos = start;

    loop {
        let b = *bytes.get(pos)?;
        match b {
            b'"' => {
                let (end, _) = scan_string(bytes, pos)?;
                pos = end;
            }
            b'-' | b'0'..=b'9' => pos = scan_number(bytes, pos)?,
            b't' => {
                let end = pos.checked_add(4)?;
                if bytes.get(pos..end) != Some(b"true") {
                    return None;
                }
                pos = end;
            }
            b'f' => {
                let end = pos.checked_add(5)?;
                if bytes.get(pos..end) != Some(b"false") {
                    return None;
                }
                pos = end;
            }
            b'n' => {
                let end = pos.checked_add(4)?;
                if bytes.get(pos..end) != Some(b"null") {
                    return None;
                }
                pos = end;
            }
            b'{' => {
                if base_depth.saturating_add(sp) >= MAX_CONTAINER_DEPTH {
                    return None;
                }
                pos = skip_ws(bytes, pos.checked_add(1)?);
                if bytes.get(pos) == Some(&b'}') {
                    pos = pos.checked_add(1)?;
                } else {
                    stack &= !1u128.wrapping_shl(sp);
                    sp = sp.checked_add(1)?;
                    let (key_end, _) = scan_string(bytes, pos)?;
                    pos = skip_ws(bytes, key_end);
                    if bytes.get(pos) != Some(&b':') {
                        return None;
                    }
                    pos = skip_ws(bytes, pos.checked_add(1)?);
                    continue;
                }
            }
            b'[' => {
                if base_depth.saturating_add(sp) >= MAX_CONTAINER_DEPTH {
                    return None;
                }
                pos = skip_ws(bytes, pos.checked_add(1)?);
                if bytes.get(pos) == Some(&b']') {
                    pos = pos.checked_add(1)?;
                } else {
                    stack |= 1u128.wrapping_shl(sp);
                    sp = sp.checked_add(1)?;
                    continue;
                }
            }
            _ => return None,
        }

        while sp > 0 {
            pos = skip_ws(bytes, pos);
            let is_arr = (stack.wrapping_shr(sp.saturating_sub(1)) & 1) != 0;
            if !is_arr {
                match bytes.get(pos) {
                    Some(&b',') => {
                        pos = skip_ws(bytes, pos.checked_add(1)?);
                        let (key_end, _) = scan_string(bytes, pos)?;
                        pos = skip_ws(bytes, key_end);
                        if bytes.get(pos) != Some(&b':') {
                            return None;
                        }
                        pos = skip_ws(bytes, pos.checked_add(1)?);
                        break;
                    }
                    Some(&b'}') => {
                        pos = pos.checked_add(1)?;
                        sp = sp.saturating_sub(1);
                    }
                    _ => return None,
                }
            } else {
                match bytes.get(pos) {
                    Some(&b',') => {
                        pos = skip_ws(bytes, pos.checked_add(1)?);
                        break;
                    }
                    Some(&b']') => {
                        pos = pos.checked_add(1)?;
                        sp = sp.saturating_sub(1);
                    }
                    _ => return None,
                }
            }
        }

        if sp == 0 {
            return Some(pos);
        }
    }
}

/// Exact zero-DOM equivalent of
/// `serde_json::from_str::<Value>(raw).ok().is_some_and(|v| v.is_object() || v.is_array())`.
pub(crate) fn is_structured_json(raw: &str) -> bool {
    let bytes = raw.as_bytes();
    let start = skip_ws(bytes, 0);
    if !matches!(bytes.get(start), Some(b'{' | b'[')) {
        return false;
    }
    let Some(end) = skip_value(bytes, start, 0) else {
        return false;
    };
    skip_ws(bytes, end) == bytes.len()
}

/// Decodes a validated JSON string literal (`"..."`) using the `has_escape` flag already computed
/// by `scan_string`, avoiding any second byte scan on unescaped strings.
#[inline(always)]
pub(crate) fn decode_json_string(raw_quoted: &str, has_escape: bool) -> Option<Cow<'_, str>> {
    if !has_escape {
        let inner = raw_quoted.strip_prefix('"')?.strip_suffix('"')?;
        Some(Cow::Borrowed(inner))
    } else {
        serde_json::from_str::<String>(raw_quoted).ok().map(Cow::Owned)
    }
}

/// Convenience helper for `RawField` when `field.kind` is `JsonKind::String`.
#[inline(always)]
pub(crate) fn decode_field_string(field: RawField<'_>) -> Option<Cow<'_, str>> {
    match field.kind {
        JsonKind::String { has_escape } => decode_json_string(field.raw, has_escape),
        _ => None,
    }
}

/// Validates `raw` as a complete JSON object and invokes `on_field` for each top-level entry in
/// source order. Inlines scalar scanning so shallow objects never invoke `skip_value`.
pub(crate) fn visit_top_level_object<'a>(
    raw: &'a str,
    mut on_field: impl FnMut(Cow<'a, str>, RawField<'a>),
) -> Option<ObjectSummary> {
    let bytes = raw.as_bytes();
    let mut pos = skip_ws(bytes, 0);
    if bytes.get(pos) != Some(&b'{') {
        return None;
    }
    pos = skip_ws(bytes, pos.checked_add(1)?);
    if bytes.get(pos) == Some(&b'}') {
        let close_brace = pos;
        let end = skip_ws(bytes, pos.checked_add(1)?);
        return (end == bytes.len()).then_some(ObjectSummary { close_brace, has_entries: false });
    }
    loop {
        let key_start = pos;
        let (key_end, key_escaped) = scan_string(bytes, key_start)?;
        pos = skip_ws(bytes, key_end);
        if bytes.get(pos) != Some(&b':') {
            return None;
        }
        let val_start = skip_ws(bytes, pos.checked_add(1)?);
        let (kind, val_end) = match *bytes.get(val_start)? {
            b'"' => {
                let (end, has_escape) = scan_string(bytes, val_start)?;
                (JsonKind::String { has_escape }, end)
            }
            b'-' | b'0'..=b'9' => (JsonKind::Number, scan_number(bytes, val_start)?),
            b't' => {
                let end = val_start.checked_add(4)?;
                if bytes.get(val_start..end) != Some(b"true") {
                    return None;
                }
                (JsonKind::Bool(true), end)
            }
            b'f' => {
                let end = val_start.checked_add(5)?;
                if bytes.get(val_start..end) != Some(b"false") {
                    return None;
                }
                (JsonKind::Bool(false), end)
            }
            b'n' => {
                let end = val_start.checked_add(4)?;
                if bytes.get(val_start..end) != Some(b"null") {
                    return None;
                }
                (JsonKind::Null, end)
            }
            b'{' => (JsonKind::Object, skip_value(bytes, val_start, 1)?),
            b'[' => (JsonKind::Array, skip_value(bytes, val_start, 1)?),
            _ => return None,
        };
        let key = decode_json_string(raw.get(key_start..key_end)?, key_escaped)?;
        let val_raw = raw.get(val_start..val_end)?;
        on_field(key, RawField { raw: val_raw, kind });
        pos = skip_ws(bytes, val_end);
        match bytes.get(pos) {
            Some(&b',') => pos = skip_ws(bytes, pos.checked_add(1)?),
            Some(&b'}') => {
                let close_brace = pos;
                let end = skip_ws(bytes, pos.checked_add(1)?);
                return (end == bytes.len())
                    .then_some(ObjectSummary { close_brace, has_entries: true });
            }
            _ => return None,
        }
    }
}

/// Parses a validated JSON array slice (`[...]`) whose elements are ALL strings; returns `None`
/// if any element is not a string or the slice is not a valid JSON array.
pub(crate) fn parse_string_array<'a>(raw: &'a str) -> Option<Vec<Cow<'a, str>>> {
    let bytes = raw.as_bytes();
    let mut pos = skip_ws(bytes, 0);
    if bytes.get(pos) != Some(&b'[') {
        return None;
    }
    pos = skip_ws(bytes, pos.checked_add(1)?);
    let mut out = Vec::new();
    if bytes.get(pos) == Some(&b']') {
        return Some(out);
    }
    loop {
        if bytes.get(pos) != Some(&b'"') {
            return None;
        }
        let (end, has_escape) = scan_string(bytes, pos)?;
        out.push(decode_json_string(raw.get(pos..end)?, has_escape)?);
        pos = skip_ws(bytes, end);
        match bytes.get(pos) {
            Some(&b',') => pos = skip_ws(bytes, pos.checked_add(1)?),
            Some(&b']') => return Some(out),
            _ => return None,
        }
    }
}

/// Parses a validated JSON array slice (`[...]`), keeping only string elements (skipping others),
/// matching `arr.iter().filter(|k| k.is_string())`.
pub(crate) fn filter_string_array<'a>(raw: &'a str) -> Option<Vec<Cow<'a, str>>> {
    let bytes = raw.as_bytes();
    let mut pos = skip_ws(bytes, 0);
    if bytes.get(pos) != Some(&b'[') {
        return None;
    }
    pos = skip_ws(bytes, pos.checked_add(1)?);
    let mut out = Vec::new();
    if bytes.get(pos) == Some(&b']') {
        return Some(out);
    }
    loop {
        let b = *bytes.get(pos)?;
        let end = if b == b'"' {
            let (end, has_escape) = scan_string(bytes, pos)?;
            out.push(decode_json_string(raw.get(pos..end)?, has_escape)?);
            end
        } else {
            skip_value(bytes, pos, 1)?
        };
        pos = skip_ws(bytes, end);
        match bytes.get(pos) {
            Some(&b',') => pos = skip_ws(bytes, pos.checked_add(1)?),
            Some(&b']') => return Some(out),
            _ => return None,
        }
    }
}

/// Parses a validated JSON number slice matching `parse::uint` (u64 or whole non-negative f64 < 1.8e19).
pub(crate) fn parse_uint_raw(raw: &str) -> Option<u64> {
    let bytes = raw.as_bytes();
    if bytes.first() == Some(&b'-') {
        return None;
    }
    if !bytes.iter().any(|&b| matches!(b, b'.' | b'e' | b'E')) {
        return raw.parse::<u64>().ok();
    }
    let val = serde_json::from_str::<Value>(raw).ok()?;
    crate::parse::uint(&val)
}

/// Parses a validated JSON number slice matching `Value::as_u64`.
pub(crate) fn parse_strict_u64_raw(raw: &str) -> Option<u64> {
    let bytes = raw.as_bytes();
    if bytes.first() == Some(&b'-') {
        return None;
    }
    if bytes.iter().any(|&b| matches!(b, b'.' | b'e' | b'E')) {
        return None;
    }
    raw.parse::<u64>().ok()
}

/// Formats a validated JSON value slice identically to `serde_json::Value::to_string()`.
/// Fast-paths clean integers, booleans, null, and unescaped strings with zero DOM parsing.
pub(crate) fn canonical_json_raw(field: RawField<'_>) -> Option<String> {
    match field.kind {
        JsonKind::Null | JsonKind::Bool(_) => Some(field.raw.to_owned()),
        JsonKind::String { has_escape: false } => Some(field.raw.to_owned()),
        JsonKind::String { has_escape: true } => {
            serde_json::from_str::<Value>(field.raw).ok().map(|v| v.to_string())
        }
        JsonKind::Number => {
            let bytes = field.raw.as_bytes();
            let is_plain_int = !bytes.iter().any(|&b| matches!(b, b'.' | b'e' | b'E'));
            if is_plain_int {
                if bytes.first() == Some(&b'-') {
                    if field.raw.len() <= 19 && field.raw != "-0" {
                        return Some(field.raw.to_owned());
                    }
                } else if field.raw.len() <= 19 {
                    return Some(field.raw.to_owned());
                }
            }
            serde_json::from_str::<Value>(field.raw).ok().map(|v| v.to_string())
        }
        JsonKind::Object | JsonKind::Array => {
            serde_json::from_str::<Value>(field.raw).ok().map(|v| v.to_string())
        }
    }
}

/// Zero-DOM equivalent of `with_more(raw)`: validates `raw` in one pass, returns `raw.to_owned()`
/// when it is not a valid JSON object or already has top-level `"more"`, otherwise splices
/// `"more":<hasMore_or_false>` before the root object's closing `}`.
pub(crate) fn with_more_fast(raw: &str) -> String {
    let mut has_more_key = false;
    let mut has_more_val: Option<&str> = None;
    let Some(summary) = visit_top_level_object(raw, |key, field| {
        if key == "more" {
            has_more_key = true;
        } else if key == "hasMore" {
            has_more_val = Some(field.raw);
        }
    }) else {
        return raw.to_owned();
    };
    if has_more_key {
        return raw.to_owned();
    }
    let val = has_more_val.unwrap_or("false");
    let (Some(prefix), Some(suffix)) =
        (raw.get(..summary.close_brace), raw.get(summary.close_brace..))
    else {
        return raw.to_owned();
    };
    let extra = val.len().saturating_add(9);
    let mut out = String::with_capacity(raw.len().saturating_add(extra));
    out.push_str(prefix);
    if summary.has_entries {
        out.push(',');
    }
    out.push_str("\"more\":");
    out.push_str(val);
    out.push_str(suffix);
    out
}

/// Single-pass zero-DOM `chat_names` extractor from a raw `"session"` JSON object slice.
/// Returns `(names, uncapped_session_id)`. Skips `icon` and every non-name field without ever
/// allocating or unescaping them.
pub(crate) fn chat_names_from_raw(
    session_raw: &str,
    override_session_id: Option<&str>,
) -> Option<(Map<String, Value>, Option<String>)> {
    const CAP: usize = 4096;
    let mut names = Map::new();
    let mut uncapped_session_id: Option<String> = None;
    let mut saw_former: Option<&str> = None;
    visit_top_level_object(session_raw, |key, field| match key.as_ref() {
        "sessionId" => {
            if let Some(val) = decode_field_string(field) {
                uncapped_session_id = Some(val.as_ref().to_owned());
                names.insert("sessionId".to_owned(), Value::String(cap_chars(&val, CAP)));
            } else {
                uncapped_session_id = None;
                names.remove("sessionId");
            }
        }
        "title" | "titleSource" | "lastPrompt" | "name" | "harness" | "family" | "displayName" => {
            if let Some(val) = decode_field_string(field) {
                names.insert(key.into_owned(), Value::String(cap_chars(&val, CAP)));
            } else {
                names.remove(key.as_ref());
            }
        }
        "indicator" => {
            if let Some(val) = decode_field_string(field)
                && val.len() <= 16
            {
                names.insert("indicator".to_owned(), Value::String(val.into_owned()));
            } else {
                names.remove("indicator");
            }
        }
        "unread" => {
            if let JsonKind::Bool(b) = field.kind {
                names.insert("unread".to_owned(), Value::Bool(b));
            } else {
                names.remove("unread");
            }
        }
        "formerNames" => {
            if field.kind == JsonKind::Array {
                saw_former = Some(field.raw);
            } else {
                saw_former = None;
            }
        }
        _ => {}
    })?;
    if let Some(id) = override_session_id {
        names.insert("sessionId".to_owned(), Value::String(cap_chars(id, CAP)));
    }
    if let Some(former_raw) = saw_former
        && let Some(items) = filter_string_array_last_k(former_raw, 8)
    {
        let kept: Vec<Value> =
            items.into_iter().map(|s| Value::String(cap_chars(&s, CAP))).collect();
        names.insert("formerNames".to_owned(), Value::Array(kept));
    }
    Some((names, uncapped_session_id))
}

/// Extracts only top-level string field `target_key` from a raw JSON object slice.
pub(crate) fn extract_string_field<'a>(obj_raw: &'a str, target_key: &str) -> Option<Cow<'a, str>> {
    let mut found: Option<Cow<'a, str>> = None;
    visit_top_level_object(obj_raw, |key, field| {
        if key == target_key {
            found = decode_field_string(field);
        }
    })?;
    found
}

/// Keeps the last `max_tail` elements of a JSON array, returning only those that are strings
/// (matching `former.iter().skip(former.len().saturating_sub(8)).filter_map(Value::as_str)`).
fn filter_string_array_last_k<'a>(raw: &'a str, max_tail: usize) -> Option<Vec<Cow<'a, str>>> {
    let bytes = raw.as_bytes();
    let mut pos = skip_ws(bytes, 0);
    if bytes.get(pos) != Some(&b'[') {
        return None;
    }
    pos = skip_ws(bytes, pos.checked_add(1)?);
    if bytes.get(pos) == Some(&b']') {
        return Some(Vec::new());
    }
    let mut elems: Vec<Option<(&'a str, bool)>> = Vec::new();
    loop {
        let b = *bytes.get(pos)?;
        let end = if b == b'"' {
            let (end, has_escape) = scan_string(bytes, pos)?;
            elems.push(raw.get(pos..end).map(|s| (s, has_escape)));
            end
        } else {
            elems.push(None);
            skip_value(bytes, pos, 1)?
        };
        pos = skip_ws(bytes, end);
        match bytes.get(pos) {
            Some(&b',') => pos = skip_ws(bytes, pos.checked_add(1)?),
            Some(&b']') => break,
            _ => return None,
        }
    }
    let skip = elems.len().saturating_sub(max_tail);
    let mut out = Vec::with_capacity(elems.len().saturating_sub(skip));
    for (item, has_escape) in elems.into_iter().skip(skip).flatten() {
        out.push(decode_json_string(item, has_escape)?);
    }
    Some(out)
}

/// Caps `text` to at most `max_chars` Unicode scalar values, avoiding UTF-8 decoding when
/// `text.len() <= max_chars`.
#[inline]
pub(crate) fn cap_chars(text: &str, max_chars: usize) -> String {
    if text.len() <= max_chars {
        return text.to_owned();
    }
    match text.char_indices().nth(max_chars) {
        Some((byte_idx, _)) => text.get(..byte_idx).unwrap_or(text).to_owned(),
        None => text.to_owned(),
    }
}
