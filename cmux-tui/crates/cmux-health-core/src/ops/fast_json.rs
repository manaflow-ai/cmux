//! Fast flat-object ASCII JSON scanner and single-buffer JSON reply writers for FFI ops.

use super::OpError;
use crate::model::Health;
use crate::{Action, Kind, RepairAction};
use serde::Serialize;

// --- Zero-DOM direct JSON bytes serializer & fast flat-object ASCII scanner ---

#[inline]
pub(crate) fn push_u64_bytes(out: &mut Vec<u8>, mut n: u64) {
    let mut buf = [0u8; 20];
    let mut i = buf.len();
    loop {
        i = i.saturating_sub(1);
        let digit = u8::try_from(n % 10).unwrap_or(0);
        if let Some(slot) = buf.get_mut(i) {
            *slot = b'0'.wrapping_add(digit);
        }
        n /= 10;
        if n == 0 {
            break;
        }
    }
    if let Some(slice) = buf.get(i..) {
        out.extend_from_slice(slice);
    }
}

#[inline]
pub(crate) fn push_json_str(out: &mut Vec<u8>, text: &str) -> Result<(), OpError> {
    if text.bytes().all(|b| b >= 0x20 && b != b'"' && b != b'\\') {
        out.push(b'"');
        out.extend_from_slice(text.as_bytes());
        out.push(b'"');
    } else {
        serde_json::to_writer(&mut *out, text).map_err(|_| OpError::Invalid)?;
    }
    Ok(())
}

#[inline]
fn push_json_str_opt(out: &mut Vec<u8>, s: Option<&str>) -> Result<(), OpError> {
    match s {
        None => {
            out.extend_from_slice(b"null");
            Ok(())
        }
        Some(text) => push_json_str(out, text),
    }
}

/// Formats `{"nextTickId":...,"nextTickMs":...}` directly into a single `Vec<u8>`.
pub(super) fn write_next_tick_json(health: &Health) -> Result<Vec<u8>, OpError> {
    let (next_ms, next_id) = health.next_tick_pair();
    let id_len = next_id.map_or(4, |s| s.len().saturating_add(2));
    let mut out = Vec::with_capacity(id_len.saturating_add(48));
    out.extend_from_slice(b"{\"nextTickId\":");
    push_json_str_opt(&mut out, next_id)?;
    out.extend_from_slice(b",\"nextTickMs\":");
    match next_ms {
        Some(ms) => push_u64_bytes(&mut out, ms),
        None => out.extend_from_slice(b"null"),
    }
    out.push(b'}');
    Ok(out)
}

/// Action wrapper whose fields serialize in alphabetical camelCase order
/// (matching `serde_json::to_value(Action)` byte-for-byte).
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ActionJsonRef<'a> {
    action: RepairAction,
    attempt: u32,
    cause: &'a str,
    id: &'a str,
    kind: Kind,
    label: &'a str,
    token: u64,
}

struct ActionsSeq<'a>(&'a [Action]);

impl Serialize for ActionsSeq<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_seq(self.0.iter().map(|a| ActionJsonRef {
            action: a.action,
            attempt: a.attempt,
            cause: &a.cause,
            id: &a.id,
            kind: a.kind,
            label: &a.label,
            token: a.token,
        }))
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct TickReplyJsonRef<'a> {
    actions: ActionsSeq<'a>,
    next_tick_id: Option<&'a str>,
    next_tick_ms: Option<u64>,
}

pub(super) fn write_actions_reply_json(
    health: &Health,
    actions: &[Action],
) -> Result<Vec<u8>, OpError> {
    let (next_ms, next_id) = health.next_tick_pair();
    if actions.is_empty() {
        let id_len = next_id.map_or(4, |s| s.len().saturating_add(2));
        let mut out = Vec::with_capacity(id_len.saturating_add(64));
        out.extend_from_slice(b"{\"actions\":[],\"nextTickId\":");
        push_json_str_opt(&mut out, next_id)?;
        out.extend_from_slice(b",\"nextTickMs\":");
        match next_ms {
            Some(ms) => push_u64_bytes(&mut out, ms),
            None => out.extend_from_slice(b"null"),
        }
        out.push(b'}');
        return Ok(out);
    }
    let reply = TickReplyJsonRef {
        actions: ActionsSeq(actions),
        next_tick_id: next_id,
        next_tick_ms: next_ms,
    };
    serde_json::to_vec(&reply).map_err(|_| OpError::Invalid)
}

// --- Zero-alloc fast flat-object ASCII JSON scanner (falls back to serde_json on any edge case) ---

struct FastJson<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> FastJson<'a> {
    #[inline]
    fn new(bytes: &'a [u8]) -> Option<Self> {
        let mut s = Self { bytes, pos: 0 };
        s.skip_ws();
        if s.eat(b'{') { Some(s) } else { None }
    }

    #[inline]
    fn skip_ws(&mut self) {
        while let Some(&b) = self.bytes.get(self.pos) {
            if matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
                self.pos = self.pos.saturating_add(1);
            } else {
                break;
            }
        }
    }

    #[inline]
    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    #[inline]
    fn eat(&mut self, expected: u8) -> bool {
        if self.peek() == Some(expected) {
            self.pos = self.pos.saturating_add(1);
            true
        } else {
            false
        }
    }

    /// Reads a plain unescaped printable-ASCII JSON string, returning `None` on any escape or
    /// non-ASCII byte so the caller falls back to `serde_json`.
    #[inline]
    fn read_plain_str(&mut self) -> Option<&'a str> {
        self.skip_ws();
        if !self.eat(b'"') {
            return None;
        }
        let start = self.pos;
        while let Some(&b) = self.bytes.get(self.pos) {
            if b == b'"' {
                let slice = self.bytes.get(start..self.pos)?;
                self.pos = self.pos.saturating_add(1);
                return std::str::from_utf8(slice).ok();
            }
            if !(0x20..=0x7e).contains(&b) || b == b'\\' {
                return None;
            }
            self.pos = self.pos.saturating_add(1);
        }
        None
    }

    /// Reads a plain non-negative JSON integer (`<= 15` digits, guaranteed `< 2^53`).
    /// Returns `None` on floats, exponents, negatives, or leading zeros so `serde_json` handles them.
    #[inline]
    fn read_plain_u64(&mut self) -> Option<u64> {
        self.skip_ws();
        let start = self.pos;
        let first = self.peek()?;
        if !first.is_ascii_digit() {
            return None;
        }
        let mut val: u64 = u64::from(first.saturating_sub(b'0'));
        self.pos = self.pos.saturating_add(1);
        let mut digits: usize = 1;
        while let Some(&b) = self.bytes.get(self.pos) {
            if b.is_ascii_digit() {
                if digits == 1 && first == b'0' {
                    return None;
                }
                digits = digits.saturating_add(1);
                if digits > 15 {
                    return None;
                }
                val = val.saturating_mul(10).saturating_add(u64::from(b.saturating_sub(b'0')));
                self.pos = self.pos.saturating_add(1);
            } else if matches!(b, b'.' | b'e' | b'E') {
                return None;
            } else {
                break;
            }
        }
        if self.pos == start { None } else { Some(val) }
    }

    #[inline]
    fn read_bool(&mut self) -> Option<bool> {
        self.skip_ws();
        let rest = self.bytes.get(self.pos..)?;
        if rest.starts_with(b"true") {
            self.pos = self.pos.saturating_add(4);
            Some(true)
        } else if rest.starts_with(b"false") {
            self.pos = self.pos.saturating_add(5);
            Some(false)
        } else {
            None
        }
    }

    /// Reads the next key after `{` or `,`, or returns `Ok(None)` at the closing `}` (verifying
    /// only trailing whitespace follows). Returns `Err(())` to fall back to `serde_json`.
    #[inline]
    fn next_key(&mut self, first: bool) -> Result<Option<&'a str>, ()> {
        self.skip_ws();
        if self.eat(b'}') {
            self.skip_ws();
            return if self.pos == self.bytes.len() { Ok(None) } else { Err(()) };
        }
        if !first && !self.eat(b',') {
            return Err(());
        }
        let key = self.read_plain_str().ok_or(())?;
        self.skip_ws();
        if !self.eat(b':') {
            return Err(());
        }
        Ok(Some(key))
    }
}

#[inline]
pub(super) fn fast_beat(bytes: &[u8]) -> Option<(&str, bool, u64)> {
    let mut j = FastJson::new(bytes)?;
    let mut id: Option<&str> = None;
    let mut rest: Option<bool> = None;
    let mut now_ms: Option<u64> = None;
    let mut first = true;
    while let Some(key) = j.next_key(first).ok()? {
        first = false;
        match key {
            "id" if id.is_none() => id = Some(j.read_plain_str()?),
            "rest" if rest.is_none() => rest = Some(j.read_bool()?),
            "nowMs" if now_ms.is_none() => now_ms = Some(j.read_plain_u64()?),
            _ => return None,
        }
    }
    Some((id?, rest.unwrap_or(false), now_ms?))
}

#[inline]
pub(super) fn fast_input(bytes: &[u8]) -> Option<(&str, u64, u64, u64)> {
    let mut j = FastJson::new(bytes)?;
    let mut id: Option<&str> = None;
    let mut sent: Option<u64> = None;
    let mut handled: Option<u64> = None;
    let mut now_ms: Option<u64> = None;
    let mut first = true;
    while let Some(key) = j.next_key(first).ok()? {
        first = false;
        match key {
            "id" if id.is_none() => id = Some(j.read_plain_str()?),
            "sent" if sent.is_none() => sent = Some(j.read_plain_u64()?),
            "handled" if handled.is_none() => handled = Some(j.read_plain_u64()?),
            "nowMs" if now_ms.is_none() => now_ms = Some(j.read_plain_u64()?),
            _ => return None,
        }
    }
    Some((id?, sent?, handled?, now_ms?))
}

#[inline]
pub(super) fn fast_visibility(bytes: &[u8]) -> Option<(&str, bool, u64)> {
    let mut j = FastJson::new(bytes)?;
    let mut id: Option<&str> = None;
    let mut visible: Option<bool> = None;
    let mut now_ms: Option<u64> = None;
    let mut first = true;
    while let Some(key) = j.next_key(first).ok()? {
        first = false;
        match key {
            "id" if id.is_none() => id = Some(j.read_plain_str()?),
            "visible" if visible.is_none() => visible = Some(j.read_bool()?),
            "nowMs" if now_ms.is_none() => now_ms = Some(j.read_plain_u64()?),
            _ => return None,
        }
    }
    Some((id?, visible?, now_ms?))
}

#[inline]
pub(super) fn fast_event(bytes: &[u8]) -> Option<(&str, &str, u64, Option<u64>)> {
    let mut j = FastJson::new(bytes)?;
    let mut id: Option<&str> = None;
    let mut event: Option<&str> = None;
    let mut now_ms: Option<u64> = None;
    let mut value: Option<Option<u64>> = None;
    let mut first = true;
    while let Some(key) = j.next_key(first).ok()? {
        first = false;
        match key {
            "id" if id.is_none() => id = Some(j.read_plain_str()?),
            "event" if event.is_none() => event = Some(j.read_plain_str()?),
            "nowMs" if now_ms.is_none() => now_ms = Some(j.read_plain_u64()?),
            "value" if value.is_none() => value = Some(Some(j.read_plain_u64()?)),
            _ => return None,
        }
    }
    Some((id?, event?, now_ms?, value.flatten()))
}

#[inline]
pub(super) fn fast_size(bytes: &[u8]) -> Option<(&str, u64, u64)> {
    let mut j = FastJson::new(bytes)?;
    let mut id: Option<&str> = None;
    let mut sz: Option<u64> = None;
    let mut now_ms: Option<u64> = None;
    let mut first = true;
    while let Some(key) = j.next_key(first).ok()? {
        first = false;
        match key {
            "id" if id.is_none() => id = Some(j.read_plain_str()?),
            "bytes" if sz.is_none() => sz = Some(j.read_plain_u64()?),
            "nowMs" if now_ms.is_none() => now_ms = Some(j.read_plain_u64()?),
            _ => return None,
        }
    }
    Some((id?, sz?, now_ms?))
}

#[inline]
pub(super) fn fast_tick(bytes: &[u8]) -> Option<u64> {
    let mut j = FastJson::new(bytes)?;
    let mut now_ms: Option<u64> = None;
    let mut first = true;
    while let Some(key) = j.next_key(first).ok()? {
        first = false;
        match key {
            "nowMs" if now_ms.is_none() => now_ms = Some(j.read_plain_u64()?),
            _ => return None,
        }
    }
    now_ms
}
