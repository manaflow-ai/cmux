use aws_lc_rs::rand::SystemRandom;
use aws_lc_rs::signature::{Ed25519KeyPair, KeyPair as _, ML_DSA_87_SIGNING, PqdsaKeyPair};
use base64::Engine as _;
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
        Partner::new(self.classical_id(), self.pq_raw(), required)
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
            && aws_lc_rs::signature::UnparsedPublicKey::new(
                &aws_lc_rs::signature::ED25519,
                signer.raw(),
            )
            .verify(&payload, &b64.decode(&s.sig).unwrap())
            .is_ok()
    });
    assert!(opened);
}

#[test]
fn a_partner_under_the_wrong_id_fails_closed() {
    let signer = Signer::new();
    let mut partner = signer.partner(false);
    partner.id = "0000000000000000".to_owned();
    let partners = vec![partner];
    // A malformed partner must fail closed rather than silently falling back to classical-only.
    assert!(open_with_partners(&signer.classical_only(), &signer.trust(), &partners).is_err());
    assert!(open_with_partners(&signer.hybrid(), &signer.trust(), &partners).is_err());
}

#[test]
fn cross_key_classical_downgrade_is_refused_after_ratchet() {
    let s1 = Signer::new();
    let s2 = Signer::new();
    let trust = vec![(s1.classical_id(), s1.raw()), (s2.classical_id(), s2.raw())];
    let partners = vec![s1.partner(false)];
    // Before any hybrid file: either key opens classical-only during transition.
    assert!(open_with_partners(&s2.classical_only(), &trust, &partners).is_ok());
    // First hybrid file arms the ratchet for this trust domain.
    assert!(open_with_partners(&s1.hybrid(), &trust, &partners).is_ok());
    // Classical-only under a sibling key in the same keyring must now be refused.
    let err = open_with_partners(&s2.classical_only(), &trust, &partners).unwrap_err();
    assert!(err.contains("ML-DSA-87"), "{err}");
}

#[test]
fn cross_key_classical_downgrade_is_refused_when_any_key_requires_pq() {
    let s1 = Signer::new();
    let s2 = Signer::new();
    let trust = vec![(s1.classical_id(), s1.raw()), (s2.classical_id(), s2.raw())];
    let partners = vec![s1.partner(true)];
    let err = open_with_partners(&s2.classical_only(), &trust, &partners).unwrap_err();
    assert!(err.contains("ML-DSA-87"), "{err}");
}

#[test]
fn a_bad_ml_dsa_signature_never_falls_through_to_another_key() {
    let s1 = Signer::new();
    let s2 = Signer::new();
    let trust = vec![(s1.classical_id(), s1.raw()), (s2.classical_id(), s2.raw())];
    let partners = vec![s1.partner(false)];
    let mut bad_sig = s1.pq_sig(PAYLOAD);
    bad_sig[42] ^= 0xff;
    // Even with a valid classical signature from s2 alongside s1's tampered PQ signature, fail closed.
    let both = s1.envelope(vec![
        s1.classical_entry(PAYLOAD),
        s1.pq_entry(&bad_sig),
        s2.classical_entry(PAYLOAD),
    ]);
    assert!(open_with_partners(&both, &trust, &partners).is_err());
    // Even without s1's classical entry, a tampered PQ signature for a trusted partner fails closed.
    let sibling_only = s1.envelope(vec![s2.classical_entry(PAYLOAD), s1.pq_entry(&bad_sig)]);
    assert!(open_with_partners(&sibling_only, &trust, &partners).is_err());
}

#[test]
fn corrupt_ratchet_file_fails_closed_and_is_not_overwritten() {
    let dir = std::env::temp_dir().join(format!("cmux-pq-corrupt-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("ratchet.json");
    std::fs::write(&path, "{not valid json").unwrap();
    let mut ratchet = Ratchet::default();
    ratchet.load(path.clone());
    assert!(ratchet.armed("feedfacecafebeef"), "corrupt ratchet must fail closed");
    assert_eq!(
        std::fs::read_to_string(&path).unwrap(),
        "{not valid json",
        "corrupt ratchet file must not be overwritten with an empty armed set"
    );
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn duplicate_key_ids_and_excess_signatures_are_refused() {
    let signer = Signer::new();
    let dup =
        signer.envelope(vec![signer.classical_entry(PAYLOAD), signer.classical_entry(PAYLOAD)]);
    assert!(open(&dup, &signer.trust()).is_err());

    let mut many = Vec::new();
    for i in 0..40_u64 {
        many.push(json!({"key_id": format!("{i:016x}"), "sig": "AAAA"}));
    }
    many.push(signer.classical_entry(PAYLOAD));
    let flooded = signer.envelope(many);
    assert!(open(&flooded, &signer.trust()).is_err());
}

#[test]
fn multi_slot_ml_dsa_partners_rotate_without_rotating_ed25519() {
    let signer = Signer::new();
    let pq2 = PqdsaKeyPair::generate(&ML_DSA_87_SIGNING).unwrap();
    let pq2_raw = pq2.public_key().as_ref().to_vec();
    let pq2_id = key_id(&pq2_raw);
    let b64 = base64::engine::general_purpose::STANDARD;
    let doc = json!({"keys": [{
        "id": signer.classical_id(),
        "ed25519": b64.encode(signer.raw()),
        "ml_dsa_87": [
            {"id": key_id(&signer.pq_raw()), "key": b64.encode(signer.pq_raw()), "required": true},
            {"id": pq2_id, "key": b64.encode(&pq2_raw), "required": true},
        ],
    }]})
    .to_string();
    let partners = partners_from_json(&doc);
    assert_eq!(partners.len(), 2);
    let mut sig2 = vec![0; SIGNATURE_LEN];
    let n = pq2.sign(PAYLOAD, &mut sig2).unwrap();
    sig2.truncate(n);
    let body = signer.envelope(vec![
        signer.classical_entry(PAYLOAD),
        json!({"key_id": pq2_id, "alg": ALG, "sig": b64.encode(&sig2)}),
    ]);
    assert_eq!(open_with_partners(&body, &signer.trust(), &partners).unwrap(), PAYLOAD);
}

#[test]
fn shipped_partners_match_web_update_keys() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(
        "../../../Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/Resources/web-update-keys.json",
    );
    let Ok(text) = std::fs::read_to_string(&path) else { return };
    let mut from_json = parse_partners_json(&text).unwrap();
    let mut shipped = partners();
    from_json.sort_by(|a, b| (&a.classical_id, &a.id).cmp(&(&b.classical_id, &b.id)));
    shipped.sort_by(|a, b| (&a.classical_id, &a.id).cmp(&(&b.classical_id, &b.id)));
    assert_eq!(shipped, from_json, "hybrid::PARTNERS must equal web-update-keys.json");
}

/// The shipped partner is the public half of the production key: a signature that key made when it
/// was minted (tests/fixtures/production_ml_dsa_87_partner.json) verifies, and a changed message does not.
#[test]
fn the_shipped_partner_verifies_the_production_keys_signature() {
    let fixture: Value =
        serde_json::from_str(include_str!("../tests/fixtures/production_ml_dsa_87_partner.json"))
            .unwrap();
    let b64 = base64::engine::general_purpose::STANDARD;
    let signature = b64.decode(fixture["signature"].as_str().unwrap()).unwrap();
    let message = fixture["message"].as_str().unwrap().as_bytes();
    let partner = partners()
        .into_iter()
        .find(|p| p.id == fixture["key_id"].as_str().unwrap())
        .expect("hybrid::PARTNERS names the production ML-DSA-87 key");
    assert_eq!(partner.classical_id, fixture["classical_id"].as_str().unwrap());
    assert!(verify(&partner.key, message, &signature));
    assert!(!verify(&partner.key, b"another message", &signature));
}

#[test]
fn parse_partners_json_fails_closed_on_malformed_entries() {
    let signer = Signer::new();
    let b64 = base64::engine::general_purpose::STANDARD;
    for bad in [
        // Wrong id digest.
        json!({"keys": [{"id": signer.classical_id(), "ed25519": b64.encode(signer.raw()),
                         "ml_dsa_87": {"id": "0000000000000000", "key": b64.encode(signer.pq_raw())}}]}),
        // Truncated key.
        json!({"keys": [{"id": signer.classical_id(), "ed25519": b64.encode(signer.raw()),
                         "ml_dsa_87": {"id": key_id(&signer.pq_raw()), "key": b64.encode([1u8; 32])}}]}),
        // Empty partner array.
        json!({"keys": [{"id": signer.classical_id(), "ed25519": b64.encode(signer.raw()),
                         "ml_dsa_87": []}]}),
        // Non-bool required.
        json!({"keys": [{"id": signer.classical_id(), "ed25519": b64.encode(signer.raw()),
                         "ml_dsa_87": {"id": key_id(&signer.pq_raw()), "key": b64.encode(signer.pq_raw()), "required": "yes"}}]}),
    ] {
        assert!(parse_partners_json(&bad.to_string()).is_err(), "{bad}");
    }
}

#[test]
fn per_path_ratchet_persists_isolates_unions_and_fails_closed_on_corrupt() {
    let dir = std::env::temp_dir().join(format!("cmux-pq-per-path-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let path_a = dir.join("ratchet-a.json");
    let path_b = dir.join("ratchet-b.json");
    let s1 = Signer::new();
    let partners = vec![s1.partner(false)];
    // Arm ratchet A via hybrid envelope.
    assert!(
        crate::open_with_partners_and_ratchet(&s1.hybrid(), &s1.trust(), &partners, Some(&path_a))
            .is_ok()
    );
    // Ratchet A now refuses classical-only; ratchet B is still unarmed.
    assert!(
        crate::open_with_partners_and_ratchet(
            &s1.classical_only(),
            &s1.trust(),
            &partners,
            Some(&path_a)
        )
        .is_err()
    );
    assert!(
        crate::open_with_partners_and_ratchet(
            &s1.classical_only(),
            &s1.trust(),
            &partners,
            Some(&path_b)
        )
        .is_ok()
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        assert_eq!(std::fs::metadata(&path_a).unwrap().permissions().mode() & 0o777, 0o600);
    }
    // Concurrent union: another process writes a second key into path_a; next arm keeps both.
    let s2 = Signer::new();
    std::fs::write(&path_a, json!({"schema": 1, "armed": [s2.classical_id()]}).to_string())
        .unwrap();
    let s3 = Signer::new();
    assert!(
        crate::open_with_partners_and_ratchet(
            &s3.hybrid(),
            &s3.trust(),
            &[s3.partner(false)],
            Some(&path_a)
        )
        .is_ok()
    );
    let saved = std::fs::read_to_string(&path_a).unwrap();
    assert!(saved.contains(&s2.classical_id()) && saved.contains(&s3.classical_id()), "{saved}");
    // Corrupting path_b fails closed without overwriting it.
    std::fs::write(&path_b, "corrupt").unwrap();
    assert!(
        crate::open_with_partners_and_ratchet(
            &s1.classical_only(),
            &s1.trust(),
            &partners,
            Some(&path_b)
        )
        .is_err()
    );
    assert_eq!(std::fs::read_to_string(&path_b).unwrap(), "corrupt");
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn non_canonical_base64_and_duplicate_json_fields_are_refused() {
    let signer = Signer::new();
    let valid: Value = serde_json::from_slice(&signer.classical_only()).unwrap();
    // Duplicate "payload" field in JSON object.
    let dup_json = format!(
        r#"{{"schema":1,"payload":"{}","payload":"{}","signatures":{}}}"#,
        valid["payload"].as_str().unwrap(),
        valid["payload"].as_str().unwrap(),
        valid["signatures"]
    );
    assert!(open(dup_json.as_bytes(), &signer.trust()).is_err());
    // Non-canonical base64 trailing bits ("e31=" vs canonical "e30=" for "{}").
    let non_canon = json!({
        "schema": 1,
        "payload": "e31=",
        "signatures": valid["signatures"],
    });
    assert!(open(&serde_json::to_vec(&non_canon).unwrap(), &signer.trust()).is_err());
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
    ratchet.arm("0123456789abcdef").unwrap();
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

#[test]
fn ratchet_persistence_failure_symlink_and_duplicate_keys_fail_closed() {
    let dir =
        std::env::temp_dir().join(format!("cmux-pq-ratchet-hardening-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let signer = Signer::new();
    let partners = vec![signer.partner(false)];

    // Blocking parent path (a regular file where a directory is expected) makes persistence fail:
    // arming must fail closed rather than accepting without persisting.
    let blocker = dir.join("not-a-dir");
    std::fs::write(&blocker, b"x").unwrap();
    let unwritable = blocker.join("ratchet.json");
    assert!(
        crate::open_with_partners_and_ratchet(
            &signer.hybrid(),
            &signer.trust(),
            &partners,
            Some(&unwritable),
        )
        .is_err()
    );

    // Duplicate JSON keys in a ratchet file must fail closed (not accept the second "armed": []).
    let dup = dir.join("dup.json");
    std::fs::write(
        &dup,
        format!(r#"{{"schema":1,"armed":["{}"],"armed":[]}}"#, signer.classical_id()),
    )
    .unwrap();
    assert!(
        crate::open_with_partners_and_ratchet(
            &signer.classical_only(),
            &signer.trust(),
            &partners,
            Some(&dup),
        )
        .is_err()
    );

    #[cfg(unix)]
    {
        let target = dir.join("real.json");
        std::fs::write(&target, r#"{"schema":1,"armed":[]}"#).unwrap();
        let link = dir.join("link.json");
        std::os::unix::fs::symlink(&target, &link).unwrap();
        assert!(
            crate::open_with_partners_and_ratchet(
                &signer.classical_only(),
                &signer.trust(),
                &partners,
                Some(&link),
            )
            .is_err()
        );
    }

    // Cross-key mix-and-match: valid classical by K2 + valid PQ by P1 (partner of K1) must be
    // refused by enforce() when K1's partner is required.
    let s1 = Signer::new();
    let s2 = Signer::new();
    let mut trust = s1.trust();
    trust.extend(s2.trust());
    let mixed = s2.envelope(vec![s2.classical_entry(PAYLOAD), s1.pq_entry(&s1.pq_sig(PAYLOAD))]);
    let err = open_with_partners(&mixed, &trust, &[s1.partner(true)]).unwrap_err();
    assert!(err.contains("needs an ML-DSA-87 partner"), "{err}");

    std::fs::remove_dir_all(&dir).unwrap();
}
