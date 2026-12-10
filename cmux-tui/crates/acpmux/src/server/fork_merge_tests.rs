#![cfg(acpmux_tests_server)]
//! `_acpmux/fork_merge`: who may call it, the notice a parent chat gets, and that it stays off
//! without `cloud.autoCloud`.

use super::*;
use crate::placement::fork_merge::Merged;

#[test]
fn only_this_machine_or_the_person() {
    assert!(allowed(Origin::Local, false));
    assert!(allowed(Origin::LocalApp, false));
    assert!(allowed(Origin::Web, true));
    assert!(!allowed(Origin::Web, false));
    assert!(!allowed(Origin::Peer, false));
}

#[test]
fn a_conflict_is_a_warning_naming_its_files() {
    let clean = Merged { branch: "fork/p/c".into(), files: 2, conflicts: vec![] };
    let n = notice(&clean);
    assert_eq!(n["severity"], "info");
    assert_eq!(n["schema"], SCHEMA);
    assert_eq!(n["files"], 2);

    let clash = Merged { branch: "fork/p/c".into(), files: 1, conflicts: vec!["a.txt".into()] };
    let n = notice(&clash);
    assert_eq!(n["severity"], "warning");
    assert_eq!(n["conflicts"][0], "a.txt");
    assert!(n["title"].as_str().unwrap().contains("conflicts"));
}

#[tokio::test]
async fn off_without_auto_cloud() {
    let hub = super::super::acp_list_tests::fleet_hub(0, 0).await;
    let err =
        handle(&hub, &serde_json::json!({"op": "base", "sessionId": "x", "child": "y"}), false)
            .await
            .unwrap_err();
    assert!(err.message.contains("cloud.autoCloud"), "{}", err.message);
}
