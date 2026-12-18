use super::*;

/// A chat with acpmux's `wrap_up` is told when to call it in `cmux_exec`'s own
/// description, since code mode shows no other tool; one without it is not.
#[test]
fn the_exec_description_names_wrap_up_only_where_it_is() {
    let with = descriptors(&[json!({"name": WRAP_UP})], false);
    let text = with[0]["description"].as_str().unwrap();
    assert!(text.contains("cmux.acpmux_wrap_up({recap, ask, actions})"), "{text}");
    assert!(text.contains("does not block"), "{text}");
    assert!(text.contains("genuinely blocked on a user-only decision"), "{text}");
    assert!(text.contains("do not invent questions"), "{text}");
    assert!(text.contains("routine work"), "{text}");
    for overstep in [
        "in place of AskUserQuestion",
        "two or three plain sentences",
        "end your answer with",
        "Then end the turn",
        "command failed",
    ] {
        assert!(!text.contains(overstep), "{overstep} leaked: {text}");
    }
    let without = descriptors(&[json!({"name": "pane_split"})], false);
    assert!(!without[0]["description"].as_str().unwrap().contains("wrap_up"));
}

/// A chat with the cmux-sessions server folded in documents `sessions_offer_session` as an
/// optional UI helper in `cmux_exec`'s description without dictating workflow; one without it
/// does not mention it.
#[test]
fn the_exec_description_names_the_session_offer_only_where_it_is() {
    let with =
        descriptors(&[json!({"name": OFFER}), json!({"name": "sessions_suggest_tasks"})], false);
    let text = with[0]["description"].as_str().unwrap();
    assert!(
        text.contains("cmux.sessions_offer_session({title, prompt, cwd?, worktree?})"),
        "{text}"
    );
    assert!(text.contains("cmux.sessions_suggest_tasks"), "{text}");
    assert!(!text.contains("do not do it inline"), "{text}");
    assert!(!text.contains("do not only mention it"), "{text}");
    let without = descriptors(&[json!({"name": "pane_split"})], false);
    assert!(!without[0]["description"].as_str().unwrap().contains("offer_session"));
}
