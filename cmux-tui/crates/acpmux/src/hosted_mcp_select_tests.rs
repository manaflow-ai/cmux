use super::*;
use serde_json::json;

fn reply() -> Value {
    json!({"jsonrpc": "2.0", "id": 1, "result": {"tools": [
        {"name": "list_repositories", "description": "List repositories."},
        {"name": "linear_create_issue", "description": "[linear: your MCP server at mcp.linear.app] Create",
         "_meta": {"cmux/mcpServer": {"id": "mcps_linear0000000000", "name": "linear"}}},
        {"name": "notes_find", "description": "[notes: your team's MCP server at notes.example] Find"},
    ]}})
}

fn names(reply: &Value) -> Vec<&str> {
    reply["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .map(|t| t["name"].as_str().unwrap())
        .collect()
}

#[test]
fn unset_keeps_every_hosted_tool() {
    assert_eq!(Selection::parse(None), None);
}

#[test]
fn the_builtin_token_keeps_only_cmux_own_tools() {
    let selection = Selection::parse(Some(" cmux-hosted ")).unwrap();
    assert!(selection.keeps_any());
    let mut reply = reply();
    let kept = selection.filter_reply(&mut reply);
    assert_eq!(names(&reply), ["list_repositories"]);
    assert!(kept.contains("list_repositories") && kept.len() == 1);
}

#[test]
fn an_added_server_is_kept_by_its_id_or_by_its_name_without_the_annotation() {
    let by_id = Selection::parse(Some("mcps_linear0000000000")).unwrap();
    let mut reply1 = reply();
    by_id.filter_reply(&mut reply1);
    assert_eq!(names(&reply1), ["linear_create_issue"]);

    let by_name = Selection::parse(Some("notes,linear")).unwrap();
    let mut reply2 = reply();
    by_name.filter_reply(&mut reply2);
    assert_eq!(names(&reply2), ["linear_create_issue", "notes_find"]);
}

/// The pick only narrows what the platform listed for this machine's own sign-in: naming a server the account
/// does not have (another person's id, a guess) adds nothing, and its tools stay out of reach.
#[test]
fn a_hosted_mcp_pick_naming_a_server_the_account_lacks_reaches_nothing() {
    let selection = Selection::parse(Some("mcps_someone_else,stripe")).unwrap();
    assert!(selection.keeps_any());
    let mut reply = reply();
    assert!(selection.filter_reply(&mut reply).is_empty());
    assert!(names(&reply).is_empty());
}

#[test]
fn an_empty_choice_keeps_no_hosted_server() {
    let selection = Selection::parse(Some("")).unwrap();
    assert!(!selection.keeps_any());
    let mut reply = reply();
    assert!(selection.filter_reply(&mut reply).is_empty());
}

#[test]
fn a_description_that_only_looks_like_a_server_prefix_stays_builtin() {
    let selection = Selection::parse(Some("cmux-hosted")).unwrap();
    let tool = json!({"name": "x", "description": "[Note: read this first] something"});
    assert!(selection.keeps(&tool));
}
