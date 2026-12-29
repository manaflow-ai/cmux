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
    if n == 0 { 1 } else { (n.ilog10() as usize) + 1 }
}

/// Exact decimal digit length of signed `n` without formatting.
#[inline]
pub const fn i64_decimal_len(n: i64) -> usize {
    if n < 0 { 1 + u64_decimal_len(n.unsigned_abs()) } else { u64_decimal_len(n as u64) }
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
        Value::Number(n) => {
            if let Some(u) = n.as_u64() {
                u64_decimal_len(u)
            } else if let Some(i) = n.as_i64() {
                i64_decimal_len(i)
            } else {
                let mut counter = ByteCounter(0);
                if serde_json::to_writer(&mut counter, n).is_ok() { counter.0 } else { 0 }
            }
        }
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
    let has_ctrl = word.wrapping_sub(LO * 0x20) & !word & HI;
    let q = word ^ (LO * (b'"' as u64));
    let has_quote = q.wrapping_sub(LO) & !q & HI;
    let bs = word ^ (LO * (b'\\' as u64));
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
