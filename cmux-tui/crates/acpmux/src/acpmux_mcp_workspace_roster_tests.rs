use super::*;

#[test]
fn bounded_roster_keeps_complete_links_and_counts_missing_neighbors() {
    let link = format!("cmux://agent/claude-sr2/{}", "a".repeat(100));
    let row = json!({"session":"s", "name":"agent", "title":"🙂".repeat(500),
        "agent_link":link, "tab_link":"cmux://tab/tab_0123456789abcdef0123456789abcdef"});
    let answer = json!({"workspace":"ws_a", "sessions":vec![row; 40]});
    let short = result(answer.clone(), false);
    let body = &short["structuredContent"];
    assert!(body.to_string().chars().count() <= MAX_CHARS);
    let kept = body["sessions"].as_array().unwrap();
    assert!(!kept.is_empty() && kept.len() <= BRIEF_SESSIONS);
    assert_eq!(body["omitted"]["sessions"], 40 - kept.len());
    assert_eq!(body["omitted"]["fields"], kept.len());
    assert_eq!(kept[0]["agent_link"], link);
    assert!(short["content"][0]["text"].as_str().unwrap().contains("detail: true"));
    assert_eq!(result(answer.clone(), true)["structuredContent"], answer);
}

#[test]
fn no_agent_is_an_answer_not_a_tool_error() {
    let answer = json!({"sessions":[], "tab_id":"tab_a", "message":"no agent in this tab"});
    let out = result(answer.clone(), false);
    assert_eq!(out["structuredContent"], answer);
    assert_eq!(out["isError"], false);
    assert!(out["content"][0]["text"].as_str().unwrap().contains("no agent in this tab"));
}

#[test]
fn ls_preserves_known_links() {
    let row =
        json!({"name":"a", "agent_link":"cmux://agent/codex/abc", "tab_link":"cmux://tab/tab_a"});
    let out = super::super::ls_result(&json!({"sessions":[row]}), &json!({}));
    assert_eq!(out["structuredContent"]["sessions"][0], row);
}

#[test]
fn who_else_keeps_whole_agent_and_tab_links_in_its_brief_answer() {
    let link = format!("cmux://agent/claude/{}", "a".repeat(150));
    let row =
        json!({"agent_link":link, "tab_link":"cmux://tab/tab_cccccccccccccccccccccccccccccccc"});
    let brief = super::super::who_else::brief(&json!({"sessions":[row]}));
    assert_eq!(brief["sessions"][0], row);
}
