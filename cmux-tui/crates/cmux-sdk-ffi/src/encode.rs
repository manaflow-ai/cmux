//! Zero-DOM streaming JSON encoders for the C ABI reply envelopes.
//!
//! Writes every reply directly into a single `Vec<u8>` (or static slice copy for
//! fixed envelopes like `{"timed_out":true}`) instead of building intermediate
//! `serde_json::Value` / `Map` trees or deep-cloning daemon payloads.

use std::fmt::{self, Write as _};
use std::io::Write as _;

use cmux::{Cursor, Error, ResourceStream, StreamEndReason};
use serde_json::Value;

use crate::CmuxSdkBytes;

const TIMED_OUT_JSON: &[u8] = br#"{"timed_out":true}"#;
const CLOSED_END_JSON: &[u8] = br#"{"end":{"reason":"closed"}}"#;

pub(crate) fn ok_envelope_bytes(result: &Value) -> CmuxSdkBytes {
    let mut buf = Vec::with_capacity(64);
    buf.extend_from_slice(br#"{"ok":true,"result":"#);
    let _ = serde_json::to_writer(&mut buf, result);
    buf.push(b'}');
    bytes_from_vec(buf)
}

pub(crate) fn command_error_bytes(code: &str, message: &str, reply: &Value) -> CmuxSdkBytes {
    let mut buf = Vec::with_capacity(128);
    buf.extend_from_slice(br#"{"ok":false,"error":{"code":"#);
    write_json_str(&mut buf, code);
    buf.extend_from_slice(br#","message":"#);
    write_json_str(&mut buf, message);
    buf.extend_from_slice(br#","details":"#);
    let _ = serde_json::to_writer(&mut buf, reply);
    buf.extend_from_slice(b"}}");
    bytes_from_vec(buf)
}

pub(crate) fn rule_error_bytes(op: &str, code: &str) -> CmuxSdkBytes {
    let mut buf = Vec::with_capacity(96);
    buf.extend_from_slice(br#"{"ok":false,"error":{"code":"#);
    write_json_str(&mut buf, code);
    buf.extend_from_slice(br#","message":"#);
    write_json_display(
        &mut buf,
        format_args!("conversation rule {op} refused its request: {code}"),
    );
    buf.extend_from_slice(b"}}");
    bytes_from_vec(buf)
}

pub(crate) fn error_envelope_bytes(error: &Error) -> CmuxSdkBytes {
    let mut buf = Vec::with_capacity(128);
    buf.extend_from_slice(br#"{"ok":false,"error":"#);
    write_error_body(&mut buf, error);
    buf.push(b'}');
    bytes_from_vec(buf)
}

pub(crate) fn stream_item_bytes(
    sequence: u64,
    cursor: Option<&Cursor>,
    value: &Value,
) -> CmuxSdkBytes {
    let mut buf = Vec::with_capacity(128);
    buf.extend_from_slice(br#"{"item":{"sequence":"#);
    write_u64(&mut buf, sequence);
    buf.extend_from_slice(br#","cursor":"#);
    match cursor {
        Some(cursor) => write_cursor(&mut buf, cursor),
        None => buf.extend_from_slice(b"null"),
    }
    buf.extend_from_slice(br#","value":"#);
    let _ = serde_json::to_writer(&mut buf, value);
    buf.extend_from_slice(b"}}");
    bytes_from_vec(buf)
}

pub(crate) fn stream_end_bytes(stream: &ResourceStream) -> CmuxSdkBytes {
    let Some(end) = stream.end() else {
        return bytes_from_slice(CLOSED_END_JSON);
    };
    let reason = match end.reason {
        StreamEndReason::Completed => "completed",
        StreamEndReason::Canceled => "canceled",
        StreamEndReason::Closed => "closed",
        StreamEndReason::Gap => "gap",
        StreamEndReason::Error => "error",
    };
    let mut buf = Vec::with_capacity(128);
    buf.extend_from_slice(br#"{"end":{"reason":"#);
    write_json_str(&mut buf, reason);
    buf.extend_from_slice(br#","cursor":"#);
    match end.cursor.as_ref() {
        Some(cursor) => write_cursor(&mut buf, cursor),
        None => buf.extend_from_slice(b"null"),
    }
    buf.extend_from_slice(br#","recovery":"#);
    let _ = serde_json::to_writer(&mut buf, &end.recovery);
    buf.extend_from_slice(br#","error":"#);
    match end.error.as_ref() {
        Some(error) => {
            buf.extend_from_slice(br#"{"code":"#);
            write_json_str(&mut buf, &error.code);
            buf.extend_from_slice(br#","message":"#);
            write_json_str(&mut buf, &error.message);
            buf.extend_from_slice(br#","details":"#);
            let _ = serde_json::to_writer(&mut buf, &error.details);
            buf.extend_from_slice(br#","retryable":"#);
            write_bool(&mut buf, error.retryable);
            buf.push(b'}');
        }
        None => buf.extend_from_slice(b"null"),
    }
    buf.extend_from_slice(b"}}");
    bytes_from_vec(buf)
}

pub(crate) fn timed_out_bytes() -> CmuxSdkBytes {
    bytes_from_slice(TIMED_OUT_JSON)
}

/// Writes an SDK error's inner object:
/// `{"code", "message", "details"?, "retryable"?, "idempotency_key"?}`.
fn write_error_body(buf: &mut Vec<u8>, error: &Error) {
    buf.extend_from_slice(br#"{"code":"#);
    let code = match error {
        Error::Protocol { code, .. } => code.as_str(),
        Error::ConfirmationRequired { .. } => "confirmation.required",
        Error::StreamEnded { .. } => "stream.ended",
        Error::MutationTransport { .. } => "mutation.transport",
        Error::Timeout(_) => "timeout",
        Error::Cancelled(_) => "cancelled",
        Error::Closed => "closed",
        Error::Connection(_) | Error::ConnectionIo { .. } => "connection",
        Error::InvalidArgument(_) => "invalid_argument",
        other => other.error_code().unwrap_or("sdk"),
    };
    write_json_str(buf, code);
    buf.extend_from_slice(br#","message":"#);
    write_json_display(buf, format_args!("{error}"));
    match error {
        Error::Protocol { details, retryable, .. } => {
            buf.extend_from_slice(br#","details":"#);
            let _ = serde_json::to_writer(&mut *buf, details);
            buf.extend_from_slice(br#","retryable":"#);
            write_bool(buf, *retryable);
        }
        Error::ConfirmationRequired { details, .. } => {
            buf.extend_from_slice(br#","details":{"confirmation_token":"#);
            write_json_str(buf, &details.confirmation_token);
            buf.extend_from_slice(br#","revision":""#);
            write_u64(buf, details.revision);
            buf.extend_from_slice(br#"","closes_panes":["#);
            for (i, pane) in details.closes_panes.iter().enumerate() {
                if i > 0 {
                    buf.push(b',');
                }
                write_json_str(buf, pane.as_str());
            }
            buf.extend_from_slice(b"]}");
        }
        Error::StreamEnded { reason, recovery, error: cause } => {
            buf.extend_from_slice(br#","details":{"reason":"#);
            let _ = serde_json::to_writer(&mut *buf, reason);
            buf.extend_from_slice(br#","recovery":"#);
            let _ = serde_json::to_writer(&mut *buf, recovery);
            buf.extend_from_slice(br#","error":"#);
            match cause.as_deref() {
                Some(inner) => write_error_body(buf, inner),
                None => buf.extend_from_slice(b"null"),
            }
            buf.push(b'}');
        }
        Error::MutationTransport { idempotency_key, .. } => {
            buf.extend_from_slice(br#","idempotency_key":"#);
            let _ = serde_json::to_writer(&mut *buf, idempotency_key);
        }
        _ => {}
    }
    buf.push(b'}');
}

/// A cursor as the wire has it: the revision is a decimal string.
fn write_cursor(buf: &mut Vec<u8>, cursor: &Cursor) {
    buf.extend_from_slice(br#"{"generation":"#);
    write_json_str(buf, &cursor.generation);
    buf.extend_from_slice(br#","revision":""#);
    write_u64(buf, cursor.revision);
    buf.extend_from_slice(br#""}"#);
}

fn write_json_str(buf: &mut Vec<u8>, s: &str) {
    let _ = serde_json::to_writer(&mut *buf, s);
}

fn write_bool(buf: &mut Vec<u8>, value: bool) {
    buf.extend_from_slice(if value { b"true" } else { b"false" });
}

fn write_u64(buf: &mut Vec<u8>, value: u64) {
    let _ = write!(buf, "{value}");
}

struct JsonEscaper<'a>(&'a mut Vec<u8>);

impl fmt::Write for JsonEscaper<'_> {
    fn write_str(&mut self, s: &str) -> fmt::Result {
        write_json_escaped(self.0, s);
        Ok(())
    }
}

fn write_json_display(buf: &mut Vec<u8>, args: fmt::Arguments<'_>) {
    buf.push(b'"');
    let _ = JsonEscaper(buf).write_fmt(args);
    buf.push(b'"');
}

fn write_json_escaped(buf: &mut Vec<u8>, s: &str) {
    if !s.bytes().any(|b| b < 0x20 || b == b'"' || b == b'\\') {
        buf.extend_from_slice(s.as_bytes());
        return;
    }
    for c in s.chars() {
        match c {
            '"' => buf.extend_from_slice(br#"\""#),
            '\\' => buf.extend_from_slice(br#"\\"#),
            '\x08' => buf.extend_from_slice(br#"\b"#),
            '\x0c' => buf.extend_from_slice(br#"\f"#),
            '\n' => buf.extend_from_slice(br#"\n"#),
            '\r' => buf.extend_from_slice(br#"\r"#),
            '\t' => buf.extend_from_slice(br#"\t"#),
            c if u32::from(c) < 0x20 => {
                let _ = write!(buf, "\\u{:04x}", u32::from(c));
            }
            c => {
                let mut utf8 = [0u8; 4];
                buf.extend_from_slice(c.encode_utf8(&mut utf8).as_bytes());
            }
        }
    }
}

fn bytes_from_vec(buf: Vec<u8>) -> CmuxSdkBytes {
    let boxed = buf.into_boxed_slice();
    let len = boxed.len();
    CmuxSdkBytes { ptr: Box::into_raw(boxed).cast::<u8>(), len }
}

fn bytes_from_slice(slice: &[u8]) -> CmuxSdkBytes {
    let boxed: Box<[u8]> = slice.into();
    let len = boxed.len();
    CmuxSdkBytes { ptr: Box::into_raw(boxed).cast::<u8>(), len }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cmux_sdk_bytes_free;
    use serde_json::json;

    fn take(raw: CmuxSdkBytes) -> Value {
        assert!(!raw.ptr.is_null());
        // SAFETY: produced by encode helpers with exact len.
        let slice = unsafe { std::slice::from_raw_parts(raw.ptr, raw.len) }.to_vec();
        // SAFETY: owned buffer from encode helpers.
        unsafe { cmux_sdk_bytes_free(raw) };
        serde_json::from_slice(&slice).expect("valid JSON envelope")
    }

    #[test]
    fn ok_and_command_error_and_rule_error_envelopes_match_schema() {
        assert_eq!(
            take(ok_envelope_bytes(&json!({"a": 1}))),
            json!({"ok": true, "result": {"a": 1}})
        );
        assert_eq!(take(ok_envelope_bytes(&Value::Null)), json!({"ok": true, "result": null}));
        assert_eq!(take(timed_out_bytes()), json!({"timed_out": true}));

        let reply = json!({"ok": false, "error_code": "bad", "error": "nope", "reason": "quota"});
        assert_eq!(
            take(command_error_bytes("bad", "nope", &reply)),
            json!({"ok": false, "error": {"code": "bad", "message": "nope", "details": reply}})
        );

        assert_eq!(
            take(rule_error_bytes("upload\"chunk", "invalid\\code")),
            json!({
                "ok": false,
                "error": {
                    "code": "invalid\\code",
                    "message": "conversation rule upload\"chunk refused its request: invalid\\code"
                }
            })
        );
    }

    #[test]
    fn stream_item_and_nested_stream_ended_error_envelopes_match_schema() {
        let cursor = Cursor { generation: "gen_1".into(), revision: 9007199254740993 };
        assert_eq!(
            take(stream_item_bytes(7, Some(&cursor), &json!({"kind": "msg"}))),
            json!({
                "item": {
                    "sequence": 7,
                    "cursor": {"generation": "gen_1", "revision": "9007199254740993"},
                    "value": {"kind": "msg"}
                }
            })
        );
        assert_eq!(
            take(stream_item_bytes(0, None, &Value::Null)),
            json!({"item": {"sequence": 0, "cursor": null, "value": null}})
        );

        let cause = Error::Protocol {
            code: "conversation.gone".into(),
            message: "deleted \"now\"".into(),
            details: json!({"id": "c1"}),
            retryable: false,
        };
        let ended = Error::StreamEnded {
            reason: "error".into(),
            recovery: Some("snapshot".into()),
            error: Some(Box::new(cause)),
        };
        let parsed = take(error_envelope_bytes(&ended));
        assert_eq!(parsed["ok"], false);
        assert_eq!(parsed["error"]["code"], "stream.ended");
        assert_eq!(parsed["error"]["details"]["reason"], "error");
        assert_eq!(parsed["error"]["details"]["recovery"], "snapshot");
        assert_eq!(parsed["error"]["details"]["error"]["code"], "conversation.gone");
        assert_eq!(parsed["error"]["details"]["error"]["details"], json!({"id": "c1"}));
        assert_eq!(parsed["error"]["details"]["error"]["retryable"], false);
    }

    #[test]
    fn json_display_escaper_matches_serde_json_on_all_edge_cases() {
        let samples = [
            "",
            "plain ascii 123",
            "quote \" and backslash \\",
            "controls \x00\x08\x0c\n\r\t\x1f end",
            "utf8 café 🚀 日本語",
        ];
        for sample in samples {
            let mut buf = Vec::new();
            write_json_display(&mut buf, format_args!("{sample}"));
            let actual: String = serde_json::from_slice(&buf).expect("valid JSON string");
            assert_eq!(actual, sample);
            assert_eq!(String::from_utf8(buf).unwrap(), serde_json::to_string(sample).unwrap());
        }
    }
}
