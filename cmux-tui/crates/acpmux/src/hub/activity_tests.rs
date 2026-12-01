use super::*;

#[test]
fn a_tool_call_names_the_activity() {
    let u = json!({"sessionUpdate": "tool_call", "toolCallId": "t1", "title": "Run  cargo test\n-p acpmux", "status": "pending"});
    assert_eq!(activity_of(&u), Some("Run cargo test -p acpmux".into()));
}

#[test]
fn an_untitled_update_says_nothing() {
    let u = json!({"sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "completed"});
    assert_eq!(activity_of(&u), None);
    assert_eq!(activity_of(&json!({"sessionUpdate": "agent_message_chunk"})), None);
}

#[test]
fn a_tool_call_is_in_flight_until_it_completes_or_fails() {
    let mut doing = TurnActivity::default();
    doing.note_tool(&json!({"sessionUpdate": "tool_call", "toolCallId": "a", "title": "Build"}));
    doing.note_tool(&json!({"sessionUpdate": "tool_call", "toolCallId": "b", "status": "pending"}));
    assert!(doing.tool_in_flight());
    doing.note_tool(
        &json!({"sessionUpdate": "tool_call_update", "toolCallId": "a", "title": "Built"}),
    );
    doing.note_tool(
        &json!({"sessionUpdate": "tool_call_update", "toolCallId": "a", "status": "completed"}),
    );
    assert!(doing.tool_in_flight(), "b still runs");
    doing.note_tool(
        &json!({"sessionUpdate": "tool_call_update", "toolCallId": "b", "status": "failed"}),
    );
    assert!(!doing.tool_in_flight());
    // A call that starts already done is never in flight.
    doing.note_tool(
        &json!({"sessionUpdate": "tool_call", "toolCallId": "c", "status": "completed"}),
    );
    assert!(!doing.tool_in_flight());
}

#[test]
fn a_build_in_flight_is_heavy_until_it_ends() {
    let mut doing = TurnActivity::default();
    let call = |id: &str, command: &str| {
        json!({"sessionUpdate": "tool_call", "toolCallId": id, "kind": "execute",
               "status": "in_progress", "rawInput": {"command": command}})
    };
    doing.note_tool(&call("a", "cd /w && cargo build -p acpmux"));
    doing.note_tool(&call("b", "git status"));
    let build = crate::host_load::classify_command("cargo build");
    assert_eq!(doing.open_heavy.get("a").copied(), build);
    assert!(!doing.open_heavy.contains_key("b"), "not a build or test");
    // A call named early gets its command in a later update.
    doing.note_tool(&json!({"sessionUpdate": "tool_call", "toolCallId": "c", "status": "pending"}));
    doing.note_tool(&json!({"sessionUpdate": "tool_call_update", "toolCallId": "c",
                            "rawInput": {"command": ["bash", "-lc", "go test ./..."]}}));
    assert_eq!(doing.open_heavy.get("c").copied(), crate::host_load::classify_command("go test"));
    doing.note_tool(
        &json!({"sessionUpdate": "tool_call_update", "toolCallId": "a", "status": "completed"}),
    );
    doing.note_tool(
        &json!({"sessionUpdate": "tool_call_update", "toolCallId": "c", "status": "failed"}),
    );
    assert!(doing.open_heavy.is_empty());
    // An update for a call that is not in flight adds nothing.
    doing.note_tool(&json!({"sessionUpdate": "tool_call_update", "toolCallId": "z",
                            "rawInput": {"command": "cargo test"}}));
    assert!(doing.open_heavy.is_empty());
}

#[test]
fn tool_calls_past_the_cap_stay_in_flight_only_until_they_end() {
    let mut doing = TurnActivity::default();
    let n = MAX_OPEN_TOOLS + 3;
    for i in 0..n {
        let id = format!("t{i}");
        doing.note_tool(&json!({"sessionUpdate": "tool_call", "toolCallId": id}));
        doing.note_tool(&json!({
            "sessionUpdate": "tool_call_update", "toolCallId": id, "status": "in_progress"
        }));
    }
    for i in 0..n {
        assert!(doing.tool_in_flight(), "t{i} and later still run");
        doing.note_tool(&json!({
            "sessionUpdate": "tool_call_update", "toolCallId": format!("t{i}"),
            "status": "completed"
        }));
    }
    assert!(!doing.tool_in_flight());
}

#[test]
fn a_turn_stalls_when_its_model_is_quiet_with_no_tool_in_flight() {
    let after = Some(600_000);
    // Heard a minute ago: not stalled.
    assert_eq!(stalled_since(1_000, 2_000_000, false, 2_060_000, after, None), None);
    // Quiet ten minutes: stalled since it was last heard.
    assert_eq!(stalled_since(1_000, 2_000_000, false, 2_600_000, after, None), Some(2_000_000));
    // Never heard: quiet since the prompt.
    assert_eq!(stalled_since(1_000, 0, false, 601_000, after, None), Some(1_000));
    // Heard only in an earlier turn: quiet since this turn's prompt.
    assert_eq!(stalled_since(5_000, 4_000, false, 300_000, after, None), None);
    // A tool call in flight (a long build) never stalls, and 0 turns it off.
    assert_eq!(stalled_since(1_000, 0, true, 99_000_000, after, None), None);
    assert_eq!(stalled_since(1_000, 0, false, 99_000_000, None, None), None);
}

#[test]
fn a_secret_in_a_tool_title_is_masked() {
    // A fake key, assembled so no file holds one.
    let key = format!("AKIA{}", "Q7ZJ4XK2MD5P3WRT");
    let mut doing = TurnActivity::default();
    doing.note(
        &json!({"sessionUpdate": "tool_call", "toolCallId": "t1",
                       "title": format!("curl -H 'x-key: {key}' https://example.com")}),
        7,
    );
    let wchan = doing.wchan().unwrap().1.title.unwrap();
    assert!(!wchan.contains(&key), "{wchan}");
    let activity = doing.activity.unwrap();
    assert!(activity.starts_with("curl -H") && !activity.contains(&key), "{activity}");
    // Masked before the cut: a key straddling it leaves no head.
    let pad = "x ".repeat((ACTIVITY_CHARS - 10) / 2);
    let u = json!({"sessionUpdate": "tool_call", "title": format!("{pad}{key}")});
    let cut = format!("{:?}", activity_of(&u));
    assert!(cut.contains('…') && !cut.contains("AKIAQ7"), "{cut}");
}

#[test]
fn a_long_title_is_cut() {
    let u = json!({"sessionUpdate": "tool_call", "title": "x".repeat(500)});
    let Some(t) = activity_of(&u) else { panic!() };
    assert_eq!(t.chars().count(), ACTIVITY_CHARS + 1);
}

#[test]
fn wchan_is_the_oldest_call_in_flight_with_its_bound() {
    let mut doing = TurnActivity::default();
    assert_eq!(doing.wchan(), None);
    doing.note(&json!({"sessionUpdate": "tool_call", "toolCallId": "b", "title": "Run cargo test",
                       "kind": "execute", "rawInput": {"command": "cargo test", "timeout": 600000}}), 100);
    doing.note(&json!({"sessionUpdate": "tool_call", "toolCallId": "a", "title": "Read x"}), 200);
    let (id, call) = doing.wchan().unwrap();
    assert_eq!(id, "b");
    assert_eq!(
        call,
        OpenCall { started_at: 100, title: Some("Run cargo test".into()), bound_ms: Some(600000) }
    );
    // An update keeps the start, takes a new title.
    doing.note(
        &json!({"sessionUpdate": "tool_call_update", "toolCallId": "b", "status": "in_progress",
                       "title": "Run cargo test -p acpmux"}),
        300,
    );
    assert_eq!(doing.wchan().unwrap().1.started_at, 100);
    assert_eq!(doing.wchan().unwrap().1.title.as_deref(), Some("Run cargo test -p acpmux"));
    doing.note(
        &json!({"sessionUpdate": "tool_call_update", "toolCallId": "b", "status": "completed"}),
        400,
    );
    let (id, call) = doing.wchan().unwrap();
    assert_eq!((id.as_str(), call.started_at, call.bound_ms), ("a", 200, None));
    doing.note(
        &json!({"sessionUpdate": "tool_call_update", "toolCallId": "a", "status": "failed"}),
        500,
    );
    assert_eq!(doing.wchan(), None);
    assert!(doing.open_calls.is_empty());
}

#[test]
fn a_call_past_the_cap_keeps_no_wchan_entry() {
    let mut doing = TurnActivity::default();
    for i in 0..MAX_OPEN_TOOLS + 3 {
        doing.note(
            &json!({"sessionUpdate": "tool_call", "toolCallId": format!("t{i:04}")}),
            i as u64,
        );
    }
    assert_eq!(doing.open_calls.len(), MAX_OPEN_TOOLS);
    assert_eq!(doing.wchan().unwrap().0, "t0000");
}

#[test]
fn a_call_past_its_declared_bound_stalls_the_turn_from_that_bound() {
    let mut t = TurnActivity::default();
    let call = |id: &str, timeout: Option<u64>| {
        let mut u = serde_json::json!({
            "sessionUpdate": "tool_call", "toolCallId": id, "status": "in_progress", "title": "cargo test",
        });
        if let Some(ms) = timeout {
            u["rawInput"] = serde_json::json!({ "timeout": ms });
        }
        u
    };
    t.note(&call("a", Some(600_000)), 10_000);
    t.note(&call("b", None), 20_000);
    t.note(&call("c", Some(60_000)), 30_000);
    let g = PAST_BOUND_GRACE_MS;
    // Within every bound and its grace: no stall, even with calls in flight.
    assert_eq!(t.past_bound_since(80_000), None);
    assert_eq!(t.past_bound_since(90_000 + g - 1), None);
    // c is due at 90_000 + grace; a, started first, only at 610_000 + grace: the earliest due wins.
    assert_eq!(t.past_bound_since(90_000 + g), Some(90_000 + g));
    assert_eq!(t.past_bound_since(700_000 + g), Some(90_000 + g));
    // c ends: a is the one past its bound; b, with no bound, never is.
    t.note(&serde_json::json!({"sessionUpdate": "tool_call_update", "toolCallId": "c", "status": "completed"}), 95_000);
    assert_eq!(t.past_bound_since(500_000 + g), None);
    assert_eq!(t.past_bound_since(700_000 + g), Some(610_000 + g));
    // A call in flight does not hide a stall past its bound; a quiet stall without one keeps its time.
    let after = Some(600_000);
    assert_eq!(stalled_since(1_000, 0, true, 700_000, after, Some(610_000)), Some(610_000));
    assert_eq!(stalled_since(1_000, 0, false, 700_000, after, None), Some(1_000));
    assert_eq!(stalled_since(1_000, 0, false, 700_000, after, Some(610_000)), Some(1_000));
    assert_eq!(stalled_since(1_000, 0, true, 700_000, None, Some(610_000)), Some(610_000));
}

#[test]
fn a_model_retry_names_the_activity() {
    let retry = |r: Value| json!({"sessionUpdate": "session_info_update", "_meta": {"acpmux": {"modelRetry": r}}});
    let u =
        retry(json!({"attempt": 3, "maxRetries": 10, "errorStatus": 429, "error": "rate_limit"}));
    assert_eq!(activity_of(&u), Some("Model retrying: 429 rate_limit (attempt 3 of 10)".into()));
    let u = retry(json!({"attempt": 1, "errorStatus": null, "error": null}));
    assert_eq!(activity_of(&u), Some("Model retrying: refused (attempt 1)".into()));
    // Other info updates (a title, a goal) say nothing.
    assert_eq!(activity_of(&json!({"sessionUpdate": "session_info_update", "title": "t"})), None);
    let mut doing = TurnActivity::default();
    doing.note(&u, 0);
    assert_eq!(doing.activity.as_deref(), Some("Model retrying: refused (attempt 1)"));
    assert!(!doing.tool_in_flight());
}
