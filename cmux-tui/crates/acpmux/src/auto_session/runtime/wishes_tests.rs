use serde_json::{Value, json};

use cmux_auto_session::holder::Side;

use super::*;

/// The store's answer for a chat the laptop holds, with the wish `moving` (null: none), read
/// the way the transport reads it.
fn view(moving: Value) -> SessionView {
    serde_json::from_value(json!({
        "id": "c", "auto": true, "holder": "device:laptop-1", "epoch": 1, "state": "local",
        "version": 7, "move": moving,
    }))
    .expect("a view")
}

fn wish(to: &str, at: u64) -> Value {
    json!({"to": to, "at": at})
}

#[test]
fn a_wish_is_told_once_and_again_when_asked_again() {
    assert_eq!(fresh(&view(Value::Null), None), None, "no wish, nothing to tell");
    let asked = view(wish("cloud", 100));
    assert_eq!(fresh(&asked, None), Some((MoveTo::Cloud, 100)));
    assert_eq!(fresh(&asked, Some(100)), None, "the same ask is told once");
    let again = view(wish("cloud", 250));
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
    chat.state = State::Serving { epoch: 2 };
    assert_eq!(chat.side(), Side::Machine);
    assert!(!watched(&chat), "a Cloud machine has no wait to watch with");
}
