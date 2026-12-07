//! Regression tests for Dec 2026 cryptographic advisories:
//! - snow 0.10.2 / 0.10.3 (Dec 1, 2026): GHSA-hxgq-9wwm-g797 (CipherState rollback on handshake
//!   error) and GHSA-5396-6p4r-5hxg (malformed key length validation in Builder::build_*).
//! - rustls 0.23.47 (Dec 2, 2026): version gate via `ServerConfig::check_quic()` (added in
//!   0.23.47 alongside the TLS 1.3 EndOfEarlyData record-boundary fix / GHSA-2mjx-qc3c-rqvc and
//!   RFC 9001 QUIC `max_early_data_size == 0` rejection).

use std::sync::Arc;

use cmux_remote::crypto::{NOISE_XX_PROTOCOL, StaticIdentity};
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use snow::error::InitStage;
use snow::params::NoiseParams;

fn make_xx_pair_after_msg2() -> (snow::HandshakeState, snow::HandshakeState) {
    let params: NoiseParams = NOISE_XX_PROTOCOL.parse().unwrap();
    let init_id = StaticIdentity::generate().unwrap();
    let resp_id = StaticIdentity::generate().unwrap();

    let mut initiator = snow::Builder::new(params.clone())
        .local_private_key(init_id.private_key())
        .unwrap()
        .build_initiator()
        .unwrap();
    let mut responder = snow::Builder::new(params)
        .local_private_key(resp_id.private_key())
        .unwrap()
        .build_responder()
        .unwrap();

    let mut buf = [0_u8; 256];
    let mut out = [0_u8; 256];

    let len = initiator.write_message(&[], &mut buf).unwrap();
    responder.read_message(&buf[..len], &mut out).unwrap();

    let len = responder.write_message(&[], &mut buf).unwrap();
    initiator.read_message(&buf[..len], &mut out).unwrap();

    (initiator, responder)
}

#[test]
fn snow_noise_xx_write_retry_restores_cipherstate() {
    let (mut initiator, mut responder) = make_xx_pair_after_msg2();
    let payload = b"cmux-remote-hello-payload-for-ghsa-hxgq-9wwm-g797";

    // Too small for encrypted static key (48) + payload + tag (16): fails after encrypting `s` and
    // running `se` MixKey. Without the 0.10.2 fix, CipherState is not rewound, causing AEAD
    // key/nonce reuse on retry and breaking responder decryption.
    let mut too_small = [0_u8; 64];
    assert!(initiator.write_message(payload, &mut too_small).is_err());

    let mut full = [0_u8; 256];
    let len = initiator.write_message(payload, &mut full).unwrap();

    let mut decoded = [0_u8; 256];
    let decoded_len = responder
        .read_message(&full[..len], &mut decoded)
        .expect("responder must decrypt retried Noise_XX message 3");
    assert_eq!(&decoded[..decoded_len], payload);
}

#[test]
fn snow_noise_xx_read_retry_restores_cipherstate() {
    let (mut initiator, mut responder) = make_xx_pair_after_msg2();
    let payload = b"cmux-remote-hello-payload-for-read-rollback";

    let mut msg3 = [0_u8; 256];
    let len = initiator.write_message(payload, &mut msg3).unwrap();

    // Flip a bit in the payload authentication tag (after the encrypted static key has decrypted
    // and `se` MixKey has run). Without the 0.10.2 fix, CipherState stays mutated and the genuine
    // message 3 can never be read.
    let mut corrupted = msg3[..len].to_vec();
    *corrupted.last_mut().unwrap() ^= 0x01;
    let mut out = [0_u8; 256];
    assert!(responder.read_message(&corrupted, &mut out).is_err());

    let decoded_len = responder
        .read_message(&msg3[..len], &mut out)
        .expect("responder must still accept genuine Noise_XX message 3 after corrupted copy");
    assert_eq!(&out[..decoded_len], payload);
}

#[test]
fn snow_builder_rejects_malformed_key_lengths() {
    let params: NoiseParams = NOISE_XX_PROTOCOL.parse().unwrap();

    // GHSA-5396-6p4r-5hxg: on snow 0.10.0, a 31-byte X25519 private key is silently zero-padded
    // into a different key and accepted, while a 33-byte private key or 57-byte remote public key
    // panics inside build(). snow 0.10.3 returns Init(ValidateKeyLengths) for all of them.
    let short_priv = [7_u8; 31];
    let long_priv = [7_u8; 33];
    assert!(
        matches!(
            snow::Builder::new(params.clone())
                .local_private_key(&short_priv)
                .and_then(|builder| builder.build_initiator()),
            Err(snow::Error::Init(InitStage::ValidateKeyLengths))
        ),
        "snow 0.10.3+ must reject a 31-byte X25519 private key with ValidateKeyLengths"
    );
    assert!(
        matches!(
            snow::Builder::new(params)
                .local_private_key(&long_priv)
                .and_then(|builder| builder.build_initiator()),
            Err(snow::Error::Init(InitStage::ValidateKeyLengths))
        ),
        "snow 0.10.3+ must reject a 33-byte X25519 private key with ValidateKeyLengths"
    );

    let ik_params: NoiseParams = "Noise_IK_25519_ChaChaPoly_SHA256".parse().unwrap();
    let valid_priv = StaticIdentity::generate().unwrap();
    let oversized_remote = [9_u8; 57];
    assert!(
        matches!(
            snow::Builder::new(ik_params)
                .local_private_key(valid_priv.private_key())
                .and_then(|builder| builder.remote_public_key(&oversized_remote))
                .and_then(|builder| builder.build_initiator()),
            Err(snow::Error::Init(InitStage::ValidateKeyLengths))
        ),
        "snow 0.10.3+ must reject a 57-byte X25519 remote public key with ValidateKeyLengths"
    );
}

#[test]
fn rustls_0_23_47_server_config_check_quic_enforces_tls13() {
    let cert = rcgen::generate_simple_self_signed(vec!["localhost".to_owned()]).unwrap();
    let cert_der = CertificateDer::from(cert.cert.der().to_vec());
    let key_der = PrivateKeyDer::try_from(cert.signing_key.serialize_der()).unwrap();

    #[allow(deprecated)]
    let provider = Arc::new(rustls::crypto::ring::default_provider());

    let tls12_only = rustls::ServerConfig::builder_with_provider(Arc::clone(&provider))
        .with_protocol_versions(&[&rustls::version::TLS12])
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(vec![cert_der.clone()], key_der.clone_key())
        .unwrap();

    // Compile-time & behavior gate for rustls >= 0.23.47 (which introduced check_quic() alongside
    // the TLS 1.3 EndOfEarlyData record-boundary fix and RFC 9001 early-data ticket check).
    assert!(
        tls12_only.check_quic().is_err(),
        "QUIC suitability check must reject a TLS 1.2-only ServerConfig"
    );

    let tls13 = rustls::ServerConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(vec![cert_der], key_der)
        .unwrap();
    assert!(
        tls13.check_quic().is_ok(),
        "QUIC suitability check must accept a TLS 1.3 ServerConfig"
    );
}
