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
            "DisabledFeatures": ["cloud", "remoteHosts"],
            "mobile.allowIPhoneConnections": false,
        }))
    );
}

#[test]
fn each_classic_key_has_its_own_effect() {
    let phone_off = json!({"mobile.allowIPhoneConnections": false});
    for (key, effect) in [
        ("DisableAutoUpdate", json!({"DisableAutoUpdate": true})),
        ("DisableTelemetry", json!({"DisableTelemetry": true})),
        ("DisableCloud", json!({"DisabledFeatures": ["cloud"]})),
        ("DisableComputerUse", json!({"DisabledFeatures": ["computerUse"]})),
        ("DisableRemoteConnections", json!({"DisabledFeatures": ["remoteHosts", "cloud"]})),
        ("DisableRemoteControl", phone_off.clone()),
        ("DisableIncomingDeviceAccess", phone_off.clone()),
        ("DisableIrohNetworking", phone_off),
    ] {
        assert!(keys().any(|k| k == key), "{key} is not read");
        assert_eq!(read(json!({}), json!({key: true})), map(effect), "{key}");
    }
    assert_eq!(keys().count(), 8);
}

/// `defaults write com.cmuxterm.app DisableCloud -bool true` is the person's,
/// not the organization's.
#[test]
fn a_value_that_is_not_forced_or_not_true_changes_nothing() {
    let mut forced = BTreeMap::new();
    read_into(&mut forced, |_| Some((json!(true), false)));
    assert_eq!(forced, BTreeMap::new());
    for value in [json!(false), json!("yes"), json!(1.0)] {
        let classic = json!({"DisableCloud": value, "DisableRemoteControl": value});
        assert_eq!(read(json!({}), classic), BTreeMap::new());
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
            "mobile.allowIPhoneConnections": true,
        }))
    );
    // One that cannot be read turns every feature off, and stays so.
    let broken = json!({"DisabledFeatures": "cloud"});
    assert_eq!(read(broken.clone(), json!({"DisableComputerUse": true})), map(broken));
}
