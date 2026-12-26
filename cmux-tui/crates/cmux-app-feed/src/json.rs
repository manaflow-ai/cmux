//! The JSON `JSONSerialization` writes with `.sortedKeys` and `.withoutEscapingSlashes`, and the
//! small readers the rules share.

use serde_json::{Map, Value};
use sha2::{Digest, Sha256};

const HIGH_BITS: u64 = 0x8080_8080_8080_8080;
const LO_BYTES: u64 = 0x0101_0101_0101_0101;
const CTRL_BOUND: u64 = 0x2020_2020_2020_2020;
const QUOTE_MASK: u64 = 0x2222_2222_2222_2222;
const SLASH_MASK: u64 = 0x5C5C_5C5C_5C5C_5C5C;

/// Byte sink shared by [`canonical`] (writes to `String`) and [`canonical_sha256`] (streams into
/// a stack-buffered `Sha256` without allocating the full JSON string).
pub(crate) trait ByteSink {
    fn push_byte(&mut self, b: u8);
    fn push_bytes(&mut self, bytes: &[u8]);
    #[inline]
    fn push_str(&mut self, s: &str) {
        self.push_bytes(s.as_bytes());
    }
}

impl ByteSink for String {
    #[inline]
    fn push_byte(&mut self, b: u8) {
        self.push(char::from(b));
    }

    #[inline]
    fn push_bytes(&mut self, bytes: &[u8]) {
        if let Ok(s) = std::str::from_utf8(bytes) {
            self.push_str(s);
        }
    }

    #[inline]
    fn push_str(&mut self, s: &str) {
        String::push_str(self, s);
    }
}

/// Stack-buffered `Sha256` sink: avoids heap allocation when hashing canonical JSON or shown text.
pub(crate) struct Sha256Sink {
    hasher: Sha256,
    buf: [u8; 1024],
    len: usize,
}

impl Sha256Sink {
    #[inline]
    pub(crate) fn new() -> Self {
        Self { hasher: Sha256::new(), buf: [0u8; 1024], len: 0 }
    }

    #[inline]
    fn flush(&mut self) {
        if self.len > 0 {
            if let Some(filled) = self.buf.get(..self.len) {
                self.hasher.update(filled);
            }
            self.len = 0;
        }
    }

    #[inline]
    pub(crate) fn finish_hex(mut self) -> String {
        self.flush();
        let digest = self.hasher.finalize();
        hex_encode_lower(&digest)
    }
}

impl ByteSink for Sha256Sink {
    #[inline]
    fn push_byte(&mut self, b: u8) {
        if self.len == self.buf.len() {
            self.flush();
        }
        if let Some(slot) = self.buf.get_mut(self.len) {
            *slot = b;
            self.len += 1;
        }
    }

    #[inline]
    fn push_bytes(&mut self, bytes: &[u8]) {
        if bytes.len() <= self.buf.len() - self.len {
            let end = self.len + bytes.len();
            if let Some(dst) = self.buf.get_mut(self.len..end) {
                dst.copy_from_slice(bytes);
                self.len = end;
            }
        } else {
            self.flush();
            if bytes.len() < self.buf.len() {
                if let Some(dst) = self.buf.get_mut(..bytes.len()) {
                    dst.copy_from_slice(bytes);
                    self.len = bytes.len();
                }
            } else {
                self.hasher.update(bytes);
            }
        }
    }
}

#[inline]
const fn hex_lower_nibble(n: u8) -> u8 {
    if n < 10 { b'0' + n } else { b'a' + (n - 10) }
}

/// Encodes `bytes` as lowercase hex in a single allocation.
pub(crate) fn hex_encode_lower(bytes: &[u8]) -> String {
    let mut out = Vec::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(hex_lower_nibble(b >> 4));
        out.push(hex_lower_nibble(b & 0x0F));
    }
    String::from_utf8(out).unwrap_or_default()
}

/// Writes an unsigned decimal integer into `sink` using a stack buffer (no heap allocation).
#[inline]
pub(crate) fn write_u64<S: ByteSink>(mut n: u64, sink: &mut S) {
    let mut buf = [0u8; 20];
    let mut pos = buf.len();
    loop {
        pos -= 1;
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0' + (n % 10) as u8;
        }
        n /= 10;
        if n == 0 {
            break;
        }
    }
    if let Some(digits) = buf.get(pos..) {
        sink.push_bytes(digits);
    }
}

/// Writes a signed decimal integer into `sink` using a stack buffer (no heap allocation).
#[inline]
pub(crate) fn write_i64<S: ByteSink>(n: i64, sink: &mut S) {
    if n < 0 {
        sink.push_byte(b'-');
    }
    write_u64(n.unsigned_abs(), sink);
}

/// `value` as compact sorted-key JSON, slashes unescaped, an integral number without a fraction
/// (Foundation writes `2.0` as `2`). Keys sort by their UTF-8 bytes.
pub fn canonical(value: &Value) -> String {
    let mut out = String::with_capacity(128);
    write_value(value, &mut out);
    out
}

/// Compact sorted-key JSON of a slice of values as an array, without cloning `items`.
pub(crate) fn canonical_array(items: &[Value]) -> String {
    let mut out = String::with_capacity(64);
    write_array(items, &mut out);
    out
}

/// SHA-256 lowercase hex of `canonical(value)` computed directly without building the JSON string.
pub(crate) fn canonical_sha256(value: &Value) -> String {
    let mut sink = Sha256Sink::new();
    write_value(value, &mut sink);
    sink.finish_hex()
}

#[inline]
fn write_array<S: ByteSink>(items: &[Value], out: &mut S) {
    out.push_byte(b'[');
    for (index, item) in items.iter().enumerate() {
        if index > 0 {
            out.push_byte(b',');
        }
        write_value(item, out);
    }
    out.push_byte(b']');
}

fn write_value<S: ByteSink>(value: &Value, out: &mut S) {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(flag) => out.push_str(if *flag { "true" } else { "false" }),
        Value::Number(number) => write_number(number, out),
        Value::String(text) => write_string(text, out),
        Value::Array(items) => write_array(items, out),
        Value::Object(map) => {
            out.push_byte(b'{');
            if map.len() <= 1 || is_sorted_keys(map) {
                for (index, (key, val)) in map.iter().enumerate() {
                    if index > 0 {
                        out.push_byte(b',');
                    }
                    write_string(key, out);
                    out.push_byte(b':');
                    write_value(val, out);
                }
            } else {
                let mut entries: Vec<(&str, &Value)> =
                    map.iter().map(|(k, v)| (k.as_str(), v)).collect();
                entries.sort_unstable_by(|a, b| a.0.cmp(b.0));
                for (index, (key, val)) in entries.into_iter().enumerate() {
                    if index > 0 {
                        out.push_byte(b',');
                    }
                    write_string(key, out);
                    out.push_byte(b':');
                    write_value(val, out);
                }
            }
            out.push_byte(b'}');
        }
    }
}

#[inline]
fn is_sorted_keys(map: &Map<String, Value>) -> bool {
    let mut prev: Option<&str> = None;
    for key in map.keys() {
        if let Some(p) = prev
            && p > key.as_str()
        {
            return false;
        }
        prev = Some(key.as_str());
    }
    true
}

#[inline]
fn write_number<S: ByteSink>(number: &serde_json::Number, out: &mut S) {
    if let Some(i) = number.as_i64() {
        write_i64(i, out);
        return;
    }
    if let Some(u) = number.as_u64() {
        write_u64(u, out);
        return;
    }
    if let Some(float) = number.as_f64()
        && float.is_finite()
        && float.fract() == 0.0
        && float.abs() < 1e15
    {
        write_i64(float as i64, out);
        return;
    }
    out.push_str(&number.to_string());
}

#[inline]
fn needs_json_escape_word(w: u64) -> bool {
    let ctrl = w.wrapping_sub(CTRL_BOUND) & !w;
    let q = w ^ QUOTE_MASK;
    let quote = q.wrapping_sub(LO_BYTES) & !q;
    let s = w ^ SLASH_MASK;
    let slash = s.wrapping_sub(LO_BYTES) & !s;
    ((ctrl | quote | slash) & HIGH_BITS) != 0
}

#[inline]
fn write_escaped_byte<S: ByteSink>(b: u8, out: &mut S) {
    match b {
        b'"' => out.push_bytes(br#"\""#),
        b'\\' => out.push_bytes(br"\\"),
        0x08 => out.push_bytes(br"\b"),
        0x0C => out.push_bytes(br"\f"),
        b'\n' => out.push_bytes(br"\n"),
        b'\r' => out.push_bytes(br"\r"),
        b'\t' => out.push_bytes(br"\t"),
        c => {
            let esc =
                [b'\\', b'u', b'0', b'0', hex_lower_nibble(c >> 4), hex_lower_nibble(c & 0x0F)];
            out.push_bytes(&esc);
        }
    }
}

/// Escapes `text` identically to `serde_json::Value::String(text).to_string()` using an 8-byte
/// SWAR fast scan for clean runs (`>= 0x20`, not `"`, not `\`, leaving `/` unescaped).
fn write_string<S: ByteSink>(text: &str, out: &mut S) {
    out.push_byte(b'"');
    let bytes = text.as_bytes();
    let mut copied = 0usize;
    let mut pos = 0usize;
    let (chunks, _) = bytes.as_chunks::<8>();
    for chunk in chunks {
        let w = u64::from_ne_bytes(*chunk);
        if needs_json_escape_word(w) {
            for (offset, &b) in chunk.iter().enumerate() {
                if b < 0x20 || b == b'"' || b == b'\\' {
                    let at = pos + offset;
                    if let Some(clean) = bytes.get(copied..at) {
                        out.push_bytes(clean);
                    }
                    write_escaped_byte(b, out);
                    copied = at + 1;
                }
            }
        }
        pos += 8;
    }
    if let Some(tail) = bytes.get(pos..) {
        for (offset, &b) in tail.iter().enumerate() {
            if b < 0x20 || b == b'"' || b == b'\\' {
                let at = pos + offset;
                if let Some(clean) = bytes.get(copied..at) {
                    out.push_bytes(clean);
                }
                write_escaped_byte(b, out);
                copied = at + 1;
            }
        }
    }
    if let Some(rest) = bytes.get(copied..) {
        out.push_bytes(rest);
    }
    out.push_byte(b'"');
}

/// The lowercase hex SHA-256 of `bytes`.
pub fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    hex_encode_lower(&digest)
}

/// `value[key]` when it is a string.
pub fn str_at<'a>(value: &'a Value, key: &str) -> Option<&'a str> {
    value.get(key).and_then(Value::as_str)
}

/// `value[key]` when it is an object.
pub fn obj_at<'a>(value: &'a Value, key: &str) -> Option<&'a Map<String, Value>> {
    value.get(key).and_then(Value::as_object)
}

/// `value[key]` when it is an array.
pub fn arr_at<'a>(value: &'a Value, key: &str) -> Option<&'a Vec<Value>> {
    value.get(key).and_then(Value::as_array)
}

/// Whether `value[key]` is the JSON boolean `true` (a `1` is not).
pub fn is_true(value: &Value, key: &str) -> bool {
    value.get(key) == Some(&Value::Bool(true))
}

/// An empty object, for a missing request.
pub fn empty() -> Value {
    Value::Object(Map::new())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn reference_canonical(value: &Value) -> String {
        let mut out = String::new();
        reference_write(value, &mut out);
        out
    }

    fn reference_write(value: &Value, out: &mut String) {
        match value {
            Value::Null => out.push_str("null"),
            Value::Bool(flag) => out.push_str(if *flag { "true" } else { "false" }),
            Value::Number(number) => {
                if number.is_i64() || number.is_u64() {
                    out.push_str(&number.to_string());
                } else {
                    match number.as_f64() {
                        Some(f) if f.is_finite() && f.fract() == 0.0 && f.abs() < 1e15 => {
                            out.push_str(&format!("{}", f as i64));
                        }
                        _ => out.push_str(&number.to_string()),
                    }
                }
            }
            Value::String(text) => out.push_str(&Value::String(text.to_owned()).to_string()),
            Value::Array(items) => {
                out.push('[');
                for (index, item) in items.iter().enumerate() {
                    if index > 0 {
                        out.push(',');
                    }
                    reference_write(item, out);
                }
                out.push(']');
            }
            Value::Object(map) => {
                let mut keys: Vec<&String> = map.keys().collect();
                keys.sort();
                out.push('{');
                for (index, key) in keys.into_iter().enumerate() {
                    if index > 0 {
                        out.push(',');
                    }
                    out.push_str(&Value::String(key.to_owned()).to_string());
                    out.push(':');
                    if let Some(val) = map.get(key) {
                        reference_write(val, out);
                    }
                }
                out.push('}');
            }
        }
    }

    #[test]
    fn canonical_and_streaming_sha256_match_reference_oracle() {
        let mut all_controls = String::new();
        for c in 0u8..0x20 {
            all_controls.push(char::from(c));
        }
        all_controls.push_str("\"\\/café日本語😀0123456789");
        let payload = json!({
            "z": [null, true, false, 0, -1, i64::MIN, i64::MAX, u64::MAX, 2.0, -42.0, 3.5, 1e20],
            "a": all_controls,
            "m": {"b": "path/to/file\t\"quoted\"\\end\n", "a": "plain ascii 16 bytes!"},
            "long": "x".repeat(2500),
        });
        let got = canonical(&payload);
        let expected = reference_canonical(&payload);
        assert_eq!(got, expected);
        assert_eq!(canonical_sha256(&payload), sha256_hex(expected.as_bytes()));
    }
}
