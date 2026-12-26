//! Forced keys of a profile written for classic cmux (`com.cmuxterm.app`),
//! which 2.0 updates in place (cmux#86216). A key 2.0 kept is taken as it is;
//! the others become the 2.0 control that turns the same thing off. Nothing
//! here turns anything on: a key that is absent or not forced changes
//! nothing, and neither does a lock that is `false` or of the wrong type. The integers 1 and 0 are
//! `true` and `false`, as classic read them: some MDM servers write a switch that way.
//!
//! The Rust reader calls [`read_into`]. The Mac app's reader has the same rule in
//! `ManagedPreferences+Classic.swift`; both are tested against `classic_cases.json`.

use std::collections::BTreeMap;

use serde_json::{Value, json};

/// Keys 2.0 still reads under their own name, whatever their value: the reader of each decides
/// what a value it cannot use means (`BrowserURLAllowlist` and `SocketControlMode` fail closed).
const KEPT: [&str; 6] = [
    "BrowserAllowLocalFiles",
    "BrowserAllowLocalhost",
    "BrowserURLAllowlist",
    "DisableAutoUpdate",
    "DisableTelemetry",
    "SocketControlMode",
];

/// The keys of [`KEPT`] that are switches.
const KEPT_SWITCHES: [&str; 4] =
    ["BrowserAllowLocalFiles", "BrowserAllowLocalhost", "DisableAutoUpdate", "DisableTelemetry"];

/// Locks 2.0 still reads under their own name, taken only when `true`.
const LOCKS: [&str; 4] = [
    "DisableAICredentialUpload",
    "DisableDeviceDiscovery",
    "DisableFileTransfer",
    "DisableTLSTrustBypass",
];

/// Keys that turn `DisabledFeatures` off. Cloud machines are attached over a
/// connection cmux makes, which `DisableRemoteConnections` always covered. A custom sidebar is an
/// app in 2.0, and nothing turns off one app alone.
const FEATURES: [(&str, &[&str]); 4] = [
    ("DisableCloud", &["cloud"]),
    ("DisableComputerUse", &["computerUse"]),
    ("DisableCustomSidebars", &["apps"]),
    ("DisableRemoteConnections", &["remoteHosts", "cloud"]),
];

const ALLOW_IPHONE: &str = "mobile.allowIPhoneConnections";
const BROWSER_ENABLED: &str = "browser.enabled";

/// Keys that turn a setting off. The first three keep other devices from reaching this Mac.
const SETTINGS_OFF: [(&str, &str); 4] = [
    ("DisableRemoteControl", ALLOW_IPHONE),
    ("DisableIncomingDeviceAccess", ALLOW_IPHONE),
    ("DisableIrohNetworking", ALLOW_IPHONE),
    ("DisableEmbeddedBrowser", BROWSER_ENABLED),
];
const DISABLED_FEATURES: &str = "DisabledFeatures";

const DISCOVERY: &str = "DisableDeviceDiscovery";
/// Keys that also turned off looking for other computers in classic.
const DISCOVERY_OFF: [&str; 3] =
    ["DisableIrohNetworking", "DisableRemoteConnections", "DisableRemoteControl"];

/// A switch as classic read it: a boolean, or the number 1 or 0.
fn switch(value: &Value) -> Option<bool> {
    value.as_bool().or_else(|| match value.as_f64()? {
        1.0 => Some(true),
        0.0 => Some(false),
        _ => None,
    })
}

/// Every classic key with an effect.
fn keys() -> impl Iterator<Item = &'static str> {
    KEPT.into_iter()
        .chain(LOCKS)
        .chain(FEATURES.iter().map(|(key, _)| *key))
        .chain(SETTINGS_OFF.iter().map(|(key, _)| *key))
}

/// Adds what the classic domain forces to `forced`, the values cmux's own
/// domain forces. `lookup` answers a key's value there and whether it is
/// forced: it is the app's own preference domain, so any other value could be
/// the person's.
pub fn read_into(
    forced: &mut BTreeMap<String, Value>,
    lookup: impl Fn(&str) -> Option<(Value, bool)>,
) {
    let classic: BTreeMap<String, Value> = keys()
        .filter_map(|key| match lookup(key) {
            Some((value, true)) => Some((key.to_string(), value)),
            _ => None,
        })
        .collect();
    apply(forced, &classic);
}

/// Adds the forced classic values `classic` to `forced`. A value cmux's own
/// domain forces for the same key wins; `DisabledFeatures` gets the features
/// of both.
fn apply(forced: &mut BTreeMap<String, Value>, classic: &BTreeMap<String, Value>) {
    let on = |key: &str| classic.get(key).and_then(switch) == Some(true);
    for key in KEPT {
        if let Some(value) = classic.get(key) {
            let read = KEPT_SWITCHES.contains(&key).then(|| switch(value)).flatten();
            forced
                .entry(key.to_string())
                .or_insert_with(|| read.map_or_else(|| value.clone(), Value::Bool));
        }
    }
    for key in LOCKS.into_iter().filter(|key| on(key)) {
        forced.entry(key.to_string()).or_insert(Value::Bool(true));
    }
    if DISCOVERY_OFF.into_iter().any(on) {
        forced.entry(DISCOVERY.to_string()).or_insert(Value::Bool(true));
    }
    for (_, setting) in SETTINGS_OFF.iter().filter(|(key, _)| on(key)) {
        forced.entry((*setting).to_string()).or_insert(Value::Bool(false));
    }
    let off = FEATURES.iter().filter(|(key, _)| on(key)).flat_map(|(_, features)| *features);
    for feature in off {
        let list = forced.entry(DISABLED_FEATURES.to_string()).or_insert_with(|| json!([]));
        // A value of another type already turns every feature off.
        if let Some(list) = list.as_array_mut()
            && !list.iter().any(|name| name.as_str() == Some(feature))
        {
            list.push(json!(feature));
        }
    }
}

#[cfg(test)]
#[path = "classic_tests.rs"]
mod tests;
