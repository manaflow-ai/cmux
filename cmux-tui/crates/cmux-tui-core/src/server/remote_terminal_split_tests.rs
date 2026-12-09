//! `remote-terminal-tab-split-v1`: `new-remote-terminal-tab {pane, split}`
//! creates a tab of another session's terminal directly in a new pane split
//! from `pane`, in one `pane.split` commit and one `pane-added` delta, so a
//! client shows the pane before the other session has made the terminal.
//! These tests drive the raw command and read every tree event it emits.

use super::super::*;
use crate::TreeDelta;
use crate::server::remote_relay::MuxRemoteRelayTestExt;

fn run(mux: &Arc<Mux>, request: Value) -> anyhow::Result<Value> {
    let command: Command = serde_json::from_value(request)?;
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new(QueuedSink { outbound, control: None });
    handle_command(mux, mux.local_test_client(0), command, &writer)
}

fn tree_deltas(events: &crate::MuxEventReceiver) -> (Vec<TreeDelta>, usize) {
    let mut deltas = Vec::new();
    let mut changed = 0;
    while let Ok(event) = events.try_recv() {
        match event {
            MuxEvent::TreeDelta(delta) => deltas.push(delta),
            MuxEvent::TreeChanged => changed += 1,
            _ => {}
        }
    }
    (deltas, changed)
}

fn pane_tabs(mux: &Arc<Mux>, pane: PaneId) -> Vec<SurfaceId> {
    mux.with_state(|state| state.panes.get(&pane).map(|pane| pane.tabs.clone()).unwrap_or_default())
}

fn request(pane: PaneId, split: Value) -> Value {
    json!({"cmd":"new-remote-terminal-tab","pane":pane,
           "session_id":"0b6f3c2e-6f0e-4f2a-9a52-6b9d3f1e2a10",
           "terminal_id":"0123456789abcdef0123456789abcdef",
           "session_name":"devbox","split":split})
}

const PANE_ID: &str = "pane_0123456789abcdef0123456789abcdef";
const SPLIT_ID: &str = "split_0123456789abcdef0123456789abcdef";

#[test]
fn remote_terminal_tab_split_capability_is_advertised() {
    assert!(advertised_capabilities(false).contains(&"remote-terminal-tab-split-v1"));
}

/// The tab lands in a new pane under the caller-minted pane and split ids, in
/// one `pane-added` delta; the source pane never lists it, and the tab is a
/// remote-terminal tab naming the other session's terminal.
#[test]
fn new_remote_terminal_tab_split_is_one_pane_added_delta() {
    let mux = Mux::new_for_test("remote-terminal-split", crate::SurfaceOptions::default());
    let terminal = mux.new_workspace(None, None).unwrap().id;
    let source = mux.with_state(|state| state.pane_of(terminal)).unwrap();
    let events = mux.subscribe();
    let split = json!({"direction":"right","pane_id":PANE_ID,"split_id":SPLIT_ID});
    let created = run(&mux, request(source, split)).unwrap();
    let surface = created["surface"].as_u64().unwrap();

    let (deltas, changed) = tree_deltas(&events);
    assert_eq!(changed, 0, "no full tree change: clients get one delta");
    let added = &deltas[0];
    assert_eq!(added.kind, TreeDeltaKind::PaneAdded, "{deltas:?}");
    for delta in &deltas[1..] {
        assert_ne!(delta.pane, Some(source), "nothing lists the tab in the source pane: {delta:?}");
    }
    let new_pane = added.pane.unwrap();
    assert_eq!(created["pane"], json!(new_pane), "{created}");
    assert_eq!(added.entity["resource_id"], PANE_ID, "{}", added.entity);
    let tabs = added.entity["tabs"].as_array().unwrap();
    assert_eq!(tabs.len(), 1, "the new pane holds only the tab: {}", added.entity);
    assert_eq!(tabs[0]["surface"], json!(surface));
    assert_eq!(tabs[0]["kind"], "remote-terminal", "{}", tabs[0]);
    assert_eq!(tabs[0]["remote"]["terminal_id"], "0123456789abcdef0123456789abcdef", "{}", tabs[0]);
    assert_eq!(tabs[0]["remote"]["session_name"], "devbox", "{}", tabs[0]);

    assert_eq!(pane_tabs(&mux, source), vec![terminal]);
    assert_eq!(pane_tabs(&mux, new_pane), vec![surface]);
    let (layout, split_ids) = mux.with_state(|state| {
        let (workspace, screen) = state.screen_of(source).unwrap();
        let screen = &state.workspaces[workspace].screens[screen];
        let ids = state.resource_indexes.splits.keys().map(|id| id.as_str().to_string());
        (screen.root.pane_ids_vec(), ids.collect::<Vec<_>>())
    });
    assert_eq!(layout, vec![source, new_pane], "right: the new pane is after the source");
    assert!(split_ids.iter().any(|id| id == SPLIT_ID), "{split_ids:?}");
    mux.shutdown();
}

/// `split` without `pane` is a bad request, and no reference is left behind.
#[test]
fn new_remote_terminal_tab_split_needs_a_pane() {
    let mux = Mux::new_for_test("remote-terminal-split-no-pane", crate::SurfaceOptions::default());
    let terminal = mux.new_workspace(None, None).unwrap().id;
    let source = mux.with_state(|state| state.pane_of(terminal)).unwrap();
    let mut without_pane = request(source, json!({"direction":"down"}));
    without_pane.as_object_mut().unwrap().remove("pane");
    let error = run(&mux, without_pane).unwrap_err();
    assert!(error.to_string().contains("split needs pane"), "{error}");
    assert_eq!(pane_tabs(&mux, source), vec![terminal]);
    mux.shutdown();
}
