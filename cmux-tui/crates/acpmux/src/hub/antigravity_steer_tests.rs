use super::*;

#[test]
fn finds_matching_queued_user_input_step_newest_first() {
    let steps = vec![
        json!({
            "type": "CORTEX_STEP_TYPE_USER_INPUT",
            "status": "CORTEX_STEP_STATUS_DONE",
            "userInput": {"userResponse": "actual video!"}
        }),
        json!({
            "type": "CORTEX_STEP_TYPE_PLANNER_RESPONSE",
            "status": "CORTEX_STEP_STATUS_RUNNING"
        }),
        json!({
            "type": "CORTEX_STEP_TYPE_USER_INPUT",
            "status": "CORTEX_STEP_STATUS_QUEUED",
            "userInput": {"items": [{"text": "first steer"}]}
        }),
        json!({
            "type": "CORTEX_STEP_TYPE_USER_INPUT",
            "status": "CORTEX_STEP_STATUS_QUEUED",
            "userInput": {"userResponse": "actual video!"}
        }),
    ];
    assert_eq!(find_queued_user_input_step(&steps, "actual video!", "actual video!", 2), Some(3));
    assert_eq!(find_queued_user_input_step(&steps, "first steer", "first steer", 2), Some(2));
    // Whitespace-normalized match works too.
    assert_eq!(find_queued_user_input_step(&steps, "actual   video!\n", "", 2), Some(3));
    // Non-matching text with multiple waiting steers refuses to guess.
    assert_eq!(find_queued_user_input_step(&steps, "other", "other", 2), None);
}

#[test]
fn does_not_match_already_read_user_input_step() {
    let steps = vec![json!({
        "type": "CORTEX_STEP_TYPE_USER_INPUT",
        "status": "CORTEX_STEP_STATUS_DONE",
        "userInput": {"userResponse": "actual video!"}
    })];
    assert_eq!(find_queued_user_input_step(&steps, "actual video!", "actual video!", 1), None);
}

#[test]
fn matches_sole_queued_step_for_media_only_steer() {
    let steps = vec![json!({
        "type": "CORTEX_STEP_TYPE_USER_INPUT",
        "status": "CORTEX_STEP_STATUS_QUEUED",
        "userInput": {"items": []}
    })];
    assert_eq!(find_queued_user_input_step(&steps, "", "", 1), Some(0));
    // With two waiting steers, an empty text must not delete arbitrarily.
    assert_eq!(find_queued_user_input_step(&steps, "", "", 2), None);
}

#[test]
fn decodes_chunked_http_bodies() {
    let raw = b"4\r\n{\"a\"\r\n5;ext=1\r\n:123}\r\n0\r\n\r\n";
    assert_eq!(decode_chunked(raw).as_deref(), Some(b"{\"a\":123}".as_slice()));
    assert_eq!(decode_chunked(b"not-hex\r\n"), None);
}
