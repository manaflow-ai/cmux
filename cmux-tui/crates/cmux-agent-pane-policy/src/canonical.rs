//! The canonical JSON bytes and digest a gesture ticket binds a question's
//! answers and annotations by (CmuxNextAgentPane `AcpmuxSecretKey
//! .canonicalJSON`, `canonicalDigest`; acpmux `hub/approvers.rs`
//! `canonical_json` writes the same bytes): object keys in UTF-8 byte order,
//! no whitespace, and only `"`, `\` and control characters escaped (`\b \f
//! \n \r \t`, else `\u00xx`). A float that is not integral, or not below
//! 1e15 in size, has no canonical form (Swift returns nil), so the value has
//! no digest.

use serde_json::Value;
use sha2::{Digest, Sha256};
use std::fmt::Write as _;

const HEX_LOWER: [u8; 16] = *b"0123456789abcdef";

#[inline]
fn hex_nibble(nibble: u8) -> u8 {
    HEX_LOWER.get(usize::from(nibble & 0x0f)).copied().unwrap_or(b'0')
}

/// Branchless lower-case hex encoding of a 32-byte SHA-256 digest.
#[inline]
fn hex_lower_32(digest: &[u8; 32]) -> String {
    let mut out = [0u8; 64];
    for (dst, &byte) in out.chunks_exact_mut(2).zip(digest.iter()) {
        if let [hi, lo] = dst {
            *hi = hex_nibble(byte >> 4);
            *lo = hex_nibble(byte);
        }
    }
    String::from_utf8(out.to_vec()).unwrap_or_default()
}

trait ByteSink {
    fn push_byte(&mut self, b: u8);
    fn push_bytes(&mut self, bytes: &[u8]);
    fn push_str(&mut self, s: &str) {
        self.push_bytes(s.as_bytes());
    }
    fn push_i64(&mut self, n: i64);
    fn push_number(&mut self, n: &serde_json::Number);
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
        self.push_str(s);
    }
    #[inline]
    fn push_i64(&mut self, n: i64) {
        let _ = write!(self, "{n}");
    }
    #[inline]
    fn push_number(&mut self, n: &serde_json::Number) {
        let _ = write!(self, "{n}");
    }
}

struct StackSha256 {
    hasher: Sha256,
    buf: [u8; 512],
    len: usize,
}

impl StackSha256 {
    #[inline]
    fn new() -> Self {
        Self { hasher: Sha256::new(), buf: [0u8; 512], len: 0 }
    }

    #[inline]
    fn flush(&mut self) {
        if self.len > 0 {
            if let Some(slice) = self.buf.get(..self.len) {
                self.hasher.update(slice);
            }
            self.len = 0;
        }
    }

    #[inline]
    fn finalize(mut self) -> [u8; 32] {
        self.flush();
        self.hasher.finalize().into()
    }
}

impl std::fmt::Write for StackSha256 {
    #[inline]
    fn write_str(&mut self, s: &str) -> std::fmt::Result {
        self.push_bytes(s.as_bytes());
        Ok(())
    }
}

impl ByteSink for StackSha256 {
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
            if let Some(dst) = self.buf.get_mut(self.len..self.len + bytes.len()) {
                dst.copy_from_slice(bytes);
                self.len += bytes.len();
            }
        } else {
            self.flush();
            if bytes.len() >= self.buf.len() {
                self.hasher.update(bytes);
            } else if let Some(dst) = self.buf.get_mut(..bytes.len()) {
                dst.copy_from_slice(bytes);
                self.len = bytes.len();
            }
        }
    }

    #[inline]
    fn push_i64(&mut self, n: i64) {
        let _ = write!(self, "{n}");
    }

    #[inline]
    fn push_number(&mut self, n: &serde_json::Number) {
        let _ = write!(self, "{n}");
    }
}

/// The canonical JSON of `value`, or None (a number with no canonical form).
pub fn canonical_json(value: &Value) -> Option<String> {
    let mut out = String::with_capacity(64);
    write_json(value, &mut out).then_some(out)
}

/// The lower-case hex sha256 of [`canonical_json`].
pub fn canonical_digest(value: &Value) -> Option<String> {
    let mut hasher = StackSha256::new();
    if !write_json(value, &mut hasher) {
        return None;
    }
    let digest = hasher.finalize();
    Some(hex_lower_32(&digest))
}

fn write_json<S: ByteSink>(value: &Value, out: &mut S) -> bool {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        Value::Number(n) => {
            if n.is_f64() {
                // Swift: an integral Double below 1e15 is written as Int64.
                let Some(f) = n.as_f64().filter(|f| f.fract() == 0.0 && f.abs() < 1e15) else {
                    return false;
                };
                out.push_i64(f as i64);
            } else {
                out.push_number(n);
            }
        }
        Value::String(s) => write_string(s, out),
        Value::Array(items) => {
            out.push_byte(b'[');
            for (i, item) in items.iter().enumerate() {
                if i > 0 {
                    out.push_byte(b',');
                }
                if !write_json(item, out) {
                    return false;
                }
            }
            out.push_byte(b']');
        }
        Value::Object(object) => {
            out.push_byte(b'{');
            let already_sorted = {
                let mut prev: Option<&[u8]> = None;
                let mut sorted = true;
                for k in object.keys() {
                    let kb = k.as_bytes();
                    if let Some(p) = prev
                        && p > kb
                    {
                        sorted = false;
                        break;
                    }
                    prev = Some(kb);
                }
                sorted
            };
            if already_sorted {
                for (i, (key, item)) in object.iter().enumerate() {
                    if i > 0 {
                        out.push_byte(b',');
                    }
                    write_string(key, out);
                    out.push_byte(b':');
                    if !write_json(item, out) {
                        return false;
                    }
                }
            } else {
                let mut entries: Vec<(&String, &Value)> = object.iter().collect();
                entries.sort_by(|(a, _), (b, _)| a.as_bytes().cmp(b.as_bytes()));
                for (i, (key, item)) in entries.into_iter().enumerate() {
                    if i > 0 {
                        out.push_byte(b',');
                    }
                    write_string(key, out);
                    out.push_byte(b':');
                    if !write_json(item, out) {
                        return false;
                    }
                }
            }
            out.push_byte(b'}');
        }
    }
    true
}

fn write_string<S: ByteSink>(s: &str, out: &mut S) {
    out.push_byte(b'"');
    let bytes = s.as_bytes();
    let mut start = 0usize;
    for (idx, &b) in bytes.iter().enumerate() {
        if b >= 0x20 && b != b'"' && b != b'\\' {
            continue;
        }
        if start < idx
            && let Some(clean) = bytes.get(start..idx)
        {
            out.push_bytes(clean);
        }
        match b {
            b'"' => out.push_bytes(b"\\\""),
            b'\\' => out.push_bytes(b"\\\\"),
            0x08 => out.push_bytes(b"\\b"),
            0x0c => out.push_bytes(b"\\f"),
            b'\n' => out.push_bytes(b"\\n"),
            b'\r' => out.push_bytes(b"\\r"),
            b'\t' => out.push_bytes(b"\\t"),
            ctrl => {
                let esc = [b'\\', b'u', b'0', b'0', hex_nibble(ctrl >> 4), hex_nibble(ctrl)];
                out.push_bytes(&esc);
            }
        }
        start = idx + 1;
    }
    if start < bytes.len()
        && let Some(tail) = bytes.get(start..)
    {
        out.push_bytes(tail);
    }
    out.push_byte(b'"');
}
