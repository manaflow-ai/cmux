use super::*;

fn ask(to: Place, reason: &str) -> MoveAsk {
    MoveAsk {
        id: "mv-1".into(),
        session: "s1".into(),
        from: Place::Local,
        to,
        why: "AutoCloud is off in the person's settings (cloud.autoCloud)",
        reason: reason.into(),
    }
}

/// The card is a question only the person answers, with Move and Not now, naming the ask.
#[test]
fn move_card_is_the_persons_question() {
    let request = card(&ask(Place::Cloud, "long build"));
    assert!(crate::questions::person_card(&request));
    assert!(crate::questions::needs_person(&request));
    assert!(!crate::questions::ancestor_answerable(&request, false));
    assert_eq!(crate::questions::move_ask(&request), Some("mv-1"));
    assert_eq!(request["toolCall"]["title"], "Move this chat to Cloud?");
    let prompt = request.pointer("/toolCall/_meta/acpmux/question/items/0/prompt").unwrap();
    assert_eq!(prompt, "The agent asks to move this chat to Cloud: long build");
    let kinds: Vec<_> =
        request["options"].as_array().unwrap().iter().map(|o| o["kind"].clone()).collect();
    assert_eq!(kinds, [json!("allow_once"), json!("reject_once")]);
    assert_eq!(
        request.pointer("/toolCall/_meta/acpmux/moveAsk/message").unwrap(),
        "asked; approve in cmux (ask mv-1)"
    );
}

#[test]
fn only_move_approves() {
    assert!(approved(&json!({"outcome": {"outcome": "selected", "optionId": "move"}})));
    assert!(!approved(&json!({"outcome": {"outcome": "selected", "optionId": "not_now"}})));
    assert!(!approved(&json!({"outcome": {"outcome": "cancelled"}})));
}
