use super::super::FILES;
use super::*;
use aws_lc_rs::signature::{KeyPair as _, ML_DSA_87_SIGNING, PqdsaKeyPair};
use base64::Engine as _;
use cmux_signed_envelope::hybrid::{ALG, Partner, SIGNATURE_LEN, key_id as pq_key_id};
use futures::future::BoxFuture;
use ring::rand::SystemRandom;
use ring::signature::{Ed25519KeyPair, KeyPair as _};
use serde_json::json;
use std::collections::HashMap;

const KEY: &str = "0123456789abcdef0123456789abcdef01234567";
const COMMIT: &str = "89abcdef0123456789abcdef0123456789abcdef";
const CHANNEL: &str = "feat-cmux-next";
const TARGET: &str = "x86_64-unknown-linux-musl";
const NOW: u64 = 1_800_000_000;

struct MapFetch(HashMap<String, Result<Vec<u8>, String>>);

impl Fetch for MapFetch {
    fn get<'a>(&'a self, url: &'a str, _max: usize) -> BoxFuture<'a, Result<Vec<u8>, String>> {
        let answer =
            self.0.get(url).cloned().unwrap_or_else(|| Err("the server answered 404".to_owned()));
        Box::pin(async move { answer })
    }
}

fn make_ed25519() -> (Ed25519KeyPair, String, [u8; 32]) {
    let rng = SystemRandom::new();
    let doc = Ed25519KeyPair::generate_pkcs8(&rng).unwrap();
    let kp = Ed25519KeyPair::from_pkcs8(doc.as_ref()).unwrap();
    let raw: [u8; 32] = kp.public_key().as_ref().try_into().unwrap();
    let id = cmux_signed_envelope::key_id(&raw);
    (kp, id, raw)
}

fn make_ml_dsa_87(classical_id: &str, required: bool) -> (PqdsaKeyPair, Partner) {
    let kp = PqdsaKeyPair::generate(&ML_DSA_87_SIGNING).unwrap();
    let raw = kp.public_key().as_ref().to_vec();
    let id = pq_key_id(&raw);
    let partner = Partner { classical_id: classical_id.to_owned(), id, key: raw, required };
    (kp, partner)
}

fn sign_envelope(
    payload: &[u8],
    ed: (&str, &Ed25519KeyPair),
    pq: Option<(&str, &PqdsaKeyPair)>,
) -> Vec<u8> {
    let b64 = base64::engine::general_purpose::STANDARD;
    let mut sigs = vec![json!({
        "key_id": ed.0,
        "sig": b64.encode(ed.1.sign(payload).as_ref()),
    })];
    if let Some((pq_id, pq_kp)) = pq {
        let mut buf = vec![0u8; SIGNATURE_LEN];
        let n = pq_kp.sign(payload, &mut buf).unwrap();
        buf.truncate(n);
        sigs.push(json!({
            "key_id": pq_id,
            "alg": ALG,
            "sig": b64.encode(&buf),
        }));
    }
    serde_json::to_vec(&json!({
        "schema": 1,
        "payload": b64.encode(payload),
        "signatures": sigs,
    }))
    .unwrap()
}

fn signed_payload(channel: &str, purpose: &str, expires_at: u64, with_tui: bool) -> Vec<u8> {
    let mut binaries = serde_json::Map::new();
    binaries.insert(format!("cmux-tui-acpmux-{TARGET}"), json!("1".repeat(64)));
    binaries.insert("cmux-tui-rd-x86_64-unknown-linux-gnu".to_owned(), json!("2".repeat(64)));
    if with_tui {
        binaries.insert(format!("cmux-tui-{TARGET}"), json!("3".repeat(64)));
    }
    serde_json::to_vec(&json!({
        "schema": 1,
        "purpose": purpose,
        "channel": channel,
        "published_at": NOW - 60,
        "expires_at": expires_at,
        "key": KEY,
        "commit": COMMIT,
        "binaries": binaries,
    }))
    .unwrap()
}

fn unsigned_channel() -> Vec<u8> {
    serde_json::to_vec(&json!({
        "key": KEY,
        "commit": COMMIT,
        "binaries": { format!("cmux-tui-acpmux-{TARGET}"): "1".repeat(64) },
    }))
    .unwrap()
}

#[tokio::test]
async fn signed_hybrid_channel_arms_ratchets_and_blocks_downgrade_and_tampering() {
    let dir = tempfile::tempdir().unwrap();
    let (ed_kp, ed_id, ed_raw) = make_ed25519();
    let (pq_kp, partner) = make_ml_dsa_87(&ed_id, false);
    let keys = vec![(ed_id.clone(), ed_raw)];
    let partners = vec![partner.clone()];
    let signed_url = signed_channel_url(CHANNEL).unwrap();
    let legacy_url = channel_url(CHANNEL).unwrap();

    // 1. Tampered signed envelope NEVER falls back to unsigned channel.
    let mut bad_files = HashMap::new();
    bad_files.insert(
        signed_url.clone(),
        Ok(br#"{"schema":1,"payload":"e30=","signatures":[]}"#.to_vec()),
    );
    bad_files.insert(legacy_url.clone(), Ok(unsigned_channel()));
    let err = fetch_channel(dir.path(), &MapFetch(bad_files), CHANNEL, &keys, &partners, NOW)
        .await
        .unwrap_err();
    assert!(err.contains("no valid signature"), "{err}");

    // 2. Wrong channel, wrong purpose, and expired payload are refused.
    for (chan, purp, exp, label) in [
        ("other", ACPMUX_CHANNEL_PURPOSE, NOW + 3600, "wrong channel"),
        (CHANNEL, "cmux-linux-release", NOW + 3600, "wrong purpose"),
        (CHANNEL, ACPMUX_CHANNEL_PURPOSE, NOW - 1, "expired"),
    ] {
        let p = signed_payload(chan, purp, exp, true);
        let env = sign_envelope(&p, (&ed_id, &ed_kp), Some((&partner.id, &pq_kp)));
        assert!(
            parse_signed_channel(
                &env,
                &keys,
                &partners,
                CHANNEL,
                NOW,
                Some(&pq_ratchet_path(dir.path()))
            )
            .is_err(),
            "{label} must be refused"
        );
    }

    // 3. Valid hybrid signed envelope succeeds and arms both PQ and signed-channel ratchets.
    let good_payload = signed_payload(CHANNEL, ACPMUX_CHANNEL_PURPOSE, NOW + 3600, true);
    let good_hybrid = sign_envelope(&good_payload, (&ed_id, &ed_kp), Some((&partner.id, &pq_kp)));
    let mut good_files = HashMap::new();
    good_files.insert(signed_url.clone(), Ok(good_hybrid));
    good_files.insert(legacy_url.clone(), Ok(unsigned_channel()));
    let (feed, from_signed) =
        fetch_channel(dir.path(), &MapFetch(good_files), CHANNEL, &keys, &partners, NOW)
            .await
            .unwrap();
    assert!(from_signed);
    assert_eq!(feed.commit, COMMIT);
    assert!(pq_ratchet_path(dir.path()).is_file());
    assert!(upgrade_ratchet_path(dir.path()).is_file());

    // 4. Classical-only signed envelope is now refused by the armed PQ ratchet.
    let classical_only = sign_envelope(&good_payload, (&ed_id, &ed_kp), None);
    let mut classical_files = HashMap::new();
    classical_files.insert(signed_url.clone(), Ok(classical_only));
    assert!(
        fetch_channel(dir.path(), &MapFetch(classical_files), CHANNEL, &keys, &partners, NOW)
            .await
            .is_err()
    );

    // 5. Stripping .signed.json to 404 after arming refuses unsigned fallback.
    let mut stripped_files = HashMap::new();
    stripped_files.insert(legacy_url.clone(), Ok(unsigned_channel()));
    let err = fetch_channel(dir.path(), &MapFetch(stripped_files), CHANNEL, &keys, &partners, NOW)
        .await
        .unwrap_err();
    assert!(err.contains("refusing downgrade to unsigned"), "{err}");

    // 6. Corrupt signed-channel ratchet fails closed on unsigned fallback.
    let corrupt_dir = tempfile::tempdir().unwrap();
    std::fs::write(upgrade_ratchet_path(corrupt_dir.path()), b"corrupt").unwrap();
    let mut legacy_only = HashMap::new();
    legacy_only.insert(legacy_url, Ok(unsigned_channel()));
    assert!(
        fetch_channel(corrupt_dir.path(), &MapFetch(legacy_only), CHANNEL, &keys, &partners, NOW)
            .await
            .is_err()
    );
}

#[tokio::test]
async fn signed_channel_without_tui_digest_refuses_unsigned_sha256_fallback() {
    let dir = tempfile::tempdir().unwrap();
    let tui_bin = dir.path().join("cmux-tui");
    std::fs::write(&tui_bin, b"old").unwrap();

    let payload = signed_payload(CHANNEL, ACPMUX_CHANNEL_PURPOSE, NOW + 3600, false);
    let feed = Channel::parse(&payload).unwrap();
    let source = Ok(super::super::tui::TuiSource::of(&feed, TARGET, true));
    let mut files = HashMap::new();
    let sha_url = format!("{FILES}/tree/{KEY}/cmux-tui-{TARGET}.sha256");
    let bin_url = format!("{FILES}/tree/{KEY}/cmux-tui-{TARGET}");
    let new_bin = b"forged-tui";
    files.insert(sha_url, Ok(crate::sha256::sha256_hex(new_bin).into_bytes()));
    files.insert(bin_url, Ok(new_bin.to_vec()));

    let outcome = super::super::tui::refresh(&tui_bin, &MapFetch(files), &source, TARGET).await;
    match outcome {
        super::super::tui::TuiOutcome::Failed(why) => {
            assert!(why.contains("refusing unsigned .sha256"), "{why}");
        }
        other => panic!("expected Failed refusal, got {other:?}"),
    }
    assert_eq!(std::fs::read(&tui_bin).unwrap(), b"old");
}
