//! Compact JSON byte sizing without allocating a serialized buffer.

use serde_json::Value;

/// Counting writer for measuring compact `serde_json` output without allocating.
pub struct ByteCounter(pub usize);

impl std::io::Write for ByteCounter {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0 = self.0.saturating_add(buf.len());
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Exact decimal digit length of `n` without formatting.
#[inline]
pub const fn u64_decimal_len(n: u64) -> usize {
    if n == 0 { 1 } else { (n.ilog10() as usize).saturating_add(1) }
}

/// Exact decimal digit length of signed `n` without formatting.
#[inline]
pub const fn i64_decimal_len(n: i64) -> usize {
    if n < 0 {
        1usize.saturating_add(u64_decimal_len(n.unsigned_abs()))
    } else {
        u64_decimal_len(n as u64)
    }
}

/// The bytes of `value` as compact JSON, counted without allocating a serialized buffer.
pub fn serialized_bytes<T: serde::Serialize + ?Sized>(value: &T) -> serde_json::Result<usize> {
    let mut counter = ByteCounter(0);
    serde_json::to_writer(&mut counter, value)?;
    Ok(counter.0)
}

/// The bytes of `value` as `serde_json` writes it compactly, counted without writing it.
pub fn json_bytes(value: &Value) -> usize {
    match value {
        Value::Null => 4,
        Value::Bool(true) => 4,
        Value::Bool(false) => 5,
        Value::Number(n) => number_bytes(n),
        Value::String(s) => string_bytes(s),
        Value::Array(items) => {
            let inner = items.iter().fold(0usize, |sum, item| sum.saturating_add(json_bytes(item)));
            items.len().saturating_sub(1).saturating_add(2).saturating_add(inner)
        }
        Value::Object(map) => {
            let inner = map.iter().fold(0usize, |sum, (k, v)| {
                sum.saturating_add(string_bytes(k)).saturating_add(1).saturating_add(json_bytes(v))
            });
            map.len().saturating_sub(1).saturating_add(2).saturating_add(inner)
        }
    }
}

#[inline]
fn number_bytes(n: &serde_json::Number) -> usize {
    if let Some(u) = n.as_u64() {
        u64_decimal_len(u)
    } else if let Some(i) = n.as_i64() {
        i64_decimal_len(i)
    } else {
        let mut counter = ByteCounter(0);
        if serde_json::to_writer(&mut counter, n).is_ok() { counter.0 } else { 0 }
    }
}

/// Like [`json_bytes`], stopping early and returning `None` as soon as the count exceeds `cap`.
pub fn json_bytes_within(value: &Value, cap: usize) -> Option<usize> {
    match value {
        Value::Null | Value::Bool(true) => (4 <= cap).then_some(4),
        Value::Bool(false) => (5 <= cap).then_some(5),
        Value::Number(n) => {
            let len = number_bytes(n);
            (len <= cap).then_some(len)
        }
        Value::String(s) => string_bytes_within(s, cap),
        Value::Array(items) => {
            let overhead = items.len().saturating_sub(1).saturating_add(2);
            if overhead > cap {
                return None;
            }
            let mut total = overhead;
            for item in items {
                let len = json_bytes_within(item, cap.saturating_sub(total))?;
                total = total.checked_add(len)?;
                if total > cap {
                    return None;
                }
            }
            Some(total)
        }
        Value::Object(map) => {
            let min_overhead = map
                .len()
                .saturating_sub(1)
                .saturating_add(2)
                .saturating_add(map.len().saturating_mul(3));
            if min_overhead > cap {
                return None;
            }
            let mut total = map.len().saturating_sub(1).saturating_add(2);
            for (k, v) in map {
                let klen = string_bytes_within(k, cap.saturating_sub(total))?;
                total = total.checked_add(klen)?.checked_add(1)?;
                if total > cap {
                    return None;
                }
                let vlen = json_bytes_within(v, cap.saturating_sub(total))?;
                total = total.checked_add(vlen)?;
                if total > cap {
                    return None;
                }
            }
            Some(total)
        }
    }
}

/// Fast O(1)-per-node lower bound on the compact JSON byte length of `value`, returning `None`
/// as soon as the unescaped lower bound alone exceeds `cap`. Never scans string contents.
#[inline]
pub fn min_json_bytes_within(value: &Value, cap: usize) -> Option<usize> {
    match value {
        Value::Null | Value::Bool(true) => (4 <= cap).then_some(4),
        Value::Bool(false) => (5 <= cap).then_some(5),
        Value::Number(n) => {
            let len = if let Some(u) = n.as_u64() {
                u64_decimal_len(u)
            } else if let Some(i) = n.as_i64() {
                i64_decimal_len(i)
            } else {
                3
            };
            (len <= cap).then_some(len)
        }
        Value::String(s) => {
            let len = s.len().checked_add(2)?;
            (len <= cap).then_some(len)
        }
        Value::Array(items) => {
            let overhead = items.len().saturating_sub(1).saturating_add(2);
            if overhead > cap {
                return None;
            }
            let mut total = overhead;
            for item in items {
                let len = min_json_bytes_within(item, cap.saturating_sub(total))?;
                total = total.checked_add(len)?;
                if total > cap {
                    return None;
                }
            }
            Some(total)
        }
        Value::Object(map) => {
            let mut total = map.len().saturating_sub(1).saturating_add(2);
            if total > cap {
                return None;
            }
            for (k, v) in map {
                total = total.checked_add(k.len())?.checked_add(3)?;
                if total > cap {
                    return None;
                }
                let vlen = min_json_bytes_within(v, cap.saturating_sub(total))?;
                total = total.checked_add(vlen)?;
                if total > cap {
                    return None;
                }
            }
            Some(total)
        }
    }
}

#[inline]
const fn escape_extra(b: u8) -> usize {
    match b {
        b'"' | b'\\' | 0x08 | 0x0c | b'\n' | b'\r' | b'\t' => 1,
        0..=0x1f => 5,
        _ => 0,
    }
}

/// True when any byte in `word` is `< 0x20`, `"` (`0x22`), or `\` (`0x5c`).
#[inline]
const fn word_needs_escape(word: u64) -> bool {
    const LO: u64 = 0x0101_0101_0101_0101;
    const HI: u64 = 0x8080_8080_8080_8080;
    const SPACE_MASK: u64 = 0x2020_2020_2020_2020;
    const QUOTE_MASK: u64 = 0x2222_2222_2222_2222;
    const BS_MASK: u64 = 0x5c5c_5c5c_5c5c_5c5c;
    let has_ctrl = word.wrapping_sub(SPACE_MASK) & !word & HI;
    let q = word ^ QUOTE_MASK;
    let has_quote = q.wrapping_sub(LO) & !q & HI;
    let bs = word ^ BS_MASK;
    let has_bs = bs.wrapping_sub(LO) & !bs & HI;
    (has_ctrl | has_quote | has_bs) != 0
}

/// A JSON string's bytes as `serde_json` escapes it: `"` and `\` and the short control escapes
/// (`\b \f \n \r \t`) take two bytes, every other control byte six (`\u00XX`), the rest one.
pub fn string_bytes(s: &str) -> usize {
    let mut extra = 0usize;
    let mut chunks = s.as_bytes().chunks_exact(8);
    for chunk in chunks.by_ref() {
        if let Ok(arr) = <[u8; 8]>::try_from(chunk) {
            let word = u64::from_ne_bytes(arr);
            if word_needs_escape(word) {
                for &b in chunk {
                    extra = extra.saturating_add(escape_extra(b));
                }
            }
        }
    }
    for &b in chunks.remainder() {
        extra = extra.saturating_add(escape_extra(b));
    }
    s.len().saturating_add(2).saturating_add(extra)
}

/// Like [`string_bytes`], stopping early and returning `None` when the escaped byte count
/// exceeds `cap`. Rejects strings whose unescaped length alone exceeds `cap` in O(1).
pub fn string_bytes_within(s: &str, cap: usize) -> Option<usize> {
    let base = s.len().checked_add(2)?;
    if base > cap {
        return None;
    }
    let max_extra = cap.saturating_sub(base);
    let mut extra = 0usize;
    let mut chunks = s.as_bytes().chunks_exact(8);
    for chunk in chunks.by_ref() {
        if let Ok(arr) = <[u8; 8]>::try_from(chunk) {
            let word = u64::from_ne_bytes(arr);
            if word_needs_escape(word) {
                for &b in chunk {
                    extra = extra.saturating_add(escape_extra(b));
                }
                if extra > max_extra {
                    return None;
                }
            }
        }
    }
    for &b in chunks.remainder() {
        extra = extra.saturating_add(escape_extra(b));
    }
    if extra > max_extra {
        return None;
    }
    Some(base.saturating_add(extra))
}
