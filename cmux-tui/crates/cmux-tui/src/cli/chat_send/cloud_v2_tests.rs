use std::time::Duration;

use serde_json::{Value, json};

use super::*;

#[test]
fn only_a_refusal_that_names_cloud_goes_there() {
    let receipt = |reason: Value| json!({"action": "chat.send", "result": {"state": "failed", "reason": reason}});
    let there =
        "chat.in_cloud: this chat runs in Cloud now, in thread th_1. Go on there in its Cloud chat";
    assert!(refused_for_cloud(&receipt(json!(there))));
    for other in [json!("transfer.moving: this chat is being moved"), json!("busy"), Value::Null] {
        assert!(!refused_for_cloud(&receipt(other)));
    }
    assert!(!refused_for_cloud(&json!({"action": "chat.send", "result": {"state": "delivered"}})));
}

#[test]
fn on_names_cloud_or_one_of_its_machines() {
    for on in ["cloud", "vm:m-1", "vm:dev"] {
        assert!(names_cloud(on), "{on}");
    }
    for on in ["here", "vm:new", "vm:", "test-host-1", "joined:1"] {
        assert!(!names_cloud(on), "{on}");
    }
}

#[test]
fn a_cloud_threads_own_id_needs_no_flag() {
    assert!(lives_there("th_1a2b", None));
    assert!(lives_there("acp-1", Some("cloud")));
    for (session, on) in [("acp-1", None), ("th_", None), ("th_1a2b", Some("here"))] {
        assert!(!lives_there(session, on), "{session} {on:?}");
    }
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
