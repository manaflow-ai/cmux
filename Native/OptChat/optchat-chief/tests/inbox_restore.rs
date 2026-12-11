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

#[test]
fn a_failed_rewind_keeps_both_keys_and_position_for_a_retry() {
    let mut h = restored(133, 1, 2);
    let key = format!("{CONV}#2");
    seed(&h, &key, "old request");
    let db = rusqlite::Connection::open(h.chat.db_path()).unwrap();
    db.execute_batch(
        "CREATE TRIGGER refuse_rewind BEFORE UPDATE ON state
         WHEN NEW.key = 'host/logged_seq'
         BEGIN SELECT RAISE(ABORT, 'injected failure'); END;",
    )
    .unwrap();
    h.connect();
    assert_eq!(h.owner.lock().unwrap().reconnects, 1);
    assert_eq!(h.brain.state().logged_seq, 133);
    assert_eq!(h.chat.logged_id(&key), Some(0));
    assert!(h.owner.lock().unwrap().sends().is_empty());

    db.execute_batch("DROP TRIGGER refuse_rewind").unwrap();
    h.connect();
    h.settle();
    assert_eq!(h.owner.lock().unwrap().sends().len(), 1);
    let id = h.chat.logged_id(&key).unwrap();
    assert_eq!(h.chat.message(id).unwrap().1, "request 2");
}

#[test]
fn a_restored_inbox_pages_back_to_the_first_unread_message() {
    let last = u64::from(cmux_chief::rules::PAGE) + 2;
    let mut h = restored(last + 1, 1, last);
    {
        let mut owner = h.owner.lock().unwrap();
        // One unread request on each page. The intervening tombstones
        // still take up sequence numbers but must not wake the Chief.
        for m in &mut owner.messages[2..last as usize - 1] {
            m.retracted_at = Some("2026-01-01T00:00:00Z".into());
        }
    }
    h.connect();
    h.settle();
    let users: Vec<_> = h
        .log()
        .into_iter()
        .filter(|(k, _)| k == "user")
        .map(|(_, t)| t)
        .collect();
    assert_eq!(users, ["request 2".to_string(), format!("request {last}")]);
    assert_eq!(h.owner.lock().unwrap().sends().len(), 1);
}

#[test]
fn a_gap_in_restored_history_leaves_the_old_position_and_keys_intact() {
    let mut h = restored(133, 1, 4);
    h.owner.lock().unwrap().messages.remove(2);
    let key = format!("{CONV}#4");
    seed(&h, &key, "previous");
    h.connect();
    assert_eq!(h.owner.lock().unwrap().reconnects, 1);
    assert_eq!(h.brain.state().logged_seq, 133);
    assert_eq!(h.chat.logged_id(&key), Some(0));
}

#[test]
fn retired_lines_keep_their_author_but_cannot_target_a_new_message() {
    let mut h = restored(133, 1, 1);
    let key = format!("{CONV}#2");
    seed(&h, &key, "another person's words");
    seed(&h, &format!("{key}:retracted"), "old tombstone");
    h.connect();
    assert_eq!(h.chat.logged_key(0), None);
    assert_eq!(h.chat.logged_id(&format!("{key}:retracted")), None);
    let authors = [(key, "other".to_owned())].into_iter().collect();
    let lines = optchat_chief::dream::read_lines(&h.chat.db_path(), None, &authors).unwrap();
    assert_eq!(lines[0].who, "other");
}
