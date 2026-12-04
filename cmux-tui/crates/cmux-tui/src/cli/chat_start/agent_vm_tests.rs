use super::*;
use serde_json::json;

fn vm(id: &str, status: &str, by: &str, at: &str) -> Value {
    json!({"machine_id": id, "title": format!("cloud-chats-{id}"), "status": status,
        "created_by": by, "last_active_at": at})
}

fn listed(machines: Vec<Value>) -> Value {
    json!({"loaded": true, "account": {"signed_in": true, "user": "user_me"}, "machines": machines})
}

fn on(id: &str) -> AgentVm {
    AgentVm::On(Machine::Target(id.to_owned()))
}

/// Two chats in a row land on the same agent VM: the pick reads only the list, so the same
/// list (and the list after the first chat, which marks the VM used just now) gives one VM.
#[test]
fn two_auto_starts_pick_the_same_agent_vm() {
    let before = listed(vec![
        vm("m_old", "running", "user_me", "2026-11-28T10:00:00Z"),
        vm("m_agent", "running", "user_me", "2026-11-29T09:00:00Z"),
    ]);
    assert_eq!(pick(&before), on("m_agent"));
    assert_eq!(pick(&before), on("m_agent"));
    let after = listed(vec![
        vm("m_old", "running", "user_me", "2026-11-28T10:00:00Z"),
        vm("m_agent", "running", "user_me", "2026-11-29T09:05:00Z"),
    ]);
    assert_eq!(pick(&after), on("m_agent"));
}

/// A paused agent VM is resumed for the chat, rather than replaced by a new VM with no login.
/// A running one comes first.
#[test]
fn a_paused_agent_vm_is_resumed_and_a_running_one_comes_first() {
    let paused = listed(vec![vm("m_agent", "paused", "user_me", "2026-11-29T09:00:00Z")]);
    assert_eq!(pick(&paused), on("m_agent"));
    let both = listed(vec![
        vm("m_paused", "paused", "user_me", "2026-11-29T09:30:00Z"),
        vm("m_running", "running", "user_me", "2026-11-28T09:00:00Z"),
    ]);
    assert_eq!(pick(&both), on("m_running"));
}

/// Never someone else's VM (a teammate's holds their login, not this person's), a VM made for
/// something else, or one failing or going away.
#[test]
fn never_another_persons_vm_a_fleet_vm_or_one_going_away() {
    let others = listed(vec![
        vm("m_teammate", "running", "user_other", "2026-11-29T09:00:00Z"),
        json!({"machine_id": "m_lease", "title": "lease-7", "status": "running",
            "created_by": "user_me"}),
        vm("m_failed", "failed", "user_me", "2026-11-29T09:00:00Z"),
        vm("m_gone", "deleting", "user_me", "2026-11-29T09:00:00Z"),
    ]);
    assert_eq!(pick(&others), AgentVm::On(Machine::New));
}

/// No agent VM yet: a new one (which becomes it). One still being made: nothing to start on, so
/// not a second VM.
#[test]
fn none_is_a_new_vm_and_one_being_made_is_waited_for() {
    assert_eq!(pick(&listed(vec![])), AgentVm::On(Machine::New));
    let mut making = listed(vec![]);
    making["creating"] = json!([{"status": "creating"}]);
    assert_eq!(pick(&making), AgentVm::Making);
    making["creating"] = json!([{"status": "failed"}]);
    assert_eq!(pick(&making), AgentVm::On(Machine::New));
}

/// A list Auto cannot read (signed out, not loaded yet) is a new VM as before; the Cloud start
/// reads the list itself and refuses it with its own reason.
#[test]
fn an_unreadable_list_is_a_new_vm_as_before() {
    let signed_out = json!({"account": {"signed_in": false}, "machines": []});
    assert_eq!(pick(&signed_out), AgentVm::On(Machine::New));
    let unloaded = json!({"loaded": false});
    assert_eq!(pick(&unloaded), AgentVm::On(Machine::New));
}
