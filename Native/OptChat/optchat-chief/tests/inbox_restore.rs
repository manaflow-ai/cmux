//! A restored Home can keep its conversation id but have a shorter history
//! than the Chief's memory. Exercise the real inbox, SQLite log and reply path.
mod common;

use common::*;
use optchat_chief::state::{HostState, StateFile};
use optchat_core::Kind;
use optchat_host::NewMessage;
use std::sync::{Arc, Mutex};

fn restored(logged: u64, cursor: u64, last: u64) -> Harness {
    let dir = tempfile::tempdir().unwrap();
    StateFile::new(&dir.path().join("host.json"))
        .save(&HostState {
            conversation: Some(CONV.into()),
            logged_seq: logged,
            ..Default::default()
        })
        .unwrap();
    let mut head = summary();
    head.last_seq = last;
    head.read_cursors.insert("agent_mux".into(), cursor);
    let owner = Owner {
        summary: Some(head),
        messages: (1..=last)
            .map(|n| message(n, "user_local", &format!("request {n}")))
            .collect(),
        ..Default::default()
    };
    Harness::in_dir(dir, default_script(), Arc::new(Mutex::new(owner)))
}

fn seed(h: &Harness, key: &str, text: &str) {
    let entry = NewMessage {
        key: Some(key.into()),
        ..NewMessage::new(Kind::User, text)
    };
    h.chat.append_with(&[entry], |_| Vec::new()).unwrap();
}

fn restart(h: Harness) -> Harness {
    let Harness {
        dir,
        owner,
        brain,
        chat,
        ..
    } = h;
    drop(brain);
    drop(chat);
    let mut store = owner.lock().unwrap();
    store.summary.as_mut().unwrap().last_seq = store.messages.len() as u64;
    drop(store);
    Harness::in_dir(dir, default_script(), owner)
}

#[test]
fn shorter_home_replays_unread_messages_and_accepts_new_ones_once() {
    let mut h = restored(133, 83, 95);
    seed(&h, &format!("{CONV}#83"), "already read");
    seed(&h, &format!("{CONV}#94"), "old request");
    seed(&h, &format!("{CONV}#97"), "old future request");
    seed(&h, "other#94", "side chat");
    h.connect();
    h.settle();
    assert_eq!(h.owner.lock().unwrap().sends().len(), 1);
    assert_eq!(h.chat.logged_id(&format!("{CONV}#83")), Some(0));
    assert_eq!(h.chat.logged_id("other#94"), Some(3));
    assert_eq!(h.chat.message(1).unwrap().1, "old request");
    assert_eq!(h.chat.message(2).unwrap().1, "old future request");
    let mut h = restart(h);
    h.connect();
    h.settle();
    assert_eq!(h.owner.lock().unwrap().sends().len(), 1);
    assert_eq!(h.say("user_local", "request 97").seq, 97);
    h.settle();
    assert_eq!(h.owner.lock().unwrap().sends().len(), 2);
    let users: Vec<_> = h
        .log()
        .into_iter()
        .skip(4)
        .filter(|(kind, _)| kind == "user")
        .map(|(_, text)| text)
        .collect();
    let expected: Vec<_> = (84..=95)
        .chain([97])
        .map(|n| format!("request {n}"))
        .collect();
    assert_eq!(users, expected);
}

#[test]
fn empty_restore_accepts_the_first_live_message_after_restart() {
    let mut h = restored(133, 0, 0);
    h.connect();
    h.settle();
    let mut h = restart(h);
    assert_eq!(h.brain.state().logged_seq, 0);
    h.connect();
    h.say("user_local", "first");
    h.settle();
    assert_eq!(h.owner.lock().unwrap().sends().len(), 1);
}

#[test]
fn a_lagging_owner_cursor_alone_never_replays_handled_messages() {
    let mut h = restored(95, 83, 95);
    h.connect();
    h.settle();
    assert!(h.owner.lock().unwrap().sends().is_empty());
    assert!(h.log().is_empty());
}
