use serde_json::json;

use super::*;

#[test]
fn absent_turns_nothing_off() {
    assert_eq!(disabled_features(None), (Vec::new(), None));
}

#[test]
fn a_malformed_value_turns_everything_off() {
    for value in [json!("mcp"), json!(["mcp", 3]), json!({})] {
        let (features, problem) = disabled_features(Some(&value));
        assert!(FEATURES.iter().chain(&["particleInference"]).all(|name| features.contains(name)));
        assert!(problem.is_some());
    }
}

#[test]
fn unknown_names_are_reported_and_the_rest_applies() {
    let (features, problem) = disabled_features(Some(&json!(["mcp", "bogus", "cloud"])));
    assert_eq!(features, vec!["mcp", "cloud"]);
    assert_eq!(
        problem.as_deref(),
        Some(
            "DisabledFeatures names unknown features bogus (known: computerUse, browserAutomation, mcp, cloud, apps, remoteHosts)"
        )
    );
}

/// Particle inference is not released: its name works, and no message or schema shows it.
#[test]
fn a_gated_feature_turns_off_and_is_not_advertised() {
    let value = json!(["particleInference"]);
    assert_eq!(disabled_features(Some(&value)), (vec!["particleInference"], None));
    let (_, problem) = disabled_features(Some(&json!(["bogus"])));
    assert!(!problem.unwrap().contains("particle"));
    let published = crate::managed::manifest::files(crate::schema::Schema::embedded());
    assert!(published.iter().all(|(_, text)| !text.contains("particleInference")));
}
