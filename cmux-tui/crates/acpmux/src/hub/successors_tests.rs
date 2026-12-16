//! `successors.rs`: a session answers for the sessions it took over and the roles it claimed.

use super::super::former_names::tests::{chat, hub};
use super::*;

#[test]
fn succeed_records_the_names_and_a_send_to_one_finds_the_heir() {
    let hub = hub();
    let heir = chat(&hub, "s2", "goal-ci-240936");
    let out = hub.succeed(&heir, &["far/goal-ci-a-2".to_owned()]).unwrap();
    assert_eq!(out["added"], json!(["far/goal-ci-a-2"]));
    assert_eq!(heir.meta().succeeds, ["far/goal-ci-a-2"]);
    match hub.successor_for("far/goal-ci-a-2") {
        Some(Ok(key)) => assert_eq!(key, "s2"),
        other => panic!("no successor: {other:?}"),
    }
    // A name some live session still has is never redirected.
    assert!(hub.successor_for("goal-ci-240936").is_none());
}

#[test]
fn a_second_heir_takes_the_name_from_the_first() {
    let hub = hub();
    let a = chat(&hub, "s1", "a");
    let b = chat(&hub, "s2", "b");
    hub.succeed(&a, &["far/old".to_owned()]).unwrap();
    hub.succeed(&b, &["far/old".to_owned()]).unwrap();
    assert!(a.meta().succeeds.is_empty(), "one heir per name here");
    assert!(matches!(hub.successor_for("far/old"), Some(Ok(k)) if k == "s2"));
}

#[test]
fn succeed_refuses_itself_and_bad_names() {
    let hub = hub();
    let a = chat(&hub, "s1", "a");
    assert!(hub.succeed(&a, &["a".to_owned()]).is_err());
    assert!(hub.succeed(&a, &["has space".to_owned()]).is_err());
    assert!(hub.succeed(&a, &[]).is_err());
}

#[test]
fn a_role_claim_moves_to_the_newest_claimant() {
    let hub = hub();
    let a = chat(&hub, "s1", "a");
    let b = chat(&hub, "s2", "b");
    hub.claim_role(&a, "goal:ci-linux").unwrap();
    assert!(matches!(hub.successor_for("goal:ci-linux"), Some(Ok(k)) if k == "s1"));
    let out = hub.claim_role(&b, "goal:ci-linux").unwrap();
    assert_eq!(out["releasedFrom"], json!(["a"]));
    assert!(a.meta().roles.is_empty());
    assert!(matches!(hub.successor_for("goal:ci-linux"), Some(Ok(k)) if k == "s2"));
    hub.release_role(&b, "goal:ci-linux").unwrap();
    assert!(hub.successor_for("goal:ci-linux").is_none());
    assert!(hub.release_role(&b, "goal:ci-linux").is_err(), "nothing held");
    assert!(hub.claim_role(&b, "goal:has space").is_err());
    assert!(hub.claim_role(&b, "lane:x").is_err());
}

#[test]
fn roles_list_shows_roles_and_successor_entries() {
    let hub = hub();
    let a = chat(&hub, "s1", "a");
    hub.claim_role(&a, "area:ci").unwrap();
    hub.succeed(&a, &["far/old".to_owned()]).unwrap();
    let ls = hub.roles_list();
    assert_eq!(ls["sessions"][0]["name"], "a");
    assert_eq!(ls["sessions"][0]["roles"][0]["address"], "area:ci");
    assert_eq!(ls["sessions"][0]["succeeds"], json!(["far/old"]));
}

#[test]
fn the_heartbeat_row_lists_successor_entries_and_roles() {
    let former = crate::mesh::heartbeat_former_names(&["old".into()], &["far/x".into()]);
    assert_eq!(former, ["old", "far/x"]);
}

/// A role a session on another machine holds is listed here, from the hub book: a reader that saw
/// only this machine's roles called `area:base-reds` unowned and claimed it from its holder
/// (2026-12-14 08:27Z, 2026-12-15 01:23Z).
#[test]
fn roles_list_names_a_holder_on_another_machine() {
    let hub = hub();
    let ls = hub.roles_list();
    assert_eq!(ls["meshRead"], false, "no book read yet is not \"no holder\": {ls}");
    assert_eq!(ls["mesh"], json!([]));
    let claim = |address: &str, at: u64| RoleClaim { address: address.into(), claimed_at: at };
    let row = |id: &str, name: &str, roles: Vec<RoleClaim>| crate::mesh::BookSession {
        name: name.into(),
        session_id: id.into(),
        host: "machine-b".into(),
        daemon_id: "d-b".into(),
        harness: "claude".into(),
        state: "ready".into(),
        last_seen_at: 5,
        roles,
        ..Default::default()
    };
    let hosts: std::collections::BTreeMap<String, u64> =
        [("machine-b".to_owned(), 5)].into_iter().collect();
    hub.set_mesh_book(
        hosts.clone(),
        vec![row("r1", "rfd-lead", vec![claim("area:base-reds", 7)]), row("r2", "idle", vec![])],
    );
    let ls = hub.roles_list();
    assert_eq!(ls["meshRead"], true);
    assert_eq!(ls["meshHosts"], json!(["machine-b"]));
    assert_eq!(ls["mesh"].as_array().map(Vec::len), Some(1), "{ls}");
    assert_eq!(ls["mesh"][0]["host"], "machine-b");
    assert_eq!(ls["mesh"][0]["sessionId"], "r1");
    assert_eq!(ls["mesh"][0]["name"], "rfd-lead");
    assert_eq!(ls["mesh"][0]["roles"][0]["address"], "area:base-reds");

    // A read where only the roles changed is seen: the row is built again, not kept.
    hub.set_mesh_book(hosts, vec![row("r1", "rfd-lead", vec![]), row("r2", "idle", vec![])]);
    assert_eq!(hub.roles_list()["mesh"], json!([]));
}

/// A claimed role stays with its session through an idle or hibernated stretch: only a release,
/// a newer claim or the session's close takes it.
#[test]
fn a_claimed_role_survives_until_released() {
    let hub = hub();
    let a = chat(&hub, "s1", "a");
    hub.claim_role(&a, "area:base-reds").unwrap();
    assert_eq!(hub.roles_list()["sessions"][0]["roles"][0]["address"], "area:base-reds");
    assert!(matches!(hub.successor_for("area:base-reds"), Some(Ok(k)) if k == "s1"));
    hub.release_role(&a, "area:base-reds").unwrap();
    assert!(hub.successor_for("area:base-reds").is_none());
}
