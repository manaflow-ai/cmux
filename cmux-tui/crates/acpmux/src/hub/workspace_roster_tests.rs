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
        "harness": "agent-a",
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

#[tokio::test]
async fn workspace_roster_distinguishes_failed_turn_from_idle_process() {
    let hub = hub();
    let meta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "chat", "name": "chat",
        "cwd": std::env::temp_dir(), "harness": "fake", "agentSessionId": "native",
        "status": "idle", "modelRequest": "gemini-test", "createdAt": 1, "updatedAt": 1000,
        "lastTurn": {"status": "failed", "endedAt": 1000,
            "errorText": "Individual quota reached. Private detail. Resets in 1h2m3s."}
    }))
    .unwrap();
    let session = hub.make_session(meta);
    hub.sessions.lock().unwrap().insert(session.id.clone(), session);
    let tabs = json!([{"id": TAB, "content_kind": "conversation",
        "agent": {"session": "native", "harness": "fake"}}]);
    for request in
        [json!({"workspace": WORKSPACE, "tabs": tabs}), json!({"link": TAB, "tabs": tabs})]
    {
        let reply = hub.workspace_roster(&request).unwrap();
        let row = &reply["sessions"][0];
        assert_eq!(row["state"], "idle");
        assert_eq!(row["status"], "idle");
        assert_eq!(row["model"], "gemini-test");
        assert_eq!(row["lane_state"], "failed");
        assert_eq!(row["failure"], "quota");
        assert_eq!(row["lane_since"], 1000);
        assert_eq!(row["resets_at"], 3_724_000);
        assert!(!reply.to_string().contains("Private detail"));
    }
}

#[test]
fn workspace_roster_shows_only_current_peer_state() {
    let mut peer = json!({
        "sessionId": "peer/chat", "peer": "peer", "workspaceId": WORKSPACE,
        "status": "ready", "model": "gemini-test",
        "lane": {"state": "idle", "since": 3000, "error": "Individual quota reached"}
    });
    let snapshot = |peer: &Value| {
        serde_json::to_value(roster::join(WORKSPACE, None, &[], &[remote(peer).unwrap()])).unwrap()
    };
    let rows = snapshot(&peer);
    assert_eq!(rows[0]["model"], "gemini-test");
    assert_eq!(rows[0]["lane_state"], "idle");
    assert!(rows[0].get("failure").is_none());
    peer["stale"] = json!(true);
    let rows = snapshot(&peer);
    assert_eq!(rows[0]["state"], "unknown");
    assert!(rows[0].get("lane_state").is_none());
    assert!(rows[0].get("model").is_none());
}

#[test]
fn working_lane_does_not_hide_a_settled_quota_failure_or_shift_its_reset() {
    let row = json!({
        "status": "ready", "turn": null, "queued": 0, "pendingPermissions": 0,
        "retry": null, "starting": false, "bgTasksRunning": 0,
        "lane": {"state":"working", "since":90000, "error":null},
        "lastTurn": {"status":"failed", "endedAt":1000,
            "errorText":"Individual quota reached. Resets in 1h2m3s."}
    });
    let fields = serde_json::to_value(details(&row)).unwrap();
    assert_eq!(fields["lane_state"], "working");
    assert_eq!(fields["lane_since"], 90000);
    assert_eq!(fields["failed_turn_at"], 1000);
    assert_eq!(fields["failure"], "quota");
    assert_eq!(fields["resets_at"], 3_724_000);
    for (key, value) in [
        ("status", json!("running")),
        ("turn", json!({"startedAt": 2000})),
        ("queued", json!(1)),
        ("pendingPermissions", json!(1)),
        ("retry", json!({})),
        ("retryDeciding", json!(true)),
        ("starting", json!(true)),
        ("capacityWait", json!({})),
        ("bgTasksRunning", json!(1)),
        ("subsessionsWaiting", json!(1)),
        ("lastTurn", json!({"status":"failed","endedAt":1000,"recoveredAt":2000})),
    ] {
        let mut busy = row.clone();
        busy[key] = value;
        let fields = serde_json::to_value(details(&busy)).unwrap();
        assert!(fields.get("failed_turn_at").is_none(), "{key}");
        assert!(fields.get("failure").is_none(), "{key}");
    }
}

#[test]
fn workspace_roster_uses_lane_error_when_turn_error_is_unavailable() {
    let mut row = json!({
        "status": "ready", "turn": null, "queued": 0, "pendingPermissions": 0,
        "lane": {"state":"failed", "since":90000,
            "error":"Individual quota reached. Resets in 1h2m3s."},
        "lastTurn": {"status":"failed", "endedAt":1000}
    });
    for text in [Value::Null, json!({"detail":"private"})] {
        row["lastTurn"] = json!({"status":"failed", "endedAt":1000, "errorText":text});
        let fields = details(&row);
        assert_eq!(fields.failure, Some("quota"));
        assert_eq!(fields.resets_at, Some(3_724_000));
    }
}
