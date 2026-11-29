use super::*;

#[test]
fn shares_give_the_first_of_several_half_and_never_pass_the_budget() {
    assert_eq!(shares(64, 1), vec![64]);
    assert_eq!(shares(64, 2), vec![32, 32]);
    let split = shares(65536, 3);
    assert_eq!(split[0], 32768);
    assert!(split.iter().sum::<u64>() <= 65536);
}

#[test]
fn a_request_parses_its_cursors_and_caps_the_budget() {
    let request = Request::parse(&json!({"v": 1, "wake": "foreground", "budgetBytes": 1 << 30,
        "workspaces": {"known": "r9", "capabilities": ["page-tabs-v1"]},
        "chatList": {"listEpoch": "E", "afterSeq": 88},
        "chats": [{"sessionId": "s1", "lastSeq": 4410}, {"sessionId": "s1"}],
        "terminals": [{"surface": "t1"}]}))
    .unwrap();
    assert_eq!(request.budget, MAX_BUDGET_BYTES);
    assert!(request.foreground);
    assert_eq!(request.workspaces.get("known"), Some(&json!("r9")));
    assert!(!request.workspaces.contains_key("capabilities"));
    assert_eq!(request.chats.len(), 1, "a chat named twice is read once");
    assert!(Request::parse(&json!({"v": 2})).is_err());
    assert!(Request::parse(&json!({"v": 1, "chatList": {"cursor": "x"}})).is_err());
    // The workspaces read stays a read: no `protocol`, `cmd` or other key reaches the line.
    for key in ["protocol", "cmd", "id", "workspace"] {
        let args = json!({"v": 1, "workspaces": {"known": "r9", key: "x"}});
        assert!(Request::parse(&args).is_err(), "{key}");
    }
    let request = Request::parse(&json!({"v": 1, "chatList": {"limit": 1u64 << 40}})).unwrap();
    assert_eq!(request.chat_list.get("limit"), Some(&json!(LIST_ROWS_MAX)));
}
