//! `create-workspace {kind: "dock"}` (`workspace-kind-dock-v1`): the request the Mac sends for its
//! right Dock's empty page. The cmux iOS app listed that workspace, named "Dock" and holding the
//! Dock's chat tab, as one of the person's workspaces: the daemon called it `normal`.

use super::super::*;
use crate::server::remote_relay::MuxRemoteRelayTestExt;

fn run(mux: &Arc<Mux>, request: Value) -> anyhow::Result<Value> {
    let command: Command = serde_json::from_value(request)?;
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new(QueuedSink { outbound, control: None });
    handle_command(mux, mux.local_test_client(0), command, &writer)
}

/// The raw tree row of the workspace keyed `key` (what the phone lists from).
fn raw_row(mux: &Arc<Mux>, key: &str) -> Value {
    let listed = super::super::list_workspaces_reply(mux).unwrap();
    listed["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .find(|workspace| workspace["key"] == key)
        .unwrap_or_else(|| panic!("no raw row for {key}: {listed}"))
        .clone()
}

/// The keys `workspace.list` answers (the CLI's and MCP's `workspace list`).
fn listed_keys(mux: &Arc<Mux>) -> Vec<String> {
    let request = json!({"protocol":"cmux.protocol/2","type":"request","id":"list",
        "operation":"workspace.list","params":{"machine":"current","session":"current"}});
    let reply = crate::resource_router::handle_resource_message(mux, &request.to_string()).unwrap();
    reply["result"]
        .as_array()
        .unwrap_or_else(|| panic!("workspace.list: {reply}"))
        .iter()
        .map(|workspace| workspace["extra"]["key"].as_str().unwrap().to_string())
        .collect()
}

#[test]
fn a_dock_made_by_create_workspace_is_kind_dock_and_listed_nowhere() {
    let mux = Mux::new_for_test("create-workspace-dock-kind", crate::SurfaceOptions::default());
    let work = "6a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d";
    let dock = "7b2c3d4e-5f6a-4b7c-8d9e-0f1a2b3c4d5e";
    run(&mux, json!({"cmd":"create-workspace","key":work,"name":"work"})).unwrap();
    let created = run(
        &mux,
        json!({"cmd":"create-workspace","key":dock,"name":"Dock","kind":"dock",
               "origin":"dock-test","mutation_id":"dock-1"}),
    )
    .unwrap();
    // The Dock's chat, as the person opens it from the empty Dock page.
    run(
        &mux,
        json!({"cmd":"new-conversation-tab","workspace":created["workspace"],
               "origin":"dock-test","mutation_id":"dock-chat-1",
               "agent_session":{"host":"registry:s-vm","harness":"claude"}}),
    )
    .unwrap();
    assert_eq!(raw_row(&mux, dock)["kind"], "dock");
    assert_eq!(raw_row(&mux, work)["kind"], "normal");
    let keys = listed_keys(&mux);
    assert!(keys.contains(&work.to_string()), "workspace.list: {keys:?}");
    assert!(!keys.contains(&dock.to_string()), "workspace.list lists the Dock: {keys:?}");
    // A retry of the same create replays the Dock.
    let replay = run(
        &mux,
        json!({"cmd":"create-workspace","key":dock,"name":"Dock","kind":"dock",
               "origin":"dock-test","mutation_id":"dock-1"}),
    )
    .unwrap();
    assert_eq!(replay["replayed"], true);
    assert_eq!(raw_row(&mux, dock)["kind"], "dock");
    // Only `normal` and `dock` are kinds a caller asks for.
    let home = run(&mux, json!({"cmd":"create-workspace","name":"fake","kind":"home"}));
    assert!(home.is_err(), "a caller made a home: {home:?}");
    mux.shutdown();
}
