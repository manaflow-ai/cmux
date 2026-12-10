use super::{GroupFacts, group_of, one_parent_refusal};
use serde_json::json;

fn facts(set: Option<&str>, vm: bool, leased: bool, reg: bool) -> GroupFacts {
    GroupFacts { set: set.map(str::to_owned), vm_boundary: vm, leased, registry_agent_vm: reg }
}

#[test]
fn derives_from_how_the_machine_is_run_never_its_name() {
    assert_eq!(group_of(&facts(None, false, false, false)), "own");
    assert_eq!(group_of(&facts(None, true, false, false)), "agent");
    assert_eq!(group_of(&facts(None, false, true, false)), "agent");
    assert_eq!(group_of(&facts(None, false, false, true)), "agent");
}

#[test]
fn the_persons_own_placing_wins() {
    assert_eq!(group_of(&facts(Some("own"), true, true, true)), "own");
    assert_eq!(group_of(&facts(Some("agent"), false, false, false)), "agent");
    assert_eq!(group_of(&facts(Some("bogus"), false, false, true)), "agent");
}

#[test]
fn a_provisioned_vm_holds_one_parent_session() {
    let root = json!({"name": "lead", "status": "idle"});
    let child = json!({"name": "kid", "startedBy": {"id": "s1"}});
    let closed = json!({"name": "old", "status": "closed"});
    assert!(one_parent_refusal("vm-1", "agent", false, [root.clone()]).is_some());
    assert!(
        one_parent_refusal("vm-1", "agent", false, [child, closed]).is_none(),
        "children and closed rows"
    );
    assert!(
        one_parent_refusal("vm-1", "agent", true, [root.clone()]).is_none(),
        "a sub-session start"
    );
    assert!(one_parent_refusal("my-vm", "own", false, [root]).is_none(), "own machines");
    assert!(one_parent_refusal("vm-1", "agent", false, []).is_none(), "the first parent");
}

#[test]
fn only_a_leased_vm_or_the_persons_agent_placing_is_refused() {
    use super::refused_group;
    assert_eq!(refused_group(true, None), "agent", "a Cloud VM the app leased");
    assert_eq!(refused_group(false, None), "own", "a fleet VM keeps its many lanes");
    assert_eq!(refused_group(false, Some("agent")), "agent");
    assert_eq!(refused_group(true, Some("own")), "own");
}

#[test]
fn config_round_trips_group() {
    let pc: crate::config::PeerConfig =
        serde_json::from_str(r#"{"url":"ssh://a","group":"agent"}"#).unwrap();
    assert_eq!(pc.group.as_deref(), Some("agent"));
    let v = serde_json::to_value(&pc).unwrap();
    assert_eq!(v["group"], "agent");
    let none: crate::config::PeerConfig = serde_json::from_str(r#"{"url":"ssh://a"}"#).unwrap();
    assert!(serde_json::to_value(&none).unwrap().get("group").is_none());
}
