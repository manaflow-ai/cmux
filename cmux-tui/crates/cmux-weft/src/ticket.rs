//! Relay tickets: the coordinator's signed statement "this WireGuard key
//! belongs to tailnet T until time E". A relay admits a connection only with
//! a valid ticket and forwards only between keys of the same tailnet.
//!
//! Format: `base64url(payload json) "." base64url(ed25519 signature)`, where
//! the signature covers `weft-ticket-v1.` followed by the payload text.

use std::io::Write;

use serde::Deserialize;

use crate::BorrowedStr;
use crate::keys::SigningKey;

const DOMAIN: &[u8] = b"weft-ticket-v1.";
const MAX_TICKET: usize = 1024;
/// Unpadded URL-safe base64 of a 64-byte Ed25519 signature is always 86 bytes.
const SIG_B64_LEN: usize = 86;
/// Upper bound on decoded payload bytes when `text.len() <= MAX_TICKET`:
/// `(1024 + 3) / 4 * 3 = 768`, with slack for `decode_slice`'s estimate check.
const MAX_DECODED_PAYLOAD_BUF: usize = 780;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Ticket {
    pub tailnet: String,
    pub node_key: [u8; 32],
    pub expires_ms: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TicketError {
    Malformed,
    BadSignature,
    Expired,
}

impl std::fmt::Display for TicketError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(match self {
            Self::Malformed => "malformed ticket",
            Self::BadSignature => "bad ticket signature",
            Self::Expired => "ticket expired",
        })
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PayloadRef<'a> {
    #[serde(borrow)]
    t: BorrowedStr<'a>,
    #[serde(borrow)]
    k: BorrowedStr<'a>,
    e: u64,
}

/// Fixed-capacity stack `io::Write` buffer that spills to a `Vec<u8>` only for
/// unusually long tailnet names.
struct TicketBuf {
    stack: [u8; 256],
    len: usize,
    heap: Vec<u8>,
}

impl TicketBuf {
    fn new() -> Self {
        Self { stack: [0u8; 256], len: 0, heap: Vec::new() }
    }

    fn as_slice(&self) -> &[u8] {
        if self.heap.is_empty() {
            self.stack.get(..self.len).unwrap_or(&[])
        } else {
            self.heap.as_slice()
        }
    }

    fn extend(&mut self, data: &[u8]) {
        if !self.heap.is_empty() {
            self.heap.extend_from_slice(data);
            return;
        }
        let end = self.len.saturating_add(data.len());
        if let Some(dst) = self.stack.get_mut(self.len..end) {
            dst.copy_from_slice(data);
            self.len = end;
            return;
        }
        self.heap = Vec::with_capacity(end);
        self.heap.extend_from_slice(self.stack.get(..self.len).unwrap_or(&[]));
        self.heap.extend_from_slice(data);
    }
}

impl Write for TicketBuf {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.extend(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

fn push_u64_decimal(mut value: u64, out: &mut TicketBuf) {
    let mut digits = [0u8; 20];
    let mut pos = digits.len();
    loop {
        pos = pos.saturating_sub(1);
        let digit = u8::try_from(value % 10).unwrap_or(0);
        if let Some(slot) = digits.get_mut(pos) {
            *slot = b'0'.wrapping_add(digit);
        }
        value /= 10;
        if value == 0 {
            break;
        }
    }
    if let Some(slice) = digits.get(pos..) {
        out.extend(slice);
    }
}

pub fn issue(
    authority: &SigningKey,
    tailnet: &str,
    node_key: &[u8; 32],
    expires_ms: u64,
) -> String {
    let mut key_b64 = [0u8; 44];
    let key_str = crate::b64::encode_key_buf(node_key, &mut key_b64);

    // Build `DOMAIN || {"t":<json>,"k":"<44B>","e":<u64>}` in one buffer so we
    // sign directly without allocating intermediate strings or copying payload.
    let mut buf = TicketBuf::new();
    buf.extend(DOMAIN);
    buf.extend(br#"{"t":"#);
    let _ = serde_json::to_writer(&mut buf, tailnet);
    buf.extend(br#","k":""#);
    buf.extend(key_str.as_bytes());
    buf.extend(br#"","e":"#);
    push_u64_decimal(expires_ms, &mut buf);
    buf.extend(b"}");

    let signed = buf.as_slice();
    let payload = signed.get(DOMAIN.len()..).unwrap_or(&[]);
    let signature = authority.sign(signed);

    // Exact capacity: base64url(payload) + '.' + base64url(64-byte sig).
    let payload_b64_len = payload.len().saturating_mul(4).saturating_add(2) / 3;
    let mut out =
        String::with_capacity(payload_b64_len.saturating_add(1).saturating_add(SIG_B64_LEN));
    crate::b64::encode_url_into(payload, &mut out);
    out.push('.');
    crate::b64::encode_url_into(&signature, &mut out);
    out
}

pub fn verify_ticket(authority: &[u8; 32], text: &str, now_ms: u64) -> Result<Ticket, TicketError> {
    if text.len() > MAX_TICKET {
        return Err(TicketError::Malformed);
    }
    let (payload_b64, sig_b64) = text.split_once('.').ok_or(TicketError::Malformed)?;
    if sig_b64.len() != SIG_B64_LEN {
        return Err(TicketError::Malformed);
    }
    // `decode_slice` requires estimate >= (86 + 3) / 4 * 3 = 66 bytes.
    let mut sig_buf = [0u8; 66];
    let sig_len =
        crate::b64::decode_url_slice(sig_b64, &mut sig_buf).ok_or(TicketError::Malformed)?;
    if sig_len != 64 {
        return Err(TicketError::Malformed);
    }

    let mut signed_buf = [0u8; DOMAIN.len() + MAX_DECODED_PAYLOAD_BUF];
    if let Some(prefix) = signed_buf.get_mut(..DOMAIN.len()) {
        prefix.copy_from_slice(DOMAIN);
    }
    let payload_dst = signed_buf.get_mut(DOMAIN.len()..).ok_or(TicketError::Malformed)?;
    let payload_len =
        crate::b64::decode_url_slice(payload_b64, payload_dst).ok_or(TicketError::Malformed)?;

    let signed_slice =
        signed_buf.get(..DOMAIN.len().saturating_add(payload_len)).ok_or(TicketError::Malformed)?;
    let sig_slice = sig_buf.get(..64).ok_or(TicketError::Malformed)?;
    if !crate::keys::verify(authority, signed_slice, sig_slice) {
        return Err(TicketError::BadSignature);
    }

    let payload_slice = signed_slice.get(DOMAIN.len()..).ok_or(TicketError::Malformed)?;
    let parsed: PayloadRef<'_> =
        serde_json::from_slice(payload_slice).map_err(|_| TicketError::Malformed)?;
    let node_key = crate::b64::decode_key(parsed.k.as_str()).ok_or(TicketError::Malformed)?;
    if now_ms > parsed.e {
        return Err(TicketError::Expired);
    }
    Ok(Ticket { tailnet: parsed.t.into_owned(), node_key, expires_ms: parsed.e })
}

/// Same as [`verify_ticket`]; the short name reads well at call sites
/// (`ticket::verify`).
pub fn verify(authority: &[u8; 32], text: &str, now_ms: u64) -> Result<Ticket, TicketError> {
    verify_ticket(authority, text, now_ms)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn issue_and_verify_handle_escaped_and_long_tailnets() {
        let authority = SigningKey::from_seed([0x33u8; 32]);
        let node_key = [0x7Au8; 32];
        let escaped_tailnet = "acme\"prod\n\u{2603}";
        let ticket_text = issue(&authority, escaped_tailnet, &node_key, 9_999_999);
        let verified =
            verify(&authority.public(), &ticket_text, 1_000).expect("valid escaped ticket");
        assert_eq!(verified.tailnet, escaped_tailnet);
        assert_eq!(verified.node_key, node_key);
        assert_eq!(verified.expires_ms, 9_999_999);

        let long_tailnet = "t".repeat(300);
        let long_ticket = issue(&authority, &long_tailnet, &node_key, 42);
        assert!(long_ticket.len() <= MAX_TICKET);
        let verified_long =
            verify(&authority.public(), &long_ticket, 42).expect("valid long ticket");
        assert_eq!(verified_long.tailnet, long_tailnet);
        assert_eq!(verified_long.node_key, node_key);
        assert_eq!(verify(&authority.public(), &long_ticket, 43), Err(TicketError::Expired));
    }
}
