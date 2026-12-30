use crate::{ApnsEnvironment, FeedAnswer, limited_utf16};
use serde::Serialize;
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};

const HEX_CHARS: [char; 16] =
    ['0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f'];
const HEX_BYTES: &[u8; 16] = b"0123456789abcdef";

pub(crate) fn hex_bytes(bytes: &[u8]) -> String {
    let mut out = vec![0u8; bytes.len().saturating_mul(2)];
    for (&byte, pair) in bytes.iter().zip(out.chunks_exact_mut(2)) {
        if let [hi, lo] = pair {
            *hi = HEX_BYTES.get(usize::from(byte >> 4)).copied().unwrap_or(b'0');
            *lo = HEX_BYTES.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0');
        }
    }
    String::from_utf8(out).unwrap_or_default()
}

#[inline]
pub(crate) fn fmt_u64_dec(mut n: u64, buf: &mut [u8; 20]) -> usize {
    if n == 0 {
        if let Some(last) = buf.last_mut() {
            *last = b'0';
        }
        return buf.len().saturating_sub(1);
    }
    let mut idx = buf.len();
    while n > 0 {
        idx = idx.saturating_sub(1);
        if let Some(slot) = buf.get_mut(idx) {
            *slot = b'0'.wrapping_add(u8::try_from(n % 10).unwrap_or(0));
        }
        n /= 10;
    }
    idx
}

#[inline]
pub(crate) fn push_u64_dec(out: &mut String, n: u64) {
    let mut buf = [0u8; 20];
    let idx = fmt_u64_dec(n, &mut buf);
    if let Some(slice) = buf.get(idx..)
        && let Ok(s) = std::str::from_utf8(slice)
    {
        out.push_str(s);
    }
}

#[inline]
pub(crate) fn push_i64_dec(out: &mut String, n: i64) {
    if n < 0 {
        out.push('-');
    }
    push_u64_dec(out, n.unsigned_abs());
}

#[inline]
pub(crate) fn push_u64_hex_lower(out: &mut String, mut n: u64) {
    if n == 0 {
        out.push('0');
        return;
    }
    let mut digits = ['0'; 16];
    let mut idx = digits.len();
    while n > 0 {
        idx = idx.saturating_sub(1);
        if let Some(slot) = digits.get_mut(idx) {
            *slot = HEX_CHARS.get(usize::try_from(n & 0x0f).unwrap_or(0)).copied().unwrap_or('0');
        }
        n >>= 4;
    }
    if let Some(slice) = digits.get(idx..) {
        for &ch in slice {
            out.push(ch);
        }
    }
}

#[inline]
pub(crate) fn hash_usize_dec(hasher: &mut Sha256, n: usize) {
    let mut buf = [0u8; 20];
    let idx = fmt_u64_dec(u64::try_from(n).unwrap_or(u64::MAX), &mut buf);
    if let Some(slice) = buf.get(idx..) {
        hasher.update(slice);
    }
}

/// Wire serializer for [`FeedAnswer`] with keys in alphabetical order matching [`FeedAnswer::value`].
#[derive(Serialize)]
#[serde(untagged)]
enum FeedAnswerWire<'a> {
    Decision {
        decision: &'static str,
        #[serde(skip_serializing_if = "Option::is_none")]
        scope: Option<&'a str>,
    },
    SignedDecision {
        decision: &'static str,
        proof: ApproveProofWire<'a>,
        #[serde(skip_serializing_if = "Option::is_none")]
        scope: Option<&'a str>,
    },
    Confirmed {
        confirmed: bool,
    },
    Text {
        text: &'a str,
    },
}

#[derive(Serialize)]
struct ApproveProofWire<'a> {
    install: &'a str,
    sig: &'a str,
    ts: i64,
}

fn answer_wire(answer: &FeedAnswer) -> FeedAnswerWire<'_> {
    match answer {
        FeedAnswer::Decision { allow, scope } => FeedAnswerWire::Decision {
            decision: if *allow { "allow" } else { "deny" },
            scope: scope.as_deref(),
        },
        FeedAnswer::SignedDecision { allow, scope, proof } => FeedAnswerWire::SignedDecision {
            decision: if *allow { "allow" } else { "deny" },
            proof: ApproveProofWire {
                install: &proof.install,
                sig: &proof.signature,
                ts: proof.timestamp_ms,
            },
            scope: scope.as_deref(),
        },
        FeedAnswer::Confirmed { value } => FeedAnswerWire::Confirmed { confirmed: *value },
        FeedAnswer::Text { value } => FeedAnswerWire::Text { text: value },
    }
}

#[derive(Serialize)]
struct CloudOpWire<'a, P: Serialize> {
    idempotency_key: &'a str,
    op: &'a str,
    origin: &'a str,
    params: P,
}

#[derive(Serialize)]
struct RegisterParamsWire<'a> {
    device_name: &'a str,
    environment: &'static str,
    token: &'a str,
    topic: &'a str,
}

#[derive(Serialize)]
struct RemoveParamsWire<'a> {
    token: &'a str,
}

#[derive(Serialize)]
struct AnswerParamsWire<'a> {
    answer: FeedAnswerWire<'a>,
    item: &'a str,
}

pub(crate) fn cloud_op_body(
    idempotency_key: &str,
    op: &str,
    origin: &str,
    params: &Map<String, Value>,
) -> String {
    serde_json::to_string(&CloudOpWire { idempotency_key, op, origin, params }).unwrap_or_default()
}

pub(crate) fn register_push_target_body(
    token: &[u8],
    topic: &str,
    environment: ApnsEnvironment,
    device_name: &str,
    idempotency_key: &str,
) -> String {
    let token_hex = hex_bytes(token);
    let limited = limited_utf16(device_name, 80);
    serde_json::to_string(&CloudOpWire {
        idempotency_key,
        op: "push.target.register",
        origin: "cli",
        params: RegisterParamsWire {
            device_name: &limited,
            environment: environment.as_str(),
            token: &token_hex,
            topic,
        },
    })
    .unwrap_or_default()
}

pub(crate) fn remove_push_target_body(token: &[u8], idempotency_key: &str) -> String {
    let token_hex = hex_bytes(token);
    serde_json::to_string(&CloudOpWire {
        idempotency_key,
        op: "push.target.remove",
        origin: "cli",
        params: RemoveParamsWire { token: &token_hex },
    })
    .unwrap_or_default()
}

pub(crate) fn answer_body(item: &str, answer: &FeedAnswer, idempotency_key: &str) -> String {
    serde_json::to_string(&CloudOpWire {
        idempotency_key,
        op: "feed.answer",
        origin: "user",
        params: AnswerParamsWire { answer: answer_wire(answer), item },
    })
    .unwrap_or_default()
}
