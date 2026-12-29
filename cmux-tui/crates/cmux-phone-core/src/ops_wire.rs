//! Fast top-level `"op"` scanner and zero-DOM reply encoders for [`crate::ops`].

use crate::input;
use crate::ops::BadRequest;
use crate::recording;
use crate::replica;
use serde::Serialize;
use std::sync::OnceLock;

struct One<'a, T: Serialize>(&'a str, &'a T);

impl<T: Serialize> Serialize for One<'_, T> {
    fn serialize<S: serde::Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeMap;
        let mut m = s.serialize_map(Some(1))?;
        m.serialize_entry(self.0, self.1)?;
        m.end()
    }
}

pub(crate) fn encode_one<T: Serialize>(key: &str, value: &T) -> Result<Vec<u8>, BadRequest> {
    serde_json::to_vec(&One(key, value)).map_err(BadRequest)
}

pub(crate) fn encode(value: &impl Serialize) -> Result<Vec<u8>, BadRequest> {
    serde_json::to_vec(value).map_err(BadRequest)
}

pub(crate) fn recorder_error(error: recording::RecorderError) -> Result<Vec<u8>, BadRequest> {
    #[derive(Serialize)]
    struct R {
        error: &'static str,
    }
    encode(&R { error: error.kind() })
}

pub(crate) fn unreadable(what: &str) -> Result<Vec<u8>, BadRequest> {
    #[derive(Serialize)]
    struct R<'a> {
        error: &'static str,
        what: &'a str,
    }
    encode(&R { error: "unreadable", what })
}

pub(crate) fn touches(
    result: Result<Vec<input::Touch>, input::OutsideScreen>,
) -> Result<Vec<u8>, BadRequest> {
    match result {
        Ok(touches) => {
            #[derive(Serialize)]
            struct R {
                touches: Vec<input::Touch>,
            }
            encode(&R { touches })
        }
        Err(input::OutsideScreen) => Ok(br#"{"error":"outside_screen"}"#.to_vec()),
    }
}

pub(crate) fn cached_replica_keys() -> &'static [u8] {
    static BYTES: OnceLock<Vec<u8>> = OnceLock::new();
    BYTES.get_or_init(|| {
        #[derive(Serialize)]
        struct R {
            host_name_limit: usize,
            published_key: &'static str,
            purge_asked_key: &'static str,
        }
        serde_json::to_vec(&R {
            host_name_limit: replica::HOST_NAME_LIMIT,
            published_key: replica::PUBLISHED_KEY,
            purge_asked_key: replica::PURGE_ASKED_KEY,
        })
        .unwrap_or_default()
    })
}

#[inline]
fn skip_ws(bytes: &[u8], mut i: usize) -> usize {
    while let Some(&b) = bytes.get(i) {
        if matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
            i += 1;
        } else {
            break;
        }
    }
    i
}

/// Scans a JSON string starting at `i` (which must point to `b'"'`).
/// Returns `(content_start, content_end, next_index, had_escape)`.
const SWAR_LO: u64 = 0x0101_0101_0101_0101;
const SWAR_HI: u64 = 0x8080_8080_8080_8080;

#[inline]
fn swar_has_quote_or_bs(w: u64) -> bool {
    let q = w ^ u64::from_ne_bytes([b'"'; 8]);
    let s = w ^ u64::from_ne_bytes([b'\\'; 8]);
    ((q.wrapping_sub(SWAR_LO) & !q) | (s.wrapping_sub(SWAR_LO) & !s)) & SWAR_HI != 0
}

fn scan_string(bytes: &[u8], i: usize) -> Option<(usize, usize, usize, bool)> {
    if bytes.get(i) != Some(&b'"') {
        return None;
    }
    let start = i + 1;
    let mut pos = start;
    let mut escaped = false;
    loop {
        while let Some(chunk) = bytes.get(pos..pos + 8) {
            let Ok(arr) = <[u8; 8]>::try_from(chunk) else { break };
            if swar_has_quote_or_bs(u64::from_ne_bytes(arr)) {
                break;
            }
            pos += 8;
        }
        let &b = bytes.get(pos)?;
        if b == b'"' {
            return Some((start, pos, pos + 1, escaped));
        }
        if b == b'\\' {
            escaped = true;
            pos += 2;
        } else {
            pos += 1;
        }
    }
}

/// Skips one JSON value starting at `i`. Returns the index just past it.
fn skip_value(bytes: &[u8], i: usize) -> Option<usize> {
    let &first = bytes.get(i)?;
    match first {
        b'"' => scan_string(bytes, i).map(|(_, _, next, _)| next),
        b'{' | b'[' => {
            let mut depth: usize = 1;
            let mut pos = i + 1;
            while depth > 0 {
                let &b = bytes.get(pos)?;
                match b {
                    b'"' => {
                        let (_, _, next, _) = scan_string(bytes, pos)?;
                        pos = next;
                    }
                    b'{' | b'[' => {
                        depth += 1;
                        pos += 1;
                    }
                    b'}' | b']' => {
                        depth -= 1;
                        pos += 1;
                    }
                    _ => pos += 1,
                }
            }
            Some(pos)
        }
        _ => {
            let mut pos = i;
            while let Some(&b) = bytes.get(pos) {
                if matches!(b, b',' | b'}' | b']' | b' ' | b'\t' | b'\n' | b'\r') {
                    break;
                }
                pos += 1;
            }
            (pos > i).then_some(pos)
        }
    }
}

/// O(1) peek for `"op":"<ident>"` at the very end of a top-level JSON object
/// (e.g. sorted-key JSON where `"op"` follows a large `"ndjson"`/`"output"` field).
/// Always verified by serde deserializing the real top-level `"op"` field.
fn peek_op_tail(bytes: &[u8]) -> Option<&str> {
    let mut end = bytes.len();
    while end > 0 && matches!(bytes.get(end - 1), Some(b' ' | b'\t' | b'\n' | b'\r')) {
        end -= 1;
    }
    if end < 10 || bytes.get(end - 1) != Some(&b'}') {
        return None;
    }
    end -= 1;
    while end > 0 && matches!(bytes.get(end - 1), Some(b' ' | b'\t' | b'\n' | b'\r')) {
        end -= 1;
    }
    if end == 0 || bytes.get(end - 1) != Some(&b'"') {
        return None;
    }
    let val_end = end - 1;
    let mut val_start = val_end;
    let limit = val_end.saturating_sub(32);
    while val_start > limit {
        match bytes.get(val_start - 1) {
            Some(b'a'..=b'z' | b'_') => val_start -= 1,
            Some(b'"') => break,
            _ => return None,
        }
    }
    if val_start == val_end || val_start == 0 || bytes.get(val_start - 1) != Some(&b'"') {
        return None;
    }
    let mut k = val_start - 1;
    while k > 0 && matches!(bytes.get(k - 1), Some(b' ' | b'\t' | b'\n' | b'\r')) {
        k -= 1;
    }
    if k == 0 || bytes.get(k - 1) != Some(&b':') {
        return None;
    }
    k -= 1;
    while k > 0 && matches!(bytes.get(k - 1), Some(b' ' | b'\t' | b'\n' | b'\r')) {
        k -= 1;
    }
    if k < 5 || bytes.get(k - 4..k) != Some(br#""op""#) {
        return None;
    }
    let mut prev = k - 4;
    while prev > 0 && matches!(bytes.get(prev - 1), Some(b' ' | b'\t' | b'\n' | b'\r')) {
        prev -= 1;
    }
    if prev == 0 || !matches!(bytes.get(prev - 1), Some(b',' | b'{')) {
        return None;
    }
    std::str::from_utf8(bytes.get(val_start..val_end)?).ok()
}

/// Fast zero-alloc scan for an unescaped top-level `"op": "<value>"` field.
/// Checks the first key (O(1) when `"op"` is first), then peeks the tail (O(1)
/// when `"op"` is last in sorted-key JSON), then scans forward.
pub(crate) fn find_op(bytes: &[u8]) -> Option<&str> {
    let mut i = skip_ws(bytes, 0);
    if bytes.get(i) != Some(&b'{') {
        return None;
    }
    i = skip_ws(bytes, i + 1);
    if bytes.get(i) == Some(&b'}') {
        return None;
    }
    // Fast path 1: `"op"` is the very first key.
    let (ks, ke, after_key, key_esc) = scan_string(bytes, i)?;
    let mut colon = skip_ws(bytes, after_key);
    if bytes.get(colon) != Some(&b':') {
        return None;
    }
    colon = skip_ws(bytes, colon + 1);
    if !key_esc && bytes.get(ks..ke) == Some(b"op") {
        let (vs, ve, _, val_esc) = scan_string(bytes, colon)?;
        if !val_esc {
            return std::str::from_utf8(bytes.get(vs..ve)?).ok();
        }
        return None;
    }
    // Fast path 2: `"op"` is the last key (common for sorted-key JSON).
    if let Some(op) = peek_op_tail(bytes) {
        return Some(op);
    }
    // Fallback: scan remaining top-level entries.
    i = skip_ws(bytes, skip_value(bytes, colon)?);
    if bytes.get(i) != Some(&b',') {
        return None;
    }
    i = skip_ws(bytes, i + 1);
    while i < bytes.len() {
        if bytes.get(i) == Some(&b'}') {
            return None;
        }
        let (ks, ke, after_key, key_esc) = scan_string(bytes, i)?;
        i = skip_ws(bytes, after_key);
        if bytes.get(i) != Some(&b':') {
            return None;
        }
        i = skip_ws(bytes, i + 1);
        if !key_esc && bytes.get(ks..ke) == Some(b"op") {
            let (vs, ve, _, val_esc) = scan_string(bytes, i)?;
            if val_esc {
                return None;
            }
            return std::str::from_utf8(bytes.get(vs..ve)?).ok();
        }
        i = skip_ws(bytes, skip_value(bytes, i)?);
        if bytes.get(i) == Some(&b',') {
            i = skip_ws(bytes, i + 1);
        } else {
            return None;
        }
    }
    None
}

#[cfg(test)]
#[path = "ops_wire_tests.rs"]
mod tests;
