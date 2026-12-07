use super::*;

/// A phone's identity key, as the phone holds it (P-256, raw r||s signatures).
struct Phone {
    id: String,
    pair: ring::signature::EcdsaKeyPair,
}

impl Phone {
    fn new(id: &str) -> Self {
        let rng = ring::rand::SystemRandom::new();
        let pkcs8 = ring::signature::EcdsaKeyPair::generate_pkcs8(
            &ring::signature::ECDSA_P256_SHA256_FIXED_SIGNING,
            &rng,
        )
        .unwrap();
        let pair = ring::signature::EcdsaKeyPair::from_pkcs8(
            &ring::signature::ECDSA_P256_SHA256_FIXED_SIGNING,
            pkcs8.as_ref(),
            &rng,
        )
        .unwrap();
        Self { id: id.to_owned(), pair }
    }

    fn public_hex(&self) -> String {
        use ring::signature::KeyPair;
        crate::seal::hex(self.pair.public_key().as_ref())
    }

    fn wake(&self, mac: &str, issued_at_ms: i64, nonce: &str) -> WakeRequest {
        let signature = self
            .pair
            .sign(&ring::rand::SystemRandom::new(), &wake_message(mac, &self.id, issued_at_ms, nonce))
            .unwrap();
        WakeRequest {
            phone_device_id: self.id.clone(),
            issued_at_ms,
            nonce: nonce.to_owned(),
            signature: crate::seal::hex(signature.as_ref()),
        }
    }
}

const MAC: &str = "11111111-2222-3333-4444-555555555555";
const PHONE: &str = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";
const NOW: i64 = 1_796_000_000_000;

fn nonce(n: u32) -> String {
    format!("{n:032x}")
}

fn config_with(phones: &[&Phone]) -> StandbyConfig {
    StandbyConfig {
        version: 1,
        base_url: "https://mobile.test".into(),
        build_space: None,
        device_id: MAC.into(),
        app: "/Applications/cmux NEXT.app".into(),
        phones: phones
            .iter()
            .map(|phone| StandbyPhone {
                id: phone.id.clone(),
                name: "Aziz's iPhone".into(),
                identity_key: phone.public_hex(),
            })
            .collect(),
    }
}

#[test]
fn signs_exactly_the_documented_bytes() {
    assert_eq!(standby_message("m", "dev:x", 5), b"cmux-mobile standby v1\nm\ndev:x\n5");
    assert_eq!(standby_message("m", "", 5), b"cmux-mobile standby v1\nm\n\n5");
    assert_eq!(wake_message("m", "p", 5, "n"), b"cmux-mobile wake v1\nm\np\n5\nn");
}

#[test]
fn the_standby_key_is_made_once_private_and_signs_its_header() {
    let dir = tempfile::tempdir().unwrap();
    let folder = dir.path().join("cmux-mobile-standby/com.example.app");
    let key = StandbyKey::load_or_create(&folder).unwrap();
    let again = StandbyKey::load_or_create(&folder).unwrap();
    assert_eq!(key.public_hex(), again.public_hex(), "the same key on the next start");
    assert_eq!(key.public_hex().len(), 130);
    assert!(key.public_hex().starts_with("04"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let file = std::fs::metadata(folder.join(KEY_FILE)).unwrap().permissions().mode() & 0o777;
        let folder_mode = std::fs::metadata(&folder).unwrap().permissions().mode() & 0o777;
        assert_eq!(file, 0o600);
        assert_eq!(folder_mode, 0o700);
    }
    let header = key.header(MAC, "dev:tag", NOW).unwrap();
    let parts: Vec<&str> = header.split(' ').collect();
    assert_eq!(parts[0], "v1");
    assert_eq!(parts[1], NOW.to_string());
    assert!(crate::pairing::verify(&key.public_hex(), &standby_message(MAC, "dev:tag", NOW), parts[2]));
    assert!(
        !crate::pairing::verify(&key.public_hex(), &standby_message(MAC, "", NOW), parts[2]),
        "bound to the space"
    );
    clear(&folder);
    assert!(!folder.join(KEY_FILE).exists());
    assert_ne!(
        StandbyKey::load_or_create(&folder).unwrap().public_hex(),
        key.public_hex(),
        "a new key after clear"
    );
}

#[test]
fn a_paired_phones_fresh_signed_wake_opens() {
    let phone = Phone::new(PHONE);
    let config = config_with(&[&phone]);
    let mut judge = Judge::new();
    assert_eq!(judge.judge(&config, &phone.wake(MAC, NOW, &nonce(1)), NOW), Verdict::Open);
}

#[test]
fn every_refusal_reason() {
    let phone = Phone::new(PHONE);
    let stranger = Phone::new("99999999-bbbb-cccc-dddd-eeeeeeeeeeee");
    let config = config_with(&[&phone]);
    let mut judge = Judge::new();
    // Not a phone this Mac paired.
    assert_eq!(
        judge.judge(&config, &stranger.wake(MAC, NOW, &nonce(1)), NOW),
        Verdict::Refused(Refusal::NotPaired)
    );
    // Signed by another key under a paired phone's id.
    let mut forged = stranger.wake(MAC, NOW, &nonce(2));
    forged.phone_device_id = PHONE.into();
    assert_eq!(judge.judge(&config, &forged, NOW), Verdict::Refused(Refusal::BadSignature));
    // Signed for another Mac.
    let other_mac = phone.wake("00000000-2222-3333-4444-555555555555", NOW, &nonce(3));
    assert_eq!(judge.judge(&config, &other_mac, NOW), Verdict::Refused(Refusal::BadSignature));
    // A changed field breaks the signature.
    let mut moved = phone.wake(MAC, NOW, &nonce(4));
    moved.issued_at_ms += 1;
    assert_eq!(judge.judge(&config, &moved, NOW), Verdict::Refused(Refusal::BadSignature));
    // Stale either way.
    assert_eq!(
        judge.judge(&config, &phone.wake(MAC, NOW - 121_000, &nonce(5)), NOW),
        Verdict::Refused(Refusal::Stale)
    );
    assert_eq!(
        judge.judge(&config, &phone.wake(MAC, NOW + 121_000, &nonce(6)), NOW),
        Verdict::Refused(Refusal::Stale)
    );
    // A good one, then the same request again.
    let good = phone.wake(MAC, NOW, &nonce(7));
    assert_eq!(judge.judge(&config, &good, NOW), Verdict::Open);
    assert_eq!(judge.judge(&config, &good, NOW + 30_000), Verdict::Refused(Refusal::Replayed));
}

#[test]
fn rate_limits_per_phone_and_per_hour() {
    let phone = Phone::new(PHONE);
    let config = config_with(&[&phone]);
    let mut judge = Judge::new();
    assert_eq!(judge.judge(&config, &phone.wake(MAC, NOW, &nonce(1)), NOW), Verdict::Open);
    judge.started(NOW);
    assert_eq!(
        judge.judge(&config, &phone.wake(MAC, NOW + 5_000, &nonce(2)), NOW + 5_000),
        Verdict::Refused(Refusal::RateLimited),
        "the same phone again within 20 s"
    );
    assert_eq!(judge.judge(&config, &phone.wake(MAC, NOW + 21_000, &nonce(3)), NOW + 21_000), Verdict::Open);
    judge.started(NOW + 21_000);
    // 12 starts in the hour, then no more until the oldest is an hour old.
    let mut at = NOW + 21_000;
    for n in 4..14 {
        at += 21_000;
        assert_eq!(judge.judge(&config, &phone.wake(MAC, at, &nonce(n)), at), Verdict::Open, "start {n}");
        judge.started(at);
    }
    at += 21_000;
    assert_eq!(
        judge.judge(&config, &phone.wake(MAC, at, &nonce(20)), at),
        Verdict::Refused(Refusal::RateLimited)
    );
    let later = NOW + 3_600_000 + 1;
    assert_eq!(judge.judge(&config, &phone.wake(MAC, later, &nonce(21)), later), Verdict::Open);
}

#[test]
fn the_config_round_trips_and_lists_only_phones_with_their_names() {
    let dir = tempfile::tempdir().unwrap();
    let phone = Phone::new(PHONE);
    let trust: crate::pairing::DeviceTrust = serde_json::from_str(&format!(
        r#"{{"devices":[
            {{"id":"{}","identity_key":"{}","approval_key":"04","name":"Aziz\u0007's iPhone"}},
            {{"id":"old","identity_key":"{}","approval_key":"04"}},
            {{"id":"mac-1","identity_key":"{}","kind":"mac"}},
            {{"id":"bad","identity_key":"04","approval_key":"04"}}
        ]}}"#,
        PHONE.to_uppercase(),
        phone.public_hex(),
        phone.public_hex(),
        phone.public_hex()
    ))
    .unwrap();
    let phones = StandbyConfig::phones_of(&trust);
    assert_eq!(
        phones,
        vec![
            StandbyPhone { id: PHONE.into(), name: "Aziz's iPhone".into(), identity_key: phone.public_hex() },
            StandbyPhone { id: "old".into(), name: String::new(), identity_key: phone.public_hex() },
        ],
        "machines and malformed keys are left out; an older app's line has no names"
    );
    let config = StandbyConfig { phones, build_space: Some("dev:tag".into()), ..config_with(&[]) };
    config.write(dir.path()).unwrap();
    assert_eq!(StandbyConfig::read(dir.path()).as_ref(), Some(&config));
    let text = std::fs::read_to_string(dir.path().join(CONFIG_FILE)).unwrap();
    assert!(
        text.contains("\"baseUrl\"") && text.contains("\"identityKey\"") && text.contains("\"buildSpace\"")
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            std::fs::metadata(dir.path().join(CONFIG_FILE)).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }
    clear(dir.path());
    assert_eq!(StandbyConfig::read(dir.path()), None);
}

#[test]
fn the_wake_log_keeps_the_newest_lines() {
    let dir = tempfile::tempdir().unwrap();
    assert_eq!(last_wake(dir.path()), None);
    for n in 0..(WAKE_LOG_LINES as i64 + 5) {
        append_wake(
            dir.path(),
            &WakeRecord {
                at_ms: n,
                phone_device_id: PHONE.into(),
                name: "p".into(),
                result: if n % 2 == 0 { WakeResult::Starting } else { WakeResult::Refused },
                reason: (n % 2 == 1).then_some(Refusal::BadSignature),
            },
        )
        .unwrap();
    }
    let text = std::fs::read_to_string(dir.path().join(WAKE_LOG_FILE)).unwrap();
    assert_eq!(text.lines().count(), WAKE_LOG_LINES);
    assert!(text.lines().next().unwrap().contains("\"atMs\":5"));
    let last = last_wake(dir.path()).unwrap();
    assert_eq!(last.at_ms, WAKE_LOG_LINES as i64 + 4);
    assert_eq!(
        serde_json::to_string(&last).unwrap(),
        format!(
            r#"{{"atMs":{},"phoneDeviceId":"{PHONE}","name":"p","result":"starting","reason":null}}"#,
            last.at_ms
        )
    );
}

#[test]
fn opens_hidden_and_never_activated() {
    let (program, args) = open_command(Path::new("/Applications/cmux NEXT.app"));
    assert_eq!(program, "/usr/bin/open");
    assert_eq!(args, vec!["-g", "-j", "/Applications/cmux NEXT.app"]);
}

#[test]
fn knows_whether_the_app_runs() {
    assert!(!app_running(Path::new("/nonexistent/cmux.app")));
    // An app whose Contents/MacOS is the folder this test binary runs from: it runs.
    let exe = std::env::current_exe().unwrap();
    let macos_dir = exe.parent().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let app = dir.path().join("Test.app");
    std::fs::create_dir_all(app.join("Contents")).unwrap();
    #[cfg(unix)]
    std::os::unix::fs::symlink(macos_dir, app.join("Contents/MacOS")).unwrap();
    assert!(app_running(&app), "this test process runs from {}", macos_dir.display());
    // A sibling app with an empty Contents/MacOS: nothing runs it.
    let idle = dir.path().join("Idle.app");
    std::fs::create_dir_all(idle.join("Contents/MacOS")).unwrap();
    assert!(!app_running(&idle));
}

#[test]
fn bundle_ids_name_one_folder() {
    assert!(valid_bundle_id("com.cmuxterm.app.debug.my-tag"));
    for bad in ["", "../x", "a/b", ".hidden", "a..b", "a b"] {
        assert!(!valid_bundle_id(bad), "{bad:?}");
    }
    assert_eq!(
        default_dir(Path::new("/Users/a"), "com.x"),
        PathBuf::from("/Users/a/Library/Application Support/cmux-mobile-standby/com.x")
    );
}

#[test]
fn wake_and_result_wire_shapes() {
    let request: WakeRequest =
        serde_json::from_str(r#"{"phoneDeviceId":"p","issuedAtMs":5,"nonce":"n","signature":"s"}"#).unwrap();
    assert_eq!(request.phone_device_id, "p");
    assert_eq!(serde_json::to_string(&WakeResult::Running).unwrap(), r#""running""#);
    assert_eq!(serde_json::to_string(&Refusal::NotPaired).unwrap(), r#""not_paired""#);
    assert_eq!(serde_json::to_string(&Refusal::LaunchFailed).unwrap(), r#""launch_failed""#);
}
