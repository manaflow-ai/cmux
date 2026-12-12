use serde_json::{Map, Value, json};

use super::tab_agent;

const TAB: &str = "tab_0123456789abcdef0123456789abcdef";

fn fields(value: Value) -> Map<String, Value> {
    value.as_object().cloned().unwrap()
}

#[test]
fn a_bound_chat_names_its_session_harness_host_and_links() {
    let agent = tab_agent(
        TAB,
        &fields(json!({"conversation": {"agent_session": {
            "host": "install:mac-1", "host_name": "Studio", "harness": "claude-sr2",
            "session": "01a26287-6a52-4f39-9b1e-2c7d3e4f5a6b",
        }}})),
    )
    .unwrap();
    assert_eq!(
        agent,
        json!({
            "session": "01a26287-6a52-4f39-9b1e-2c7d3e4f5a6b", "harness": "claude-sr2",
            "host": "install:mac-1", "host_name": "Studio", "bound": true,
            "agent_link": "cmux://agent/claude-sr2/01a26287-6a52-4f39-9b1e-2c7d3e4f5a6b",
            "tab_link": format!("cmux://tab/{TAB}"),
        })
    );
}

#[test]
fn an_empty_new_tab_chat_is_listed_unbound() {
    let agent = tab_agent(
        TAB,
        &fields(json!({"conversation": {"agent_session": {
            "host": "install:mac-1", "host_name": null, "harness": null, "session": null,
        }}})),
    )
    .unwrap();
    assert_eq!(agent["bound"], false);
    assert_eq!(agent["agent_link"], Value::Null);
    assert_eq!(agent["tab_link"], format!("cmux://tab/{TAB}"));
}

#[test]
fn tabs_without_an_agent_get_no_agent() {
    assert_eq!(tab_agent(TAB, &fields(json!({}))), None);
    assert_eq!(tab_agent(TAB, &fields(json!({"conversation": {"page": "settings"}}))), None);
    assert_eq!(
        tab_agent(TAB, &fields(json!({"conversation": {"conversation": "c1", "owner": "o"}}))),
        None
    );
}

#[test]
fn a_legacy_prefix_is_dropped_and_unsafe_tokens_get_no_link() {
    let agent = |harness: &str, session: &str| {
        tab_agent(
            TAB,
            &fields(json!({"conversation": {"agent_session": {
                "host": "h", "harness": harness, "session": session,
            }}})),
        )
        .unwrap()
    };
    assert_eq!(agent("codex", "acp:s1")["agent_link"], "cmux://agent/codex/s1");
    assert_eq!(agent("codex", "a/b")["agent_link"], Value::Null);
    assert_eq!(agent("co dex", "s1")["agent_link"], Value::Null);
    assert_eq!(agent("codex", "s?x=1")["agent_link"], Value::Null);
}
