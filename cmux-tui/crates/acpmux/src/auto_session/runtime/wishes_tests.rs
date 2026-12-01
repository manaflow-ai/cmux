use cmux_auto_session::wire::{Holder, MoveWish, State as Shown};

use super::*;

fn view(moving: Option<MoveWish>) -> SessionView {
    SessionView {
        id: "c".into(),
        title: String::new(),
        harness: String::new(),
        team: None,
        owner: String::new(),
        auto: true,
        keep_in_cloud: true,
        holder: Holder::device("laptop-1"),
        epoch: 1,
        state: Shown::Local,
        blocked: None,
        needs_run: false,
        standby: Vec::new(),
        last_seq: 3,
        snapshot: 1,
        inbox: 0,
        inbox_acked: 0,
        repo: None,
        version: 7,
        created_at: 0,
        updated_at: 0,
        lease_expires_at: 0,
        moving,
    }
}

fn wish(to: MoveTo, at: u64) -> Option<MoveWish> {
    Some(MoveWish { to, device: None, at })
}

#[test]
fn a_wish_is_told_once_and_again_when_asked_again() {
    assert_eq!(fresh(&view(None), None), None, "no wish, nothing to tell");
    let asked = view(wish(MoveTo::Cloud, 100));
    assert_eq!(fresh(&asked, None), Some((MoveTo::Cloud, 100)));
    assert_eq!(fresh(&asked, Some(100)), None, "the same ask is told once");
    let again = view(wish(MoveTo::Cloud, 250));
    assert_eq!(fresh(&again, Some(100)), Some((MoveTo::Cloud, 250)), "asked again: a new wish");
}

#[test]
fn only_a_laptop_that_holds_the_chat_watches_it() {
    let mut chat = Chat::new(Side::Laptop, 0);
    assert!(!watched(&chat), "a chat not registered yet has no wish to act on");
    chat.state = State::Holding { epoch: 1 };
    assert!(watched(&chat));
    chat.state = State::Away;
    assert!(!watched(&chat), "a chat held elsewhere is projected, not given from here");
    let mut machine = Chat::new(Side::Machine, 0);
    machine.state = State::Holding { epoch: 1 };
    assert!(!watched(&machine), "a Cloud machine has no wait to watch with");
}
