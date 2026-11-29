//! Signed Chief question answers (cmux-next-ios `verify/phone-approvals.md`,
//! #13742 draft gap 1). A question part in a Chief conversation can ask the
//! person to choose, and its answer may grant something, so a phone's
//! `conversation-op` `question.answer` counts only with the paired phone's
//! approval-key signature (Face ID), as an agent answer does in acpmux
//! (`hub/approvers.rs`):
//!
//! - The command carries `approval: {approver, nonce, expiresAt, signature}`.
//!   `approver` is the link's phone (its backend-stamped device id), which the
//!   Mac paired with that approval key (the app's `devices` line).
//! - `signature` is ECDSA P-256 / SHA-256, raw `r || s` as lowercase hex, over
//!   [`message`]: the domain, this Mac's device id, the approver, the
//!   conversation, the question's message and part, the nonce, the expiry and
//!   the digest of the answer ([`answer_digest`], acpmux's canonical JSON).
//! - It counts once (a spent-nonce store for this hostd) and only until
//!   `expiresAt`, at most [`MAX_LIFETIME`] ahead.
//!
//! hostd strips `approval` before the line reaches the Chief owner. Without
//! pairing (unsupervised hostd: tests, `run-host.sh`) there is no key to check
//! against and answers pass as before.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};

use serde_json::Value;
use tokio::sync::watch;

use crate::pairing::DeviceTrust;

/// The domain of a Chief answer signature.
pub const DOMAIN: &str = "cmux-mobile-chief-answer-v1";
/// The furthest ahead `expiresAt` may be, in seconds.
pub const MAX_LIFETIME: u64 = 300;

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
    let mut out = DOMAIN.as_bytes().to_vec();
    for field in [p.mac, p.approver, p.conversation, p.message_id, &part, p.nonce, &expires, p.answer] {
        out.push(0);
        out.extend_from_slice(field.as_bytes());
    }
    out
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

/// Spent nonces with their expiry, shared by every link of one hostd.
#[derive(Debug, Default)]
pub struct SpentNonces(Mutex<HashMap<String, u64>>);

impl SpentNonces {
    /// Records `key` until `expires`; false when it was spent already.
    fn spend(&self, key: String, expires: u64, now: u64) -> bool {
        let mut spent = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        spent.retain(|_, until| *until >= now);
        spent.insert(key, expires).is_none()
    }
}

/// Checks one link's signed answers.
#[derive(Clone)]
pub struct AnswerCheck {
    /// This Mac's device id (bound into every signature).
    pub mac: String,
    /// The link's phone: the only approver it may name.
    pub phone: String,
    pub trust: watch::Receiver<Option<DeviceTrust>>,
    pub spent: Arc<SpentNonces>,
}

impl std::fmt::Debug for AnswerCheck {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AnswerCheck")
            .field("mac", &self.mac)
            .field("phone", &self.phone)
            .finish_non_exhaustive()
    }
}

fn now() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

impl AnswerCheck {
    /// Whether `approval` is this phone's valid, unexpired, unspent signature
    /// over `op` (a `question.answer`) in `conversation`. Spends the nonce.
    pub fn verify(&self, conversation: &str, op: &Value, approval: Option<&Value>) -> Result<(), String> {
        self.verify_at(conversation, op, approval, now())
    }

    pub fn verify_at(
        &self,
        conversation: &str,
        op: &Value,
        approval: Option<&Value>,
        now: u64,
    ) -> Result<(), String> {
        let Some(Value::Object(approval)) = approval else {
            return Err("a question answer needs the iPhone's Face ID approval (approval)".into());
        };
        if approval.keys().any(|k| !["approver", "nonce", "expiresAt", "signature"].contains(&k.as_str())) {
            return Err("approval takes approver, nonce, expiresAt and signature".into());
        }
        let text = |k: &str| approval.get(k).and_then(Value::as_str);
        let (Some(approver), Some(nonce), Some(signature)) =
            (text("approver"), text("nonce"), text("signature"))
        else {
            return Err("approval needs approver, nonce and signature".into());
        };
        let Some(expires) = approval.get("expiresAt").and_then(Value::as_u64) else {
            return Err("approval needs expiresAt (Unix seconds)".into());
        };
        if approver != self.phone {
            return Err("the approver is not this iPhone".into());
        }
        if !(16..=128).contains(&nonce.len())
            || !nonce.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        {
            return Err("nonce is 16 to 128 letters, digits or dashes".into());
        }
        if expires < now || expires > now.saturating_add(MAX_LIFETIME) {
            return Err("the approval expired or lives too long".into());
        }
        let key = self
            .trust
            .borrow()
            .as_ref()
            .and_then(|t| t.devices.iter().find(|d| d.id == self.phone).map(|d| d.approval_key.clone()))
            .filter(|k| !k.is_empty())
            .ok_or_else(|| "this iPhone has no approval key paired with the Mac".to_owned())?;
        let field = |k: &str| op.get(k).and_then(Value::as_str).unwrap_or_default();
        let part_index = op.get("part_index").and_then(Value::as_u64).ok_or("part_index is a number")?;
        let digest = answer_digest(op.get("answer").unwrap_or(&Value::Null));
        let signed = message(&Parts {
            mac: &self.mac,
            approver,
            conversation,
            message_id: field("message_id"),
            part_index,
            nonce,
            expires_at: expires,
            answer: &digest,
        });
        if !crate::pairing::verify(&key, &signed, signature) {
            return Err("the approval signature does not match this answer".into());
        }
        if !self.spent.spend(format!("{approver}\0{nonce}"), expires, now) {
            return Err("this approval was used already".into());
        }
        Ok(())
    }
}

#[cfg(test)]
#[path = "chief_answers_tests.rs"]
mod tests;
