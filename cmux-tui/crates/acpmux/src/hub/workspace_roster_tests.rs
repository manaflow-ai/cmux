use super::*;
use crate::config::{Config, StoreMode};
use crate::store::MemoryStore;
use serde_json::json;

const WORKSPACE: &str = "ws_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const TAB: &str = "tab_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

fn hub() -> std::sync::Arc<Hub> {
    let mut config: Config = serde_json::from_value(
        json!({"harnesses":{"fake":{"argv":["fake"]}}, "defaultHarness":"fake"}),
    )
    .unwrap();
    config.store.mode = StoreMode::Memory;
    Hub::new(config, Box::new(MemoryStore::default()))
}

#[test]
fn remote_row_keeps_peer_identity_and_workspace_placement() {
    let row = remote(&json!({
        "sessionId": "mac-a/sess-1",
        "peer": "mac-a",
        "agentSessionId": "native-1",
        "name": "Reviewer",
        "title": "Check the roster",
        "harness": "claude-sr2",
        "family": "claude",
        "status": "running",
        "workspaceId": WORKSPACE,
        "tab_link": format!("cmux://tab/{TAB}")
    }))
    .expect("session id");
    assert_eq!(row.session, "sess-1");
    assert_eq!(row.agent_session_id.as_deref(), Some("native-1"));
    assert_eq!(row.name.as_deref(), Some("Reviewer"));
    assert_eq!(row.title.as_deref(), Some("Check the roster"));
    assert_eq!(row.host.as_deref(), Some("mac-a"));
    assert_eq!(row.host_name.as_deref(), Some("mac-a"));
    assert_eq!(row.workspace_id.as_deref(), Some(WORKSPACE));
    assert_eq!(row.tab_id.as_deref(), Some(TAB));
    assert_eq!(row.state, "running");
}

#[test]
fn remote_row_marks_stale_peer_unknown_and_uses_goal_title() {
    let row = remote(&json!({
        "sessionId": "host/sess",
        "peer": "host",
        "goal": {"objective": "Ship it"},
        "stale": true
    }))
    .unwrap();
    assert_eq!(row.state, "unknown");
    assert_eq!(row.title.as_deref(), Some("Ship it"));
    assert_eq!(row.session, "sess");
}

#[tokio::test]
async fn workspace_roster_requires_exactly_one_target_and_tabs() {
    let hub = hub();
    let err = hub.workspace_roster(&json!({})).unwrap_err();
    assert_eq!(err.code, crate::rpc::RpcError::invalid_params("").code);

    let err = hub.workspace_roster(&json!({"workspace": WORKSPACE})).unwrap_err();
    assert_eq!(err.code, crate::rpc::RpcError::invalid_params("").code);

    let err = hub
        .workspace_roster(
            &json!({"workspace": WORKSPACE, "link": format!("cmux://tab/{TAB}"), "tabs": []}),
        )
        .unwrap_err();
    assert_eq!(err.code, crate::rpc::RpcError::invalid_params("").code);
}

#[tokio::test]
async fn workspace_roster_returns_empty_workspace_snapshot() {
    let hub = hub();
    let reply = hub.workspace_roster(&json!({"workspace": WORKSPACE, "tabs": []})).unwrap();
    assert_eq!(reply["workspace"], WORKSPACE);
    assert_eq!(reply["sessions"], json!([]));
}

#[tokio::test]
async fn resolve_tab_link_reports_an_empty_tab() {
    let hub = hub();
    let reply = hub
        .workspace_roster(&json!({
            "link": format!("cmux-nightly://tab/{TAB}"),
            "tabs": [{
                "id": TAB,
                "pane_id": "pane-1",
                "content_kind": "conversation",
                "name": "New Agent"
            }]
        }))
        .unwrap();
    assert_eq!(reply["tab_id"], TAB);
    assert_eq!(reply["sessions"], json!([]));
    assert_eq!(reply["message"], "no agent in this tab");
}
