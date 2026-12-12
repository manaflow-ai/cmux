//! vault-v2's KEM against the draft's published test vector (known answers, byte for byte), and the wraps built on
//! it: sizes, round trips, every changed byte refused, keys of the wrong suite or shape refused.

use hpke::aead::AesGcm256;
use hpke::kdf::HkdfSha384;
use hpke::{Deserializable, Kem, OpModeR, OpModeS, Serializable};
use serde_json::Value;

use crate::crypto::{self, CryptoError, DeviceKey, Sealed, Suite, VaultKey};
use crate::hybrid::{self, MlKem1024P384};

const VECTOR: &str = include_str!("../testdata/hpke-pq-mlkem1024p384.json");

fn vector() -> Value {
    serde_json::from_str(VECTOR).unwrap()
}

fn hex(value: &Value) -> Vec<u8> {
    let text = value.as_str().unwrap();
    (0..text.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(text.get(i..i + 2).unwrap(), 16).unwrap())
        .collect()
}

/// A "random" source that hands out fixed bytes, as the vector's derandomized encap does with `ikmE`.
struct Fixed(Vec<u8>, usize);

impl hpke::rand_core::RngCore for Fixed {
    fn next_u32(&mut self) -> u32 {
        unreachable!()
    }
    fn next_u64(&mut self) -> u64 {
        unreachable!()
    }
    fn fill_bytes(&mut self, out: &mut [u8]) {
        out.copy_from_slice(&self.0[self.1..self.1 + out.len()]);
        self.1 += out.len();
    }
}

impl hpke::rand_core::CryptoRng for Fixed {}

#[test]
fn hybrid_kem_matches_the_draft_test_vector() {
    let v = vector();
    let ids: Vec<Option<u64>> =
        ["mode", "kem_id", "kdf_id", "aead_id"].iter().map(|k| v[*k].as_u64()).collect();
    assert_eq!(ids, [Some(0), Some(0x51), Some(2), Some(2)]);
    assert_eq!(hybrid::KEM_ID, 0x0051);

    // DeriveKeyPair(ikmR) gives skRm (the seed), and the seed expands to pkRm.
    let (sk, pk) = MlKem1024P384::derive_keypair(&hex(&v["ikmR"]));
    assert_eq!(sk.to_bytes().as_slice(), hex(&v["skRm"]));
    assert_eq!(pk.to_bytes().as_slice(), hex(&v["pkRm"]));
    let sk = <MlKem1024P384 as Kem>::PrivateKey::from_bytes(&hex(&v["skRm"])).unwrap();
    assert_eq!(sk.public().to_bytes().as_slice(), hex(&v["pkRm"]));
    let pk = <MlKem1024P384 as Kem>::PublicKey::from_bytes(&hex(&v["pkRm"])).unwrap();

    // Encap with ikmE (32 bytes of ML-KEM randomness, then the P-384 scalar) gives enc and the shared secret;
    // decap of enc gives the same secret.
    let ikm_e = hex(&v["ikmE"]);
    assert_eq!(ikm_e.len(), 80);
    let (shared, enc) = MlKem1024P384::encap(&pk, None, &mut Fixed(ikm_e.clone(), 0)).unwrap();
    assert_eq!(enc.to_bytes().as_slice(), hex(&v["enc"]));
    assert_eq!(shared.0.as_slice(), hex(&v["shared_secret"]));
    let enc = <MlKem1024P384 as Kem>::EncappedKey::from_bytes(&hex(&v["enc"])).unwrap();
    assert_eq!(
        MlKem1024P384::decap(&sk, None, &enc).unwrap().0.as_slice(),
        hex(&v["shared_secret"])
    );

    // The whole HPKE context (KEM 0x0051, HKDF-SHA384, AES-256-GCM): every encryption in order, both ways, and
    // every export.
    let info = hex(&v["info"]);
    let (sender_enc, mut sender) = hpke::setup_sender::<AesGcm256, HkdfSha384, MlKem1024P384, _>(
        &OpModeS::Base,
        &pk,
        &info,
        &mut Fixed(ikm_e, 0),
    )
    .unwrap();
    assert_eq!(sender_enc.to_bytes().as_slice(), hex(&v["enc"]));
    let mut receiver = hpke::setup_receiver::<AesGcm256, HkdfSha384, MlKem1024P384>(
        &OpModeR::Base,
        &sk,
        &enc,
        &info,
    )
    .unwrap();
    let encryptions = v["encryptions"].as_array().unwrap();
    assert_eq!(encryptions.len(), 10);
    for e in encryptions {
        let (aad, pt, ct) = (hex(&e["aad"]), hex(&e["pt"]), hex(&e["ct"]));
        assert_eq!(sender.seal(&pt, &aad).unwrap(), ct);
        assert_eq!(receiver.open(&ct, &aad).unwrap(), pt);
    }
    let exports = v["exports"].as_array().unwrap();
    assert!(!exports.is_empty());
    for x in exports {
        let mut out = vec![0_u8; usize::try_from(x["L"].as_u64().unwrap()).unwrap()];
        receiver.export(&hex(&x["exporter_context"]), &mut out).unwrap();
        assert_eq!(out, hex(&x["exported_value"]));
    }
}

#[test]
fn a_changed_ciphertext_or_key_does_not_decap_to_the_same_secret() {
    let v = vector();
    let sk = <MlKem1024P384 as Kem>::PrivateKey::from_bytes(&hex(&v["skRm"])).unwrap();
    let good = hex(&v["shared_secret"]);
    let enc = hex(&v["enc"]);
    // A byte of the ML-KEM ciphertext (implicit rejection: another secret), a byte of the P-384 point (refused or
    // another secret).
    for at in [0, 1567, 1569, 1664] {
        let mut changed = enc.clone();
        changed[at] ^= 1;
        let changed = <MlKem1024P384 as Kem>::EncappedKey::from_bytes(&changed).unwrap();
        if let Ok(secret) = MlKem1024P384::decap(&sk, None, &changed) {
            assert_ne!(secret.0.as_slice(), good, "byte {at}");
        }
    }
    // Wrong sizes are refused before any math.
    assert!(<MlKem1024P384 as Kem>::EncappedKey::from_bytes(&enc[..1664]).is_err());
    assert!(<MlKem1024P384 as Kem>::PublicKey::from_bytes(&hex(&v["pkRm"])[1..]).is_err());
    assert!(<MlKem1024P384 as Kem>::PrivateKey::from_bytes(&[0_u8; 31]).is_err());
}

#[test]
fn a_public_key_off_the_curve_or_out_of_range_is_refused() {
    let pk = hex(&vector()["pkRm"]);
    // The P-384 point: a compressed-form tag, a changed y, a changed x (both off the curve).
    for (at, value) in [(1568, 0x02_u8), (1664, 0x00), (1600, 0x5a)] {
        let mut changed = pk.clone();
        changed[at] ^= value.max(1);
        assert!(<MlKem1024P384 as Kem>::PublicKey::from_bytes(&changed).is_err(), "byte {at}");
    }
    // FIPS 203's modulus check: a first coefficient of 0xFFF (above q = 3329).
    let mut changed = pk;
    changed[0] = 0xFF;
    changed[1] |= 0x0F;
    assert!(<MlKem1024P384 as Kem>::PublicKey::from_bytes(&changed).is_err());
}

#[test]
fn a_new_device_key_is_post_quantum_and_keeps_its_shape() {
    let key = DeviceKey::generate().unwrap();
    assert_eq!(key.suite(), Suite::MlKem1024P384);
    assert!(key.suite().post_quantum());
    assert_eq!(key.public_bytes().len(), crypto::V2_PUBLIC_SIZE);
    assert_eq!(key.public_bytes().len(), 1667);
    assert_eq!(&key.public_bytes()[..2], &[0x00, 0x51]);
    assert_eq!(key.private_bytes().len(), crypto::V2_PRIVATE_SIZE);
    assert_eq!(key.x25519_private(), None);
    // The stored form comes back as the same key.
    let back = DeviceKey::from_private(key.private_bytes()).unwrap();
    assert_eq!(back.public_bytes(), key.public_bytes());
    assert_eq!(crypto::safety_code(back.public_bytes()), crypto::safety_code(key.public_bytes()));
    // No key byte in a Debug.
    let debug = format!("{key:?}");
    assert!(debug.contains("MlKem1024P384") && debug.len() < 80, "{debug}");
    // Two keys differ.
    assert_ne!(DeviceKey::generate().unwrap().public_bytes(), key.public_bytes());

    let old = DeviceKey::generate_x25519().unwrap();
    assert_eq!(old.suite(), Suite::X25519);
    assert_eq!((old.public_bytes().len(), old.private_bytes().len()), (32, 32));
    assert!(old.x25519_private().is_some());
    assert_eq!(
        DeviceKey::from_private(old.private_bytes()).unwrap().public_bytes(),
        old.public_bytes()
    );
}

#[test]
fn stored_keys_of_no_known_shape_are_refused() {
    let key = DeviceKey::generate().unwrap();
    let mut wrong_tag = key.private_bytes().to_vec();
    wrong_tag[1] = 0x50;
    for bad in [&[][..], &[0_u8; 31], &[0_u8; 33], &wrong_tag, &key.private_bytes()[..33]] {
        assert_eq!(
            DeviceKey::from_private(bad).unwrap_err(),
            CryptoError::BadKey,
            "{} bytes",
            bad.len()
        );
    }
    assert_eq!(Suite::of_public(&[0_u8; 1665]), None);
    assert_eq!(Suite::of_public(&key.public_bytes()[1..]), None);
    let mut wrong_tag = key.public_bytes().to_vec();
    wrong_tag[0] = 1;
    assert_eq!(Suite::of_public(&wrong_tag), None);
}

#[test]
fn a_v2_wrap_opens_only_for_its_device_vault_and_epoch() {
    let vk = VaultKey::generate().unwrap();
    let device = DeviceKey::generate().unwrap();
    let wrap = crypto::wrap_key(&vk, "personal", "dev_a", device.public_bytes(), 3).unwrap();
    assert_eq!(wrap.enc.len(), crypto::V2_ENC_SIZE);
    assert_eq!(wrap.ct.len(), 32 + 16);
    let opened = crypto::unwrap_key(&device, "personal", "dev_a", 3, &wrap).unwrap();
    assert_eq!(opened.as_bytes(), vk.as_bytes());

    // Moved to another device id, vault or epoch.
    for (vault, id, epoch) in
        [("personal", "dev_b", 3), ("team:team_x", "dev_a", 3), ("personal", "dev_a", 4)]
    {
        assert_eq!(
            crypto::unwrap_key(&device, vault, id, epoch, &wrap).unwrap_err(),
            CryptoError::OpenFailed
        );
    }
    // Another device's key.
    let other = DeviceKey::generate().unwrap();
    assert!(crypto::unwrap_key(&other, "personal", "dev_a", 3, &wrap).is_err());
    // Any changed byte: the ML-KEM ciphertext, the P-384 point, the AEAD ciphertext and tag.
    for at in [0, 800, 1567, 1568, 1600, 1664] {
        let mut enc = wrap.enc.clone();
        enc[at] ^= 0x01;
        let changed = Sealed { enc, ct: wrap.ct.clone() };
        assert!(
            crypto::unwrap_key(&device, "personal", "dev_a", 3, &changed).is_err(),
            "enc byte {at}"
        );
    }
    for at in [0, 31, 32, 47] {
        let mut ct = wrap.ct.clone();
        ct[at] ^= 0x80;
        let changed = Sealed { enc: wrap.enc.clone(), ct };
        assert!(
            crypto::unwrap_key(&device, "personal", "dev_a", 3, &changed).is_err(),
            "ct byte {at}"
        );
    }
    // A cut enc.
    let cut = Sealed { enc: wrap.enc[..1600].to_vec(), ct: wrap.ct.clone() };
    assert_eq!(
        crypto::unwrap_key(&device, "personal", "dev_a", 3, &cut).unwrap_err(),
        CryptoError::OpenFailed
    );
}

#[test]
fn a_wrap_of_one_suite_never_opens_as_the_other() {
    let vk = VaultKey::generate().unwrap();
    let new = DeviceKey::generate().unwrap();
    let old = DeviceKey::generate_x25519().unwrap();
    let to_new = crypto::wrap_key(&vk, "personal", "dev_a", new.public_bytes(), 1).unwrap();
    let to_old = crypto::wrap_key(&vk, "personal", "dev_a", old.public_bytes(), 1).unwrap();
    assert_eq!((to_new.enc.len(), to_old.enc.len()), (1665, 32));
    assert!(crypto::unwrap_key(&old, "personal", "dev_a", 1, &to_new).is_err());
    assert!(crypto::unwrap_key(&new, "personal", "dev_a", 1, &to_old).is_err());
    assert_eq!(
        crypto::unwrap_key(&old, "personal", "dev_a", 1, &to_old).unwrap().as_bytes(),
        vk.as_bytes()
    );
    // A public key of neither shape takes no wrap.
    assert_eq!(
        crypto::wrap_key(&vk, "personal", "dev_a", &new.public_bytes()[..1666], 1).unwrap_err(),
        CryptoError::BadKey
    );
}

#[test]
fn a_delivery_seals_to_either_suite_of_daemon_key() {
    for daemon in [DeviceKey::generate().unwrap(), DeviceKey::generate_x25519().unwrap()] {
        let sealed =
            crypto::seal_delivery(daemon.public_bytes(), "vm_x", "A", 7, b"value").unwrap();
        let opened =
            crypto::open_delivery(daemon.private_bytes(), "vm_x", "A", 7, &sealed).unwrap();
        assert_eq!(opened.as_slice(), b"value");
        assert!(crypto::open_delivery(daemon.private_bytes(), "vm_x", "A", 8, &sealed).is_err());
    }
}

/// Client cost of each suite, per operation (`cargo test --release -p cmux-vault-e2e -- --ignored --nocapture
/// crypto_cost`): a wrap is sealed once per device per rotation or approve, opened once per vault operation.
#[test]
#[ignore = "a measurement, not a check: run it by name"]
fn crypto_cost_per_suite() {
    let time = |runs: u32, mut f: Box<dyn FnMut()>| {
        let start = std::time::Instant::now();
        for _ in 0..runs {
            f();
        }
        start.elapsed().as_secs_f64() * 1e6 / f64::from(runs)
    };
    let vk = VaultKey::generate().unwrap();
    for (suite, make) in [
        ("v1 X25519", DeviceKey::generate_x25519 as fn() -> Result<DeviceKey, CryptoError>),
        ("v2 MLKEM1024-P384", DeviceKey::generate),
    ] {
        let key = make().unwrap();
        let public = key.public_bytes().to_vec();
        let wrap = crypto::wrap_key(&vk, "personal", "dev_a", &public, 1).unwrap();
        let keygen = time(200, Box::new(move || drop(make().unwrap())));
        let seal = time(200, {
            let (vk, public) = (vk.clone(), public.clone());
            Box::new(move || drop(crypto::wrap_key(&vk, "personal", "dev_a", &public, 1).unwrap()))
        });
        let open = time(200, {
            let wrap = wrap.clone();
            let private = key.private_bytes().to_vec();
            Box::new(move || {
                let key = DeviceKey::from_private(&private).unwrap();
                drop(crypto::unwrap_key(&key, "personal", "dev_a", 1, &wrap).unwrap());
            })
        });
        let line = serde_json::json!({
            "suite": suite,
            "keygen_us": keygen.round(),
            "wrap_us": seal.round(),
            "unwrap_with_key_load_us": open.round(),
            "rotation_64_devices_wraps_ms": (seal * 64.0 / 1000.0 * 10.0).round() / 10.0,
            "public_key_bytes": public.len(),
            "enc_bytes": wrap.enc.len(),
            "wrap_ct_bytes": wrap.ct.len(),
        });
        println!("VAULT_CRYPTO_COST {line}");
    }
}

/// Encap draws P-384 scalar candidates until one is in `[1, n-1]`, at most 4: a candidate of all 0xFF (above n) or of
/// zeros is passed over, and four bad draws end in `EncapError` instead of a weak or zero scalar.
#[test]
fn encap_passes_over_scalars_outside_the_group_and_stops_after_four() {
    let (sk, pk) = MlKem1024P384::derive_keypair(&[9_u8; 32]);
    let mut one = [0_u8; 48];
    one[47] = 1;
    let mut bytes = vec![3_u8; 32];
    bytes.extend_from_slice(&[0xFF; 48]);
    bytes.extend_from_slice(&[0; 48]);
    bytes.extend_from_slice(&one);
    let mut rng = Fixed(bytes, 0);
    let (shared, enc) = MlKem1024P384::encap(&pk, None, &mut rng).unwrap();
    assert_eq!(rng.1, 32 + 3 * 48, "it read the two bad candidates and stopped at the good one");
    assert_eq!(MlKem1024P384::decap(&sk, None, &enc).unwrap().0, shared.0);

    let mut bad = vec![3_u8; 32];
    for _ in 0..4 {
        bad.extend_from_slice(&[0xFF; 48]);
    }
    assert_eq!(hybrid::ENCAP_RANDOM_MAX, bad.len());
    let refused = MlKem1024P384::encap(&pk, None, &mut Fixed(bad, 0));
    assert!(matches!(refused, Err(hpke::HpkeError::EncapError)));
}
