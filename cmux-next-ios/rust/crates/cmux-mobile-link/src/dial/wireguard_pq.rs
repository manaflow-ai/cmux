//! Post-quantum WireGuard: an ML-KEM-1024 shared secret as the tunnel's preshared key
//! (PROTOCOL.md "Post-quantum key exchange").
//!
//! WireGuard's handshake (Noise IK) agrees its keys with X25519 alone; a recording of the tunnel
//! could be opened by whoever later breaks X25519 ("record now, decrypt later"). WireGuard mixes an
//! optional 32-byte preshared key into that handshake, so a preshared key that only an ML-KEM
//! exchange knows makes the tunnel's keys depend on both X25519 and ML-KEM-1024 (FIPS 203, the CNSA
//! 2.0 parameter set): the same construction as Mullvad's and Rosenpass's quantum-resistant tunnels.
//!
//! - The dialer (the phone) makes a fresh ML-KEM-1024 key pair per session and sends its
//!   encapsulation key as `pqKey` in `wg-init`.
//! - The answerer (the Mac) encapsulates to it, sends the ciphertext as `pqCiphertext` in
//!   `wg-resp`, and starts its tunnel with the derived preshared key.
//! - The dialer decapsulates and starts its tunnel with the same key.
//!
//! The key is HKDF-SHA256 of the ML-KEM shared secret, bound to the session id and both
//! WireGuard public keys, so it is good for this one tunnel only. Both ML-KEM values are public:
//! the exchange needs no secrecy from signaling, only that it is not changed in flight, as for the
//! WireGuard public keys beside them. A peer without either field (an older phone or Mac) keeps
//! the classical tunnel (timeline mark `wg_classical`); a ciphertext changed in flight makes the
//! WireGuard handshake fail, never a classical tunnel.
//!
//! What this guards: a passive recording of the tunnel (harvest now, decrypt later). What it does
//! not yet guard: an active attacker on signaling who strips `pqKey` from `wg-init`, so the Mac
//! takes the phone for an older one (stripping `pqCiphertext` fails the handshake instead). That attacker can already swap the WireGuard keys themselves, because
//! the phone's `auth` proof (v1) does not cover the tunnel; the fix for both is one proof over the
//! tunnel keys and this exchange, plus a per-Mac record that it answered with ML-KEM before.

use aws_lc_rs::kem::{Ciphertext, DecapsulationKey, EncapsulationKey, ML_KEM_1024};
use base64::Engine as _;
use zeroize::Zeroizing;

use super::DialError;

/// The length of an ML-KEM-1024 encapsulation key (FIPS 203, table 3).
pub const ENCAPSULATION_KEY_LEN: usize = 1568;
/// The length of an ML-KEM-1024 ciphertext.
pub const CIPHERTEXT_LEN: usize = 1568;
const SALT: &[u8] = b"cmux wireguard ml-kem-1024 psk v1";

/// What the keys are bound to: the session and both sides' WireGuard public keys.
pub struct Binding<'a> {
    pub session_id: &'a str,
    pub dialer: &'a [u8; 32],
    pub answerer: &'a [u8; 32],
}

/// The dialer's half: its decapsulation key, kept until the answer comes.
pub struct Offer {
    key: DecapsulationKey<aws_lc_rs::kem::AlgorithmId>,
    /// `pqKey`: the encapsulation key, base64.
    pub public: String,
}

fn b64(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

fn unb64(text: &str, len: usize, what: &str) -> Result<Vec<u8>, DialError> {
    base64::engine::general_purpose::STANDARD
        .decode(text)
        .ok()
        .filter(|bytes| bytes.len() == len)
        .ok_or_else(|| DialError::Unexpected(format!("bad ML-KEM-1024 {what}")))
}

fn failed(what: &str) -> DialError {
    DialError::Unexpected(format!("ML-KEM-1024 {what} failed"))
}

/// A fresh key pair for one session (the dialer).
pub fn offer() -> Result<Offer, DialError> {
    let key = DecapsulationKey::generate(&ML_KEM_1024).map_err(|_| failed("key generation"))?;
    let public = key.encapsulation_key().and_then(|ek| ek.key_bytes()).map_err(|_| failed("key export"))?;
    Ok(Offer { public: b64(public.as_ref()), key })
}

/// The answerer: encapsulates to the dialer's `pqKey`; `pqCiphertext` and the preshared key.
pub fn answer(pq_key: &str, binding: &Binding<'_>) -> Result<(String, Zeroizing<[u8; 32]>), DialError> {
    let bytes = unb64(pq_key, ENCAPSULATION_KEY_LEN, "key")?;
    let key = EncapsulationKey::new(&ML_KEM_1024, &bytes).map_err(|_| failed("key import"))?;
    let (ciphertext, secret) = key.encapsulate().map_err(|_| failed("encapsulation"))?;
    Ok((b64(ciphertext.as_ref()), derive(secret.as_ref(), binding)?))
}

impl Offer {
    /// The dialer: the preshared key from the answerer's `pqCiphertext`.
    pub fn finish(
        self,
        pq_ciphertext: &str,
        binding: &Binding<'_>,
    ) -> Result<Zeroizing<[u8; 32]>, DialError> {
        let bytes = unb64(pq_ciphertext, CIPHERTEXT_LEN, "ciphertext")?;
        let secret =
            self.key.decapsulate(Ciphertext::from(bytes.as_slice())).map_err(|_| failed("decapsulation"))?;
        derive(secret.as_ref(), binding)
    }
}

fn derive(secret: &[u8], binding: &Binding<'_>) -> Result<Zeroizing<[u8; 32]>, DialError> {
    use aws_lc_rs::hkdf::{HKDF_SHA256, Salt};
    let session = binding.session_id.as_bytes();
    let session_len = (session.len() as u64).to_be_bytes();
    let info: [&[u8]; 4] = [&session_len, session, binding.dialer, binding.answerer];
    let mut out = Zeroizing::new([0u8; 32]);
    Salt::new(HKDF_SHA256, SALT)
        .extract(secret)
        .expand(&info, HKDF_SHA256)
        .and_then(|okm| okm.fill(&mut out[..]))
        .map_err(|_| failed("key derivation"))?;
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn binding<'a>(session_id: &'a str, dialer: &'a [u8; 32], answerer: &'a [u8; 32]) -> Binding<'a> {
        Binding { session_id, dialer, answerer }
    }

    #[test]
    fn both_sides_derive_the_same_preshared_key() {
        let (d, a) = ([1u8; 32], [2u8; 32]);
        let offer = offer().unwrap();
        assert_eq!(base64::engine::general_purpose::STANDARD.decode(&offer.public).unwrap().len(), 1568);
        let (ciphertext, mac) = answer(&offer.public, &binding("s", &d, &a)).unwrap();
        assert_eq!(base64::engine::general_purpose::STANDARD.decode(&ciphertext).unwrap().len(), 1568);
        let phone = offer.finish(&ciphertext, &binding("s", &d, &a)).unwrap();
        assert_eq!(*phone, *mac);
        assert_ne!(*phone, [0u8; 32]);
    }

    #[test]
    fn the_key_is_bound_to_the_session_and_both_wireguard_keys() {
        let (d, a, other) = ([1u8; 32], [2u8; 32], [3u8; 32]);
        for wrong in
            [binding("t", &d, &a), binding("s", &other, &a), binding("s", &d, &other), binding("s", &a, &d)]
        {
            let offer = offer().unwrap();
            let (ciphertext, mac) = answer(&offer.public, &binding("s", &d, &a)).unwrap();
            assert_ne!(*offer.finish(&ciphertext, &wrong).unwrap(), *mac);
        }
    }

    #[test]
    fn a_changed_ciphertext_gives_another_key_never_the_same_one() {
        // ML-KEM rejects implicitly: a changed ciphertext decapsulates to an unrelated secret, so
        // the WireGuard handshake fails instead of linking.
        let (d, a) = ([1u8; 32], [2u8; 32]);
        let offer = offer().unwrap();
        let (ciphertext, mac) = answer(&offer.public, &binding("s", &d, &a)).unwrap();
        let mut bytes = base64::engine::general_purpose::STANDARD.decode(&ciphertext).unwrap();
        bytes[100] ^= 1;
        assert_ne!(*offer.finish(&b64(&bytes), &binding("s", &d, &a)).unwrap(), *mac);
    }

    #[test]
    fn a_malformed_key_or_ciphertext_is_refused() {
        let (d, a) = ([1u8; 32], [2u8; 32]);
        assert!(answer("not base64!", &binding("s", &d, &a)).is_err());
        assert!(answer(&b64(&[0u8; 1567]), &binding("s", &d, &a)).is_err());
        assert!(offer().unwrap().finish(&b64(&[0u8; 32]), &binding("s", &d, &a)).is_err());
    }

    /// NIST ACVP ML-KEM-1024 decapsulation vectors (tests/fixtures/ml_kem_1024_acvp.json): a valid
    /// ciphertext and a modified one (implicit rejection) give the expected shared secrets.
    #[test]
    fn nist_acvp_ml_kem_1024_decapsulation_known_answers() {
        let fixture: serde_json::Value =
            serde_json::from_str(include_str!("../../tests/fixtures/ml_kem_1024_acvp.json")).unwrap();
        let tests = fixture["tests"].as_array().unwrap();
        assert!(tests.iter().any(|t| t["reason"] == "modified ciphertext"));
        for t in tests {
            let hex = |key: &str| {
                let text = t[key].as_str().unwrap();
                (0..text.len())
                    .step_by(2)
                    .map(|i| u8::from_str_radix(&text[i..i + 2], 16).unwrap())
                    .collect::<Vec<u8>>()
            };
            let key = DecapsulationKey::new(&ML_KEM_1024, &hex("dk")).unwrap();
            let c = hex("c");
            let secret = key.decapsulate(Ciphertext::from(c.as_slice())).unwrap();
            assert_eq!(secret.as_ref(), hex("k").as_slice(), "tcId {}", t["tcId"]);
        }
    }
}
