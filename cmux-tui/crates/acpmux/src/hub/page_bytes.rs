//! What a record adds to a page's JSON, counted without writing it (`paging.rs`).

use crate::store::EventRecord;
use serde_json::Value;

pub(super) struct ByteCounter(pub(super) usize);

impl std::io::Write for ByteCounter {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0 = self.0.saturating_add(buf.len());
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Borrowed serialization layout matching [`EventRecord`] with `msg: null`, avoiding cloning
/// `dir` and `kind` while counting envelope bytes.
#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
struct RecordEnvelope<'a> {
    seq: u64,
    at: u64,
    dir: &'a str,
    kind: &'a str,
    msg: (),
    #[serde(skip_serializing_if = "Option::is_none")]
    host_seq: Option<u64>,
}

/// About what a record adds to a page's JSON: the record as written, escapes and all, plus the
/// `sessionId` the page adds. Its envelope goes through a zero-allocation counting writer, its
/// `msg` through [`json_bytes`]: written out only to be counted, a page's records were most of
/// its read after the log's own parse (2026-12-18: a long Codex chat read back whole, 578 of
/// 3,206 samples in this count's escaping).
pub(super) fn record_bytes(rec: &EventRecord) -> usize {
    let envelope = RecordEnvelope {
        seq: rec.seq,
        at: rec.at,
        dir: &rec.dir,
        kind: &rec.kind,
        msg: (),
        host_seq: rec.host_seq,
    };
    let len = serialized_bytes(&envelope).unwrap_or(0);
    // `null` stands where the `msg` goes.
    len.saturating_sub(4).saturating_add(json_bytes(&rec.msg)).saturating_add(120)
}

/// The bytes of `value` as compact JSON, counted without allocating a serialized buffer.
pub(crate) fn serialized_bytes<T: serde::Serialize + ?Sized>(
    value: &T,
) -> serde_json::Result<usize> {
    let mut counter = ByteCounter(0);
    serde_json::to_writer(&mut counter, value)?;
    Ok(counter.0)
}

/// The bytes of `value` as `serde_json` writes it compactly, counted without writing it.
pub(crate) fn json_bytes(value: &Value) -> usize {
    match value {
        Value::Null => 4,
        Value::Bool(true) => 4,
        Value::Bool(false) => 5,
        Value::Number(n) => {
            let mut counter = ByteCounter(0);
            if serde_json::to_writer(&mut counter, n).is_ok() { counter.0 } else { 0 }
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

/// A JSON string's bytes as `serde_json` escapes it: `"` and `\` and the short control escapes
/// (`\b \f \n \r \t`) take two bytes, every other control byte six (`\u00XX`), the rest one.
pub(crate) fn string_bytes(s: &str) -> usize {
    let extra = s.as_bytes().iter().fold(0usize, |sum, &b| {
        sum.saturating_add(match b {
            b'"' | b'\\' | 0x08 | 0x0c | b'\n' | b'\r' | b'\t' => 1,
            0..=0x1f => 5,
            _ => 0,
        })
    });
    s.len().saturating_add(2).saturating_add(extra)
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::*;
    use serde_json::json;

    /// A record's counted bytes are the bytes `serde_json` writes for it (plus the page's 120 for its
    /// `sessionId`), escapes, numbers and non-ASCII text included: a page bounds its replies by them.
    #[test]
    fn a_records_counted_bytes_are_the_bytes_it_is_written_as() {
        let text = "quote \" backslash \\ newline \n tab \t cr \r bell \u{7} nul \u{0} del \u{7f} \
            esc \u{1b} form \u{c} back \u{8} snowman \u{2603} emoji \u{1F600} </script>";
        let msg = json!({"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": "c", "update": {"sessionUpdate": "tool_call_update", "toolCallId": "t\n1",
                "content": [{"type": "content", "content": {"type": "text", "text": text}}],
                "rawOutput": {"exit_code": -1, "ratio": 0.125, "big": 18446744073709551615u64,
                    "neg": -9007199254740993i64, "ok": true, "no": false, "none": null,
                    "empty": {}, "list": [], "nested": [[1, 2.5e-7], {"k\u{1}ey": "v"}]}}}});
        for host_seq in [None, Some(7)] {
            let rec = EventRecord {
                seq: 123_456,
                at: 1_797_566_388_833,
                dir: "in".into(),
                kind: "tool_call_update".into(),
                msg: msg.clone(),
                host_seq,
            };
            assert_eq!(record_bytes(&rec), serde_json::to_string(&rec).unwrap().len() + 120);
        }
        for value in [json!(null), json!(""), json!([]), json!({}), json!(text), msg.clone()] {
            let expected = serde_json::to_string(&value).map_or(0, |s| s.len());
            assert_eq!(json_bytes(&value), expected, "{value}");
            assert_eq!(serialized_bytes(&value).ok(), Some(expected), "{value}");
        }
        assert_eq!(string_bytes(text), serde_json::to_string(text).map_or(0, |s| s.len()));
    }
}
