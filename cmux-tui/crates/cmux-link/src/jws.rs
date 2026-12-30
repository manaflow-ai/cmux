//! The compact JWS checks shared by every token the Cloud keyset signs (the
//! Native link token and the carrier grant): the three-part shape, canonical
//! base64url, the `{alg, kid, typ}` header with `alg: EdDSA` and the expected
//! `typ`, a known kid, and the Ed25519 signature. Each refusal names its check
//! with the same reasons the link token always used.

use std::borrow::Cow;

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use ring::signature;
use serde::Deserialize;

use crate::keyset::Keyset;
use crate::token::{TokenRefusal, TokenRefused};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Header<'a> {
    #[serde(borrow)]
    alg: Cow<'a, str>,
    #[serde(borrow)]
    kid: Cow<'a, str>,
    #[serde(borrow)]
    typ: Cow<'a, str>,
}

const STACK_CLAIMS_DECODE_BYTES: usize = 1024;

/// Check `token`'s shape, header (`typ` must equal `typ`) and signature
/// against `keys`, then invoke `parse` on the decoded claims bytes (decoded on
/// the stack when <= 1 KiB). An unknown kid is [`TokenRefused::UnknownKey`],
/// so the keyset owner may make its bounded unknown-kid fetch.
pub(crate) fn with_verified_claims<T>(
    token: &str,
    typ: &str,
    keys: &Keyset,
    parse: impl FnOnce(&[u8]) -> Result<T, TokenRefusal>,
) -> Result<T, TokenRefusal> {
    use TokenRefused::Invalid;
    let no = TokenRefusal::new;
    let mut parts = token.split('.');
    let shape = || no(Invalid, "token_shape");
    let h = parts.next().ok_or_else(shape)?;
    let p = parts.next().ok_or_else(shape)?;
    let s = parts.next().ok_or_else(shape)?;
    if parts.next().is_some() {
        return Err(shape());
    }
    if h.is_empty() {
        return Err(no(Invalid, "header_encoding"));
    }
    // Decode the compact JWS header on the stack (typical headers are 50-140 bytes);
    // fall back to heap only for unusually large headers.
    let mut header_stack = [0u8; 256];
    let header_heap: Vec<u8>;
    let header_bytes: &[u8] = if h.len() <= 341 {
        let len = URL_SAFE_NO_PAD
            .decode_slice(h, &mut header_stack)
            .map_err(|_| no(Invalid, "header_encoding"))?;
        header_stack.get(..len).ok_or_else(|| no(Invalid, "header_encoding"))?
    } else {
        header_heap = decode(h).map_err(|k| no(k, "header_encoding"))?;
        &header_heap
    };
    let header: Header<'_> =
        serde_json::from_slice(header_bytes).map_err(|_| no(Invalid, "header_malformed"))?;
    if header.alg != "EdDSA" {
        return Err(no(Invalid, "header_alg"));
    }
    if header.typ != typ {
        return Err(no(Invalid, "header_typ"));
    }
    if !kid(&header.kid) {
        return Err(no(Invalid, "kid"));
    }
    let key =
        *keys.keys.get(header.kid.as_ref()).ok_or(no(TokenRefused::UnknownKey, "unknown_kid"))?;
    // 64 raw bytes in canonical unpadded base64url is always exactly 86 bytes.
    if s.len() != 86 {
        return Err(no(Invalid, "signature"));
    }
    let mut sig = [0u8; 64];
    if URL_SAFE_NO_PAD.decode_slice(s, &mut sig) != Ok(64) {
        return Err(no(Invalid, "signature"));
    }
    let signed =
        token.get(..h.len().saturating_add(1).saturating_add(p.len())).ok_or_else(shape)?;
    signature::UnparsedPublicKey::new(&signature::ED25519, key)
        .verify(signed.as_bytes(), &sig)
        .map_err(|_| no(Invalid, "signature"))?;
    if p.is_empty() {
        return Err(no(Invalid, "claims_encoding"));
    }
    let mut claims_stack = [0u8; STACK_CLAIMS_DECODE_BYTES];
    let claims_heap: Vec<u8>;
    let claims_bytes: &[u8] = if base64::decoded_len_estimate(p.len()) <= claims_stack.len() {
        let len = URL_SAFE_NO_PAD
            .decode_slice(p, &mut claims_stack)
            .map_err(|_| no(Invalid, "claims_encoding"))?;
        claims_stack.get(..len).ok_or_else(|| no(Invalid, "claims_encoding"))?
    } else {
        claims_heap = decode(p).map_err(|k| no(k, "claims_encoding"))?;
        &claims_heap
    };
    parse(claims_bytes)
}

/// Canonical, non-empty base64url without padding.
/// `URL_SAFE_NO_PAD` uses `DecodePaddingMode::RequireNone` and rejects non-zero trailing
/// bits (`decode_allow_trailing_bits == false`), so every accepted input is already canonical.
pub(crate) fn decode(value: &str) -> Result<Vec<u8>, TokenRefused> {
    if value.is_empty() {
        return Err(TokenRefused::Invalid);
    }
    URL_SAFE_NO_PAD.decode(value).map_err(|_| TokenRefused::Invalid)
}

/// A kid of 1 to 64 characters from `A-Z a-z 0-9 . _ -`.
pub(crate) fn kid(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 64
        && value.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// A keyset a verifier may hold: 1 or 2 valid kids and a 16-hex version.
pub(crate) fn valid_keys(keys: &Keyset) -> bool {
    (1..=2).contains(&keys.keys.len())
        && keys.keys.keys().all(|s| kid(s))
        && keys.version.len() == 16
        && keys.version.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Decodes a `jti` (16 random bytes in canonical unpadded base64url -> 22 chars) on the stack.
#[inline]
pub(crate) fn decode_jti(jti: &str) -> Option<[u8; 16]> {
    if jti.len() != 22 {
        return None;
    }
    let mut raw = [0u8; 16];
    (URL_SAFE_NO_PAD.decode_slice(jti, &mut raw) == Ok(16)).then_some(raw)
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use ring::rand::SystemRandom;
    use ring::signature::{Ed25519KeyPair, KeyPair as _};

    use super::*;

    fn sign_token(typ: &str, claims: &[u8]) -> (String, Keyset) {
        let rng = SystemRandom::new();
        let pkcs8 = Ed25519KeyPair::generate_pkcs8(&rng).unwrap();
        let pair = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
        let pub_bytes: [u8; 32] = pair.public_key().as_ref().try_into().unwrap();
        let header = format!(r#"{{"alg":"EdDSA","kid":"k1","typ":"{typ}"}}"#);
        let msg = format!(
            "{}.{}",
            URL_SAFE_NO_PAD.encode(header.as_bytes()),
            URL_SAFE_NO_PAD.encode(claims),
        );
        let sig = pair.sign(msg.as_bytes());
        let token = format!("{msg}.{}", URL_SAFE_NO_PAD.encode(sig.as_ref()));
        let mut keys = BTreeMap::new();
        keys.insert("k1".to_string(), pub_bytes);
        (token, Keyset { version: "0123456789abcdef".to_string(), keys })
    }

    #[test]
    fn with_verified_claims_handles_stack_and_heap_payloads() {
        for len in [2usize, 64, STACK_CLAIMS_DECODE_BYTES, STACK_CLAIMS_DECODE_BYTES + 256] {
            let mut payload = vec![b'a'; len];
            payload[0] = b'{';
            *payload.last_mut().unwrap() = b'}';
            let (token, keys) = sign_token("test+jwt", &payload);
            let got = with_verified_claims(&token, "test+jwt", &keys, |bytes| Ok(bytes.to_vec()))
                .expect("valid token");
            assert_eq!(got, payload, "mismatch for claims len={len}");
        }
    }
}
