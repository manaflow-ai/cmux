//! `remote-terminal-tab-split-v1`: `new-remote-terminal-tab {pane, split}`
//! creates a remote-terminal tab (a Cloud machine's terminal shown in this
//! session's layout) directly in a new pane split from `pane`, in one
//! `pane.split` commit and one `pane-added` delta. Cmd-D on a Cloud terminal
//! used to be two requests (`new-remote-terminal-tab` in the source pane, then
//! `move-tab-to-split`), so the app drew the tab in the source pane's strip,
//! then the split. These tests drive the raw command and read every event.

use super::super::*;
use crate::TreeDelta;
use crate::server::remote_relay::MuxRemoteRelayTestExt;

fn run(mux: &Arc<Mux>, request: Value) -> anyhow::Result<Value> {
    let command: Command = serde_json::from_value(request)?;
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new(QueuedSink { outbound, control: None });
    handle_command(mux, mux.local_test_client(0), command, &writer)
}

fn tree_events(events: &crate::MuxEventReceiver) -> (Vec<TreeDelta>, usize) {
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
           "session_id":SESSION,"terminal_id":TERMINAL,"session_name":"cloud-vm",
           "split":split})
}

const SESSION: &str = "3f2b8c1e-4d5a-4b6c-9e7f-0a1b2c3d4e5f";
const TERMINAL: &str = "0123456789abcdef0123456789abcdef";
const PANE_ID: &str = "pane_0123456789abcdef0123456789abcdef";
const SPLIT_ID: &str = "split_0123456789abcdef0123456789abcdef";

#[test]
fn cmux_next_remote_terminal_tab_split_capability_is_advertised() {
    assert!(advertised_capabilities(false).contains(&"remote-terminal-tab-split-v1"));
}

/// The split makes the remote-terminal tab in a new pane in one `pane-added`
/// delta under the caller-minted ids, and that pane is the screen's active
/// pane; the source pane never lists the tab.
#[test]
fn cmux_next_new_remote_terminal_tab_split_is_one_pane_added_delta() {
    let mux = Mux::new_for_test("remote-terminal-split", crate::SurfaceOptions::default());
    let terminal = mux.new_workspace(None, None).unwrap().id;
    let source = mux.with_state(|state| state.pane_of(terminal)).unwrap();
    let events = mux.subscribe();
    let split = json!({"direction":"right","pane_id":PANE_ID,"split_id":SPLIT_ID});
    let created = run(&mux, request(source, split)).unwrap();
    let surface = created["surface"].as_u64().unwrap();
    assert!(created["tab_resource_id"].is_string(), "{created}");

    let (deltas, changed) = tree_events(&events);
    assert_eq!(changed, 0, "no full tree change: clients get deltas");
    // The split is the first delta; after it only the new tab's own title (`tab-changed` of the new pane), as on
    // the non-split path: no delta lists the tab in the source pane, and none moves it.
    let added = &deltas[0];
    for later in &deltas[1..] {
        assert_eq!(later.kind, TreeDeltaKind::TabChanged, "{later:?}");
        assert_ne!(later.pane, Some(source), "{later:?}");
    }
    assert_eq!(added.kind, TreeDeltaKind::PaneAdded, "{added:?}");
    let new_pane = added.pane.unwrap();
    assert_ne!(new_pane, source);
    assert_eq!(added.entity["resource_id"], PANE_ID, "the caller-minted pane id: {}", added.entity);
    let tabs = added.entity["tabs"].as_array().unwrap();
    assert_eq!(tabs.len(), 1, "the new pane holds only the tab: {}", added.entity);
    assert_eq!(tabs[0]["surface"], json!(surface));
    assert_eq!(tabs[0]["kind"], "remote-terminal", "{}", tabs[0]);
    assert_eq!(tabs[0]["remote"]["terminal_id"], TERMINAL, "{}", tabs[0]);

    assert_eq!(pane_tabs(&mux, source), vec![terminal], "the source pane never listed the tab");
    assert_eq!(pane_tabs(&mux, new_pane), vec![surface]);
    let (layout, active_pane) = mux.with_state(|state| {
        let (workspace, screen) = state.screen_of(source).unwrap();
        let screen = &state.workspaces[workspace].screens[screen];
        (screen.root.pane_ids_vec(), screen.active_pane)
    });
    assert_eq!(layout, vec![source, new_pane], "right: the new pane is after the source");
    assert_eq!(active_pane, new_pane, "the new pane is the screen's active pane");
    mux.shutdown();
}

/// `left` and `up` put the new pane before the source (Split Left, Split Up).
#[test]
fn cmux_next_new_remote_terminal_tab_split_left_and_up_put_the_pane_first() {
    for direction in ["left", "up"] {
        let mux =
            Mux::new_for_test("remote-terminal-split-before", crate::SurfaceOptions::default());
        let terminal = mux.new_workspace(None, None).unwrap().id;
        let source = mux.with_state(|state| state.pane_of(terminal)).unwrap();
        let surface =
            run(&mux, request(source, json!({"direction":direction}))).unwrap()["surface"]
                .as_u64()
                .unwrap();
        let new_pane = mux.with_state(|state| state.pane_of(surface)).unwrap();
        let layout = mux.with_state(|state| {
            let (workspace, screen) = state.screen_of(source).unwrap();
            state.workspaces[workspace].screens[screen].root.pane_ids_vec()
        });
        assert_eq!(
            layout,
            vec![new_pane, source],
            "{direction}: the new pane is before the source"
        );
        mux.shutdown();
    }
}

/// A split without `pane`, or with a bad direction, is a bad request that
/// makes nothing and leaves no stored reference.
#[test]
fn cmux_next_new_remote_terminal_tab_split_refuses_bad_input() {
    let mux = Mux::new_for_test("remote-terminal-split-bad", crate::SurfaceOptions::default());
    let terminal = mux.new_workspace(None, None).unwrap().id;
    let source = mux.with_state(|state| state.pane_of(terminal)).unwrap();
    let mut no_pane = request(source, json!({"direction":"right"}));
    no_pane.as_object_mut().unwrap().remove("pane");
    for bad in [no_pane, request(source, json!({"direction":"sideways"}))] {
        let error = run(&mux, bad).unwrap_err().to_string();
        assert!(error.contains("bad request"), "{error}");
    }
    assert_eq!(pane_tabs(&mux, source), vec![terminal]);
    assert_eq!(mux.with_state(|state| state.panes.len()), 1, "no pane was made");
    mux.shutdown();
}

/// Without `split` the tab still lands in `pane`'s strip, as before.
#[test]
fn cmux_next_new_remote_terminal_tab_without_split_stays_in_pane() {
    let mux = Mux::new_for_test("remote-terminal-no-split", crate::SurfaceOptions::default());
    let terminal = mux.new_workspace(None, None).unwrap().id;
    let source = mux.with_state(|state| state.pane_of(terminal)).unwrap();
    let mut plain = request(source, Value::Null);
    plain.as_object_mut().unwrap().remove("split");
    let surface = run(&mux, plain).unwrap()["surface"].as_u64().unwrap();
    assert_eq!(pane_tabs(&mux, source), vec![terminal, surface]);
    mux.shutdown();
}
