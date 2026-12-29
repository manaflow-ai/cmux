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
use std::fmt::Write;

const HEX: [u8; 16] = *b"0123456789abcdef";

/// Exact truncation of a finite `f64` toward zero into `i64` without `as`
/// truncation casts. Returns `None` for NaN, infinities, or out-of-range values.
pub(crate) fn f64_trunc_to_i64(f: f64) -> Option<i64> {
    if !f.is_finite() {
        return None;
    }
    let bits = f.to_bits();
    let neg = (bits >> 63) != 0;
    let exp_bits = (bits >> 52) & 0x7ff;
    if exp_bits < 1023 {
        return Some(0);
    }
    let exp = exp_bits.checked_sub(1023)?;
    let mantissa = bits & 0x000f_ffff_ffff_ffff;
    if exp == 63 {
        return (neg && mantissa == 0).then_some(i64::MIN);
    }
    if exp > 63 {
        return None;
    }
    let sig = mantissa | 0x0010_0000_0000_0000;
    let mag: u64 = if exp >= 52 {
        let shift = u32::try_from(exp.checked_sub(52)?).ok()?;
        sig.checked_shl(shift)?
    } else {
        sig >> 52u64.checked_sub(exp)?
    };
    let val = i64::try_from(mag).ok()?;
    if neg { val.checked_neg() } else { Some(val) }
}

trait JsonSink {
    fn push_str(&mut self, s: &str);
    fn push_byte(&mut self, b: u8);
}

impl JsonSink for String {
    #[inline]
    fn push_str(&mut self, s: &str) {
        String::push_str(self, s);
    }

    #[inline]
    fn push_byte(&mut self, b: u8) {
        // Callers only push ASCII bytes through `push_byte`.
        self.push(char::from(b));
    }
}

impl JsonSink for Sha256 {
    #[inline]
    fn push_str(&mut self, s: &str) {
        self.update(s.as_bytes());
    }

    #[inline]
    fn push_byte(&mut self, b: u8) {
        self.update([b]);
    }
}

/// Small stack buffer for formatting numbers directly into a [`JsonSink`]
/// without heap allocations.
struct StackText {
    buf: [u8; 48],
    len: usize,
}

impl StackText {
    fn new() -> Self {
        Self { buf: [0; 48], len: 0 }
    }

    fn as_str(&self) -> &str {
        self.buf
            .get(..self.len)
            .and_then(|bytes| std::str::from_utf8(bytes).ok())
            .unwrap_or_default()
    }
}

impl Write for StackText {
    fn write_str(&mut self, s: &str) -> std::fmt::Result {
        let bytes = s.as_bytes();
        let end = self.len.checked_add(bytes.len()).ok_or(std::fmt::Error)?;
        let dst = self.buf.get_mut(self.len..end).ok_or(std::fmt::Error)?;
        dst.copy_from_slice(bytes);
        self.len = end;
        Ok(())
    }
}

/// The canonical JSON of `value`, or None (a number with no canonical form).
pub fn canonical_json(value: &Value) -> Option<String> {
    let mut out = String::new();
    write_json(value, &mut out).then_some(out)
}

/// The lower-case hex sha256 of [`canonical_json`], streamed directly into
/// `Sha256` without allocating the intermediate JSON text.
pub fn canonical_digest(value: &Value) -> Option<String> {
    let mut hasher = Sha256::new();
    if !write_json(value, &mut hasher) {
        return None;
    }
    let digest = hasher.finalize();
    let mut hex = String::with_capacity(64);
    for byte in digest {
        if let Some(&hi) = HEX.get(usize::from(byte >> 4)) {
            hex.push(char::from(hi));
        }
        if let Some(&lo) = HEX.get(usize::from(byte & 0x0f)) {
            hex.push(char::from(lo));
        }
    }
    Some(hex)
}

fn write_json(value: &Value, out: &mut impl JsonSink) -> bool {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        Value::Number(n) => {
            let mut text = StackText::new();
            if n.is_f64() {
                // Swift: an integral Double below 1e15 is written as Int64.
                let Some(f) = n.as_f64().filter(|f| f.fract() == 0.0 && f.abs() < 1e15) else {
                    return false;
                };
                let Some(int) = f64_trunc_to_i64(f) else {
                    return false;
                };
                let _ = write!(text, "{int}");
            } else {
                let _ = write!(text, "{n}");
            }
            out.push_str(text.as_str());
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
            let already_sorted =
                object.keys().zip(object.keys().skip(1)).all(|(a, b)| a.as_bytes() <= b.as_bytes());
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

fn write_string(s: &str, out: &mut impl JsonSink) {
    out.push_byte(b'"');
    let bytes = s.as_bytes();
    let mut start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        if b >= 0x20 && b != b'"' && b != b'\\' {
            continue;
        }
        if let Some(chunk) = s.get(start..i).filter(|c| !c.is_empty()) {
            out.push_str(chunk);
        }
        match b {
            b'"' => out.push_str("\\\""),
            b'\\' => out.push_str("\\\\"),
            0x08 => out.push_str("\\b"),
            0x0c => out.push_str("\\f"),
            b'\n' => out.push_str("\\n"),
            b'\r' => out.push_str("\\r"),
            b'\t' => out.push_str("\\t"),
            ctrl => {
                let hi = HEX.get(usize::from(ctrl >> 4)).copied().unwrap_or(b'0');
                let lo = HEX.get(usize::from(ctrl & 0x0f)).copied().unwrap_or(b'0');
                let escaped = [b'\\', b'u', b'0', b'0', hi, lo];
                if let Ok(text) = std::str::from_utf8(&escaped) {
                    out.push_str(text);
                }
            }
        }
        start = i.saturating_add(1);
    }
    if let Some(tail) = s.get(start..).filter(|c| !c.is_empty()) {
        out.push_str(tail);
    }
    out.push_byte(b'"');
}

#[cfg(test)]
mod tests {
    use super::{canonical_digest, canonical_json, f64_trunc_to_i64};
    use serde_json::json;
    use sha2::{Digest, Sha256};

    #[test]
    fn f64_trunc_to_i64_matches_exact_boundaries() {
        assert_eq!(f64_trunc_to_i64(0.0), Some(0));
        assert_eq!(f64_trunc_to_i64(-0.0), Some(0));
        assert_eq!(f64_trunc_to_i64(0.999), Some(0));
        assert_eq!(f64_trunc_to_i64(-0.999), Some(0));
        assert_eq!(f64_trunc_to_i64(1.9), Some(1));
        assert_eq!(f64_trunc_to_i64(-1.9), Some(-1));
        assert_eq!(f64_trunc_to_i64(65_535.0), Some(65_535));
        assert_eq!(f64_trunc_to_i64(1_000_000.0), Some(1_000_000));
        assert_eq!(f64_trunc_to_i64(999_999_999_999_999.0), Some(999_999_999_999_999));
        assert_eq!(f64_trunc_to_i64(-999_999_999_999_999.0), Some(-999_999_999_999_999));
        assert_eq!(f64_trunc_to_i64(i64::MIN as f64), Some(i64::MIN));
        assert_eq!(f64_trunc_to_i64(f64::NAN), None);
        assert_eq!(f64_trunc_to_i64(f64::INFINITY), None);
        assert_eq!(f64_trunc_to_i64(1e30), None);
    }

    #[test]
    fn streaming_digest_matches_canonical_json_sha256() {
        let value = json!({
            "z": "hello \"world\" \\ \u{0001}\u{0008}\u{000c}\n\r\t café 😀",
            "a": [-0.0, 0.0, 42.0, -999_999_999_999_999.0, true, false, null],
            "m": {"b": 2, "a": 1}
        });
        let text = canonical_json(&value).expect("canonical json");
        assert!(text.contains(r#""a":[0,0,42,-999999999999999,true,false,null]"#));
        assert!(text.contains(r#"\u0001\b\f\n\r\t café 😀"#));
        let expected: String =
            Sha256::digest(text.as_bytes()).iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(canonical_digest(&value).as_deref(), Some(expected.as_str()));
        assert_eq!(canonical_json(&json!({"x": 1.5})), None);
        assert_eq!(canonical_digest(&json!({"x": 1e15})), None);
    }
}
