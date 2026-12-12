use std::path::PathBuf;
use std::time::Duration;

use serde_json::{Value, json};

use super::*;

/// A registry as cloud-ts moves.ts writes it: one chat moved to Cloud, one brought back.
fn registry() -> Value {
    json!({"chats": {
        "mv_1": {"chatId": "mv_1", "local": "acp:local-1", "session": "cv2_1", "shown": "acp:shown-1",
                 "threadId": "th_1", "place": "cloud", "agent": "claude", "agentSessionId": "a1", "cwd": "/w",
                 "policy": "manual", "updatedAt": 1},
        "mv_2": {"chatId": "mv_2", "local": "acp:local-2", "threadId": "th_2", "place": "local",
                 "agent": "claude", "agentSessionId": "a2", "cwd": "/w", "policy": "manual", "updatedAt": 2}
    }, "offers": {}})
}

#[test]
fn the_registry_is_the_bridges_moves_json_beside_its_state() {
    assert_eq!(
        registry_path(Some(PathBuf::from("/s")), Some(PathBuf::from("/h"))),
        Some(PathBuf::from("/s/moves.json"))
    );
    assert_eq!(
        registry_path(None, Some(PathBuf::from("/h"))),
        Some(PathBuf::from("/h/.cmux/cloud-v2/moves.json"))
    );
    assert_eq!(
        registry_path(Some(PathBuf::new()), Some(PathBuf::from("/h"))),
        Some(PathBuf::from("/h/.cmux/cloud-v2/moves.json"))
    );
    assert_eq!(registry_path(None, None), None);
}

#[test]
fn a_moved_chat_is_found_by_every_id_the_bridge_finds_it_by() {
    let registry = registry();
    for id in ["mv_1", "th_1", "acp:local-1", "cv2_1", "acp:shown-1"] {
        assert_eq!(moved_thread(&registry, id).as_deref(), Some("th_1"), "{id}");
    }
    // Brought back: the chat is here again, so the send stays here.
    assert_eq!(moved_thread(&registry, "acp:local-2"), None);
    assert_eq!(moved_thread(&registry, "acp:other"), None);
    assert_eq!(moved_thread(&json!({}), "th_1"), None);
}

#[test]
fn the_route_is_the_moved_thread_or_with_on_cloud_the_session_itself() {
    let registry = registry();
    // The probe's two failures: `--on vm:M` (Cloud v1's machine list) and no --on (out of scope).
    assert_eq!(chat_for(Some("vm:m-1"), "cv2_1", Some(&registry)).as_deref(), Some("th_1"));
    assert_eq!(chat_for(None, "cv2_1", Some(&registry)).as_deref(), Some("th_1"));
    assert_eq!(chat_for(Some("cloud"), "acp:local-1", Some(&registry)).as_deref(), Some("th_1"));
    // `--on vm:ID|cloud` with no record: Cloud v2 takes the session id for its chat.
    assert_eq!(chat_for(Some("vm:m-1"), "cv2_9", None).as_deref(), Some("cv2_9"));
    assert_eq!(chat_for(Some("cloud"), "cv2_9", Some(&registry)).as_deref(), Some("cv2_9"));
    // Every other send keeps its route: here, a joined machine, an unmoved chat, vm:new.
    assert_eq!(chat_for(Some("here"), "cv2_1", Some(&registry)), None);
    assert_eq!(chat_for(Some("cmux22"), "cv2_1", Some(&registry)), None);
    assert_eq!(chat_for(None, "acp:local-2", Some(&registry)), None);
    assert_eq!(chat_for(None, "s-here", None), None);
    assert_eq!(chat_for(Some("vm:new"), "s-here", None), None);
}

#[test]
fn the_bridge_sends_without_a_second_login_and_waits_as_chat_send_does() {
    assert_eq!(
        bridge_words("th_1", "-n hi", false, None),
        ["cloud", "send", "--no-model-login", "--json", "--", "th_1", "-n hi"]
    );
    assert_eq!(
        bridge_words("th_1", "hi", true, Some(Duration::from_secs(300))),
        [
            "cloud",
            "send",
            "--no-model-login",
            "--json",
            "--wait",
            "--timeout",
            "300",
            "--",
            "th_1",
            "hi"
        ]
    );
    let default = bridge_words("th_1", "hi", true, None);
    assert_eq!(default[6], turn::DEFAULT_TIMEOUT.as_secs().to_string());
}

#[test]
fn an_ended_turn_answers_its_reply_under_the_session_named() {
    let out = json!({"thread_id": "th_1", "session_id": "cv2_1", "machine_id": "m-1", "sent": true,
                     "state": "ended", "reply": "ok", "timed_out": false, "exit": 0})
    .to_string();
    let turn::Outcome::Done(answer) = read_answer(Some(0), "acp:local-1", &out, "") else {
        panic!()
    };
    assert_eq!(answer["session_id"], "acp:local-1");
    assert_eq!(answer["cloud_session_id"], "cv2_1");
    assert_eq!(
        (answer["thread_id"].as_str(), answer["reply"].as_str()),
        (Some("th_1"), Some("ok"))
    );
    assert_eq!(answer["path"], "cloud_v2");
    assert!(answer.get("exit").is_none());
}

#[test]
fn a_failed_turn_a_timeout_and_a_refusal_keep_chat_sends_exits() {
    let failed =
        json!({"thread_id": "th_1", "state": "failed", "error": "Invalid API key", "exit": 1})
            .to_string();
    let turn::Outcome::Failed { error, exit } = read_answer(Some(1), "s", &failed, "") else {
        panic!()
    };
    assert_eq!(
        (error["code"].as_str(), error["message"].as_str(), exit),
        (Some("chat.turn_failed"), Some("Invalid API key"), 1)
    );

    let late =
        json!({"thread_id": "th_1", "state": "running", "timed_out": true, "exit": 3}).to_string();
    let turn::Outcome::Failed { error, exit } = read_answer(Some(3), "s", &late, "") else {
        panic!()
    };
    assert_eq!((error["code"].as_str(), exit), (Some("chat.wait_timeout"), 3));
    assert_eq!(error["details"]["answer"]["timed_out"], true);

    let refused = json!({"error": {"code": "not_found", "message": "no chat th_9"}}).to_string();
    let turn::Outcome::Failed { error, exit } = read_answer(Some(4), "s", "", &refused) else {
        panic!()
    };
    assert_eq!((error["code"].as_str(), exit), (Some("not_found"), 4));

    let turn::Outcome::Failed { error, exit } = read_answer(None, "s", "", "killed") else {
        panic!()
    };
    assert_eq!((error["code"].as_str(), exit), (Some("chat.cloud_v2_unreachable"), 1));
    assert!(error["message"].as_str().unwrap_or_default().contains("killed"));
}
