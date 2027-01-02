use super::*;

fn map(value: Value) -> BTreeMap<String, Value> {
    serde_json::from_value(value).unwrap()
}

/// What the reader has for a profile that forces `classic` in the classic
/// domain and `own` in cmux's.
fn read(own: Value, classic: Value) -> BTreeMap<String, Value> {
    let mut forced = map(own);
    let classic = map(classic);
    read_into(&mut forced, |key| classic.get(key).map(|value| (value.clone(), true)));
    forced
}

/// The profile of cmux#86216 keeps what 2.0 has a control for.
#[test]
fn a_classic_profile_keeps_its_locks() {
    let forced = read(
        json!({}),
        json!({
            "BrowserURLAllowlist": ["example.com"],
            "DisableCloud": true,
            "DisableEmbeddedBrowser": true,
            "DisableFileTransfer": true,
            "DisableIrohNetworking": true,
            "DisableRemoteConnections": true,
            "DisableRemoteControl": true,
            "IrohRelayAllowlist": ["relay.example.com"],
        }),
    );
    assert_eq!(
        forced,
        map(json!({
            "BrowserURLAllowlist": ["example.com"],
            "DisableDeviceDiscovery": true,
            "DisableFileTransfer": true,
            "DisabledFeatures": ["cloud", "remoteHosts"],
            "browser.enabled": false,
            "mobile.allowIPhoneConnections": false,
        }))
    );
}

#[test]
fn each_classic_key_has_its_own_effect() {
    let phone_off = json!({"mobile.allowIPhoneConnections": false});
    let unseen = json!({"mobile.allowIPhoneConnections": false, "DisableDeviceDiscovery": true});
    for (key, effect) in [
        ("DisableAutoUpdate", json!({"DisableAutoUpdate": true})),
        ("DisableTelemetry", json!({"DisableTelemetry": true})),
        ("DisableAICredentialUpload", json!({"DisableAICredentialUpload": true})),
        ("DisableDeviceDiscovery", json!({"DisableDeviceDiscovery": true})),
        ("DisableFileTransfer", json!({"DisableFileTransfer": true})),
        ("DisableTLSTrustBypass", json!({"DisableTLSTrustBypass": true})),
        ("DisableEmbeddedBrowser", json!({"browser.enabled": false})),
        ("DisableCustomSidebars", json!({"DisabledFeatures": ["apps"]})),
        ("DisableCloud", json!({"DisabledFeatures": ["cloud"]})),
        ("DisableComputerUse", json!({"DisabledFeatures": ["computerUse"]})),
        (
            "DisableRemoteConnections",
            json!({"DisabledFeatures": ["remoteHosts", "cloud"], "DisableDeviceDiscovery": true}),
        ),
        ("DisableRemoteControl", unseen.clone()),
        ("DisableIncomingDeviceAccess", phone_off),
        ("DisableIrohNetworking", unseen),
    ] {
        assert!(keys().any(|k| k == key), "{key} is not read");
        assert_eq!(read(json!({}), json!({key: true})), map(effect), "{key}");
    }
    // The four that are not on/off locks are taken as they are, whatever their value: the reader
    // of each decides what a value it cannot use means (`a_value_policy_keeps_a_broken_value`).
    assert_eq!(keys().count(), 14 + 4);
}

/// These fail closed where they are used, so a value that cannot be read must get there.
#[test]
fn a_value_policy_keeps_a_broken_value() {
    let classic = json!({
        "BrowserAllowLocalFiles": false,
        "BrowserAllowLocalhost": false,
        "BrowserURLAllowlist": "example.com",
        "SocketControlMode": "allowAll",
    });
    assert_eq!(read(json!({}), classic.clone()), map(classic));
}

/// Classic's opposite-sense switches never open what cmux's own domain closed.
#[test]
fn an_embedded_browser_lock_does_not_loosen_the_own_domain() {
    let own = json!({"browser.enabled": false, "BrowserURLAllowlist": []});
    let classic = json!({"DisableEmbeddedBrowser": false, "BrowserURLAllowlist": ["a.com"]});
    assert_eq!(read(own.clone(), classic), map(own));
}

/// `defaults write com.cmuxterm.app DisableCloud -bool true` is the person's,
/// not the organization's.
#[test]
fn a_value_that_is_not_forced_or_not_true_changes_nothing() {
    let mut forced = BTreeMap::new();
    read_into(&mut forced, |_| Some((json!(true), false)));
    assert_eq!(forced, BTreeMap::new());
    for value in [json!(false), json!("yes"), json!(0), json!(2), json!(null)] {
        let classic = json!({"DisableCloud": value, "DisableRemoteControl": value});
        assert_eq!(read(json!({}), classic), BTreeMap::new());
    }
}

/// Classic read `<integer>1</integer>` as on and 0 as off, and so do its keys here.
#[test]
fn a_switch_written_as_a_number_still_holds() {
    for one in [json!(1), json!(1.0)] {
        assert_eq!(
            read(json!({}), json!({"DisableCloud": one, "DisableFileTransfer": one})),
            map(json!({"DisabledFeatures": ["cloud"], "DisableFileTransfer": true}))
        );
        let kept = read(json!({}), json!({"DisableTelemetry": one, "BrowserAllowLocalhost": 0}));
        assert_eq!(kept, map(json!({"DisableTelemetry": true, "BrowserAllowLocalhost": false})));
    }
}

#[test]
fn cmuxs_own_domain_wins_and_disabled_features_add_up() {
    let own = json!({
        "DisabledFeatures": ["apps", "cloud"],
        "DisableAutoUpdate": false,
        "mobile.allowIPhoneConnections": true,
    });
    let classic = json!({
        "DisableAutoUpdate": true, "DisableRemoteConnections": true, "DisableRemoteControl": true,
    });
    assert_eq!(
        read(own, classic),
        map(json!({
            "DisabledFeatures": ["apps", "cloud", "remoteHosts"],
            "DisableAutoUpdate": false,
            "DisableDeviceDiscovery": true,
            "mobile.allowIPhoneConnections": true,
        }))
    );
    // One that cannot be read turns every feature off, and stays so.
    let broken = json!({"DisabledFeatures": "cloud"});
    assert_eq!(read(broken.clone(), json!({"DisableComputerUse": true})), map(broken));
}

/// The Mac app reads the same cases (`ClassicManagedKeysTests.swift`), so the two rules stay equal.
#[test]
fn the_shared_cases_hold() {
    let cases: Vec<Value> = serde_json::from_str(include_str!("classic_cases.json")).unwrap();
    let mut seen = std::collections::BTreeSet::new();
    for case in &cases {
        let classic = map(case["classic"].clone());
        seen.extend(classic.keys().cloned());
        let forced = read(case["own"].clone(), case["classic"].clone());
        assert_eq!(forced, map(case["forced"].clone()), "{case}");
    }
    for key in keys() {
        assert!(seen.contains(key), "no case for {key}");
    }
}
