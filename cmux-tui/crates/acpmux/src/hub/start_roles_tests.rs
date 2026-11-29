//! `start_roles.rs`: session/new's `_meta.acpmux.roles` is checked before the create and
//! claimed after it.

use super::super::former_names::tests::{chat, hub};
use super::*;

#[test]
fn requested_reads_trims_and_dedups_role_addresses() {
    assert!(requested(None).unwrap().is_empty());
    assert!(requested(Some(&json!({}))).unwrap().is_empty());
    assert!(requested(Some(&json!({"roles": null}))).unwrap().is_empty());
    let meta = json!({"roles": [" topic:lane-x ", "goal:ci-linux", "topic:lane-x"]});
    assert_eq!(requested(Some(&meta)).unwrap(), ["topic:lane-x", "goal:ci-linux"]);
}

#[test]
fn requested_refuses_what_is_no_role_before_anything_starts() {
    for bad in [
        json!({"roles": "topic:x"}),
        json!({"roles": [1]}),
        json!({"roles": ["lane:x"]}),
        json!({"roles": ["topic:has space"]}),
        json!({"roles": ["topic:"]}),
    ] {
        let error = requested(Some(&bad)).unwrap_err();
        assert_eq!(error.data.as_ref().unwrap()["reason"], "role.invalid", "{bad}");
    }
    let many: Vec<String> = (0..=crate::mesh::MAX_ROLES).map(|i| format!("topic:t{i}")).collect();
    assert!(requested(Some(&json!({"roles": many}))).is_err());
}

#[test]
fn a_started_chat_holds_its_topic_and_takes_it_from_an_older_holder() {
    let hub = hub();
    let old = chat(&hub, "s1", "old");
    hub.claim_role(&old, "topic:lane-x").unwrap();
    let new = chat(&hub, "s2", "new");
    hub.claim_start_roles(&new, &["topic:lane-x".to_owned()]);
    assert!(old.meta().roles.is_empty(), "the latest claim wins");
    assert!(matches!(hub.successor_for("topic:lane-x"), Some(Ok(k)) if k == "s2"));
}
