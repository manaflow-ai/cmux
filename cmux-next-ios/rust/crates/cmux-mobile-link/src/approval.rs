//! Bytes signed by paired phones and verified by the Mac. Keep the digest over
//! exactly the JSON on the wire, including serde_json's numeric representation.
use serde_json::Value;

/// `domain`, then each part after a NUL.
pub fn joined(domain: &str, parts: &[&str]) -> Vec<u8> {
    let mut out = domain.as_bytes().to_vec();
    for part in parts {
        out.push(0);
        out.extend_from_slice(part.as_bytes());
    }
    out
}

/// The domain of a Chief answer signature.
pub const DOMAIN: &str = "cmux-mobile-chief-answer-v1";
/// What a phone signs for one answer.
pub struct Parts<'a> {
    pub mac: &'a str,
    pub approver: &'a str,
    pub conversation: &'a str,
    pub message_id: &'a str,
    pub part_index: u64,
    pub nonce: &'a str,
    pub expires_at: u64,
    /// [`answer_digest`] of the answer.
    pub answer: &'a str,
}

/// The signed bytes: the domain, then each part after one NUL.
pub fn message(p: &Parts<'_>) -> Vec<u8> {
    let (part, expires) = (p.part_index.to_string(), p.expires_at.to_string());
    joined(DOMAIN, &[p.mac, p.approver, p.conversation, p.message_id, &part, p.nonce, &expires, p.answer])
}

/// Lowercase hex SHA-256 of the answer's canonical JSON.
pub fn answer_digest(answer: &Value) -> String {
    let mut text = String::new();
    canonical_json(answer, &mut text);
    hex(ring::digest::digest(&ring::digest::SHA256, text.as_bytes()).as_ref())
}

/// acpmux's `canonical_json` (and the phone's `ApprovalPayload.canonicalJSON`):
/// object keys in byte order, no whitespace, only `"`, `\` and control
/// characters escaped.
pub fn canonical_json(v: &Value, out: &mut String) {
    match v {
        Value::Null => out.push_str("null"),
        Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        Value::Number(n) => out.push_str(&n.to_string()),
        Value::String(s) => canonical_string(s, out),
        Value::Array(a) => {
            out.push('[');
            for (i, x) in a.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                canonical_json(x, out);
            }
            out.push(']');
        }
        Value::Object(o) => {
            let mut keys: Vec<&String> = o.keys().collect();
            keys.sort_by(|a, b| a.as_bytes().cmp(b.as_bytes()));
            out.push('{');
            for (i, k) in keys.into_iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                canonical_string(k, out);
                out.push(':');
                if let Some(value) = o.get(k) {
                    canonical_json(value, out);
                }
            }
            out.push('}');
        }
    }
}

fn canonical_string(s: &str, out: &mut String) {
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{8}' => out.push_str("\\b"),
            '\u{c}' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}
