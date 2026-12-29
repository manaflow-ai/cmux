use std::time::Duration;

use serde_json::{Value, json};

use super::*;

#[test]
fn only_a_refusal_that_names_cloud_goes_there() {
    let receipt = |error: Value| json!({"action": "chat.send", "result": {"state": "failed", "error": error}});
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

    let gone = json!({"error": "no chat th_9", "code": "chat.not_found", "sent": false});
    let turn::Outcome::Failed { error, exit } = read_answer(Some(5), "s", &gone.to_string(), "")
    else {
        panic!()
    };
    assert_eq!((error["code"].as_str(), exit), (Some("chat.not_found"), 5));
    assert_eq!(error["message"], "no chat th_9");
}

/// Its code, whether a retry is offered, and the words.
fn failure(outcome: &turn::Outcome) -> (String, bool, String) {
    let turn::Outcome::Failed { error, .. } = outcome else { panic!("it worked") };
    let text = |key: &str| error[key].as_str().unwrap().to_owned();
    (text("code"), error["retryable"].as_bool().unwrap(), text("message"))
}

#[test]
fn a_send_nobody_confirmed_is_never_offered_again() {
    let unsaid = json!({"error": "fetch failed", "code": "server.unreachable", "sent": null});
    let late = std::io::Error::new(std::io::ErrorKind::TimedOut, "ran past its bound");
    for outcome in [
        read_answer(None, "s", "", "killed"),
        read_answer(Some(0), "s", "", ""),
        read_answer(Some(7), "s", &unsaid.to_string(), ""),
        no_run(&late),
    ] {
        let (code, retryable, message) = failure(&outcome);
        assert_eq!((code.as_str(), retryable), ("chat.cloud_unconfirmed", false));
        assert_eq!(message, UNCONFIRMED);
    }
    let unread = json!({"error": "fetch failed", "code": "server.unreachable", "sent": true});
    let (code, retryable, message) = failure(&read_answer(Some(7), "s", &unread.to_string(), ""));
    assert_eq!((code.as_str(), retryable), ("chat.cloud_reply_unread", false));
    assert!(message.starts_with("Cloud has this message"), "{message}");
}

#[test]
fn a_send_that_never_left_can_be_tried_again() {
    let missing = std::io::Error::from(std::io::ErrorKind::NotFound);
    let (code, retryable, _) = failure(&no_run(&missing));
    assert_eq!((code.as_str(), retryable), ("chat.cloud_v2_unreachable", true));
    let refusal = |code: &str| json!({"error": "no", "code": code, "sent": false}).to_string();
    for (code, again) in [
        ("server.unreachable", true),
        ("chat.not_ready", true),
        ("auth.required", false),
        ("chat.not_found", false),
    ] {
        let (said, retryable, message) = failure(&read_answer(Some(1), "s", &refusal(code), ""));
        assert_eq!((said.as_str(), retryable, message.as_str()), (code, again, "no"));
    }
}

#[test]
fn only_a_chat_cloud_never_had_goes_the_old_way() {
    let refusal = |code: &str| {
        read_answer(
            Some(5),
            "s",
            &json!({"error": "no", "code": code, "sent": false}).to_string(),
            "",
        )
    };
    assert!(knows_no_such_chat(&refusal("chat.not_found")));
    assert!(!knows_no_such_chat(&refusal("not_found")));
    assert!(!knows_no_such_chat(&read_answer(None, "s", "", "killed")));
}
