use super::*;

fn key() -> Vec<u8> {
    (0u8..32).collect()
}

const NONCE: [u8; NONCE_LEN] = [0xa5; NONCE_LEN];
/// The same vector the Swift side tests (`FrontendInstallKeyTests`).
const VECTOR: &str = "1878e5949b7e511bb06b3f98939beabd11626e5519834bb0fa371420cecb6793";

#[test]
fn hello_proof_matches_the_shared_vector() {
    assert_eq!(hello_proof(&key(), "inst_test-01", &NONCE), VECTOR);
    assert!(verify_hello_proof(&key(), "inst_test-01", &NONCE, VECTOR));
    assert!(verify_hello_proof(&key(), "inst_test-01", &NONCE, &VECTOR.to_uppercase()));
}

#[test]
fn hex_unhex_and_policy_check_differential_parity() {
    // Round-trip all 256 byte values through LUT hex and unhex (lower + upper).
    let all_bytes: [u8; 256] = std::array::from_fn(|i| u8::try_from(i).unwrap_or(0));
    let encoded = hex(&all_bytes);
    assert_eq!(encoded.len(), 512);
    assert_eq!(unhex::<256>(&encoded), Some(all_bytes));
    assert_eq!(unhex::<256>(&encoded.to_uppercase()), Some(all_bytes));
    assert_eq!(unhex::<32>(&encoded[..63]), None);
    assert_eq!(unhex::<32>(&format!("{}zz", &encoded[..62])), None);

    // Proof parity across install ids and invalid inputs.
    assert!(!verify_hello_proof(&key(), "", &NONCE, VECTOR));
    assert!(!verify_hello_proof(&key(), "bad/id", &NONCE, VECTOR));
    assert!(!verify_hello_proof(&key(), "inst_test-01", &NONCE, "not-hex"));
    let p2 = hello_proof(&key(), "inst_a-Z_09", &NONCE);
    assert!(verify_hello_proof(&key(), "inst_a-Z_09", &NONCE, &p2));

    // Reference parse_origin and ListenerPolicy::check parity across edge cases.
    let origins = [
        ("http://127.0.0.1:7319", Some("http://127.0.0.1:7319")),
        ("  HTTP://LOCALHOST.:80/  ", Some("http://localhost")),
        ("HTTPS://APP.CMUX.DEV:443/", Some("https://app.cmux.dev")),
        ("wss://example.com:443", Some("wss://example.com")),
        ("ws://[::1]:80/", Some("ws://[::1]")),
        ("http://[::1]:7319", Some("http://[::1]:7319")),
        ("FILE://", Some("file://")),
        ("http://", None),
        ("null", None),
        ("http://user@127.0.0.1:7319", None),
        ("http://127.0.0.1:7319/path", None),
        ("http://::1:7319", None),
        ("http://[::1].:7319", None),
    ];
    for (raw, expected) in origins {
        assert_eq!(crate::parse_origin(raw).as_deref(), expected, "parse_origin({raw:?})");
    }

    let policy = crate::ListenerPolicy::loopback(7319)
        .with_host("MacBook.Tailnet.ts.net.")
        .with_origin("https://APP.CMUX.DEV:443/")
        .with_origin("http://127.0.0.1:5173")
        .with_origin("file://");
    assert_eq!(policy.check(&["127.0.0.1:7319"], &["http://127.0.0.1:7319"]), Ok(()));
    assert_eq!(policy.check(&["LOCALHOST.:7319"], &["HTTP://LOCALHOST.:7319/"]), Ok(()));
    assert_eq!(policy.check(&["[::1]:7319"], &["http://[::1]:7319"]), Ok(()));
    assert_eq!(policy.check(&["macbook.tailnet.ts.net:7319"], &["https://app.cmux.dev"]), Ok(()));
    assert_eq!(policy.check(&["127.0.0.1:7319"], &["HTTP://127.0.0.1:5173/"]), Ok(()));
    assert_eq!(policy.check(&["127.0.0.1:7319"], &["FILE://"]), Ok(()));
    assert_eq!(policy.check(&["127.0.0.1:7319"], &["null"]), Err(crate::Refusal::NullOrigin));
    assert_eq!(
        policy.check(&["127.0.0.1:7319"], &["http://127.0.0.1:80"]),
        Err(crate::Refusal::ForeignOrigin)
    );
    assert_eq!(
        policy.check(&["evil.example:7319"], &["http://127.0.0.1:7319"]),
        Err(crate::Refusal::ForeignHost)
    );
    let port80 = crate::ListenerPolicy::loopback(80);
    assert_eq!(port80.check(&["localhost"], &["http://localhost:80"]), Ok(()));
    assert_eq!(port80.check(&["localhost"], &["http://localhost"]), Ok(()));
}

#[test]
fn hmac_sha256_matches_rfc4231_and_hmac_crate_across_key_lengths() {
    use hmac::{Hmac, Mac};

    // RFC 4231 Test Case 1 (20-byte key)
    assert_eq!(
        hex(&hmac_sha256(&[0x0b; 20], b"Hi There")),
        "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"
    );
    // RFC 4231 Test Case 2 (short ASCII key)
    assert_eq!(
        hex(&hmac_sha256(b"Jefe", b"what do ya want for nothing?")),
        "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
    );
    // RFC 4231 Test Case 6 (131-byte key > 64-byte SHA-256 block size)
    assert_eq!(
        hex(&hmac_sha256(&[0xaa; 131], b"Test Using Larger Than Block-Size Key - Hash Key First")),
        "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"
    );

    // Differential parity against RustCrypto `hmac::Hmac<Sha256>` around block boundaries.
    let msg = b"cmux-local-auth differential parity payload";
    for key_len in [0usize, 1, 16, 31, 32, 33, 63, 64, 65, 96, 128, 131, 200] {
        let k: Vec<u8> = (0..key_len).map(|i| u8::try_from(i % 251).unwrap_or(0)).collect();
        let mut ref_mac = <Hmac<Sha256> as Mac>::new_from_slice(&k).expect("valid key");
        ref_mac.update(msg);
        let expected: [u8; 32] = ref_mac.finalize().into_bytes().into();
        assert_eq!(hmac_sha256(&k, msg), expected, "key_len={key_len}");
    }
}
