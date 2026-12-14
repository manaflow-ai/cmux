use super::*;

#[test]
fn describe_lists_threads_and_messages() {
    assert_eq!(describe(&json!({"threads": []})), "The inbox is empty.");
    let threads = json!({"threads": [{"threadId": "pr:12", "label": "#12", "class": "action", "unread": 2, "count": 3, "from": ["lane-a", "lane-b"], "newestPreview": "merged"}]});
    assert_eq!(
        describe(&threads),
        "#12 (action): 2 unread of 3, from lane-a, lane-b; newest: merged [thread pr:12]"
    );
    let thread = json!({"threadId": "pr:12", "label": "#12", "messages": [{"kind": "blocker", "from": "lane-a", "promptId": "p1", "text": "rebase"}]});
    assert_eq!(
        describe(&thread),
        "Thread #12 (pr:12), newest first:\n\n[blocker] from lane-a, promptId p1:\nrebase"
    );
}

#[test]
fn workspace_roster_links_label_each_inbox_message() {
    let thread = json!({"messages": [{
        "from": "lane-a", "kind": "action", "promptId": "p1", "text": "hello",
        "sender": {"agent_link": "cmux://agent/codex/session-a",
                   "tab_link": "cmux://tab/tab_0123456789abcdef0123456789abcdef"}
    }]});
    assert!(describe(&thread).contains(
        "from lane-a cmux://agent/codex/session-a cmux://tab/tab_0123456789abcdef0123456789abcdef, promptId p1"
    ));
}

#[test]
fn each_thread_message_names_when_it_came() {
    let thread = json!({"threadId": "topic:host/dp", "label": "host/dp", "messages": [
        {"kind": "fyi", "from": "dp", "promptId": "p2", "text": "new", "at": 1797216046544_i64},
        {"kind": "fyi", "from": "dp", "promptId": "p1", "text": "old", "at": "1796451199112"}
    ]});
    assert_eq!(
        describe(&thread),
        "Thread host/dp (topic:host/dp), newest first:\n\n[fyi] from dp, at 2026-12-14 02:40Z, promptId p2:\nnew\n\n[fyi] from dp, at 2026-12-05 06:13Z, promptId p1:\nold"
    );
}
