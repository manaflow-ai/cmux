use std::collections::BTreeSet;

use super::*;

#[test]
fn mux_description_has_strict_input_and_open_output() {
    let reply = api_describe("list-workspaces").unwrap();

    assert_eq!(reply["contract"], API_ENVELOPE);
    assert_eq!(reply["surface"], "mux");
    assert_eq!(reply["method"], "list-workspaces");
    assert_eq!(reply["input"]["$schema"], JSON_SCHEMA);
    assert_eq!(reply["input"]["additionalProperties"], false);
    assert_eq!(reply["output"]["x-cmux-open"], true);
    assert_eq!(reply["output"]["$schema"], JSON_SCHEMA);
    assert!(reply["stream"].is_null());
}

#[test]
fn mux_description_contains_only_reachable_types() {
    let reply = api_describe("list-workspaces").unwrap();
    let types = reply["types"].as_object().unwrap();

    assert!(types.contains_key("ListWorkspacesKnown"));
    assert!(types.contains_key("ListWorkspacesSince"));
    assert!(!types.contains_key("BrowserDeviceList"));
}

#[test]
fn mux_stream_description_marks_open_items() {
    let schema = sdk_schema();
    let method = schema["commands"]
        .as_object()
        .unwrap()
        .iter()
        .find(|(_, command)| command.get("stream").is_some_and(|stream| !stream.is_null()))
        .map(|(name, _)| name.clone())
        .expect("sdk schema has a streaming command");
    let reply = api_describe(&method).unwrap();

    assert_eq!(reply["stream"]["x-cmux-open"], true);
    assert_eq!(reply["stream"]["item"]["x-cmux-open"], true);
    assert_eq!(reply["stream_item"], reply["stream"]["item"]);
}

#[test]
fn resource_description_has_metadata_and_error_schemas() {
    let reply = api_describe("workspace.list").unwrap();
    assert_eq!(reply["surface"], "resource-api-v2");
    assert_eq!(reply["class"], "read");
    assert_eq!(reply["idempotency"], "forbidden");
    assert_eq!(reply["target"], "workspace");
    assert_eq!(reply["ancestors"].as_array().unwrap().len(), 2);
    assert_eq!(reply["input"]["additionalProperties"], false);
    assert_eq!(reply["input"]["properties"]["selectors"]["additionalProperties"], false);
    assert_eq!(reply["input"]["properties"]["fields"]["additionalProperties"], false);

    let errors = reply["errors"].as_array().unwrap();
    let error_codes: BTreeSet<_> =
        errors.iter().filter_map(|error| error["code"].as_str()).collect();
    assert!(error_codes.contains("operation.failed"));
    assert!(error_codes.contains("selector.not_found"));
    for error in errors {
        assert!(error["retryable"].is_boolean());
        assert!(!error["schema"].is_null());
    }
}

#[test]
fn description_is_deterministic_and_unknown_methods_fail() {
    assert_eq!(api_describe("settings.schema").unwrap(), api_describe("settings.schema").unwrap());
    let error = api_describe("does-not-exist").unwrap_err().to_string();
    assert!(error.contains("unknown api method: does-not-exist"));
}
