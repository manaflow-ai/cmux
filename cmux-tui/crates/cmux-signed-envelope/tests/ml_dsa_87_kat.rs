//! ML-DSA-87 known answers: NIST's ACVP vectors (FIPS 204) and an OpenSSL-signed file, so the
//! verifier the envelope uses agrees with the standard and with the signer CI runs.

use aws_lc_rs::signature::{KeyPair as _, ML_DSA_87_SIGNING, PqdsaKeyPair};
use base64::Engine as _;
use cmux_signed_envelope::hybrid;
use serde_json::Value;

fn fixture(name: &str) -> Value {
    let path = format!("{}/tests/fixtures/{name}", env!("CARGO_MANIFEST_DIR"));
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

fn hex(value: &Value) -> Vec<u8> {
    hex::decode(value.as_str().unwrap()).unwrap()
}

#[test]
fn nist_key_generation_vectors_give_their_public_keys() {
    let vectors = fixture("ml_dsa_87_acvp.json");
    let keygen = vectors["keygen"].as_array().unwrap();
    assert!(!keygen.is_empty());
    for case in keygen {
        let pair = PqdsaKeyPair::from_seed(&ML_DSA_87_SIGNING, &hex(&case["seed"])).unwrap();
        assert_eq!(
            pair.public_key().as_ref(),
            hex(&case["pk"]).as_slice(),
            "tcId {}",
            case["tcId"]
        );
    }
}

#[test]
fn nist_signature_vectors_check_or_fail_as_nist_says() {
    let vectors = fixture("ml_dsa_87_acvp.json");
    let cases = vectors["sigver"].as_array().unwrap();
    assert!(cases.iter().any(|c| c["testPassed"] == true));
    assert!(cases.iter().any(|c| c["testPassed"] == false));
    for case in cases {
        let ok =
            hybrid::verify(&hex(&case["pk"]), &hex(&case["message"]), &hex(&case["signature"]));
        assert_eq!(
            ok,
            case["testPassed"].as_bool().unwrap(),
            "tcId {} {}",
            case["tcId"],
            case["reason"]
        );
    }
}

#[test]
fn a_nist_signature_with_one_bit_flipped_fails() {
    let vectors = fixture("ml_dsa_87_acvp.json");
    let case =
        vectors["sigver"].as_array().unwrap().iter().find(|c| c["testPassed"] == true).unwrap();
    let mut sig = hex(&case["signature"]);
    sig[0] ^= 1;
    assert!(!hybrid::verify(&hex(&case["pk"]), &hex(&case["message"]), &sig));
}

#[test]
fn an_openssl_ml_dsa_87_signature_checks() {
    let file = fixture("openssl_ml_dsa_87.json");
    let b64 = base64::engine::general_purpose::STANDARD;
    let key = b64.decode(file["public_key"].as_str().unwrap()).unwrap();
    let payload = b64.decode(file["payload"].as_str().unwrap()).unwrap();
    let sig = b64.decode(file["signature"].as_str().unwrap()).unwrap();
    assert!(hybrid::verify(&key, &payload, &sig));
    assert!(!hybrid::verify(&key, b"another payload", &sig));
}
