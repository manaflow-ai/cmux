use super::*;
use ring::signature::{Ed25519KeyPair, KeyPair};

fn key_pair() -> Ed25519KeyPair {
    Ed25519KeyPair::from_seed_unchecked(&[3u8; 32]).unwrap()
}

fn encode(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

#[test]
fn only_the_key_holder_signs_a_document() {
    let pair = key_pair();
    let key = encode(pair.public_key().as_ref());
    let data = br#"{"version":1}"#;
    let signature = format!("{}\n", encode(pair.sign(data).as_ref()));
    assert!(verify(data, signature.as_bytes(), &key));
    assert!(!verify(br#"{"version":2}"#, signature.as_bytes(), &key));
    assert!(!verify(data, signature.as_bytes(), PUBLIC_KEY));
    assert!(!verify(data, b"not base64!", &key));
}

#[test]
fn a_cohort_replaces_the_default_keys() {
    let document = serde_json::json!({
        "version": 1,
        "default": {"DisabledFeatures": ["a"], "MinimumVersion": "1.0.0"},
        "cohorts": {"wave-1": {"DisabledFeatures": ["b"]}},
    });
    let wave = resolve(&document, "wave-1").unwrap();
    assert_eq!(disabled_features(&wave), ["b"]);
    assert_eq!(wave["MinimumVersion"], "1.0.0");
    assert_eq!(disabled_features(&resolve(&document, "other").unwrap()), ["a"]);
    assert!(resolve(&serde_json::json!({"version": 2}), "wave-1").is_none());
}

#[test]
fn the_cohort_comes_from_the_environment_then_the_settings() {
    let settings = serde_json::json!({"tester": {"cohort": "mac-wave-2"}});
    let none = |_: &str| -> Option<String> { None };
    let set = |name: &str| (name == "CMUX_TUI_COHORT").then(|| "linux-wave-1".to_string());
    assert_eq!(cohort(&set, Some(&settings)), "linux-wave-1");
    assert_eq!(cohort(&none, Some(&settings)), "mac-wave-2");
    assert_eq!(cohort(&none, None), "default");
}

#[test]
fn docked_workspaces_stay_off_unless_requested() {
    let none = |_: &str| -> Option<String> { None };
    let on = |name: &str| (name == DOCKED_WORKSPACES_ENV).then(|| "1".to_string());
    let off = |name: &str| (name == DOCKED_WORKSPACES_ENV).then(|| "0".to_string());
    assert!(!docked_workspaces_enabled(false, &none));
    assert!(!docked_workspaces_enabled(false, &off));
    assert_eq!(docked_workspaces_enabled(false, &on), !disables(DOCKED_WORKSPACES));
    assert_eq!(docked_workspaces_enabled(true, &none), !disables(DOCKED_WORKSPACES));
}

#[test]
fn only_a_verified_document_is_cached() {
    let root = tempfile::tempdir().unwrap();
    let pair = key_pair();
    let key = encode(pair.public_key().as_ref());
    let data = br#"{"version":1,"default":{"DisabledFeatures":["x"]}}"#;
    let signature = encode(pair.sign(data).as_ref());
    assert!(store(root.path(), b"{}", signature.as_bytes(), &key).is_err());
    assert!(cached(root.path(), &key).is_none());
    store(root.path(), data, signature.as_bytes(), &key).unwrap();
    assert!(cached(root.path(), &key).is_some());
    // An edit on disk voids the cache.
    std::fs::write(root.path().join(CACHE_NAME), br#"{"version":1}"#).unwrap();
    assert!(cached(root.path(), &key).is_none());
}

#[test]
fn tmux_control_mode_stays_off_unless_requested() {
    let none = |_: &str| -> Option<String> { None };
    let on = |name: &str| (name == TMUX_CONTROL_MODE_ENV).then(|| "1".to_string());
    let off = |name: &str| (name == TMUX_CONTROL_MODE_ENV).then(|| "0".to_string());
    assert!(!tmux_control_mode_enabled(&none));
    assert!(!tmux_control_mode_enabled(&off));
    assert_eq!(tmux_control_mode_enabled(&on), !disables(TMUX_CONTROL_MODE));
}

#[test]
fn the_hybrid_start_flag_is_the_env_then_the_disabled_list_then_none() {
    let env = |value: &'static str| {
        move |name: &str| (name == HYBRID_CHAT_START_ENV).then(|| value.to_string())
    };
    let none = |_: &str| None;
    let kept = |_: &str| false;
    let dropped = |name: &str| name == HYBRID_CHAT_START;
    let no_key = || None;
    for on in ["1", "true", "on", "yes", " yes "] {
        assert_eq!(hybrid_chat_start_flag(&env(on), &dropped, &no_key), Some(true), "{on}");
    }
    for off in ["0", "false", "off", "no"] {
        assert_eq!(hybrid_chat_start_flag(&env(off), &kept, &no_key), Some(false), "{off}");
    }
    assert_eq!(hybrid_chat_start_flag(&none, &kept, &no_key), None);
    assert_eq!(hybrid_chat_start_flag(&env("maybe"), &kept, &no_key), None);
    assert_eq!(hybrid_chat_start_flag(&none, &dropped, &no_key), Some(false));
    assert_eq!(hybrid_chat_start_flag(&env(""), &dropped, &no_key), Some(false));
}

/// Every combination of `CMUX_HYBRID_START` (on, off, absent, unreadable), cmux-next.json's
/// `cloud.autoCloud` (true, false, absent) and `hybrid-chat-start` disabled or not: the env wins
/// both ways, then disabled is off, then only a `true` key is on; a false or absent key is none,
/// as before the key, so no plan's default moves.
#[test]
fn cloud_auto_cloud_turns_the_hybrid_start_on_below_the_env_and_the_disabled_list() {
    let env = |value: Option<&'static str>| {
        move |name: &str| {
            (name == HYBRID_CHAT_START_ENV).then_some(value).flatten().map(str::to_owned)
        }
    };
    let disabled = |off: bool| move |name: &str| off && name == HYBRID_CHAT_START;
    for (env_value, key, off, expected) in [
        (Some("1"), Some(true), false, Some(true)),
        (Some("1"), Some(false), false, Some(true)),
        (Some("1"), None, false, Some(true)),
        (Some("1"), Some(true), true, Some(true)),
        (Some("1"), Some(false), true, Some(true)),
        (Some("1"), None, true, Some(true)),
        (Some("0"), Some(true), false, Some(false)),
        (Some("0"), Some(false), false, Some(false)),
        (Some("0"), None, false, Some(false)),
        (Some("0"), Some(true), true, Some(false)),
        (Some("0"), Some(false), true, Some(false)),
        (Some("0"), None, true, Some(false)),
        (None, Some(true), false, Some(true)),
        (None, Some(false), false, None),
        (None, None, false, None),
        (None, Some(true), true, Some(false)),
        (None, Some(false), true, Some(false)),
        (None, None, true, Some(false)),
        (Some("maybe"), Some(true), false, Some(true)),
        (Some("maybe"), Some(false), false, None),
        (Some(""), None, false, None),
        (Some(""), Some(true), true, Some(false)),
    ] {
        let reads = std::cell::Cell::new(0);
        let auto_cloud = || {
            reads.set(reads.get() + 1);
            key
        };
        assert_eq!(
            hybrid_chat_start_flag(&env(env_value), &disabled(off), &auto_cloud),
            expected,
            "env {env_value:?}, cloud.autoCloud {key:?}, disabled {off}"
        );
        let decided_above = matches!(env_value, Some("1" | "0")) || off;
        assert_eq!(
            reads.get(),
            usize::from(!decided_above),
            "the key is read only when it decides"
        );
    }
}

/// The key through the real settings reader: a cmux-next.json with `cloud.autoCloud: true` turns
/// the hybrid start on, `false` and no key leave it to the plan.
#[test]
fn a_settings_file_with_auto_cloud_true_turns_the_hybrid_start_on() {
    use cmux_tui_core::user_settings::auto_cloud_from_config_file;
    let path =
        std::env::temp_dir().join(format!("cmux-hybrid-auto-cloud-{}.json", std::process::id()));
    let none = |_: &str| None;
    let kept = |_: &str| false;
    let flag = |text: Option<&str>| {
        match text {
            Some(text) => std::fs::write(&path, text).unwrap(),
            None => {
                let _ = std::fs::remove_file(&path);
            }
        }
        hybrid_chat_start_flag(&none, &kept, &|| auto_cloud_from_config_file(&path))
    };
    assert_eq!(
        flag(Some(concat!(
            "{\n  // AutoCloud\n  \"labs\": {\"autoCloud\": true},\n",
            "  \"cloud\": {\"autoCloud\": true,},\n}"
        ))),
        Some(true)
    );
    // The labs.autoCloud flag off (the default): cloud.autoCloud alone leaves it to the plan.
    assert_eq!(flag(Some(r#"{"cloud": {"autoCloud": true}}"#)), None);
    assert_eq!(flag(Some(r#"{"cloud": {"autoCloud": false}}"#)), None);
    assert_eq!(flag(Some("{}")), None);
    assert_eq!(flag(None), None);
}

#[test]
fn verify_refuses_non_canonical_base64_and_wrong_length_signature() {
    let pair = key_pair();
    let key = encode(pair.public_key().as_ref());
    let data = br#"{"version":1}"#;
    let sig = encode(pair.sign(data).as_ref());
    assert!(verify(data, sig.as_bytes(), &key));
    // Non-canonical trailing base64 bits (64-byte sig ends with "=="; low 4 bits of char 85 are unused).
    let mut bytes = sig.as_bytes().to_vec();
    let alphabet = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let pos = alphabet.iter().position(|b| *b == bytes[85]).unwrap();
    bytes[85] = alphabet[pos ^ 1];
    assert!(!verify(data, &bytes, &key), "non-canonical base64 padding bits must be refused");
    // Embedded whitespace and wrong-length key/signature must be refused.
    assert!(!verify(data, format!("{} {}", &sig[..10], &sig[10..]).as_bytes(), &key));
    assert!(!verify(data, encode(&[0u8; 63]).as_bytes(), &key));
}

#[test]
fn store_refuses_rollback_expired_and_oversized_documents() {
    let root = tempfile::tempdir().unwrap();
    let pair = key_pair();
    let key = encode(pair.public_key().as_ref());
    let sign = |doc: &[u8]| encode(pair.sign(doc).as_ref());

    // Store seq 5 first.
    let v5 = br#"{"version":1,"seq":5,"default":{"DisabledFeatures":["x"]}}"#;
    store(root.path(), v5, sign(v5).as_bytes(), &key).unwrap();
    // Replaying older seq 4 must be refused and keep seq 5.
    let v4 = br#"{"version":1,"seq":4,"default":{"DisabledFeatures":[]}}"#;
    assert!(
        store(root.path(), v4, sign(v4).as_bytes(), &key).is_err(),
        "lower seq replay must be refused"
    );
    assert_eq!(cached(root.path(), &key).unwrap()["seq"], 5);

    // An already-expired document must be refused.
    let expired = br#"{"version":1,"seq":6,"expires_at":1,"default":{"DisabledFeatures":[]}}"#;
    assert!(
        store(root.path(), expired, sign(expired).as_bytes(), &key).is_err(),
        "expired flags document must be refused"
    );

    // An oversized document (> 256 KiB) must be refused.
    let pad = "a".repeat(300 * 1024);
    let huge = format!(r#"{{"version":1,"seq":7,"pad":"{pad}","default":{{}}}}"#);
    assert!(
        store(root.path(), huge.as_bytes(), sign(huge.as_bytes()).as_bytes(), &key).is_err(),
        "oversized flags document must be refused"
    );
}

#[test]
fn hybrid_flags_envelope_arms_ratchets_and_blocks_downgrade_rollback_and_tampering() {
    use aws_lc_rs::signature::{KeyPair as _, ML_DSA_87_SIGNING, PqdsaKeyPair};
    use cmux_signed_envelope::hybrid::{ALG, Partner, SIGNATURE_LEN, key_id as pq_key_id};

    let root = tempfile::tempdir().unwrap();
    let pair = key_pair();
    let raw_ed: [u8; 32] = pair.public_key().as_ref().try_into().unwrap();
    let ed_id = cmux_signed_envelope::key_id(&raw_ed);
    let key = encode(&raw_ed);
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
        let mut sigs = vec![serde_json::json!({
            "key_id": ed_id,
            "sig": encode(pair.sign(payload).as_ref()),
        })];
        if with_pq {
            let mut buf = vec![0u8; SIGNATURE_LEN];
            let n = pq.sign(payload, &mut buf).unwrap();
            buf.truncate(n);
            sigs.push(serde_json::json!({
                "key_id": partner.id,
                "alg": ALG,
                "sig": encode(&buf),
            }));
        }
        serde_json::to_vec(&serde_json::json!({
            "schema": 1,
            "payload": encode(payload),
            "signatures": sigs,
        }))
        .unwrap()
    };

    let now = 1_800_000_000u64;
    // Wrong purpose must be refused.
    let bad_purpose = br#"{"schema":1,"purpose":"cmux-config-ring","version":1,"seq":1,"expires_at":1800003600,"default":{"DisabledFeatures":["x"]}}"#;
    assert!(
        store_envelope_with_partners_at(
            root.path(),
            &sign_env(bad_purpose, true),
            &key,
            &partners,
            now
        )
        .is_err()
    );

    // Valid hybrid envelope succeeds and arms both PQ and upgrade ratchets.
    let v5 = br#"{"schema":1,"purpose":"cmux-feature-flags","version":1,"seq":5,"expires_at":1800003600,"default":{"DisabledFeatures":["cloud-vm"]},"cohorts":{}}"#;
    store_envelope_with_partners_at(root.path(), &sign_env(v5, true), &key, &partners, now)
        .unwrap();
    let got = cached_with_partners_at(root.path(), &key, &partners, now).unwrap();
    assert_eq!(got["seq"], 5);
    assert!(root.path().join(PQ_RATCHET_NAME).is_file());
    assert!(root.path().join(UPGRADE_RATCHET_NAME).is_file());

    // Classical-only envelope is refused now that the PQ ratchet is armed.
    let v6 = br#"{"schema":1,"purpose":"cmux-feature-flags","version":1,"seq":6,"expires_at":1800003600,"default":{"DisabledFeatures":[]},"cohorts":{}}"#;
    assert!(
        store_envelope_with_partners_at(root.path(), &sign_env(v6, false), &key, &partners, now)
            .is_err(),
        "PQ ratchet must reject classical-only envelope"
    );

    // Lower sequence rollback in a valid hybrid envelope is refused.
    let v4 = br#"{"schema":1,"purpose":"cmux-feature-flags","version":1,"seq":4,"expires_at":1800003600,"default":{"DisabledFeatures":[]},"cohorts":{}}"#;
    assert!(
        store_envelope_with_partners_at(root.path(), &sign_env(v4, true), &key, &partners, now)
            .is_err()
    );

    // Legacy detached flags.json + .sig downgrade is refused once upgrade ratchet is armed.
    let legacy =
        br#"{"version":1,"seq":9,"expires_at":1800003600,"default":{"DisabledFeatures":[]}}"#;
    let legacy_sig = encode(pair.sign(legacy).as_ref());
    assert!(
        store_at(root.path(), legacy, legacy_sig.as_bytes(), &key, now).is_err(),
        "upgrade ratchet must refuse legacy detached downgrade"
    );

    // Corrupt upgrade ratchet fails closed on both store and cached reads.
    std::fs::write(root.path().join(UPGRADE_RATCHET_NAME), b"corrupt").unwrap();
    assert!(cached_with_partners_at(root.path(), &key, &partners, now).is_none());
    assert!(
        store_envelope_with_partners_at(root.path(), &sign_env(v6, true), &key, &partners, now)
            .is_err()
    );
}
