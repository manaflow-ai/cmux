//! `DisabledFeatures` (Swift `ManagedPreferences.disabledFeatures`): a
//! malformed value turns every feature off (the administrator meant to
//! restrict), an unknown name is reported and ignored, and a problem never
//! turns a feature on.

use serde_json::Value;

/// The features an action can belong to (Swift `ActionFeature`), in case order.
pub const FEATURES: [&str; 6] =
    ["computerUse", "browserAutomation", "mcp", "cloud", "apps", "remoteHosts"];

/// Features not released yet. Their names work, so an administrator can turn one off ahead of its
/// release, but no message, schema or document names them until the release gate is gone.
pub const GATED_FEATURES: [&str; 1] = ["particleInference"];

fn all() -> impl Iterator<Item = &'static str> {
    FEATURES.into_iter().chain(GATED_FEATURES)
}

/// `(features, problem message)` for the forced policy value of `DisabledFeatures`.
pub fn disabled_features(value: Option<&Value>) -> (Vec<&'static str>, Option<String>) {
    let Some(value) = value else { return (Vec::new(), None) };
    let items = value.as_array().filter(|items| items.iter().all(Value::is_string));
    let Some(items) = items else {
        return (
            all().collect(),
            Some("DisabledFeatures must be an array of feature names; every feature is turned off until it is fixed".into()),
        );
    };
    let names: Vec<&str> = items.iter().filter_map(Value::as_str).collect();
    let unknown: Vec<&str> = names.iter().copied().filter(|n| !all().any(|f| f == *n)).collect();
    let features: Vec<&'static str> = all().filter(|f| names.contains(f)).collect();
    let problem = (!unknown.is_empty()).then(|| {
        format!(
            "DisabledFeatures names unknown features {} (known: {})",
            unknown.join(", "),
            FEATURES.join(", ")
        )
    });
    (features, problem)
}

#[cfg(test)]
#[path = "features_tests.rs"]
mod tests;
