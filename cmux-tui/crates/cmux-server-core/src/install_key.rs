//! The ES256 (P-256) install key of a cmux Cloud machine (plans/cmux-next
//! cloud-client-contract.md 1.7 "bind"; vm-image.md 6.3).
//!
//! The machine registers the public half as a JWK at bind and signs the
//! server's auth challenge (prefix + nonce) with the private half. A
//! signature is the fixed 64-byte `r || s` form, base64url without padding,
//! the same bytes WebCrypto's `ECDSA` with `SHA-256` returns.
//!
//! Pure except for the random source, which the caller passes in (ring's
//! ECDSA mixes randomness into every nonce).

use base64::Engine as _;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use ring::rand::SecureRandom;
use ring::signature::{
    ECDSA_P256_SHA256_FIXED, ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair, KeyPair,
    UnparsedPublicKey,
};
use serde_json::{Value, json};

pub use ring::rand::SystemRandom;

/// One ES256 key pair and its PKCS#8 encoding (what the machine stores).
pub struct InstallKey {
    pkcs8: Vec<u8>,
    pair: EcdsaKeyPair,
}

impl std::fmt::Debug for InstallKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        // Never print the private key.
        f.debug_struct("InstallKey").field("public_jwk", &self.public_jwk()).finish()
    }
}

impl InstallKey {
    /// A new random key.
    pub fn generate(rng: &dyn SecureRandom) -> Result<InstallKey, String> {
        let doc = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, rng)
            .map_err(|_| "install key: generation failed".to_owned())?;
        InstallKey::from_pkcs8(doc.as_ref(), rng)
    }

    /// The key stored as PKCS#8 bytes.
    pub fn from_pkcs8(pkcs8: &[u8], rng: &dyn SecureRandom) -> Result<InstallKey, String> {
        let pair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, pkcs8, rng)
            .map_err(|e| format!("install key: unreadable PKCS#8 ({e})"))?;
        Ok(InstallKey { pkcs8: pkcs8.to_vec(), pair })
    }

    pub fn pkcs8(&self) -> &[u8] {
        &self.pkcs8
    }

    /// The stored form: PKCS#8, base64url.
    pub fn pkcs8_base64url(&self) -> String {
        URL_SAFE_NO_PAD.encode(&self.pkcs8)
    }

    pub fn from_pkcs8_base64url(text: &str, rng: &dyn SecureRandom) -> Result<InstallKey, String> {
        let bytes = URL_SAFE_NO_PAD.decode(text).map_err(|_| "install key: not base64url")?;
        InstallKey::from_pkcs8(&bytes, rng)
    }

    /// `{"kty":"EC","crv":"P-256","x":…,"y":…}`: the public half only.
    pub fn public_jwk(&self) -> Value {
        let point = self.pair.public_key().as_ref();
        // An uncompressed SEC1 point: 0x04 || x (32) || y (32).
        let x = point.get(1..33).unwrap_or_default();
        let y = point.get(33..65).unwrap_or_default();
        json!({
            "kty": "EC",
            "crv": "P-256",
            "x": URL_SAFE_NO_PAD.encode(x),
            "y": URL_SAFE_NO_PAD.encode(y),
        })
    }

    /// DER SubjectPublicKeyInfo (id-ecPublicKey, prime256v1, uncompressed point).
    /// This public encoding is stable across PKCS#8 serialization and restarts.
    pub fn public_spki(&self) -> Vec<u8> {
        const PREFIX: [u8; 26] = [
            0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06,
            0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
        ];
        let pk = self.pair.public_key().as_ref();
        let mut der = Vec::with_capacity(PREFIX.len().saturating_add(pk.len()));
        der.extend_from_slice(&PREFIX);
        der.extend_from_slice(pk);
        der
    }

    /// ES256 over `message`: 64 bytes `r || s`, base64url.
    pub fn sign(&self, message: &[u8], rng: &dyn SecureRandom) -> Result<String, String> {
        let sig = self.pair.sign(rng, message).map_err(|_| "install key: signing failed")?;
        Ok(URL_SAFE_NO_PAD.encode(sig.as_ref()))
    }
}

/// Whether `signature` (base64url `r || s`) is an ES256 signature of
/// `message` by the public JWK `jwk` (what the server checks).
pub fn verify(jwk: &Value, message: &[u8], signature: &str) -> bool {
    if jwk.get("kty").and_then(Value::as_str) != Some("EC")
        || jwk.get("crv").and_then(Value::as_str) != Some("P-256")
        || signature.len() != 86
    {
        return false;
    }
    let Some(x_str) = jwk.get("x").and_then(Value::as_str) else { return false };
    let Some(y_str) = jwk.get("y").and_then(Value::as_str) else { return false };
    if x_str.len() != 43 || y_str.len() != 43 {
        return false;
    }
    let mut point = [0u8; 65];
    if let Some(first) = point.first_mut() {
        *first = 4;
    }
    let mut coord = [0u8; 34];
    if URL_SAFE_NO_PAD.decode_slice(x_str, &mut coord).ok() != Some(32) {
        return false;
    }
    if let (Some(dst), Some(src)) = (point.get_mut(1..33), coord.get(..32)) {
        dst.copy_from_slice(src);
    } else {
        return false;
    }
    if URL_SAFE_NO_PAD.decode_slice(y_str, &mut coord).ok() != Some(32) {
        return false;
    }
    if let (Some(dst), Some(src)) = (point.get_mut(33..65), coord.get(..32)) {
        dst.copy_from_slice(src);
    } else {
        return false;
    }
    let mut sig_buf = [0u8; 68];
    if URL_SAFE_NO_PAD.decode_slice(signature, &mut sig_buf).ok() != Some(64) {
        return false;
    }
    let Some(sig) = sig_buf.get(..64) else {
        return false;
    };
    UnparsedPublicKey::new(&ECDSA_P256_SHA256_FIXED, point).verify(message, sig).is_ok()
}

#[cfg(test)]
mod perf_parity_tests {
    use super::*;

    #[test]
    fn verify_and_public_spki_round_trip_and_reject_bad_shapes() {
        let rng = SystemRandom::new();
        let key = InstallKey::generate(&rng).expect("generate key");
        let jwk = key.public_jwk();
        let msg = b"cmux-server-core-verify-parity";
        let sig = key.sign(msg, &rng).expect("sign");
        assert!(verify(&jwk, msg, &sig));
        assert!(!verify(&jwk, b"wrong", &sig));
        assert!(!verify(&jwk, msg, "short"));
        assert!(!verify(&json!({"kty": "RSA"}), msg, &sig));
        let spki = key.public_spki();
        assert_eq!(spki.len(), 91);
        assert_eq!(&spki[26..], key.pair.public_key().as_ref());
    }
}
