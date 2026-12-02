//! `spec/api-registry.json` against the specs it names, in this checkout: the
//! same check `api-compat-check --registry` runs in CI.

use std::path::Path;

#[test]
fn the_committed_api_registry_matches_every_spec() {
    let crate_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
    // The registry's specs and SCAN_DIRS, not the whole tree (scripts/ci/cargo_affected.py):
    // affected-reads: cmux-tui cmux-next-ios/rust/crates
    let repo = crate_dir.join("../../..");
    let mut registry: serde_json::Value = serde_json::from_slice(
        &std::fs::read(crate_dir.join("../../spec/api-registry.json")).unwrap(),
    )
    .unwrap();
    let problems = cmux_api_compat::registry::check(&mut registry, &repo, false);
    assert!(
        problems.is_empty(),
        "{}\nrun: cargo run -p cmux-api-compat --bin api-compat-check --locked -- --registry --write",
        problems.join("\n")
    );
}

#[test]
fn a_new_method_list_spec_without_a_row_fails() {
    let dir = std::env::temp_dir().join(format!("api-registry-{}", std::process::id()));
    let spec = dir.join("cmux-tui/spec");
    std::fs::create_dir_all(&spec).unwrap();
    std::fs::write(spec.join("known.json"), r#"{"methods":[{"name":"a"}]}"#).unwrap();
    std::fs::write(spec.join("stray.json"), r#"{"commands":{"x":{}}}"#).unwrap();
    let mut registry = serde_json::json!({"surfaces": [{
        "id": "known", "daemon": "d", "transport": "t", "served_by": "known.describe",
        "spec": "cmux-tui/spec/known.json", "lists": {"methods": "/methods"}
    }]});
    let written = cmux_api_compat::registry::check(&mut registry, &dir, true);
    assert_eq!(written.len(), 1, "{written:?}");
    assert!(written[0].starts_with("cmux-tui/spec/stray.json"), "{written:?}");
    assert_eq!(registry["surfaces"][0]["counts"]["methods"], 1);

    registry["not_api"] = serde_json::json!({"cmux-tui/spec/stray.json": "test"});
    assert!(cmux_api_compat::registry::check(&mut registry, &dir, false).is_empty());

    std::fs::write(spec.join("known.json"), r#"{"methods":[{"name":"b"}]}"#).unwrap();
    let drift = cmux_api_compat::registry::check(&mut registry, &dir, false);
    assert!(drift.iter().any(|p| p.contains("method names changed")), "{drift:?}");
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn a_row_without_a_spec_must_name_its_gap() {
    let mut registry = serde_json::json!({"surfaces": [{
        "id": "hub", "daemon": "d", "transport": "t", "served_by": "hub.describe", "spec": null
    }]});
    let problems =
        cmux_api_compat::registry::check(&mut registry, Path::new("/nonexistent"), false);
    assert_eq!(problems, vec!["hub: a row with `spec: null` must say why in `gap`".to_owned()]);
}
