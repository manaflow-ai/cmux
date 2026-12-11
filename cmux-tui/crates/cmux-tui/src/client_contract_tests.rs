use std::path::Path;

use serde_json::Value;

use super::{contract, report};

#[test]
fn the_report_is_one_json_line_with_a_version_and_the_commands() {
    let line = report();
    assert!(!line.contains('\n'));
    let value: Value = serde_json::from_str(&line).unwrap();
    assert!(value["contract_version"].as_u64().unwrap() >= 1);
    let commands: Vec<&str> =
        value["commands"].as_array().unwrap().iter().filter_map(Value::as_str).collect();
    // The subcommand NIGHTLY 4633054079301's older client did not have.
    assert!(commands.contains(&"carrier supervise-hub"), "{commands:?}");
    let mut sorted = commands.clone();
    sorted.sort_unstable();
    sorted.dedup();
    assert_eq!(commands, sorted, "sorted, each once");
}

/// Every carrier child the app spawns (the argv fixture the real parser is
/// held to in carrier/argv_contract_tests.rs) is in the contract.
#[test]
fn every_carrier_child_of_the_app_is_in_the_contract() {
    let path = Path::new(
        std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR").leak(),
    )
    .join("../../spec/fixtures/carrier-child-argv.json");
    let fixture: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    let (_, commands) = contract();
    for child in fixture["children"].as_array().unwrap() {
        let argv: Vec<&str> =
            child["argv"].as_array().unwrap().iter().filter_map(Value::as_str).collect();
        let lead = argv[..2].join(" ");
        assert!(commands.contains(&lead), "`{lead}` is not in spec/app-client-contract.json");
    }
}
