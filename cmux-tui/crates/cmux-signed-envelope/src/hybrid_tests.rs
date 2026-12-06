use aws_lc_rs::signature::{KeyPair as _, ML_DSA_87_SIGNING, PqdsaKeyPair};
use base64::Engine as _;
use ring::rand::SystemRandom;
use ring::signature::{Ed25519KeyPair, KeyPair as _};
use serde_json::{Value, json};

use super::*;
use crate::{Key, open, open_with_partners};

const PAYLOAD: &[u8] = br#"{"schema":1,"purpose":"cmux-test","seq":1}"#;

struct Signer {
    classical: Ed25519KeyPair,
    pq: PqdsaKeyPair,
}

impl Signer {
    fn new() -> Self {
        let pkcs8 = Ed25519KeyPair::generate_pkcs8(&SystemRandom::new()).unwrap();
        Self {
            classical: Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap(),
            pq: PqdsaKeyPair::generate(&ML_DSA_87_SIGNING).unwrap(),
        }
    }

    fn classical_id(&self) -> String {
        crate::key_id(&self.raw())
    }

    fn raw(&self) -> [u8; 32] {
        self.classical.public_key().as_ref().try_into().unwrap()
    }

    fn trust(&self) -> Vec<Key> {
        vec![(self.classical_id(), self.raw())]
    }

    fn pq_raw(&self) -> Vec<u8> {
        self.pq.public_key().as_ref().to_vec()
    }

    fn partner(&self, required: bool) -> Partner {
        Partner {
            classical_id: self.classical_id(),
            id: key_id(&self.pq_raw()),
            key: self.pq_raw(),
            required,
        }
    }

    fn pq_sig(&self, payload: &[u8]) -> Vec<u8> {
        let mut sig = vec![0; SIGNATURE_LEN];
        let n = self.pq.sign(payload, &mut sig).unwrap();
        sig.truncate(n);
        sig
    }

    fn classical_entry(&self, payload: &[u8]) -> Value {
        let b64 = base64::engine::general_purpose::STANDARD;
        json!({"key_id": self.classical_id(), "sig": b64.encode(self.classical.sign(payload).as_ref())})
    }

    fn pq_entry(&self, sig: &[u8]) -> Value {
        let b64 = base64::engine::general_purpose::STANDARD;
        json!({"key_id": key_id(&self.pq_raw()), "alg": ALG, "sig": b64.encode(sig)})
    }

    fn envelope(&self, signatures: Vec<Value>) -> Vec<u8> {
        let b64 = base64::engine::general_purpose::STANDARD;
        serde_json::to_vec(
            &json!({"schema": 1, "payload": b64.encode(PAYLOAD), "signatures": signatures}),
        )
        .unwrap()
    }

    fn hybrid(&self) -> Vec<u8> {
        self.envelope(vec![self.classical_entry(PAYLOAD), self.pq_entry(&self.pq_sig(PAYLOAD))])
    }

    fn classical_only(&self) -> Vec<u8> {
        self.envelope(vec![self.classical_entry(PAYLOAD)])
    }
}

#[test]
fn a_hybrid_file_opens_with_both_signatures_checked() {
    let signer = Signer::new();
    let partners = vec![signer.partner(true)];
    assert_eq!(open_with_partners(&signer.hybrid(), &signer.trust(), &partners).unwrap(), PAYLOAD);
}

#[test]
fn a_required_partner_refuses_a_file_with_the_ml_dsa_signature_stripped() {
    let signer = Signer::new();
    let partners = vec![signer.partner(true)];
    let refused =
        open_with_partners(&signer.classical_only(), &signer.trust(), &partners).unwrap_err();
    assert!(refused.contains("ML-DSA-87"), "{refused}");
}

#[test]
fn a_bad_ml_dsa_signature_refuses_even_when_ed25519_checks() {
    let signer = Signer::new();
    let partners = vec![signer.partner(false)];
    let mut sig = signer.pq_sig(PAYLOAD);
    sig[100] ^= 1;
    let body = signer.envelope(vec![signer.classical_entry(PAYLOAD), signer.pq_entry(&sig)]);
    let refused = open_with_partners(&body, &signer.trust(), &partners).unwrap_err();
    assert!(refused.contains("does not check"), "{refused}");
}

#[test]
fn an_ml_dsa_signature_over_other_bytes_refuses() {
    let signer = Signer::new();
    let partners = vec![signer.partner(false)];
    let body = signer
        .envelope(vec![signer.classical_entry(PAYLOAD), signer.pq_entry(&signer.pq_sig(b"other"))]);
    assert!(open_with_partners(&body, &signer.trust(), &partners).is_err());
}

#[test]
fn the_ratchet_arms_on_the_first_hybrid_file_and_never_lets_go() {
    let signer = Signer::new();
    let partners = vec![signer.partner(false)];
    // Before any hybrid file: the transition still takes the ed25519-only file.
    assert!(open_with_partners(&signer.classical_only(), &signer.trust(), &partners).is_ok());
    assert!(!ratchet_armed(&signer.classical_id()));
    assert!(open_with_partners(&signer.hybrid(), &signer.trust(), &partners).is_ok());
    assert!(ratchet_armed(&signer.classical_id()));
    let refused =
        open_with_partners(&signer.classical_only(), &signer.trust(), &partners).unwrap_err();
    assert!(refused.contains("signed with ML-DSA-87 before"), "{refused}");
}

#[test]
fn a_key_with_no_partner_opens_as_before() {
    let signer = Signer::new();
    assert!(open(&signer.classical_only(), &signer.trust()).is_ok());
    // Its hybrid file opens too: an unknown post-quantum entry is skipped, as an old reader does.
    assert!(open(&signer.hybrid(), &signer.trust()).is_ok());
}

#[test]
fn an_ml_dsa_signature_alone_never_opens_a_file() {
    let signer = Signer::new();
    let partners = vec![signer.partner(true)];
    let body = signer.envelope(vec![signer.pq_entry(&signer.pq_sig(PAYLOAD))]);
    assert!(open_with_partners(&body, &signer.trust(), &partners).is_err());
}

#[test]
fn a_reader_without_hybrid_support_still_opens_a_hybrid_file() {
    // The shape a reader built before this file parses: `key_id` and `sig`, unknown fields
    // ignored, any trusted ed25519 signature opens.
    #[derive(serde::Deserialize)]
    struct OldEnvelope {
        payload: String,
        signatures: Vec<OldSignature>,
    }
    #[derive(serde::Deserialize)]
    struct OldSignature {
        key_id: String,
        sig: String,
    }
    let signer = Signer::new();
    let old: OldEnvelope = serde_json::from_slice(&signer.hybrid()).unwrap();
    let b64 = base64::engine::general_purpose::STANDARD;
    let payload = b64.decode(old.payload).unwrap();
    let opened = old.signatures.iter().any(|s| {
        s.key_id == signer.classical_id()
            && ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, signer.raw())
                .verify(&payload, &b64.decode(&s.sig).unwrap())
                .is_ok()
    });
    assert!(opened);
}

#[test]
fn a_partner_under_the_wrong_id_is_not_trusted() {
    let signer = Signer::new();
    let mut partner = signer.partner(true);
    partner.id = "0000000000000000".to_owned();
    let partners = vec![partner];
    // The bad row was dropped, so the key has no partner and the classical file opens.
    assert!(open_with_partners(&signer.classical_only(), &signer.trust(), &partners).is_ok());
}

#[test]
fn a_keys_file_names_its_partners() {
    let signer = Signer::new();
    let b64 = base64::engine::general_purpose::STANDARD;
    let json = json!({"keys": [{
        "id": signer.classical_id(),
        "ed25519": b64.encode(signer.raw()),
        "ml_dsa_87": {"id": key_id(&signer.pq_raw()), "key": b64.encode(signer.pq_raw()), "required": true},
    }]})
    .to_string();
    assert_eq!(partners_from_json(&json), vec![signer.partner(true)]);
}

#[test]
fn the_ratchet_file_keeps_its_keys_across_runs() {
    // Its own Ratchet, not the process one: other tests arm that one while this runs.
    let dir = std::env::temp_dir().join(format!("cmux-pq-ratchet-{}", std::process::id()));
    let path = dir.join("ratchet.json");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(&path, r#"{"schema":1,"armed":["feedfacecafebeef"]}"#).unwrap();
    let mut ratchet = Ratchet::default();
    ratchet.load(path.clone());
    assert!(ratchet.armed("feedfacecafebeef"));
    ratchet.arm("0123456789abcdef");
    let text = std::fs::read_to_string(&path).unwrap();
    assert!(text.contains("feedfacecafebeef") && text.contains("0123456789abcdef"), "{text}");
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn a_partner_passed_for_one_call_does_not_hold_for_the_next() {
    let signer = Signer::new();
    let partners = vec![signer.partner(true)];
    assert!(open_with_partners(&signer.classical_only(), &signer.trust(), &partners).is_err());
    assert!(open(&signer.classical_only(), &signer.trust()).is_ok());
}

#[test]
fn an_ml_dsa_entry_without_its_alg_is_refused() {
    let signer = Signer::new();
    let partners = vec![signer.partner(false)];
    let b64 = base64::engine::general_purpose::STANDARD;
    let entry =
        json!({"key_id": key_id(&signer.pq_raw()), "sig": b64.encode(signer.pq_sig(PAYLOAD))});
    let body = signer.envelope(vec![signer.classical_entry(PAYLOAD), entry]);
    assert!(open_with_partners(&body, &signer.trust(), &partners).is_err());
}

#[test]
fn shipped_partners_are_well_formed() {
    let b64 = base64::engine::general_purpose::STANDARD;
    for (classical_id, id, key, _) in PARTNERS {
        let key = b64.decode(key).unwrap();
        assert_eq!(key.len(), PUBLIC_KEY_LEN, "{id}");
        assert_eq!(key_id(&key), *id);
        assert_eq!(classical_id.len(), 16);
    }
}
