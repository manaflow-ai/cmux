//! `remote-object-tabs-v1`: one reference for another session's terminal or
//! detached conversation. These tests drive the raw commands and read the raw
//! tree: an old terminal row still loads as a terminal, a conversation
//! reference reads as a `conversation` tab with its `remote` object (also
//! made straight in a split), and Reopen Closed Tab keeps its kind.

use super::super::*;
use crate::TreeDelta;
use crate::server::remote_relay::MuxRemoteRelayTestExt;
use crate::state::remote_terminal_tabs_store::{
    RemoteObject, create_remote_terminal_tabs_schema, read_remote_terminals,
};

const SESSION: &str = "0b6f3c2e-6f0e-4f2a-9a52-6b9d3f1e2a10";
const OBJECT: &str = "0123456789abcdef0123456789abcdef";

fn run(mux: &Arc<Mux>, request: Value) -> anyhow::Result<Value> {
    let command: Command = serde_json::from_value(request)?;
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new(QueuedSink { outbound, control: None });
    handle_command(mux, mux.local_test_client(0), command, &writer)
}

fn terminal_pane(mux: &Arc<Mux>) -> (SurfaceId, PaneId) {
    let terminal = mux.new_workspace(None, None).unwrap().id;
    (terminal, mux.with_state(|state| state.pane_of(terminal)).unwrap())
}

fn raw_tab(mux: &Arc<Mux>, surface: SurfaceId) -> Option<Value> {
    let tree = run(mux, json!({"cmd":"list-workspaces"})).unwrap();
    tree["workspaces"]
        .as_array()?
        .iter()
        .flat_map(|workspace| workspace["screens"].as_array().into_iter().flatten())
        .flat_map(|screen| screen["panes"].as_array().into_iter().flatten())
        .flat_map(|pane| pane["tabs"].as_array().into_iter().flatten())
        .find(|tab| tab["surface"] == json!(surface))
        .cloned()
}

fn pane_tabs(mux: &Arc<Mux>, pane: PaneId) -> Vec<SurfaceId> {
    mux.with_state(|state| state.panes.get(&pane).map(|pane| pane.tabs.clone()).unwrap_or_default())
}

fn conversation_request(pane: PaneId) -> Value {
    json!({"cmd":"new-remote-tab","pane":pane,"session_id":SESSION,"session_name":"devbox",
           "kind":"conversation","id":OBJECT})
}

#[test]
fn remote_object_tabs_capability_is_advertised() {
    assert!(advertised_capabilities(false).contains(&"remote-object-tabs-v1"));
}

/// A `remote_terminal_tabs` row stored before the `kind` column loads as a
/// terminal reference after the migration.
#[test]
fn a_row_stored_before_the_kind_column_loads_as_a_terminal() {
    let mut connection = rusqlite::Connection::open_in_memory().unwrap();
    connection
        .execute_batch(
            "CREATE TABLE resource_browsers (public_id TEXT, lifecycle TEXT);
             CREATE TABLE remote_terminal_tabs (
               browser_id TEXT PRIMARY KEY NOT NULL, session_id TEXT NOT NULL,
               terminal_id TEXT NOT NULL, session_name TEXT NOT NULL, title TEXT, snapshot TEXT);",
        )
        .unwrap();
    connection
        .execute(
            "INSERT INTO remote_terminal_tabs(browser_id, session_id, terminal_id, session_name)
             VALUES('brw_old', ?1, ?2, 'devbox')",
            [SESSION, OBJECT],
        )
        .unwrap();
    let transaction = connection.transaction().unwrap();
    create_remote_terminal_tabs_schema(&transaction).unwrap();
    // The migration runs once: a second schema pass finds the column.
    create_remote_terminal_tabs_schema(&transaction).unwrap();
    transaction.commit().unwrap();
    let records = read_remote_terminals(&connection).unwrap();
    let record = &records["brw_old"];
    assert_eq!(record.object, RemoteObject::Terminal(OBJECT.to_string()));
    assert_eq!(record.display_title(), "Terminal on devbox");
    assert_eq!(record.wire()["terminal_id"], OBJECT);
    assert_eq!(record.wire()["kind"], "terminal");
}

/// `new-remote-terminal-tab` keeps its tree shape and adds `kind` and `id`.
#[test]
fn a_terminal_reference_keeps_remote_terminal_and_names_its_kind() {
    let mux = Mux::new_for_test("remote-object-terminal", crate::SurfaceOptions::default());
    let (_, pane) = terminal_pane(&mux);
    let created = run(
        &mux,
        json!({"cmd":"new-remote-terminal-tab","pane":pane,"session_id":SESSION,
               "terminal_id":OBJECT,"session_name":"devbox"}),
    )
    .unwrap();
    let tab = raw_tab(&mux, created["surface"].as_u64().unwrap()).unwrap();
    assert_eq!(tab["kind"], "remote-terminal", "{tab}");
    assert_eq!(tab["remote"]["terminal_id"], OBJECT, "{tab}");
    assert_eq!(tab["remote"]["kind"], "terminal", "{tab}");
    assert_eq!(tab["remote"]["id"], OBJECT, "{tab}");
    mux.shutdown();
}

/// A conversation reference reads as a `conversation` tab with its `remote`
/// object and no `conversation` record.
#[test]
fn a_conversation_reference_reads_as_a_conversation_tab_with_remote() {
    let mux = Mux::new_for_test("remote-object-conversation", crate::SurfaceOptions::default());
    let (_, pane) = terminal_pane(&mux);
    let created = run(&mux, conversation_request(pane)).unwrap();
    let tab = raw_tab(&mux, created["surface"].as_u64().unwrap()).unwrap();
    assert_eq!(tab["kind"], "conversation", "{tab}");
    assert_eq!(tab["remote"]["kind"], "conversation", "{tab}");
    assert_eq!(tab["remote"]["id"], OBJECT, "{tab}");
    assert_eq!(tab["remote"]["session_id"], SESSION, "{tab}");
    assert!(tab["remote"].get("terminal_id").is_none(), "{tab}");
    assert!(tab["conversation"].is_null(), "{tab}");
    assert_eq!(tab["title"], "Chat on devbox", "{tab}");
    let bad = run(
        &mux,
        json!({"cmd":"new-remote-tab","pane":pane,"session_id":SESSION,
                                "session_name":"devbox","kind":"browser","id":OBJECT}),
    );
    assert!(bad.is_err(), "an unknown kind is refused");
    mux.shutdown();
}

/// `new-remote-tab {split}` makes the conversation reference in a new pane,
/// in one `pane-added` delta.
#[test]
fn a_conversation_reference_split_is_one_pane_added_delta() {
    let mux = Mux::new_for_test("remote-object-split", crate::SurfaceOptions::default());
    let (terminal, source) = terminal_pane(&mux);
    let events = mux.subscribe();
    let mut request = conversation_request(source);
    request["split"] = json!({"direction":"left",
        "pane_id":"pane_0123456789abcdef0123456789abcdef",
        "split_id":"split_0123456789abcdef0123456789abcdef"});
    let created = run(&mux, request).unwrap();
    let mut deltas: Vec<TreeDelta> = Vec::new();
    while let Ok(event) = events.try_recv() {
        if let MuxEvent::TreeDelta(delta) = event {
            deltas.push(delta);
        }
    }
    let added = deltas.iter().find(|delta| delta.kind == TreeDeltaKind::PaneAdded).unwrap();
    assert_eq!(
        deltas.iter().filter(|delta| delta.kind == TreeDeltaKind::PaneAdded).count(),
        1,
        "{deltas:?}"
    );
    let tabs = added.entity["tabs"].as_array().unwrap();
    assert_eq!(tabs.len(), 1, "{}", added.entity);
    assert_eq!(tabs[0]["surface"], created["surface"]);
    assert_eq!(tabs[0]["kind"], "conversation", "{}", tabs[0]);
    assert_eq!(tabs[0]["remote"]["kind"], "conversation", "{}", tabs[0]);
    assert_eq!(pane_tabs(&mux, source), vec![terminal]);
    mux.shutdown();
}

/// Close and Reopen Closed bring a conversation reference back as one.
#[test]
fn reopen_closed_keeps_a_conversation_reference() {
    let mux = Mux::new_for_test("remote-object-reopen", crate::SurfaceOptions::default());
    let (terminal, pane) = terminal_pane(&mux);
    let created = run(&mux, conversation_request(pane)).unwrap();
    run(&mux, json!({"cmd":"close-surface","surface":created["surface"]})).unwrap();
    let closed = resource(&mux, "closed.list", json!({}), None);
    let group = closed.as_array().unwrap().first().cloned().expect("the close is recorded");
    resource(&mux, "closed.reopen", json!({"closed": group["id"]}), Some("reopen-remote-1"));
    let back = pane_tabs(&mux, pane).into_iter().find(|surface| *surface != terminal).unwrap();
    let tab = raw_tab(&mux, back).unwrap();
    assert_eq!(tab["kind"], "conversation", "{tab}");
    assert_eq!(tab["remote"]["kind"], "conversation", "{tab}");
    assert_eq!(tab["remote"]["id"], OBJECT, "{tab}");
    mux.shutdown();
}

fn resource(mux: &Arc<Mux>, operation: &str, params: Value, key: Option<&str>) -> Value {
    let mut params = params;
    params["machine"] = json!("current");
    params["session"] = json!("current");
    let mut envelope = json!({"protocol":"cmux.protocol/2","type":"request","id":operation,
                              "operation":operation,"params":params});
    if let Some(key) = key {
        envelope["idempotency_key"] = json!(key);
    }
    let response =
        crate::resource_router::handle_resource_message(mux, &envelope.to_string()).unwrap();
    assert_eq!(response["ok"], true, "{operation}: {response}");
    response["result"].clone()
}
