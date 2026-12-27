//! Fast SWAR JSON string escaping, integer formatting, and direct `Effect`/`Step` FFI serialization.
//!
//! 100% safe Rust, zero slice indexing, byte-for-byte identical to `serde_json::to_string`.

use crate::json_fast::find_special_str_byte;
use crate::wire::{Effect, Step};
use serde_json::Value;

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

/// Appends `s` as a JSON string (INCLUDING surrounding quotes) to `out`, copying contiguous
/// unescaped byte runs in chunks. Byte-for-byte identical to `serde_json::to_writer`.
pub(crate) fn push_json_str_bytes(out: &mut Vec<u8>, s: &str) {
    out.push(b'"');
    push_json_escaped_inner_bytes(out, s.as_bytes());
    out.push(b'"');
}

/// Appends JSON-escaped contents of `bytes` (WITHOUT surrounding quotes) to `out`, using 32-byte
/// unrolled SWAR to copy safe runs in bulk.
pub(crate) fn push_json_escaped_inner_bytes(out: &mut Vec<u8>, bytes: &[u8]) {
    let mut chunk_start = 0usize;
    let mut i = 0usize;
    while i < bytes.len() {
        i = find_special_str_byte(bytes, i);
        let Some(&b) = bytes.get(i) else { break };
        if i > chunk_start
            && let Some(slice) = bytes.get(chunk_start..i)
        {
            out.extend_from_slice(slice);
        }
        match b {
            b'"' => out.extend_from_slice(b"\\\""),
            b'\\' => out.extend_from_slice(b"\\\\"),
            0x08 => out.extend_from_slice(b"\\b"),
            0x0c => out.extend_from_slice(b"\\f"),
            b'\n' => out.extend_from_slice(b"\\n"),
            b'\r' => out.extend_from_slice(b"\\r"),
            b'\t' => out.extend_from_slice(b"\\t"),
            ctrl => {
                let hi = *HEX_LOWER.get(usize::from(ctrl >> 4)).unwrap_or(&b'0');
                let lo = *HEX_LOWER.get(usize::from(ctrl & 0x0f)).unwrap_or(&b'0');
                out.extend_from_slice(&[b'\\', b'u', b'0', b'0', hi, lo]);
            }
        }
        i = i.saturating_add(1);
        chunk_start = i;
    }
    if chunk_start < bytes.len()
        && let Some(slice) = bytes.get(chunk_start..)
    {
        out.extend_from_slice(slice);
    }
}

/// Appends `s` as a JSON string (INCLUDING surrounding quotes) to a `String`.
pub(crate) fn push_json_str(out: &mut String, s: &str) {
    out.push('"');
    let bytes = s.as_bytes();
    let mut chunk_start = 0usize;
    let mut i = 0usize;
    while i < bytes.len() {
        i = find_special_str_byte(bytes, i);
        let Some(&b) = bytes.get(i) else { break };
        if i > chunk_start
            && let Some(slice) = s.get(chunk_start..i)
        {
            out.push_str(slice);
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
                let hi = char::from(*HEX_LOWER.get(usize::from(ctrl >> 4)).unwrap_or(&b'0'));
                let lo = char::from(*HEX_LOWER.get(usize::from(ctrl & 0x0f)).unwrap_or(&b'0'));
                out.push_str("\\u00");
                out.push(hi);
                out.push(lo);
            }
        }
        i = i.saturating_add(1);
        chunk_start = i;
    }
    if chunk_start < bytes.len()
        && let Some(slice) = s.get(chunk_start..)
    {
        out.push_str(slice);
    }
    out.push('"');
}

#[inline]
pub(crate) fn push_u64_str(out: &mut String, mut n: u64) {
    if n == 0 {
        out.push('0');
        return;
    }
    let mut buf = [0u8; 20];
    let mut pos = buf.len();
    while n > 0 {
        pos = pos.saturating_sub(1);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.wrapping_add(u8::try_from(n % 10).unwrap_or(0));
        }
        n /= 10;
    }
    if let Some(slice) = buf.get(pos..)
        && let Ok(s) = std::str::from_utf8(slice)
    {
        out.push_str(s);
    }
}

#[inline]
pub(crate) fn push_u64_bytes(out: &mut Vec<u8>, mut n: u64) {
    if n == 0 {
        out.push(b'0');
        return;
    }
    let mut buf = [0u8; 20];
    let mut pos = buf.len();
    while n > 0 {
        pos = pos.saturating_sub(1);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.wrapping_add(u8::try_from(n % 10).unwrap_or(0));
        }
        n /= 10;
    }
    if let Some(slice) = buf.get(pos..) {
        out.extend_from_slice(slice);
    }
}

#[inline]
fn push_i64_bytes(out: &mut Vec<u8>, n: i64) {
    if n < 0 {
        out.push(b'-');
    }
    push_u64_bytes(out, n.unsigned_abs());
}

fn push_effect_bytes(out: &mut Vec<u8>, effect: &Effect) -> bool {
    match effect {
        Effect::Emit { frame } => {
            out.extend_from_slice(br#"{"effect":"emit","frame":"#);
            push_json_str_bytes(out, frame);
            out.push(b'}');
            true
        }
        Effect::Call { task, verb, args } => {
            out.extend_from_slice(br#"{"effect":"call","task":"#);
            push_u64_bytes(out, *task);
            out.extend_from_slice(br#","verb":"#);
            push_json_str_bytes(out, verb);
            out.extend_from_slice(br#","args":"#);
            if matches!(args, Value::Object(m) if m.is_empty()) {
                out.extend_from_slice(b"{}");
            } else if serde_json::to_writer(&mut *out, args).is_err() {
                return false;
            }
            out.push(b'}');
            true
        }
        Effect::Tell { step } => {
            out.extend_from_slice(br#"{"effect":"tell","step":"#);
            push_json_str_bytes(out, step);
            out.push(b'}');
            true
        }
        Effect::CloseClient => {
            out.extend_from_slice(br#"{"effect":"close_client"}"#);
            true
        }
        Effect::ClaudeSignedIn => {
            out.extend_from_slice(br#"{"effect":"claude_signed_in"}"#);
            true
        }
        Effect::ClosePage { code, reason } => {
            out.extend_from_slice(br#"{"effect":"close_page","code":"#);
            push_i64_bytes(out, *code);
            out.extend_from_slice(br#","reason":"#);
            push_json_str_bytes(out, reason);
            out.push(b'}');
            true
        }
        Effect::HostReply { call_id, code, message } => {
            out.extend_from_slice(br#"{"effect":"host_reply","call_id":"#);
            push_u64_bytes(out, *call_id);
            out.extend_from_slice(br#","code":"#);
            push_json_str_bytes(out, code);
            out.extend_from_slice(br#","message":"#);
            push_json_str_bytes(out, message);
            out.push(b'}');
            true
        }
        other => serde_json::to_writer(&mut *out, other).is_ok(),
    }
}

/// Serializes `&[Effect]` directly into JSON UTF-8 bytes, matching `serde_json::to_string(list)`.
pub(crate) fn serialize_effects_json(list: &[Effect]) -> Option<Vec<u8>> {
    if list.is_empty() {
        return Some(b"[]".to_vec());
    }
    let cap = match list.first() {
        Some(Effect::Emit { frame }) => frame.len().saturating_add(64),
        _ => 128,
    };
    let mut out = Vec::with_capacity(cap);
    out.push(b'[');
    for (idx, effect) in list.iter().enumerate() {
        if idx > 0 {
            out.push(b',');
        }
        if !push_effect_bytes(&mut out, effect) {
            return None;
        }
    }
    out.push(b']');
    Some(out)
}

/// Serializes `&Step` directly into JSON UTF-8 bytes, matching `serde_json::to_string(step)`.
pub(crate) fn serialize_step_json(step: &Step) -> Option<Vec<u8>> {
    if !step.accepted && step.effects.is_empty() {
        return Some(br#"{"accepted":false,"effects":[]}"#.to_vec());
    }
    let cap = match step.effects.first() {
        Some(Effect::Emit { frame }) => frame.len().saturating_add(96),
        _ => 160,
    };
    let mut out = Vec::with_capacity(cap);
    out.extend_from_slice(if step.accepted {
        br#"{"accepted":true,"effects":["#
    } else {
        br#"{"accepted":false,"effects":["#
    });
    for (idx, effect) in step.effects.iter().enumerate() {
        if idx > 0 {
            out.push(b',');
        }
        if !push_effect_bytes(&mut out, effect) {
            return None;
        }
    }
    out.extend_from_slice(b"]}");
    Some(out)
}

/// Serializes a single forwarded JSON-RPC notification (`Event::Record` / `Event::Permission`)
/// directly into `[{"effect":"emit","frame":"{\"jsonrpc\":\"2.0\",\"method\":\"...\",\"params\":...}"}]`
/// without allocating an intermediate `frame: String` or `Vec<Effect>`.
pub(crate) fn serialize_single_notify_ffi_json(method: &str, params: &str) -> Vec<u8> {
    let mut out = Vec::with_capacity(params.len().saturating_add(method.len()).saturating_add(96));
    out.extend_from_slice(br#"[{"effect":"emit","frame":"{\"jsonrpc\":\"2.0\",\"method\":\""#);
    push_json_escaped_inner_bytes(&mut out, method.as_bytes());
    out.extend_from_slice(br#"\",\"params\":"#);
    push_json_escaped_inner_bytes(&mut out, params.as_bytes());
    out.extend_from_slice(br#"}"}]"#);
    out
}
