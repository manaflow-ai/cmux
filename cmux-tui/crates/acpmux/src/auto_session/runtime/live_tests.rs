use super::*;

fn view(holder: Holder, auto: bool, state: State) -> SessionView {
    let mut view: SessionView = serde_json::from_value(serde_json::json!({
        "id": "c", "auto": auto, "holder": holder.to_string(), "epoch": 2,
        "state": state, "version": 1, "team": "team_1",
    }))
    .unwrap();
    view.state = state;
    view
}

#[test]
fn the_laptop_syncs_with_a_machine_that_took_the_chat_in() {
    let at = |v: SessionView| wanted(Side::Laptop, Some(&v));
    let synced = Some(("vm_a".to_owned(), Some("team_1".to_owned())));
    assert_eq!(at(view(Holder::vm("vm_a"), true, State::Cloud)), synced);
    assert_eq!(at(view(Holder::vm("vm_a"), true, State::ComingBack)), synced);
    // Not acked yet: the machine is still making the folder.
    assert_eq!(at(view(Holder::vm("vm_a"), true, State::Resuming)), None);
    // Home, parked, or Auto off: no sync.
    assert_eq!(at(view(Holder::device("d1"), true, State::Local)), None);
    assert_eq!(at(view(Holder::Parked, true, State::Parked)), None);
    assert_eq!(at(view(Holder::vm("vm_a"), false, State::Cloud)), None);
    assert_eq!(wanted(Side::Laptop, None), None);
    // A machine never syncs a chat it holds with itself.
    let held = view(Holder::vm("vm_a"), true, State::Cloud);
    assert_eq!(wanted(Side::Machine, Some(&held)), None);
}
