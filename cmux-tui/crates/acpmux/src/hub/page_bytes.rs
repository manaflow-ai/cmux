//! What a record adds to a page's JSON, counted without writing it (`paging.rs`).

use crate::store::EventRecord;
use acpmux_rpc::json_bytes::u64_decimal_len;
pub(crate) use acpmux_rpc::json_bytes::{ByteCounter, json_bytes, serialized_bytes, string_bytes};

/// Fixed literal bytes of `{"seq":,"at":,"dir":,"kind":,"msg":}` (without values).
const ENVELOPE_FIXED_BYTES: usize = 36;
/// Fixed literal bytes of `,"hostSeq":` when `host_seq` is `Some(_)`.
const HOST_SEQ_KEY_BYTES: usize = 11;

/// About what a record adds to a page's JSON: the record as written, escapes and all, plus the
/// `sessionId` the page adds. Computes the envelope length directly in O(1) arithmetic and its
/// `msg` through [`json_bytes`]: written out only to be counted, a page's records were most of
/// its read after the log's own parse (2026-12-18: a long Codex chat read back whole, 578 of
/// 3,206 samples in this count's escaping).
pub(super) fn record_bytes(rec: &EventRecord) -> usize {
    let host_seq_bytes =
        rec.host_seq.map_or(0, |h| HOST_SEQ_KEY_BYTES.saturating_add(u64_decimal_len(h)));
    ENVELOPE_FIXED_BYTES
        .saturating_add(u64_decimal_len(rec.seq))
        .saturating_add(u64_decimal_len(rec.at))
        .saturating_add(string_bytes(&rec.dir))
        .saturating_add(string_bytes(&rec.kind))
        .saturating_add(json_bytes(&rec.msg))
        .saturating_add(host_seq_bytes)
        .saturating_add(120)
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
