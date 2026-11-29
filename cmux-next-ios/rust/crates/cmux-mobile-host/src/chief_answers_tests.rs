use super::*;
use ring::rand::SystemRandom;
use ring::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair, KeyPair};
use serde_json::json;

fn key() -> (EcdsaKeyPair, String) {
    let rng = SystemRandom::new();
    let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &rng).unwrap();
    let pair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, pkcs8.as_ref(), &rng).unwrap();
    let public = hex(pair.public_key().as_ref());
    (pair, public)
}

fn check(approval_key: &str) -> AnswerCheck {
    let trust = DeviceTrust {
        devices: vec![crate::pairing::TrustedDevice {
            id: "phone-1".into(),
            identity_key: "04".into(),
            approval_key: approval_key.into(),
            ..Default::default()
        }],
        denied: Vec::new(),
    };
    AnswerCheck {
        mac: "mac-1".into(),
        phone: "phone-1".into(),
        trust: watch::channel(Some(trust)).1,
        spent: Arc::default(),
    }
}

fn signed(pair: &EcdsaKeyPair, op: &Value, nonce: &str, expires: u64) -> Value {
    let digest = answer_digest(&op["answer"]);
    let bytes = message(&Parts {
        mac: "mac-1",
        approver: "phone-1",
        conversation: "conv_CHIEF",
        message_id: op["message_id"].as_str().unwrap(),
        part_index: op["part_index"].as_u64().unwrap(),
        nonce,
        expires_at: expires,
        answer: &digest,
    });
    let signature = pair.sign(&SystemRandom::new(), &bytes).unwrap();
    json!({"approver": "phone-1", "nonce": nonce, "expiresAt": expires, "signature": hex(signature.as_ref())})
}

#[test]
fn the_message_is_fixed() {
    // The same vector is in the phone's ChiefAnswerPayloadTests.
    let digest = answer_digest(&json!({"selections": {"q1": ["b", "a"]}, "note": "ok"}));
    assert_eq!(digest, "cb8e07eaf77edb7c15c3ceb327ec738655893099180928f4d3ce7d8958716d3e");
    let m = message(&Parts {
        mac: "mac-1",
        approver: "phone-1",
        conversation: "conv_A",
        message_id: "msg_B",
        part_index: 2,
        nonce: "n0n0n0n0n0n0n0n0",
        expires_at: 1_800_000_000,
        answer: &digest,
    });
    assert_eq!(&m[..28], b"cmux-mobile-chief-answer-v1\0");
    assert_eq!(
        hex(ring::digest::digest(&ring::digest::SHA256, &m).as_ref()),
        "efdb94cfaf0c3176d7286d56d9f43b3bc0320bfec0fa026689e51f3a3074b6fb"
    );
}

#[test]
fn only_this_phones_fresh_signature_over_this_answer_counts_once() {
    let (pair, public) = key();
    let check = check(&public);
    let op = json!({"kind": "question.answer", "message_id": "msg_Q", "part_index": 0,
                    "answer": {"selections": {"q": ["yes"]}}});
    let now = 1_800_000_000;
    let approval = signed(&pair, &op, "nonce-0123456789ab", now + 60);
    assert_eq!(
        check.verify_at("conv_CHIEF", &op, None, now).unwrap_err(),
        "a question answer needs the iPhone's Face ID approval (approval)"
    );
    assert!(check.verify_at("conv_CHIEF", &op, Some(&approval), now).is_ok());
    // Once.
    assert!(check.verify_at("conv_CHIEF", &op, Some(&approval), now).is_err());
    // Another answer, conversation or part is not what was signed.
    let fresh = signed(&pair, &op, "nonce-1123456789ab", now + 60);
    let mut other = op.clone();
    other["answer"] = json!({"selections": {"q": ["no"]}});
    assert!(check.verify_at("conv_CHIEF", &other, Some(&fresh), now).is_err());
    assert!(check.verify_at("conv_OTHER", &op, Some(&fresh), now).is_err());
    // Expired, or too long-lived.
    let late = signed(&pair, &op, "nonce-2123456789ab", now - 1);
    assert!(check.verify_at("conv_CHIEF", &op, Some(&late), now).is_err());
    let long = signed(&pair, &op, "nonce-3123456789ab", now + MAX_LIFETIME + 1);
    assert!(check.verify_at("conv_CHIEF", &op, Some(&long), now).is_err());
    // Another key, or another approver.
    let (stranger, _) = key();
    let forged = signed(&stranger, &op, "nonce-4123456789ab", now + 60);
    assert!(check.verify_at("conv_CHIEF", &op, Some(&forged), now).is_err());
    let mut named = signed(&pair, &op, "nonce-5123456789ab", now + 60);
    named["approver"] = json!("phone-2");
    assert!(check.verify_at("conv_CHIEF", &op, Some(&named), now).is_err());
    // The fresh one still counts.
    assert!(check.verify_at("conv_CHIEF", &op, Some(&fresh), now).is_ok());
}
