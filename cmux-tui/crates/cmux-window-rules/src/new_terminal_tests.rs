use super::*;

fn cloud_chat_workspace() -> PlaceFacts {
    PlaceFacts {
        opens_on_chat_machine: true,
        pane_on_this_mac: true,
        chat_machine: Some("vm-1".to_owned()),
        ..PlaceFacts::default()
    }
}

#[test]
fn a_cloud_chats_workspace_opens_new_terminals_on_its_machine() {
    assert_eq!(
        place(&cloud_chat_workspace()),
        Place::Machine { machine: "vm-1".to_owned(), chat: true }
    );
}

#[test]
fn asking_for_this_mac_opens_on_this_mac() {
    let facts = PlaceFacts { on_this_mac: true, ..cloud_chat_workspace() };
    assert_eq!(place(&facts), Place::Pane);
    let in_machine_workspace =
        PlaceFacts { on_this_mac: true, pane_on_this_mac: false, ..PlaceFacts::default() };
    assert_eq!(place(&in_machine_workspace), Place::ThisMac);
}

#[test]
fn the_setting_off_keeps_terminals_on_this_mac() {
    let facts = PlaceFacts { opens_on_chat_machine: false, ..cloud_chat_workspace() };
    assert_eq!(place(&facts), Place::Pane);
    let machine_workspace = PlaceFacts { pane_on_this_mac: false, ..facts };
    assert_eq!(place(&machine_workspace), Place::ThisMac);
}

#[test]
fn after_the_chat_moves_back_new_terminals_are_local_again() {
    let moved_back = PlaceFacts { chat_machine: None, ..cloud_chat_workspace() };
    assert_eq!(place(&moved_back), Place::Pane);
    let empty_id = PlaceFacts { chat_machine: Some(String::new()), ..cloud_chat_workspace() };
    assert_eq!(place(&empty_id), Place::Pane);
}

#[test]
fn a_machine_workspace_keeps_its_own_terminals() {
    let facts = PlaceFacts { pane_on_this_mac: false, ..cloud_chat_workspace() };
    assert_eq!(place(&facts), Place::Pane);
}

#[test]
fn beside_another_machines_terminal_the_terminal_opens_there() {
    let facts =
        PlaceFacts { selected_machine: Some("ssh-box".to_owned()), ..cloud_chat_workspace() };
    assert_eq!(place(&facts), Place::Machine { machine: "ssh-box".to_owned(), chat: false });
    let off = PlaceFacts { opens_on_chat_machine: false, chat_machine: None, ..facts.clone() };
    assert_eq!(place(&off), Place::Machine { machine: "ssh-box".to_owned(), chat: false });
    let mac = PlaceFacts { on_this_mac: true, ..facts };
    assert_eq!(place(&mac), Place::Pane);
}

#[test]
fn a_plain_workspace_opens_plain_tabs() {
    let facts =
        PlaceFacts { opens_on_chat_machine: true, pane_on_this_mac: true, ..PlaceFacts::default() };
    assert_eq!(place(&facts), Place::Pane);
}

#[test]
fn a_machine_that_answers_opens_at_once() {
    let facts = WakeFacts {
        answers: true,
        paused: true,
        elapsed_ms: WAKE_DEADLINE_MS + 1,
        ..WakeFacts::default()
    };
    assert_eq!(wake_step(facts), WakeStep::Open);
}

#[test]
fn a_paused_machine_is_resumed_then_waited_on() {
    assert_eq!(wake_step(WakeFacts { paused: true, ..WakeFacts::default() }), WakeStep::Resume);
    assert_eq!(
        wake_step(WakeFacts { paused: true, waking: true, ..WakeFacts::default() }),
        WakeStep::Wait
    );
}

#[test]
fn a_running_machine_that_does_not_answer_yet_is_waited_on() {
    // "running" right after a resume, before its daemon answers.
    assert_eq!(wake_step(WakeFacts::default()), WakeStep::Connect);
    assert_eq!(
        wake_step(WakeFacts { waking: true, elapsed_ms: 60_000, ..WakeFacts::default() }),
        WakeStep::Wait
    );
}

#[test]
fn the_wait_ends_with_a_reason() {
    assert_eq!(
        wake_step(WakeFacts { waking: true, elapsed_ms: WAKE_DEADLINE_MS, ..WakeFacts::default() }),
        WakeStep::GiveUp { reason: WakeRefusal::TimedOut }
    );
    assert_eq!(
        wake_step(WakeFacts { gone: true, ..WakeFacts::default() }),
        WakeStep::GiveUp { reason: WakeRefusal::Gone }
    );
    assert_eq!(
        wake_step(WakeFacts { refused: true, ..WakeFacts::default() }),
        WakeStep::GiveUp { reason: WakeRefusal::Refused }
    );
}
