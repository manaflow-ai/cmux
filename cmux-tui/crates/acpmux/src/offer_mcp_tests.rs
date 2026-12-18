use super::*;

#[test]
fn a_task_is_checked_as_the_daemon_checks_it() {
    let task = |title: &str| json!({"title": title, "prompt": "Do it."});
    assert_eq!(check_task(&task("Fix the flaky upload test")), Ok(()));
    assert_eq!(check_task(&task(&"é".repeat(MAX_TITLE_CHARS))), Ok(()));
    let long = check_task(&task(&"a".repeat(MAX_TITLE_CHARS + 1)));
    assert_eq!(long, Err("title must be 1 to 80 characters".to_owned()));
    assert!(check_task(&task("   ")).is_err());
    assert!(check_task(&json!({"title": "No prompt"})).is_err());
    assert!(check_task(&json!("Fix it")).is_err());
}

#[test]
fn both_titles_carry_the_limit_in_the_schema() {
    let tools = tools();
    let titles = [
        &tools[0]["inputSchema"]["properties"]["title"],
        &tools[1]["inputSchema"]["properties"]["tasks"]["items"]["properties"]["title"],
    ];
    for title in titles {
        assert_eq!(title["maxLength"], MAX_TITLE_CHARS, "{title}");
        assert_eq!(title["minLength"], 1, "{title}");
    }
}

#[test]
fn suggest_tasks_schema_and_request_forward_cwd() {
    let tools = tools();
    let item_props = &tools[1]["inputSchema"]["properties"]["tasks"]["items"]["properties"];
    assert_eq!(item_props["cwd"]["type"], "string", "{item_props}");

    let req = task_offer_request(
        "sess-1",
        "g-abc",
        &json!({
            "title": "Fix webview bug",
            "prompt": "Fix the bug in cmux.",
            "cwd": "/Users/example/cmux",
            "worktree": true,
            "harness": "claude",
            "model": "opus",
            "ignored": "nope",
        }),
    );
    assert_eq!(req["sessionId"], "sess-1");
    assert_eq!(req["groupId"], "g-abc");
    assert_eq!(req["cwd"], "/Users/example/cmux");
    assert_eq!(req["worktree"], true);
    assert_eq!(req["harness"], "claude");
    assert_eq!(req["model"], "opus");
    assert!(req.get("ignored").is_none());
}

#[test]
fn follow_up_cards_leave_turn_timing_and_task_choice_to_the_agent() {
    let descriptions = tools();
    let notes = std::iter::once(INSTRUCTIONS).chain(
        descriptions.as_array().unwrap().iter().map(|tool| tool["description"].as_str().unwrap()),
    );
    for note in notes {
        for steer in ["instead of doing it", "do not do", "end your turn"] {
            assert!(!note.contains(steer), "{note}");
        }
    }
    assert!(INSTRUCTIONS.contains("only when the user asked"));
}
