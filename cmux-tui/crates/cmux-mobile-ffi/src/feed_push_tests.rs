use super::*;

#[test]
fn answers_like_the_mac_channel() {
    let answer = feed_push_json(
        "answer_for_action".into(),
        r#"{"action":"FEED_REPLY","text":"  hi  "}"#.into(),
    )
    .unwrap();
    let answer: serde_json::Value = serde_json::from_str(&answer).unwrap();
    assert_eq!(answer["value"], serde_json::json!({"text": "hi"}));
}

#[test]
fn refuses_unknown_and_bad_requests() {
    assert_eq!(
        feed_push_json("nope".into(), "{}".into()),
        Err(FeedPushJsonError::UnknownOperation { operation: "nope".into() })
    );
    assert!(matches!(
        feed_push_json("op_reply".into(), "[".into()),
        Err(FeedPushJsonError::Invalid { .. })
    ));
    assert!(matches!(
        feed_push_json("op_reply".into(), "{}".into()),
        Err(FeedPushJsonError::Invalid { .. })
    ));
}
