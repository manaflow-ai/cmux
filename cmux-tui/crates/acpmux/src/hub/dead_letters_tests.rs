//! `dead_letters.rs`: what a dead letter says.

use super::*;

#[test]
fn a_dead_letter_names_the_target_the_reason_and_the_text() {
    let d: Delivery = serde_json::from_value(json!({
        "id": "d1", "target": "far/lane", "caller": "s1", "state": "failed", "attempts": 4,
        "request": {"sessionId": "far/lane", "prompt": [{"type": "text", "text": "hi"}]},
        "error": "failed attempt 4", "createdAt": 1, "updatedAt": 2
    }))
    .unwrap();
    let line = line(&d);
    assert_eq!(line["deliveryId"], "d1");
    assert_eq!(line["target"], "far/lane");
    assert_eq!(line["sender"], "s1");
    assert_eq!(line["reason"], "failed attempt 4");
    assert_eq!(line["text"], "hi");
    let long = "x".repeat(TEXT_CHARS + 5);
    let mut d = d;
    d.request["prompt"][0]["text"] = json!(long);
    assert_eq!(super::text_of(&d).chars().count(), TEXT_CHARS + 1);
}

#[test]
fn a_burst_of_bounces_about_one_target_wakes_its_sender_once() {
    use crate::prompt_class::PromptClass;
    let mut woke = std::collections::HashMap::new();
    let t0 = 1_000_000;
    assert_eq!(bounce_class(&mut woke, "s1", "far/a", t0), PromptClass::Result);
    for i in 1..60 {
        assert_eq!(bounce_class(&mut woke, "s1", "far/a", t0 + i * 5_000), PromptClass::Fyi);
    }
    // another target, or another sender, is news of its own
    assert_eq!(bounce_class(&mut woke, "s1", "far/b", t0 + 1), PromptClass::Result);
    assert_eq!(bounce_class(&mut woke, "s2", "far/a", t0 + 1), PromptClass::Result);
    // past the window from the waking one, the next bounce wakes again
    assert_eq!(bounce_class(&mut woke, "s1", "far/a", t0 + FOLD_MS), PromptClass::Result);
    assert_eq!(bounce_class(&mut woke, "s1", "far/a", t0 + FOLD_MS + 1), PromptClass::Fyi);
}
