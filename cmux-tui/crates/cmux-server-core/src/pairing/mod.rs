//! Pairing code, fingerprint words and QR payload (server.md 6.2).
//!
//! Code: 8 Crockford base32 symbols (40 bits) from 5 random bytes the caller
//! provides, shown as `7KQ4-M2XD`. Input is case-insensitive and accepts
//! `O` for `0` and `I`/`L` for `1`; `U` is refused. Words: 4 words from the
//! 2,048-word list, from the first 44 bits of SHA-256(install public key).
//! QR: `https://cmux.com/pair?c=<code>#fp=<first 16 base32 symbols of
//! SHA-256(pubkey)>`.

mod base32;
pub mod enrollment;
pub mod native;
mod words;

use sha2::{Digest, Sha256};
use std::fmt;

pub use base32::{ALPHABET, decode_symbol, encode_bits};
pub use words::{WORDLIST, word_count};

pub const CODE_LEN: usize = 8;
pub const FP_LEN: usize = 16;
pub const PAIR_URL: &str = "https://cmux.com/pair";

/// A pairing code: 8 canonical Crockford symbols.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct PairingCode([u8; CODE_LEN]);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CodeError {
    /// `U` is not a Crockford symbol (it is reserved).
    ReservedU,
    /// A character that is not a symbol, a hyphen or a space.
    Invalid(char),
    /// Not 8 symbols after removing hyphens and spaces.
    Length(usize),
}

impl PairingCode {
    pub fn from_random(bytes: [u8; 5]) -> PairingCode {
        let mut out = [0u8; CODE_LEN];
        base32::encode_bits_into(&bytes, &mut out);
        PairingCode(out)
    }

    /// The canonical form, as sent to the API and in the QR: `7KQ4M2XD`.
    pub fn as_str(&self) -> &str {
        // Both constructors store only ALPHABET bytes (ASCII), so this is
        // always Ok.
        std::str::from_utf8(&self.0).unwrap_or_default()
    }

    /// The display form: `7KQ4-M2XD`.
    pub fn display(&self) -> String {
        let (head, tail) = self.as_str().split_at_checked(4).unwrap_or_default();
        let mut out = String::with_capacity(CODE_LEN + 1);
        out.push_str(head);
        out.push('-');
        out.push_str(tail);
        out
    }

    /// Parses what a person typed or read aloud.
    pub fn normalize(input: &str) -> Result<PairingCode, CodeError> {
        let mut code = [0u8; CODE_LEN];
        let mut count = 0usize;
        for c in input.chars() {
            if c == '-' || c.is_whitespace() {
                continue;
            }
            let upper = c.to_ascii_uppercase();
            if upper == 'U' {
                return Err(CodeError::ReservedU);
            }
            let canonical = decode_symbol(upper).ok_or(CodeError::Invalid(c))?;
            if let Some(slot) = code.get_mut(count) {
                *slot = ALPHABET.get(usize::from(canonical)).copied().unwrap_or(b'0');
            }
            count = count.saturating_add(1);
        }
        if count != CODE_LEN {
            return Err(CodeError::Length(count));
        }
        Ok(PairingCode(code))
    }
}

impl fmt::Display for PairingCode {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let (head, tail) = self.as_str().split_at_checked(4).unwrap_or_default();
        f.write_str(head)?;
        f.write_str("-")?;
        f.write_str(tail)
    }
}

/// Four words from the first 44 bits of SHA-256(pubkey), 11 bits each.
pub fn fingerprint_words(pubkey: &[u8]) -> [&'static str; 4] {
    let digest = Sha256::digest(pubkey);
    let first = digest.as_slice().first_chunk::<8>().copied().unwrap_or([0u8; 8]);
    let bits = u64::from_be_bytes(first);
    let word = |shift: u32| {
        let index = usize::try_from((bits >> shift) & 0x7ff).unwrap_or(0);
        WORDLIST.get(index).copied().unwrap_or_default()
    };
    [word(53), word(42), word(31), word(20)]
}

/// The first 16 Crockford symbols (80 bits) of SHA-256(pubkey).
pub fn key_fingerprint(pubkey: &[u8]) -> String {
    encode_bits(&Sha256::digest(pubkey), FP_LEN)
}

pub fn qr_payload(code: &PairingCode, pubkey: &[u8]) -> String {
    let mut fp = [0u8; FP_LEN];
    base32::encode_bits_into(&Sha256::digest(pubkey), &mut fp);
    let mut out = String::with_capacity(
        PAIR_URL
            .len()
            .saturating_add(3)
            .saturating_add(CODE_LEN)
            .saturating_add(4)
            .saturating_add(FP_LEN),
    );
    out.push_str(PAIR_URL);
    out.push_str("?c=");
    out.push_str(code.as_str());
    out.push_str("#fp=");
    out.push_str(std::str::from_utf8(&fp).unwrap_or_default());
    out
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum QrError {
    /// Not `https://cmux.com/pair?c=…#fp=…`.
    Malformed,
    Code(CodeError),
    /// The fingerprint does not match the key the pairing record holds:
    /// the code was swapped (server.md 6.2 step 3).
    FingerprintMismatch,
}

/// Checks a scanned payload against the install key the pairing record
/// holds and returns the code. Symbols are compared after normalization.
pub fn verify_qr_fp(payload: &str, pubkey: &[u8]) -> Result<PairingCode, QrError> {
    let rest = payload
        .strip_prefix(PAIR_URL)
        .and_then(|r| r.strip_prefix("?c="))
        .ok_or(QrError::Malformed)?;
    let (code, fp) = rest.split_once("#fp=").ok_or(QrError::Malformed)?;
    if code.contains(['&', '#', '?']) || fp.contains(['&', '#', '?']) {
        return Err(QrError::Malformed);
    }
    let code = PairingCode::normalize(code).map_err(QrError::Code)?;
    let mut scanned = [0u8; FP_LEN];
    let mut count = 0usize;
    for c in fp.chars() {
        let v = decode_symbol(c.to_ascii_uppercase()).ok_or(QrError::Malformed)?;
        let Some(slot) = scanned.get_mut(count) else {
            return Err(QrError::Malformed);
        };
        *slot = ALPHABET.get(usize::from(v)).copied().unwrap_or(b'0');
        count = count.saturating_add(1);
    }
    if count != FP_LEN {
        return Err(QrError::Malformed);
    }
    let mut expected = [0u8; FP_LEN];
    base32::encode_bits_into(&Sha256::digest(pubkey), &mut expected);
    if scanned != expected {
        return Err(QrError::FingerprintMismatch);
    }
    Ok(code)
}
