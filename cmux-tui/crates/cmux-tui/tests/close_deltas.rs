//! A tab close and a pane close that keep their workspace reach a delta client as exact deltas,
//! through a real daemon: the client that reads `selection-changed` gets no `tree-changed`, and
//! the tree it holds after it applies only those events equals a fresh `list-workspaces`.
//!
//! Each Cmd-W sent a coarse `tree-changed` after the close's deltas. The app answers that event
//! with a read of the whole tree (`list-workspaces`, a decode and a diff of every workspace), so
//! the cost of one close grew with the number of workspaces (1,266 in one person's session). A
//! client that did not ask for deltas still gets `tree-changed` for each close.
//!
//! `cargo test -p cmux-tui --test it -- close_deltas::`

#![cfg(unix)]

use crate::fault_support;

use std::io::{BufRead as _, BufReader, Write as _};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::time::Duration;

use fault_support::{FaultDir, NO_MAINTENANCE, Owner, request};
use serde_json::{Value, json};

const READY_BOUND: Duration = Duration::from_secs(45);
const ANSWER_BOUND: Duration = Duration::from_secs(30);

/// One request on its own connection; its `data`, asserting `ok`.
fn data(socket: &Path, value: Value) -> Value {
    let reply = request(socket, value.clone(), ANSWER_BOUND)
        .unwrap_or_else(|| panic!("no answer to {value}"));
    assert_eq!(reply["ok"], true, "{value}: {reply}");
    reply["data"].clone()
}

/// A subscription: `set-client-info` with `capabilities`, then `subscribe` (`tree_events` when
/// given), each answered before it returns.
fn subscriber(
    socket: &Path,
    capabilities: &[&str],
    tree_events: Option<&str>,
) -> BufReader<UnixStream> {
    let stream = UnixStream::connect(socket).unwrap();
    stream.set_read_timeout(Some(ANSWER_BOUND)).unwrap();
    let mut reader = BufReader::new(stream);
    let mut subscribe = json!({"id": "sub", "cmd": "subscribe"});
    if let Some(mode) = tree_events {
        subscribe["tree_events"] = json!(mode);
    }
    let info = json!({"id": "info", "cmd": "set-client-info", "name": "close-deltas",
                      "capabilities": capabilities});
    for message in [info, subscribe] {
        writeln!(reader.get_mut(), "{message}").unwrap();
        loop {
            let reply = next_line(&mut reader);
            if reply["id"] == message["id"] {
                assert_eq!(reply["ok"], true, "{message}: {reply}");
                break;
            }
        }
    }
    reader
}

fn next_line(reader: &mut BufReader<UnixStream>) -> Value {
    let mut line = String::new();
    let read = reader.read_line(&mut line).expect("a line within the bound");
    assert!(read > 0, "the subscription ended");
    serde_json::from_str(&line).unwrap_or_else(|error| panic!("{error}: {line}"))
}

/// Sends a marker event (`set-window-title`) and returns every event each subscriber got before
/// it: the daemon emits a command's events before it answers, and a subscriber gets them in order.
fn events_until_marker(
    socket: &Path,
    marker: &str,
    subscribers: &mut [&mut BufReader<UnixStream>],
) -> Vec<Vec<Value>> {
    data(socket, json!({"cmd": "set-window-title", "title": marker}));
    subscribers
        .iter_mut()
        .map(|reader| {
            let mut seen = Vec::new();
            loop {
                let event = next_line(reader);
                if event["event"] == "window-title-requested" && event["title"] == marker {
                    return seen;
                }
                seen.push(event);
            }
        })
        .collect()
}

fn count(events: &[Value], name: &str) -> usize {
    events.iter().filter(|event| event["event"] == name).count()
}

fn find<'a>(items: &'a mut Value, key: &str, id: &Value) -> Option<&'a mut Value> {
    items[key].as_array_mut()?.iter_mut().find(|item| item["id"] == *id)
}

fn remove(items: &mut Value, key: &str, matches: impl Fn(&Value) -> bool) {
    if let Some(list) = items[key].as_array_mut() {
        list.retain(|item| !matches(item));
    }
}

/// Applies one tree event to `tree` (a `list-workspaces` answer) as a delta client does. Only the
/// structure and the selection are applied; a tab's own fields are not compared (`shape`).
fn apply(tree: &mut Value, event: &Value) {
    let name = event["event"].as_str().unwrap_or_default();
    let workspace = &event["workspace"];
    match name {
        "workspace-closed" => remove(tree, "workspaces", |item| item["id"] == *workspace),
        "workspace-presentation-changed" => {
            if let Some(item) = find(tree, "workspaces", workspace) {
                *item = event["entity"].clone();
            }
        }
        "screen-closed" | "pane-closed" | "tab-closed" | "layout-changed" | "selection-changed" => {
            let Some(item) = find(tree, "workspaces", workspace) else { return };
            match name {
                "screen-closed" => {
                    remove(item, "screens", |screen| screen["id"] == event["screen"])
                }
                "selection-changed" => apply_selection(item, event),
                _ => {
                    let Some(screen) = find(item, "screens", &event["screen"]) else { return };
                    apply_in_screen(screen, name, event);
                }
            }
        }
        "workspace-added" | "screen-added" | "pane-added" | "tab-added" => {
            panic!("a close sent an add: {event}")
        }
        _ => {}
    }
}

fn apply_in_screen(screen: &mut Value, name: &str, event: &Value) {
    match name {
        "pane-closed" => remove(screen, "panes", |pane| pane["id"] == event["pane"]),
        "tab-closed" => {
            if let Some(pane) = find(screen, "panes", &event["pane"]) {
                remove(pane, "tabs", |tab| tab["surface"] == event["surface"]);
            }
        }
        // `layout-delta-v1`: the screen's layout fields, flat.
        _ => {
            for (key, value) in event.as_object().into_iter().flatten() {
                if !["event", "screen", "workspace", "transaction"].contains(&key.as_str()) {
                    screen[key] = value.clone();
                }
            }
        }
    }
}

fn apply_selection(workspace: &mut Value, event: &Value) {
    for selected in event["screens"].as_array().into_iter().flatten() {
        let Some(screen) = find(workspace, "screens", &selected["id"]) else { continue };
        screen["active"] = selected["active"].clone();
        screen["active_pane"] = selected["active_pane"].clone();
        for chosen in selected["panes"].as_array().into_iter().flatten() {
            let Some(pane) = find(screen, "panes", &chosen["id"]) else { continue };
            pane["active_tab"] = chosen["active_tab"].clone();
            pane["focused_at"] = chosen["focused_at"].clone();
        }
    }
}

/// The structure, the selection and the group runs of a tree: what a close changes.
fn shape(tree: &Value) -> Value {
    let list = |value: &Value, key: &str| value[key].as_array().cloned().unwrap_or_default();
    json!(list(tree, "workspaces").iter().map(|workspace| json!({
        "id": workspace["id"],
        "unread_count": workspace["unread_count"],
        "screen_groups": workspace["screen_groups"],
        "screens": list(workspace, "screens").iter().map(|screen| json!({
            "id": screen["id"],
            "active": screen["active"],
            "active_pane": screen["active_pane"],
            "zoomed_pane": screen["zoomed_pane"],
            "layout": screen["layout"],
            "panes": list(screen, "panes").iter().map(|pane| json!({
                "id": pane["id"],
                "active_tab": pane["active_tab"],
                "focused_at": pane["focused_at"],
                "tab_groups": pane["tab_groups"],
                "tabs": list(pane, "tabs").iter().map(|tab| tab["surface"].clone()).collect::<Vec<_>>(),
            })).collect::<Vec<_>>(),
        })).collect::<Vec<_>>(),
    })).collect::<Vec<_>>())
}

fn workspace_named<'a>(tree: &'a Value, name: &str) -> &'a Value {
    tree["workspaces"]
        .as_array()
        .and_then(|list| list.iter().find(|workspace| workspace["name"] == name))
        .unwrap_or_else(|| panic!("no workspace {name}: {tree}"))
}

fn tabs_of(screen: &Value, pane: &Value) -> Vec<Value> {
    let pane = screen["panes"].as_array().unwrap().iter().find(|item| item["id"] == *pane).unwrap();
    pane["tabs"].as_array().unwrap().iter().map(|tab| tab["surface"].clone()).collect()
}

#[test]
fn a_tab_or_pane_close_reaches_a_delta_client_as_exact_deltas_without_tree_changed() {
    let dir = FaultDir::new("close-deltas");
    let owner = Owner::start(&dir, "close-deltas", &[NO_MAINTENANCE], READY_BOUND);
    let s = dir.socket();

    // The workspace the closes happen in: pane one with three tabs, the last two of them in a tab
    // group, a second pane right of it and a third below pane one, each with one tab.
    let created = data(&s, json!({"cmd": "new-workspace", "name": "target"}));
    let first = created["surface"].clone();
    let tree = data(&s, json!({"cmd": "list-workspaces"}));
    let pane_one = workspace_named(&tree, "target")["screens"][0]["active_pane"].clone();
    for _ in 0..2 {
        data(&s, json!({"cmd": "new-tab", "pane": pane_one, "cols": 80, "rows": 24}));
    }
    data(&s, json!({"cmd": "split", "pane": pane_one, "dir": "right", "cols": 80, "rows": 24}));
    data(&s, json!({"cmd": "split", "pane": pane_one, "dir": "down", "cols": 80, "rows": 24}));
    // A workspace with one tab, whose close closes the workspace.
    let single = data(&s, json!({"cmd": "new-workspace", "name": "single"}))["surface"].clone();
    // Two more workspaces; the last one made is the focused one.
    for name in ["other-1", "other-2"] {
        data(&s, json!({"cmd": "new-workspace", "name": name}));
    }
    let tree = data(&s, json!({"cmd": "list-workspaces"}));
    let target = workspace_named(&tree, "target");
    assert_eq!(target["active"], false, "the closes happen outside the focused workspace");
    let screen = &target["screens"][0];
    let others = screen["panes"].as_array().unwrap().iter().map(|pane| pane["id"].clone());
    let others = others.filter(|pane| *pane != pane_one).collect::<Vec<_>>();
    assert_eq!(others.len(), 2, "{screen}");
    let one_tabs = tabs_of(screen, &pane_one);
    assert_eq!(one_tabs.len(), 3, "{screen}");
    assert_eq!(one_tabs[0], first, "{screen}");
    let lone_tab = tabs_of(screen, &others[0]);
    assert_eq!(lone_tab.len(), 1, "{screen}");
    // Pane one's last two tabs in a group: a close before them moves the group's start, a field of
    // the pane that no close delta carries.
    let surfaces = [one_tabs[1].clone(), one_tabs[2].clone()];
    data(&s, json!({"cmd": "create-tab-group", "surfaces": surfaces, "name": "pair"}));

    let mut app = subscriber(&s, &["tree-selection-deltas-v1"], Some("deltas"));
    // A delta client that does not read `selection-changed` gets `tree-changed` for a moved
    // selection instead.
    let mut plain = subscriber(&s, &[], Some("deltas"));
    let mut coarse = subscriber(&s, &[], None);
    let _ = events_until_marker(&s, "start", &mut [&mut app, &mut plain, &mut coarse]);
    let mut held = data(&s, json!({"cmd": "list-workspaces"}));

    let closes = [
        // A tab before the pane's active one, or the active one itself: the pane's selection moves.
        ("tab", json!({"cmd": "close-surface", "surface": first}), "tab-closed"),
        // The only tab of a pane: the pane collapses out of the split tree.
        ("last-tab", json!({"cmd": "close-surface", "surface": lone_tab[0]}), "pane-closed"),
        // `close-pane`.
        ("pane", json!({"cmd": "close-pane", "pane": others[1]}), "pane-closed"),
        // The only tab of a workspace that is not the focused one: the workspace closes.
        ("workspace", json!({"cmd": "close-surface", "surface": single}), "workspace-closed"),
    ];
    for (label, close, delta) in closes {
        data(&s, close);
        let seen = events_until_marker(&s, label, &mut [&mut app, &mut plain, &mut coarse]);
        let (app_seen, plain_seen, coarse_seen) = (&seen[0], &seen[1], &seen[2]);
        assert_eq!(
            count(app_seen, "tree-changed"),
            0,
            "{label}: a delta client that reads selection-changed got tree-changed: {app_seen:?}"
        );
        assert_eq!(count(app_seen, delta), 1, "{label}: no {delta}: {app_seen:?}");
        if label == "tab" {
            assert!(
                count(app_seen, "selection-changed") > 0,
                "{label}: the pane's selection moved: {app_seen:?}"
            );
            assert!(
                count(app_seen, "workspace-presentation-changed") > 0,
                "{label}: the tab group's start moved: {app_seen:?}"
            );
            assert!(
                count(plain_seen, "tree-changed") > 0,
                "{label}: a delta client without selection deltas must get tree-changed for the \
                 moved selection: {plain_seen:?}"
            );
        }
        assert!(
            count(coarse_seen, "tree-changed") > 0,
            "{label}: a client without deltas must still get tree-changed: {coarse_seen:?}"
        );
        for event in app_seen {
            apply(&mut held, event);
        }
        let fresh = data(&s, json!({"cmd": "list-workspaces"}));
        assert_eq!(
            shape(&held),
            shape(&fresh),
            "{label}: the tree from the deltas differs from list-workspaces; events: {app_seen:?}"
        );
    }

    owner.stop();
}
