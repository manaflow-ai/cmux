//! BIND tickets: `hop1.<session>.<expires_unix>.<base64url hmac>`.
//!
//! The same authority shape as cmux-relay's `TicketAuthority`: an HMAC-SHA256
//! secret shared with the minter (`/v1/ice` mints one per session, as it mints
//! TURN credentials), or open mode for netlab, where any non-empty ticket is
//! its own session key. The session names the allocation: a BIND with the same
//! ticket from a new address moves it (roam keeps the relayed port).

use std::fmt::Write as _;
use std::time::{SystemTime, UNIX_EPOCH};

use base64::{DecodeSliceError, Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use hmac::{Hmac, Mac};
use sha2::Sha256;

const PREFIX: &str = "hop1";
pub const MINIMUM_SECRET_BYTES: usize = 32;
pub const MAXIMUM_TICKET_BYTES: usize = 512;
const MAXIMUM_SESSION_BYTES: usize = 128;
const SHA256_BYTES: usize = 32;
/// Base64url without padding for 32 bytes is 43 characters.
const SIG_B64_BYTES: usize = 43;

type HmacSha256 = Hmac<Sha256>;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TicketError {
    ShortSecret,
    TooLong,
    Malformed,
    BadSignature,
    Expired,
    Clock,
}

impl std::fmt::Display for TicketError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::ShortSecret => "the ticket secret is shorter than 32 bytes",
            Self::TooLong => "ticket too long",
            Self::Malformed => "malformed ticket",
            Self::BadSignature => "ticket signature mismatch",
            Self::Expired => "ticket expired",
            Self::Clock => "system clock is before the Unix epoch",
        })
    }
}

impl std::error::Error for TicketError {}

#[derive(Clone)]
pub struct TicketAuthority {
    /// Pre-keyed HMAC-SHA256 state; cloned per ticket to avoid recomputing the key schedule.
    mac: Option<HmacSha256>,
}

impl TicketAuthority {
    /// Development mode: any non-empty ticket binds, and is its own session.
    pub const fn open() -> Self {
        Self { mac: None }
    }

    pub fn hmac(secret: Vec<u8>) -> Result<Self, TicketError> {
        if secret.len() < MINIMUM_SECRET_BYTES {
            return Err(TicketError::ShortSecret);
        }
        let mac = HmacSha256::new_from_slice(&secret).map_err(|_| TicketError::ShortSecret)?;
        Ok(Self { mac: Some(mac) })
    }

    pub const fn is_open(&self) -> bool {
        self.mac.is_none()
    }

    pub fn issue(&self, session: &str, expires_unix: u64) -> Result<String, TicketError> {
        valid_session(session)?;
        let cap =
            PREFIX.len().saturating_add(session.len()).saturating_add(22).saturating_add(
                if self.mac.is_some() { SIG_B64_BYTES.saturating_add(1) } else { 0 },
            );
        let mut out = String::with_capacity(cap);
        let _ = write!(out, "{PREFIX}.{session}.{expires_unix}");
        let Some(mac_template) = &self.mac else {
            return Ok(out);
        };
        let mut mac = mac_template.clone();
        mac.update(out.as_bytes());
        let digest = mac.finalize().into_bytes();
        let mut sig_b64 = [0_u8; SIG_B64_BYTES + 1];
        let encoded_len = URL_SAFE_NO_PAD
            .encode_slice(digest.as_slice(), &mut sig_b64)
            .map_err(|_| TicketError::Malformed)?;
        let sig_str = std::str::from_utf8(sig_b64.get(..encoded_len).unwrap_or_default())
            .map_err(|_| TicketError::Malformed)?;
        out.push('.');
        out.push_str(sig_str);
        Ok(out)
    }

    /// The session key the ticket binds, if it is valid now.
    pub fn verify(&self, ticket: &[u8]) -> Result<Vec<u8>, TicketError> {
        if ticket.is_empty() {
            return Err(TicketError::Malformed);
        }
        if ticket.len() > MAXIMUM_TICKET_BYTES {
            return Err(TicketError::TooLong);
        }
        let Some(mac_template) = &self.mac else {
            return Ok(ticket.to_vec());
        };
        let text = std::str::from_utf8(ticket).map_err(|_| TicketError::Malformed)?;
        let (body, signature) = text.rsplit_once('.').ok_or(TicketError::Malformed)?;
        let mut parts = body.split('.');
        let (Some(PREFIX), Some(session), Some(expires), None) =
            (parts.next(), parts.next(), parts.next(), parts.next())
        else {
            return Err(TicketError::Malformed);
        };
        valid_session(session)?;
        let expires: u64 = expires.parse().map_err(|_| TicketError::Malformed)?;
        let mut sig_buf = [0_u8; SHA256_BYTES];
        let sig_len = match URL_SAFE_NO_PAD.decode_slice(signature, &mut sig_buf) {
            Ok(len) => len,
            Err(DecodeSliceError::DecodeError(_)) => return Err(TicketError::Malformed),
            Err(DecodeSliceError::OutputSliceTooSmall) => {
                // Distinguish malformed base64 from an oversized valid-base64 signature.
                URL_SAFE_NO_PAD.decode(signature).map_err(|_| TicketError::Malformed)?;
                return Err(TicketError::BadSignature);
            }
        };
        let mut mac = mac_template.clone();
        mac.update(body.as_bytes());
        mac.verify_slice(sig_buf.get(..sig_len).unwrap_or_default())
            .map_err(|_| TicketError::BadSignature)?;
        if expires < unix_now()? {
            return Err(TicketError::Expired);
        }
        Ok(session.as_bytes().to_vec())
    }
}

fn valid_session(session: &str) -> Result<(), TicketError> {
    let ok = !session.is_empty()
        && session.len() <= MAXIMUM_SESSION_BYTES
        && session.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
    if ok { Ok(()) } else { Err(TicketError::Malformed) }
}

pub fn unix_now() -> Result<u64, TicketError> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .map_err(|_| TicketError::Clock)
}

#[cfg(test)]
#[path = "ticket_tests.rs"]
mod tests;
