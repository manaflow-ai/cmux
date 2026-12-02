use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use cmux_mobile_api::PHONE_API_JSON;
use cmux_mobile_api::lower::{Inputs, build};
use serde_json::Value;

const REGENERATE: &str = "Run CMUX_UPDATE_PHONE_API=1 cargo test -p cmux-mobile-host --test phone_api_contract \
    from cmux-next-ios/rust and commit the regenerated snapshots.";

fn acpmux_types(doc: &Value) -> BTreeMap<&str, &Value> {
    doc["types"]
        .as_object()
        .expect("phone API types object")
        .iter()
        .filter(|(name, _)| name.starts_with("acpmux."))
        .map(|(name, schema)| (name.as_str(), schema))
        .collect()
}

#[test]
fn committed_phone_acpmux_snapshot_matches_protocol_ir() {
    let committed: Value = serde_json::from_str(PHONE_API_JSON).expect("parse phone-api.json");
    // affected-reads: cmux-tui/crates/acpmux/spec/acpmux-protocol.json
    let ir_path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../../cmux-tui/crates/acpmux/spec/acpmux-protocol.json");
    let ir = std::fs::read(&ir_path).unwrap_or_else(|err| panic!("read {}: {err}", ir_path.display()));
    let ir: Value = serde_json::from_slice(&ir).expect("parse acpmux-protocol.json");

    // The host contract test checks the method list against the host's policy.
    // This test checks the schemas for the snapshot's methods without building the host.
    let methods: Vec<_> = committed["methods"]
        .as_array()
        .expect("phone API methods array")
        .iter()
        .filter(|method| method["service"] == "acpmux")
        .cloned()
        .collect();
    assert!(!methods.is_empty(), "phone API snapshot has no acpmux methods");
    let names = methods
        .iter()
        .map(|method| {
            method["name"]
                .as_str()
                .and_then(|name| name.strip_prefix("acpmux/"))
                .expect("acpmux method name starts with acpmux/")
        })
        .collect();
    let fresh = build(&Inputs {
        sdk: &Value::Null,
        acpmux: &ir,
        daemon_commands: &BTreeSet::new(),
        host_commands: &[],
        acpmux_methods: &names,
        services: &[],
    })
    .unwrap_or_else(|problems| panic!("phone API acpmux methods: {}. {REGENERATE}", problems.join("; ")));

    let committed_types = acpmux_types(&committed);
    let fresh_types = acpmux_types(&fresh);
    let changed_types: BTreeSet<_> = committed_types
        .keys()
        .chain(fresh_types.keys())
        .filter(|name| committed_types.get(**name) != fresh_types.get(**name))
        .copied()
        .collect();
    assert!(
        fresh["methods"] == Value::Array(methods) && changed_types.is_empty(),
        "phone-api.json has stale acpmux methods or types. Changed types: {changed_types:?}. {REGENERATE}"
    );
}
