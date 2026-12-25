//! Zero-allocation compact JSON byte counting.
//!
//! Counts the exact byte length that `serde_json::to_vec` / `serde_json::to_string`
//! emits for a value without allocating or copying a temporary buffer.

use serde::Serialize;
use serde_json::{Map, Value};
use std::io;

struct ByteCounter(usize);

impl io::Write for ByteCounter {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.0 = self.0.saturating_add(buf.len());
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Exact compact JSON byte length of any `Serialize` value, without allocating a buffer.
pub fn serialized_bytes<T: Serialize + ?Sized>(value: &T) -> serde_json::Result<usize> {
    let mut counter = ByteCounter(0);
    serde_json::to_writer(&mut counter, value)?;
    Ok(counter.0)
}

/// Exact compact JSON byte length of a [`serde_json::Value`], without allocating a buffer.
pub fn json_bytes(value: &Value) -> usize {
    match value {
        Value::Null => 4,
        Value::Bool(true) => 4,
        Value::Bool(false) => 5,
        Value::Number(number) => serialized_bytes(number).unwrap_or(0),
        Value::String(text) => string_bytes(text),
        Value::Array(items) => {
            let inner = items.iter().fold(0usize, |sum, item| sum.saturating_add(json_bytes(item)));
            items.len().saturating_sub(1).saturating_add(2).saturating_add(inner)
        }
        Value::Object(map) => object_bytes(map),
    }
}

/// Exact compact JSON byte length of a [`serde_json::Map`], without allocating a buffer.
pub fn object_bytes(map: &Map<String, Value>) -> usize {
    let inner = map.iter().fold(0usize, |sum, (key, value)| {
        sum.saturating_add(string_bytes(key)).saturating_add(1).saturating_add(json_bytes(value))
    });
    map.len().saturating_sub(1).saturating_add(2).saturating_add(inner)
}

/// Exact compact JSON byte length of a JSON string (including quotes and escapes).
pub fn string_bytes(text: &str) -> usize {
    let extra = text.as_bytes().iter().fold(0usize, |sum, &byte| {
        sum.saturating_add(match byte {
            b'"' | b'\\' | 0x08 | 0x0c | b'\n' | b'\r' | b'\t' => 1,
            0..=0x1f => 5,
            _ => 0,
        })
    });
    text.len().saturating_add(2).saturating_add(extra)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn counted_bytes_match_serde_json_compact_output() {
        let text = "quote \" backslash \\ newline \n tab \t cr \r bell \u{7} nul \u{0} del \u{7f} \
            esc \u{1b} form \u{c} back \u{8} snowman \u{2603} emoji \u{1F600} </script>";
        let sample = json!({
            "null": null,
            "t": true,
            "f": false,
            "i": -9007199254740993i64,
            "u": 18446744073709551615u64,
            "fl": 2.5e-7,
            "s": text,
            "empty_obj": {},
            "empty_arr": [],
            "nested": [[1, 0, -1], {"k\u{1}ey": "v"}],
        });
        for value in [
            json!(null),
            json!(true),
            json!(false),
            json!(0),
            json!(""),
            json!([]),
            json!({}),
            sample,
        ] {
            let expected = serde_json::to_vec(&value).map_or(0, |b| b.len());
            assert_eq!(json_bytes(&value), expected, "{value}");
            assert_eq!(serialized_bytes(&value).ok(), Some(expected), "{value}");
            if let Value::Object(map) = &value {
                assert_eq!(object_bytes(map), expected, "{value}");
            }
        }
        assert_eq!(string_bytes(text), serde_json::to_string(text).map_or(0, |s| s.len()));
    }
}
