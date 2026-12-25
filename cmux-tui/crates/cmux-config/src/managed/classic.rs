//! Forced keys of a profile written for classic cmux (`com.cmuxterm.app`),
//! which 2.0 updates in place (cmux#86216). A key 2.0 kept is taken as it is;
//! the others become the 2.0 control that turns the same thing off. Nothing
//! here turns anything on: a key that is absent, `false`, of the wrong type
//! or not forced changes nothing.
//!
//! The one place of this rule: the Rust reader calls [`read_into`], the Mac
//! app's reader the `managed.classic` op.

use std::collections::BTreeMap;

use serde_json::{Value, json};

/// Keys 2.0 still reads under their own name.
const KEPT: [&str; 2] = ["DisableAutoUpdate", "DisableTelemetry"];

/// Keys that turn `DisabledFeatures` off. Cloud machines are attached over a
/// connection cmux makes, which `DisableRemoteConnections` always covered.
const FEATURES: [(&str, &[&str]); 3] = [
    ("DisableCloud", &["cloud"]),
    ("DisableComputerUse", &["computerUse"]),
    ("DisableRemoteConnections", &["remoteHosts", "cloud"]),
];

/// Keys that keep other devices from reaching this Mac.
const DEVICES: [&str; 3] =
    ["DisableRemoteControl", "DisableIncomingDeviceAccess", "DisableIrohNetworking"];

const ALLOW_IPHONE: &str = "mobile.allowIPhoneConnections";
const DISABLED_FEATURES: &str = "DisabledFeatures";

/// Every classic key with an effect.
pub fn keys() -> impl Iterator<Item = &'static str> {
    KEPT.into_iter().chain(FEATURES.iter().map(|(key, _)| *key)).chain(DEVICES)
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
pub fn apply(forced: &mut BTreeMap<String, Value>, classic: &BTreeMap<String, Value>) {
    let on = |key: &str| classic.get(key).and_then(Value::as_bool) == Some(true);
    for key in KEPT {
        if let Some(value) = classic.get(key) {
            forced.entry(key.to_string()).or_insert_with(|| value.clone());
        }
    }
    if DEVICES.into_iter().any(on) {
        forced.entry(ALLOW_IPHONE.to_string()).or_insert(Value::Bool(false));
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
