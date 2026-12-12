//! `tab-place` against the tree it must agree with, and what it builds: a tab's place is
//! what `list-workspaces` holds there, and no row of the tree is built for it, in a session
//! of 3 workspaces and of 48. The tests count rows and bytes; none reads a clock.

use std::sync::Arc;

use serde_json::{Value, json};

use super::try_handle;
use crate::server::agent_session_attach_tests::{Client, SESSION, agent_tab, assert_code, run};
use crate::server::line_value::LineValue;
use crate::server::{BoundedOutbound, ClientTransport, MessageWriter, QueuedSink};
use crate::{Mux, SurfaceId, SurfaceOptions};

/// A session of `filler` workspaces with a terminal each, and one more, titled "Release prep",
/// that holds a terminal tab, a chat tab of `SESSION` and a remote terminal tab. Returns the
/// chat tab's surface with it.
fn session(label: &str, filler: usize) -> (Arc<Mux>, SurfaceId) {
    let mux = Mux::new_for_test(label, SurfaceOptions::default());
    for index in 0..filler {
        mux.new_workspace(Some(format!("w{index}")), Some((80, 24))).unwrap();
    }
    let chat = agent_tab(&mux, Some(SESSION));
    let pane = mux.with_state(|state| state.pane_of(chat)).unwrap();
    run(
        &mux,
        json!({"cmd":"new-remote-terminal-tab","pane":pane,"session_name":"other",
               "session_id":"11111111-2222-3333-4444-555555555555",
               "terminal_id":"0123456789abcdef0123456789abcdef"}),
    );
    let key = mux.with_state(|state| {
        let (workspace, _) = state.screen_of(pane).unwrap();
        state.workspaces[workspace].key.clone()
    });
    run(&mux, json!({"cmd":"set-workspace-metadata","key":key,"title":"Release prep"}));
    (mux, chat)
}

/// What a reader of the whole tree learned of each tab: the place `tab-place` must give.
fn places_in_tree(tree: &Value) -> Vec<Value> {
    let list = |value: &Value, key: &str| value[key].as_array().cloned().unwrap_or_default();
    let mut places = Vec::new();
    for workspace in list(tree, "workspaces") {
        for screen in list(&workspace, "screens") {
            for pane in list(&screen, "panes") {
                for tab in list(&pane, "tabs") {
                    places.push(json!({
                        "surface": tab["surface"],
                        "kind": tab["kind"],
                        "workspace": {
                            "id": workspace["id"],
                            "key": workspace["key"],
                            "name": workspace["name"],
                            "title": workspace["title"],
                        },
                    }));
                }
            }
        }
    }
    places
}

fn place(client: &mut Client, surface: impl Into<Value>) -> Value {
    let surface: Value = surface.into();
    let reply = client.request(json!({"cmd":"tab-place","surface":surface}));
    assert_eq!(reply["ok"], true, "{reply}");
    reply["data"]["place"].clone()
}

/// A connection that reads every tab kind, as a client that knows `tab-place` does: one that
/// negotiated none reads a chat tab of the tree as a browser tab (`tab_projection.rs`).
fn reader_of_every_kind(mux: &Arc<Mux>, label: &str) -> Client {
    let mut client = Client::connect(mux, label);
    let info = client.request(json!({"cmd":"set-client-info","name":"tab-place test",
        "capabilities":["conversation-tabs-v1","agent-session-tabs-v1","page-tabs-v1"]}));
    assert_eq!(info["ok"], true, "{info}");
    client
}

/// Every tab of the tree, of each kind (a terminal, a chat, a remote terminal), in a titled
/// workspace and in untitled ones: `tab-place` gives the values the tree's rows hold.
#[test]
fn the_place_of_a_tab_is_what_the_tree_holds_there() {
    for (label, filler) in [("tab-place-tree-3", 3), ("tab-place-tree-48", 48)] {
        let (mux, _) = session(label, filler);
        let mut client = reader_of_every_kind(&mux, label);
        let tree = client.request(json!({"cmd":"list-workspaces"}));
        let in_tree = places_in_tree(&tree["data"]);
        // Each filler workspace has its terminal; the titled one has three tabs.
        assert!(in_tree.len() >= filler + 3, "tabs the tree lists in a session of {filler}");
        let mut kinds = Vec::new();
        for expected in &in_tree {
            let got = place(&mut client, expected["surface"].clone());
            assert_eq!(&got, expected, "the place of tab {}", expected["surface"]);
            kinds.push(got["kind"].as_str().unwrap_or_default().to_owned());
        }
        kinds.sort();
        kinds.dedup();
        assert_eq!(kinds, ["conversation", "pty", "remote-terminal"], "the kinds compared");
        let titled: Vec<&Value> =
            in_tree.iter().filter(|place| place["workspace"]["title"] == "Release prep").collect();
        assert_eq!(titled.len(), 3, "the tabs of the titled workspace");
    }
}

/// A connection that negotiated no tab kind reads a chat tab of the tree as a browser tab;
/// `tab-place` answers it the kind the daemon holds, as it answers every connection.
#[test]
fn the_kind_of_a_place_is_the_one_the_daemon_holds_for_any_connection() {
    let (mux, chat) = session("tab-place-kinds", 1);
    let mut plain = Client::connect(&mux, "tab-place-kinds");
    let tree = plain.request(json!({"cmd":"list-workspaces"}));
    let in_tree = places_in_tree(&tree["data"]);
    let read_as = in_tree.iter().find(|place| place["surface"] == json!(chat)).unwrap();
    assert_eq!(read_as["kind"], "browser", "the chat tab as this connection reads the tree");
    let asked = place(&mut plain, chat);
    assert_eq!(asked["kind"], "conversation");
    assert_eq!(asked, place(&mut reader_of_every_kind(&mux, "tab-place-kinds"), chat));
}

/// A tab the daemon no longer has, and a surface it never had: `place` is null, and the
/// request is answered, not refused.
#[test]
fn a_tab_the_tree_does_not_list_has_no_place() {
    let (mux, chat) = session("tab-place-gone", 3);
    let mut client = Client::connect(&mux, "tab-place-gone");
    assert_eq!(place(&mut client, chat)["kind"], "conversation");
    mux.close_surface(chat).unwrap();
    assert_eq!(place(&mut client, chat), Value::Null);
    assert_eq!(place(&mut client, u64::MAX), Value::Null);
}

/// The cost of one answer: no pane row of the tree is built for it, in a session of 3
/// workspaces and of 48, and its reply has the same members and (but for the digits of an
/// id) the same size, while the whole tree's reply grows with the session.
#[test]
fn a_place_builds_no_row_of_the_tree_in_a_session_of_any_size() {
    let measured = |label: &str, filler: usize| {
        let (mux, chat) = session(label, filler);
        let presentation = mux.presentation_snapshot();
        let before = crate::tree_wire::panes_built_for_test();
        let place =
            mux.with_state(|state| crate::tree_wire::tab_place_json(state, &presentation, chat));
        let built = crate::tree_wire::panes_built_for_test() - before;
        let mut client = Client::connect(&mux, label);
        let tree = client.request(json!({"cmd":"list-workspaces"})).to_string().len();
        (built, place.unwrap().to_string().len(), tree)
    };
    let (small_built, small_bytes, small_tree) = measured("tab-place-cost-3", 3);
    let (large_built, large_bytes, large_tree) = measured("tab-place-cost-48", 48);
    assert_eq!(
        (small_built, large_built),
        (0, 0),
        "pane rows built for one place, in a session of 3 workspaces and of 48"
    );
    assert!(
        large_bytes <= small_bytes + 8 && large_bytes < 400,
        "one place is {small_bytes} bytes in a session of 3 workspaces and {large_bytes} in one \
         of 48: it grew with the session"
    );
    assert!(
        large_tree > 4 * small_tree,
        "the whole tree is {small_tree} bytes at 3 workspaces and {large_tree} at 48: the \
         sessions compared are not of different sizes"
    );
}

/// Only a local connection may ask, and it names one tab by its surface.
#[test]
fn only_a_local_connection_asks_and_it_names_one_tab() {
    let (mux, chat) = session("tab-place-trust", 1);
    let mut local = Client::connect(&mux, "tab-place-trust");
    for bad in [json!({}), json!({"agent_session": SESSION}), json!({"surface": "s1"})] {
        let mut request = bad;
        request["cmd"] = json!("tab-place");
        assert_code(&local.request(request), "tab_place.bad_request");
    }

    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new(QueuedSink { outbound: outbound.clone(), control: None });
    let websocket = mux.control_clients().register(ClientTransport::WebSocket, writer.clone());
    let unregistered = 999_999;
    for client in [websocket, unregistered] {
        let text = json!({"id": 7, "cmd": "tab-place", "surface": chat}).to_string();
        assert_eq!(try_handle(&mux, client, &LineValue::new(&text), &writer), Some(true));
        let reply: Value = serde_json::from_str(&outbound.try_pop().unwrap()).unwrap();
        assert_code(&reply, "tab_place.not_trusted");
        assert_eq!(reply["id"], 7);
        assert!(reply.get("data").is_none(), "a refusal names no place: {reply}");
    }
    // Another command's line is not this hook's.
    let other = json!({"id": 8, "cmd": "list-workspaces"}).to_string();
    assert_eq!(try_handle(&mux, websocket, &LineValue::new(&other), &writer), None);
}
