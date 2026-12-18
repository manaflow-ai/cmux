use super::*;

/// A chat with acpmux's `wrap_up` gets a concise optional capability note in `cmux_exec`'s
/// description without forcing closing recaps, unsolicited questions, or extra `learned` calls;
/// one without it is not told about it.
#[test]
fn the_exec_description_names_wrap_up_only_where_it_is() {
    let with = descriptors(&[json!({"name": WRAP_UP})], false);
    let text = with[0]["description"].as_str().unwrap();
    assert!(text.contains("cmux.acpmux_wrap_up({recap, ask, actions})"), "{text}");
    assert!(text.contains("non-blocking"), "{text}");
    assert!(text.contains("never invent questions"), "{text}");
    assert!(text.contains("defer to user instructions and native question tools"), "{text}");
    for overstep in [
        "in place of AskUserQuestion",
        "two or three plain sentences",
        "end your answer with",
        "as the last step",
        "Then end the turn",
        "command failed",
        "with learned",
    ] {
        assert!(!text.contains(overstep), "{overstep} leaked: {text}");
    }
    let without = descriptors(&[json!({"name": "pane_split"})], false);
    assert!(!without[0]["description"].as_str().unwrap().contains("wrap_up"));
}

/// A chat with the cmux-sessions server folded in documents `sessions_offer_session` and
/// `sessions_suggest_tasks` as optional UI cards without forbidding inline fixes; one without
/// them does not mention them.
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
    for overstep in ["do not do it inline", "do not only mention it"] {
        assert!(!text.contains(overstep), "{overstep} leaked: {text}");
    }
    let without = descriptors(&[json!({"name": "pane_split"})], false);
    assert!(!without[0]["description"].as_str().unwrap().contains("offer_session"));
}
