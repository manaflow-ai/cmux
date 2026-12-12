#![cfg(acpmux_tests_server)]
use super::*;
use std::time::Duration;

#[test]
fn cloud_prepare_deadline_is_defaulted_bounded_and_strictly_typed() {
    assert_eq!(preparation_budget(None, 1000).unwrap(), Duration::from_secs(120));
    assert_eq!(preparation_budget(Some(&json!(601000)), 1000).unwrap(), Duration::from_secs(600));
    for invalid in [json!(1000), json!(999), json!(601001), json!(null), json!("2000"), json!(-1)] {
        assert!(preparation_budget(Some(&invalid), 1000).is_err(), "{invalid}");
    }
}
