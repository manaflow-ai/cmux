use super::*;

/// `cmux_exec` is always loaded, so its description is part of every turn's cached prefix:
/// an app action added or removed mid-chat (`action.catalog.changed` re-lists the tools) must
/// leave it byte for byte the same, or the next turn writes the whole prompt to the cache
/// again. A family that appears or goes away still shows.
#[test]
fn the_exec_description_does_not_move_when_a_family_gains_a_tool() {
    let before =
        descriptors(&[json!({"name": "app_new_tab"}), json!({"name": "pane_split"})], false);
    let after = descriptors(
        &[
            json!({"name": "app_new_tab"}),
            json!({"name": "app_close_tab"}),
            json!({"name": "pane_split"}),
        ],
        false,
    );
    assert_eq!(before[0]["description"], after[0]["description"]);
    let text = before[0]["description"].as_str().unwrap();
    assert!(text.contains("Families: app, pane."), "{text}");
    let fewer = descriptors(&[json!({"name": "pane_split"})], false);
    assert!(fewer[0]["description"].as_str().unwrap().contains("Families: pane."));
}

/// `cmux_exec` carries only neutral JS-runner, selector, result-shape, and family-index
/// mechanics: folded tool servers stay discoverable via `cmux.docs(...)` without injecting
/// behavioral steers into the always-loaded tool description.
#[test]
fn the_exec_description_carries_no_behavioral_steers_and_stays_compact() {
    let tools = vec![
        json!({"name": "pane_split"}),
        json!({"name": "acpmux_bg_start"}),
        json!({"name": "acpmux_github_status"}),
        json!({"name": "acpmux_settings_ask"}),
        json!({"name": "acpmux_wrap_up"}),
        json!({"name": "acpmux_send"}),
        json!({"name": "acpmux_inbox_reply"}),
        json!({"name": "sessions_offer_session"}),
        json!({"name": "sessions_suggest_tasks"}),
        json!({"name": "subsessions_start_session"}),
    ];
    let text = descriptors(&tools, false)[0]["description"].as_str().unwrap().to_owned();
    assert!(text.len() <= 1_100, "cmux_exec description bloated: {} B\n{text}", text.len());
    for required in [
        "await cmux.<tool>({...})",
        "await cmux.docs(\"query\")",
        "{items: [...]}",
        "{value: {...}}",
        "error.cmux",
        "Families: acpmux, pane, sessions, subsessions.",
    ] {
        assert!(text.contains(required), "missing {required}: {text}");
    }
    for banned in [
        "acpmux_wrap_up",
        "acpmux_bg_start",
        "acpmux_github_status",
        "acpmux_settings_ask",
        "acpmux_send",
        "sessions_offer_session",
        "subsessions_start_session",
        "Common tools (no docs search needed)",
        "do not do it inline",
        "Then end the turn",
        "never sleep or poll",
        "instead of ffmpeg",
    ] {
        assert!(!text.contains(banned), "unexpected steer/tutorial {banned:?}: {text}");
    }
}
