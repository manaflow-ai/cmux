use std::fs;

use aws_lc_rs::signature::{KeyPair as _, ML_DSA_87_SIGNING, PqdsaKeyPair};
use base64::Engine as _;
use cmux_signed_envelope::hybrid::{ALG, Partner, SIGNATURE_LEN, key_id as pq_key_id};
use ring::signature::{Ed25519KeyPair, KeyPair as _};
use serde_json::json;

use super::{TEAM_SIGNED_PURPOSE, fetch_team_signed_completion};

#[test]
fn team_signed_completion_envelope_arms_ratchet_and_refuses_unsigned_downgrade() {
    let tree = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    let completion = json!({
        "schema": 1,
        "purpose": TEAM_SIGNED_PURPOSE,
        "key": tree,
        "team": "ABCDEF1234",
        "files": {}
    });
    let completion_bytes = serde_json::to_vec(&completion).unwrap();

    let b64 = base64::engine::general_purpose::STANDARD;
    let ed = Ed25519KeyPair::from_seed_unchecked(&[9u8; 32]).unwrap();
    let raw_ed: [u8; 32] = ed.public_key().as_ref().try_into().unwrap();
    let ed_id = cmux_signed_envelope::key_id(&raw_ed);
    let keys = vec![(ed_id.clone(), raw_ed)];
    let pq = PqdsaKeyPair::generate(&ML_DSA_87_SIGNING).unwrap();
    let pq_raw = pq.public_key().as_ref().to_vec();
    let partner = Partner {
        classical_id: ed_id.clone(),
        id: pq_key_id(&pq_raw),
        key: pq_raw,
        required: false,
    };
    let partners = [partner.clone()];
    let sign_env = |payload: &[u8], with_pq: bool| -> Vec<u8> {
        let mut sigs = vec![json!({
            "key_id": ed_id,
            "sig": b64.encode(ed.sign(payload).as_ref()),
        })];
        if with_pq {
            let mut buf = vec![0u8; SIGNATURE_LEN];
            let n = pq.sign(payload, &mut buf).unwrap();
            buf.truncate(n);
            sigs.push(json!({
                "key_id": partner.id,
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
    };

    let root = tempfile::tempdir().unwrap();
    let base = format!("file://{}/", root.path().display());
    let team_dir = root.path().join("tree").join(tree).join("team-signed");
    fs::create_dir_all(&team_dir).unwrap();
    fs::write(team_dir.join("completion.json"), &completion_bytes).unwrap();
    let signed_path = team_dir.join("completion.signed.json");
    let state = tempfile::tempdir().unwrap();

    // 1. Tampered completion.signed.json refuses instead of falling back to unsigned completion.json.
    fs::write(&signed_path, br#"{"schema":1,"payload":"e30=","signatures":[]}"#).unwrap();
    assert!(fetch_team_signed_completion(&base, tree, state.path(), &keys, &partners).is_err());

    // 2. Wrong purpose is refused.
    let mut wrong = completion.clone();
    wrong["purpose"] = json!("cmux-mac-live-update");
    fs::write(&signed_path, sign_env(&serde_json::to_vec(&wrong).unwrap(), true)).unwrap();
    assert!(fetch_team_signed_completion(&base, tree, state.path(), &keys, &partners).is_err());

    // 3. Valid hybrid envelope succeeds and arms both PQ and upgrade ratchets.
    fs::write(&signed_path, sign_env(&completion_bytes, true)).unwrap();
    let got =
        fetch_team_signed_completion(&base, tree, state.path(), &keys, &partners).unwrap().unwrap();
    assert_eq!(got["key"], tree);

    // 4. Classical-only envelope is now refused by the armed PQ ratchet.
    fs::write(&signed_path, sign_env(&completion_bytes, false)).unwrap();
    assert!(fetch_team_signed_completion(&base, tree, state.path(), &keys, &partners).is_err());

    // 5. Removing completion.signed.json (404) refuses unsigned completion.json once armed.
    fs::remove_file(&signed_path).unwrap();
    let err =
        fetch_team_signed_completion(&base, tree, state.path(), &keys, &partners).unwrap_err();
    assert!(err.contains("refusing unsigned completion.json"), "{err}");

    // 6. Corrupt ratchet fails closed even before arming.
    let corrupt = tempfile::tempdir().unwrap();
    fs::write(corrupt.path().join("team-signed-ratchet.json"), b"not-json").unwrap();
    assert!(fetch_team_signed_completion(&base, tree, corrupt.path(), &keys, &partners).is_err());
}
