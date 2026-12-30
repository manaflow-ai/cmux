//! Safe, SIMD-accelerated top-level JSON object scanner and 8-byte SWAR
//! string validators for JSONL chat stores.

#[path = "json_de.rs"]
mod de_helpers;

pub(crate) use de_helpers::{
    IsTrue, OptCowStr, OptI64, OptObj, OptStr, PromptField, ignore_json_variants,
};

/// Control flow for [`visit_top_level`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ScanFlow {
    /// Continue scanning top-level fields.
    Continue,
    /// Stop scanning and fall back to full zero-DOM `serde_json` parsing.
    Fallback,
}

#[inline]
fn skip_ws(bytes: &[u8], mut pos: usize) -> usize {
    while let Some(&b) = bytes.get(pos) {
        if !matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
            break;
        }
        pos = pos.saturating_add(1);
    }
    pos
}

/// Scans a JSON string starting right after its opening `"`.
/// Returns `(index_of_closing_quote, has_backslash_escape)`.
#[inline]
fn skip_string(bytes: &[u8], mut pos: usize) -> Option<(usize, bool)> {
    let mut escaped = false;
    loop {
        let rest = bytes.get(pos..)?;
        let rel = memchr::memchr2(b'"', b'\\', rest)?;
        pos = pos.checked_add(rel)?;
        match bytes.get(pos).copied()? {
            b'"' => return Some((pos, escaped)),
            b'\\' => {
                escaped = true;
                pos = pos.checked_add(2)?;
                if pos > bytes.len() {
                    return None;
                }
            }
            _ => return None,
        }
    }
}

/// Skips a balanced `{...}` or `[...]` container starting at `open_pos`.
/// Returns the byte index immediately after the matching closing delimiter.
#[inline]
fn skip_container(bytes: &[u8], open_pos: usize, open: u8, close: u8) -> Option<usize> {
    let mut depth = 1usize;
    let mut pos = open_pos.checked_add(1)?;
    while depth > 0 {
        let rest = bytes.get(pos..)?;
        let rel = memchr::memchr3(b'"', open, close, rest)?;
        pos = pos.checked_add(rel)?;
        let b = bytes.get(pos).copied()?;
        if b == b'"' {
            let (end_quote, _) = skip_string(bytes, pos.checked_add(1)?)?;
            pos = end_quote.checked_add(1)?;
        } else if b == open {
            depth = depth.checked_add(1)?;
            pos = pos.checked_add(1)?;
        } else {
            depth = depth.saturating_sub(1);
            pos = pos.checked_add(1)?;
        }
    }
    Some(pos)
}

/// Skips any JSON value starting at `pos` and returns the index right after it.
#[inline]
fn skip_value(bytes: &[u8], pos: usize) -> Option<usize> {
    let first = bytes.get(pos).copied()?;
    match first {
        b'"' => {
            let (end_quote, _) = skip_string(bytes, pos.checked_add(1)?)?;
            end_quote.checked_add(1)
        }
        b'{' => skip_container(bytes, pos, b'{', b'}'),
        b'[' => skip_container(bytes, pos, b'[', b']'),
        _ => {
            let mut end = pos.checked_add(1)?;
            while let Some(&b) = bytes.get(end) {
                if matches!(b, b',' | b'}' | b']' | b' ' | b'\t' | b'\n' | b'\r') {
                    break;
                }
                end = end.saturating_add(1);
            }
            Some(end)
        }
    }
}

/// Returns the unescaped inner bytes of a raw JSON string token, or `None` if
/// `val` is not a quoted string or contains a backslash escape.
#[inline]
pub(crate) fn unescaped_str(val: &[u8]) -> Option<&[u8]> {
    let inner = val.strip_prefix(b"\"")?.strip_suffix(b"\"")?;
    if memchr::memchr(b'\\', inner).is_some() {
        return None;
    }
    Some(inner)
}

/// Walks every top-level `"key": value` pair of a JSON object without DOM
/// allocation. Returns `ScanFlow::Continue` only if the entire slice is a
/// top-level JSON object with unescaped keys and `on_field` returned
/// `ScanFlow::Continue` for every field; otherwise returns `ScanFlow::Fallback`.
/// Validates an unescaped JSON string payload (already known to contain no `"` or `\\`)
/// against RFC 8259: no unescaped control bytes `< 0x20` (checked via 8-byte SWAR) and
/// valid UTF-8.
#[inline]
pub(crate) fn validate_unescaped_str(inner: &[u8]) -> Option<&str> {
    let (chunks, tail) = inner.as_chunks::<8>();
    for &chunk in chunks {
        let w = u64::from_ne_bytes(chunk);
        // High bit of byte lane is set iff byte < 0x20.
        if (w.wrapping_sub(0x2020_2020_2020_2020) & !w & 0x8080_8080_8080_8080) != 0 {
            return None;
        }
    }
    if tail.iter().any(|&b| b < 0x20) {
        return None;
    }
    std::str::from_utf8(inner).ok()
}

/// Validates a raw JSON string token (including quotes) with no backslash escapes,
/// returning its borrowed `&str` contents if strictly RFC 8259 valid.
#[inline]
pub(crate) fn valid_unescaped_str(val: &[u8]) -> Option<&str> {
    let inner = unescaped_str(val)?;
    validate_unescaped_str(inner)
}

/// Validates a JSON string token that may contain simple single-byte escapes
/// (`\"`, `\\`, `\/`, `\b`, `\f`, `\n`, `\r`, `\t`), rejecting `\u` escapes or
/// control bytes so callers fall back to `serde_json` for Unicode escapes.
#[inline]
pub(crate) fn is_valid_simple_json_str(val: &[u8]) -> bool {
    let Some(inner) = val.strip_prefix(b"\"").and_then(|s| s.strip_suffix(b"\"")) else {
        return false;
    };
    let mut pos = 0usize;
    while pos < inner.len() {
        let rest = inner.get(pos..).unwrap_or_default();
        match memchr::memchr(b'\\', rest) {
            Some(rel) => {
                if validate_unescaped_str(rest.get(..rel).unwrap_or_default()).is_none() {
                    return false;
                }
                let esc_pos = pos.saturating_add(rel).saturating_add(1);
                let Some(&esc) = inner.get(esc_pos) else {
                    return false;
                };
                if !matches!(esc, b'"' | b'\\' | b'/' | b'b' | b'f' | b'n' | b'r' | b't') {
                    return false;
                }
                pos = esc_pos.saturating_add(1);
            }
            None => return validate_unescaped_str(rest).is_some(),
        }
    }
    true
}

/// Walks every top-level `"key": value` pair of a JSON object without DOM
/// allocation. Non-object lines (e.g. scalars, arrays, invalid garbage) return
/// `ScanFlow::Continue` immediately because `Value::get` on non-objects always
/// yields `None`. Returns `ScanFlow::Fallback` only when a key/value requires
/// full zero-DOM `serde_json` parsing.
pub(crate) fn visit_top_level<'a>(
    bytes: &'a [u8],
    mut on_field: impl FnMut(&'a [u8], &'a [u8]) -> ScanFlow,
) -> ScanFlow {
    let mut pos = skip_ws(bytes, 0);
    if bytes.get(pos) != Some(&b'{') {
        return ScanFlow::Continue;
    }
    pos = skip_ws(bytes, pos.saturating_add(1));
    if bytes.get(pos) == Some(&b'}') {
        pos = skip_ws(bytes, pos.saturating_add(1));
        return if pos == bytes.len() { ScanFlow::Continue } else { ScanFlow::Fallback };
    }
    loop {
        if bytes.get(pos) != Some(&b'"') {
            return ScanFlow::Fallback;
        }
        let key_start = pos.saturating_add(1);
        let Some((key_end, key_escaped)) = skip_string(bytes, key_start) else {
            return ScanFlow::Fallback;
        };
        if key_escaped {
            return ScanFlow::Fallback;
        }
        let Some(key) = bytes.get(key_start..key_end) else {
            return ScanFlow::Fallback;
        };
        pos = skip_ws(bytes, key_end.saturating_add(1));
        if bytes.get(pos) != Some(&b':') {
            return ScanFlow::Fallback;
        }
        let val_start = skip_ws(bytes, pos.saturating_add(1));
        let Some(val_end) = skip_value(bytes, val_start) else {
            return ScanFlow::Fallback;
        };
        let Some(val) = bytes.get(val_start..val_end) else {
            return ScanFlow::Fallback;
        };
        if on_field(key, val) == ScanFlow::Fallback {
            return ScanFlow::Fallback;
        }
        pos = skip_ws(bytes, val_end);
        match bytes.get(pos).copied() {
            Some(b',') => pos = skip_ws(bytes, pos.saturating_add(1)),
            Some(b'}') => {
                pos = skip_ws(bytes, pos.saturating_add(1));
                return if pos == bytes.len() { ScanFlow::Continue } else { ScanFlow::Fallback };
            }
            _ => return ScanFlow::Fallback,
        }
    }
}
