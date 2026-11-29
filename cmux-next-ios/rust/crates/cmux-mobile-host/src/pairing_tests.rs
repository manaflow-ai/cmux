use super::*;

#[test]
fn a_phone_app_is_named_by_its_bundle_id_and_build() {
    assert_eq!(app_variant(Some("com.cmux.app")), "appstore");
    assert_eq!(app_variant(Some("dev.cmux.app.internal")), "testflight");
    assert_eq!(app_variant(Some("dev.cmux.mobile")), "dev");
    assert_eq!(app_variant(Some("dev.cmux.mobile.my-tag")), "dev");
    assert_eq!(app_variant(Some("dev.cmux.mobilex")), "other");
    assert_eq!(app_variant(None), "unknown");
    let app = PhoneApp::from_args(
        &json!({"kind": "phone", "bundleId": "dev.cmux.app.internal", "appBuild": "1234"}),
    );
    assert_eq!(
        app,
        PhoneApp {
            bundle_id: Some("dev.cmux.app.internal".into()),
            build: Some("1234".into()),
            variant: "testflight"
        }
    );
    // An older phone sends no build; a malformed field is dropped, never refused.
    let old = PhoneApp::from_args(&json!({"kind": "phone", "bundleId": "com.cmux.app"}));
    assert_eq!(old.build, None);
    assert_eq!(old.variant, "appstore");
    let odd = PhoneApp::from_args(&json!({"bundleId": "a b", "appBuild": "1 2"}));
    assert_eq!(odd, PhoneApp { bundle_id: None, build: None, variant: "unknown" });
    assert!(!is_app_build(&"1".repeat(33)));
}

#[test]
fn the_phone_app_is_recorded_per_device_and_a_machine_is_not() {
    let phone = "phone-app-record-test";
    let args = json!({"kind": "phone", "bundleId": "dev.cmux.mobile.tag", "appBuild": "77"});
    let noted = note_phone_app(phone, &args, Some("direct")).unwrap();
    assert_eq!(phone_app(phone), Some(noted));
    assert_eq!(phone_app(phone).unwrap().variant, "dev");
    // A later auth from the same device replaces it.
    note_phone_app(phone, &json!({"kind": "phone", "bundleId": "com.cmux.app", "appBuild": "80"}), None);
    assert_eq!(phone_app(phone).unwrap().build.as_deref(), Some("80"));
    // The unpair auth states no app: the recorded one stays.
    let unpair = json!({"kind": "phone", "identityKey": "04aa", "approvalKey": "04bb", "name": "", "action": "unpair"});
    assert_eq!(note_phone_app(phone, &unpair, None).unwrap().variant, "appstore");
    assert_eq!(phone_app(phone).unwrap().build.as_deref(), Some("80"));
    let machine = "machine-app-record-test";
    assert_eq!(note_phone_app(machine, &json!({"kind": "mac", "bundleId": "com.cmux.app"}), None), None);
    assert_eq!(phone_app(machine), None);
}

#[test]
fn a_bundle_id_is_forwarded_only_in_its_plain_shape() {
    assert!(is_bundle_id("dev.cmux.mobile.my-tag-v2"));
    assert!(is_bundle_id("com.cmux.app"));
    assert!(!is_bundle_id(""));
    assert!(!is_bundle_id("dev.cmux.mobile.a b"));
    assert!(!is_bundle_id("dev.cmux.mobile.\u{202e}x"));
    assert!(!is_bundle_id(&"a".repeat(156)));
}

#[test]
fn the_challenge_is_fixed() {
    // The same vector is in the phone's LinkAuthTests.
    use ring::digest::{SHA256, digest};
    let m = challenge_message("mac-1", "phone-1", "n0", "04aa", "04bb", "pair");
    assert_eq!(&m[..25], b"cmux-mobile-link-auth-v1\0");
    let hex: String = digest(&SHA256, &m).as_ref().iter().map(|b| format!("{b:02x}")).collect();
    assert_eq!(hex, "9b706236232d90e6548bf7de5c624845d5209a65bb08dba15e4561b85fd26ae2");
}

#[test]
fn the_v2_messages_cover_the_tunnel_keys() {
    // The same vectors are in the phone's MacPinTests.
    let keys = TunnelKeys { dialer: "D".into(), answerer: "A".into() };
    assert_eq!(
        challenge_message_v2("m", "p", "n", "i", "a", "pair", &keys),
        b"cmux-mobile-link-auth-v2\0m\0p\0n\0i\0a\0pair\0D\0A"
    );
    assert_eq!(
        mac_proof_message_v2("m", "p", "pn", "c", &keys),
        b"cmux-mobile-mac-identity-v2\0m\0p\0pn\0c\0D\0A"
    );
    assert_eq!(
        challenge_message("m", "p", "n", "i", "a", "pair"),
        b"cmux-mobile-link-auth-v1\0m\0p\0n\0i\0a\0pair"
    );
}

#[tokio::test]
async fn waiters_follow_every_running_auth() {
    // No auth yet: refused at once.
    let link = LinkAuth::default();
    assert!(!link.paired().await);
    // Two auths running; the first fails, the second passes: the waiter is served.
    link.begin();
    link.begin();
    let waiter = {
        let link = std::sync::Arc::new(link);
        let held = std::sync::Arc::clone(&link);
        (tokio::spawn(async move { held.paired().await }), link)
    };
    waiter.1.end(false);
    tokio::task::yield_now().await;
    assert!(!waiter.0.is_finished());
    waiter.1.end(true);
    assert!(waiter.0.await.unwrap());
    // Paired holds for the link: a later failed auth (an unpair) changes nothing.
    waiter.1.begin();
    waiter.1.end(false);
    assert!(waiter.1.is_authenticated());
    // The last running auth failing refuses the waiters.
    let other = LinkAuth::default();
    other.begin();
    other.end(false);
    assert!(!other.paired().await);
}

fn denied(id: &str, key: &str) -> DeviceTrust {
    DeviceTrust { devices: vec![], denied: vec![DeniedDevice { id: id.into(), identity_key: key.into() }] }
}

#[test]
fn a_push_key_counts_only_with_the_identity_keys_signature() {
    let v: Value = serde_json::from_str(include_str!("../tests/fixtures/seal-vectors.json")).unwrap();
    let t = |k: &str| v[k].as_str().unwrap().to_owned();
    let (mac, phone, identity) = (t("mac"), t("phone"), t("phoneIdentityKey"));
    let args = json!({"pushKey": t("phonePushKey"), "pushKeySignature": t("pushKeySignature")});
    assert_eq!(push_key_arg(&args, &mac, &phone, &identity).unwrap(), Some(t("phonePushKey")));
    // None sent: none kept.
    assert_eq!(push_key_arg(&json!({}), &mac, &phone, &identity).unwrap(), None);
    // Signed for another Mac or phone, or by another key: refused.
    assert!(push_key_arg(&args, "other-mac", &phone, &identity).is_err());
    assert!(push_key_arg(&args, &mac, "other-phone", &identity).is_err());
    assert!(push_key_arg(&args, &mac, &phone, &t("macIdentityKey")).is_err());
    // A key without its signature, or not a point: refused.
    assert!(push_key_arg(&json!({"pushKey": t("phonePushKey")}), &mac, &phone, &identity).is_err());
    assert!(
        push_key_arg(
            &json!({"pushKey": "04", "pushKeySignature": t("pushKeySignature")}),
            &mac,
            &phone,
            &identity
        )
        .is_err()
    );
}

#[test]
fn a_bad_push_key_is_refused_by_itself() {
    // `auth` ignores it (`unwrap_or_else`): the pairing goes on without sealed pushes.
    let v: Value = serde_json::from_str(include_str!("../tests/fixtures/seal-vectors.json")).unwrap();
    let t = |k: &str| v[k].as_str().unwrap().to_owned();
    let bad = json!({"pushKey": "04", "pushKeySignature": t("pushKeySignature")});
    let kept = push_key_arg(&bad, &t("mac"), &t("phone"), &t("phoneIdentityKey")).unwrap_or(None);
    assert_eq!(kept, None);
}

#[test]
fn the_mac_identity_carries_its_box_key() {
    let v: Value = serde_json::from_str(include_str!("../tests/fixtures/seal-vectors.json")).unwrap();
    let t = |k: &str| v[k].as_str().unwrap().to_owned();
    let identity = MacIdentity::from_raw(&t("macIdentityScalar"), &t("macIdentityKey")).unwrap();
    assert_eq!(identity.box_public_key(), t("macBoxKey"));
    let fresh = MacIdentity::generate().unwrap();
    assert_ne!(fresh.box_public_key(), identity.box_public_key());
    assert!(verify(fresh.public_key(), b"m", &fresh.sign(b"m").unwrap()));
}

#[test]
fn registration_dates_become_epoch_millis() {
    assert_eq!(epoch_millis("1970-01-01T00:00:00Z"), Some(0));
    assert_eq!(epoch_millis("2026-10-14T07:12:09.681Z"), Some(1_791_961_929_681));
    assert_eq!(epoch_millis("2000-02-29T12:00:00.5+00:00"), Some(951_825_600_500));
    assert_eq!(epoch_millis("2026-10-14 07:12:09Z"), None);
    assert_eq!(epoch_millis("2026-10-14T07:12:09+02:00"), None);
}

#[test]
fn new_keys_ask_a_bounded_number_of_times() {
    let mut limiter = PromptLimiter::default();
    let none = DeviceTrust::default();
    let t0 = Instant::now();
    for key in ["k1", "k2", "k3"] {
        assert!(limiter.admit("p", key, &none, t0).is_ok());
    }
    // The same key again is no new key; a fourth key waits for the window.
    assert!(limiter.admit("p", "k1", &none, t0).is_ok());
    let wait = limiter.admit("p", "k4", &none, t0).unwrap_err();
    assert_eq!(wait, PROMPT_WINDOW);
    assert!(limiter.admit("p", "k4", &none, t0 + PROMPT_WINDOW).is_ok());
    // All phones together: at most PROMPTS_PER_ACCOUNT new keys per window.
    let mut limiter = PromptLimiter::default();
    for n in 0..PROMPTS_PER_ACCOUNT {
        assert!(limiter.admit(&format!("p{n}"), "k", &none, t0).is_ok());
    }
    assert!(limiter.admit("other", "k", &none, t0).is_err());
}

#[test]
fn a_refusal_silences_that_device_whatever_key() {
    let mut limiter = PromptLimiter::default();
    let none = DeviceTrust::default();
    let t0 = Instant::now();
    assert!(limiter.admit("p", "k1", &none, t0).is_ok());
    limiter.denied("p", "k1", t0);
    assert_eq!(limiter.admit("p", "k2", &none, t0).unwrap_err(), DENY_COOLDOWN);
    // Another phone is not affected; this one asks again after the cooldown.
    assert!(limiter.admit("q", "k2", &none, t0).is_ok());
    assert!(limiter.admit("p", "k2", &none, t0 + DENY_COOLDOWN).is_ok());
    // A refusal seen only in the app's list (the request's channel was gone).
    let mut limiter = PromptLimiter::default();
    assert!(limiter.admit("p", "k1", &none, t0).is_ok());
    assert!(limiter.admit("p", "k2", &denied("p", "k1"), t0).is_err());
    // A refusal of a key this hostd never asked about (an older run) starts nothing.
    let mut limiter = PromptLimiter::default();
    assert!(limiter.admit("p", "k2", &denied("p", "k0"), t0).is_ok());
}

#[tokio::test]
async fn only_so_many_channels_wait_behind_auth() {
    let link = std::sync::Arc::new(LinkAuth::default());
    assert_eq!(link.gate().await, Gate::Unpaired);
    assert!(link.try_begin());
    assert!(!link.try_begin(), "one auth at a time");
    let waiters: Vec<_> = (0..MAX_WAITERS)
        .map(|_| {
            let link = std::sync::Arc::clone(&link);
            tokio::spawn(async move { link.gate().await })
        })
        .collect();
    while link.waiters.load(std::sync::atomic::Ordering::SeqCst) < MAX_WAITERS {
        tokio::task::yield_now().await;
    }
    assert_eq!(link.gate().await, Gate::Busy);
    link.end(true);
    for waiter in waiters {
        assert_eq!(waiter.await.unwrap(), Gate::Paired);
    }
    assert!(link.try_begin(), "a paired link may unpair");
}

#[test]
fn standing_needs_the_same_id_and_both_keys() {
    let trust = DeviceTrust {
        devices: vec![TrustedDevice {
            id: "p".into(),
            identity_key: "i".into(),
            approval_key: "a".into(),
            ..Default::default()
        }],
        denied: vec![DeniedDevice { id: "q".into(), identity_key: "i".into() }],
    };
    assert_eq!(trust.standing("p", "i", "a"), Standing::Trusted);
    assert_eq!(trust.standing("p", "i", "b"), Standing::Unknown);
    assert_eq!(trust.standing("x", "i", "a"), Standing::Unknown);
    assert_eq!(trust.standing("q", "i", "a"), Standing::Denied);
    // A new identity key (the phone signed out and in) asks again.
    assert_eq!(trust.standing("q", "j", "a"), Standing::Unknown);
}

/// `cargo test --release -p cmux-mobile-host --lib -- --ignored --nocapture
/// proof_cost`: the cost of v1 against v2 (tunnel keys) `auth` proofs.
#[test]
#[ignore]
fn proof_cost() {
    let id = MacIdentity::generate().unwrap();
    let hex = "ab".repeat(32);
    let keys = TunnelKeys { dialer: "A".repeat(43) + "=", answerer: "B".repeat(43) + "=" };
    let v1 = challenge_message("mac-0123", "phone-0123", &hex, id.public_key(), id.public_key(), "pair");
    let v2 =
        challenge_message_v2("mac-0123", "phone-0123", &hex, id.public_key(), id.public_key(), "pair", &keys);
    let n = 20_000u32;
    for (name, message) in [("v1", &v1), ("v2", &v2)] {
        let started = Instant::now();
        let signature = (0..n).map(|_| id.sign(message).unwrap()).next_back().unwrap();
        let sign = started.elapsed() / n;
        let started = Instant::now();
        assert!((0..n).all(|_| verify(id.public_key(), message, &signature)));
        let check = started.elapsed() / n;
        println!("{name}: {} bytes, sign {sign:?}, verify {check:?} (n={n})", message.len());
    }
}
