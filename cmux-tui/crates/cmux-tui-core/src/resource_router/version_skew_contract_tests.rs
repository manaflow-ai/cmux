//! Version-skew contract for the daemon's `sidebar.get` reply (Leo, 2026-11-29: "ok well we need
//! to add better gracefulness for all our various version changes"). In cmux#66145 a reducer that
//! wrote `host_group` before the catalog listed it made 279 of 279 `sidebar.get` calls on Leo's
//! NIGHTLY fail: the daemon refused its whole reply for one unknown field on `sections[13]`.
//!
//! The recorded replies in `version_skew_fixtures/` are the shapes a daemon one version back (N-1),
//! this version (N) and one ahead (N+1) produce. The catalog check alone (`strict`) refuses the
//! N+1 reply, as in #66145. The reply a client receives (`validate_operation_outcome`) must carry
//! every one of them, with unknown fields removed and the known ones intact.
//!
//! The detector in `sidebar_doc_catalog_tests.rs` stays strict, so CI still catches a reducer field
//! missing from the catalog; this file covers the binary that ships anyway.

use serde_json::{Value, json};

use super::*;

const SIDEBAR_GET_REPLIES: [(&str, &str); 3] = [
    ("n-1", include_str!("version_skew_fixtures/sidebar.get.n-1.json")),
    ("n", include_str!("version_skew_fixtures/sidebar.get.n.json")),
    ("n+1", include_str!("version_skew_fixtures/sidebar.get.n+1.json")),
];

fn reply(name: &str) -> Value {
    let (_, text) = SIDEBAR_GET_REPLIES.iter().find(|(n, _)| *n == name).unwrap();
    serde_json::from_str(text).unwrap()
}

#[test]
fn every_recorded_sidebar_get_reply_reaches_the_client() {
    let mut strict_failures = Vec::new();
    let mut delivered_failures = Vec::new();
    for (name, text) in SIDEBAR_GET_REPLIES {
        let result: Value = serde_json::from_str(text).unwrap();
        if validate_operation_result(ResourceOperation::SidebarGet, &result).is_err() {
            strict_failures.push(name);
        }
        if validate_operation_outcome(ResourceOperation::SidebarGet, Ok(result)).is_err() {
            delivered_failures.push(name);
        }
    }
    // Before this change the delivered reply was the strict one: the N+1 reply (the #66145 case) failed.
    assert_eq!(strict_failures, ["n+1"], "the fixture still reproduces #66145");
    assert_eq!(delivered_failures, Vec::<&str>::new(), "a skewed reply was refused");
}

#[test]
fn a_newer_reply_loses_only_the_fields_this_catalog_does_not_list() {
    let delivered =
        validate_operation_outcome(ResourceOperation::SidebarGet, Ok(reply("n+1"))).unwrap();
    let mut expected = reply("n+1");
    expected.as_object_mut().unwrap().remove("layout_epoch");
    expected["sections"][13].as_object_mut().unwrap().remove("host_group_color");
    expected["items"][0].as_object_mut().unwrap().remove("pinned_at");
    assert_eq!(delivered, expected);
    assert_eq!(delivered["sections"].as_array().unwrap().len(), 14);
    assert_eq!(delivered["sections"][13]["host_group"], true, "known fields are kept");
}

#[test]
fn a_reply_that_is_wrong_not_just_newer_is_still_refused() {
    let mut wrong_type = reply("n+1");
    wrong_type["sections"][2]["keeps_closed"] = json!("yes");
    let error = validate_operation_outcome(ResourceOperation::SidebarGet, Ok(wrong_type))
        .expect_err("a wrong type passed");
    assert_eq!(error.code, "operation.failed");

    let mut missing = reply("n");
    missing["sections"][0].as_object_mut().unwrap().remove("order");
    validate_operation_outcome(ResourceOperation::SidebarGet, Ok(missing))
        .expect_err("a missing required field passed");
}

#[test]
fn every_operation_result_tolerates_a_field_from_a_newer_daemon() {
    // The class, not only sidebar.get: each operation's catalog result, with an unknown key added
    // to its top-level object, still reaches the client.
    let catalog = operation_catalog();
    let mut refused = Vec::new();
    let mut checked = 0;
    for name in catalog["operations"].as_object().unwrap().keys() {
        let Ok(operation) = serde_json::from_value::<ResourceOperation>(json!(name)) else {
            continue;
        };
        let (_, descriptor) = operation_descriptor(operation).unwrap();
        let mut result = super::tests::catalog_fixture(&descriptor["result"], &HashMap::new());
        if validate_operation_result(operation, &result).is_err() {
            continue; // the generated fixture does not fit this result; nothing to compare
        }
        let Some(object) = result.as_object_mut() else { continue };
        object.insert("field_from_a_newer_daemon".into(), json!(1));
        checked += 1;
        if validate_operation_outcome(operation, Ok(result)).is_err() {
            refused.push(name.clone());
        }
    }
    assert!(checked > 50, "only {checked} operations checked");
    assert_eq!(refused, Vec::<String>::new());
}
