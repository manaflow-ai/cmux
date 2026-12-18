use super::*;

/// A chat with acpmux's `wrap_up` sees its signature in `cmux_exec`'s own
/// description, since code mode shows no other tool; one without it is not.
#[test]
fn the_exec_description_names_wrap_up_only_where_it_is() {
    let with = descriptors(&[json!({"name": WRAP_UP})], false);
    let text = with[0]["description"].as_str().unwrap();
    assert!(text.contains("cmux.acpmux_wrap_up({recap, ask, actions})"), "{text}");
    assert!(text.contains("does not block"), "{text}");
    assert!(!text.contains("end the turn"), "{text}");
    assert!(!text.contains("a command failed"), "{text}");
    assert!(!text.contains("in place of AskUserQuestion"), "{text}");
    assert!(!text.contains("two or three plain sentences"), "{text}");
    assert!(!text.contains("end your answer"), "{text}");
    let without = descriptors(&[json!({"name": "pane_split"})], false);
    assert!(!without[0]["description"].as_str().unwrap().contains("wrap_up"));
}

/// A chat with the cmux-sessions server folded in sees the optional follow-up card
/// (`sessions_offer_session`) in `cmux_exec`'s description; one without it is not.
#[test]
fn the_exec_description_names_the_session_offer_only_where_it_is() {
    let with =
        descriptors(&[json!({"name": OFFER}), json!({"name": "sessions_suggest_tasks"})], false);
    let text = with[0]["description"].as_str().unwrap();
    assert!(
        text.contains("cmux.sessions_offer_session({title, prompt, cwd?, worktree?})"),
        "{text}"
    );
    assert!(!text.contains("do not do it inline"), "{text}");
    let without = descriptors(&[json!({"name": "pane_split"})], false);
    assert!(!without[0]["description"].as_str().unwrap().contains("offer_session"));
}
