//! `list-workspaces-omit-empty-v1`: a connection that declares it reads each row without its
//! empty fields (null, false, [], {}), the rest of the row as it was; one that does not, and
//! every tree delta, reads the whole shape. `list-workspaces-slim-v1`: every workspace, screen,
//! pane and tab, each with only the fields the phone reads.

use super::super::tests::captured_writer;
use super::*;
use crate::SurfaceOptions;
use crate::server::MuxClientRegistryExt as _;

fn session(name: &str) -> Arc<Mux> {
    let mux = Mux::new_for_test(name, SurfaceOptions::default());
    for index in 0..40 {
        mux.new_workspace(Some(format!("Workspace {index}")), Some((80, 24))).unwrap();
    }
    mux
}

/// `request` on a connection that declared `capabilities` (`set-client-info`, as the phone does).
fn run_declared(mux: &Arc<Mux>, capabilities: &[&str], request: Value) -> Value {
    let (writer, _) = captured_writer();
    // The registry holds the connection's writer, as a socket's does: what `set-client-info`
    // records there, its requests read.
    let client = mux.control_clients().register(ClientTransport::Unix, writer.clone());
    let info: Command = serde_json::from_value(json!({
        "cmd": "set-client-info", "name": "phone", "kind": "ios", "capabilities": capabilities,
    }))
    .unwrap();
    handle_command(mux, client, info, &writer).unwrap();
    handle_command(mux, client, serde_json::from_value(request).unwrap(), &writer).unwrap()
}

fn empty(value: &Value) -> bool {
    match value {
        Value::Null => true,
        Value::Bool(flag) => !flag,
        Value::Array(items) => items.is_empty(),
        Value::Object(fields) => fields.is_empty(),
        _ => false,
    }
}

/// Each field of `full`'s object that `slim` lacks was empty, and every field `slim` has is
/// `full`'s; `screens`, `panes` and `tabs` stay, each walked in turn.
fn same_but_empties(full: &Value, slim: &Value, level: usize) -> usize {
    let (full, slim) = (full.as_object().unwrap(), slim.as_object().unwrap());
    let mut left_out = 0;
    for (key, value) in full {
        match slim.get(key) {
            None => {
                assert!(empty(value), "{key} = {value} was left out at level {level}");
                assert!(!matches!(key.as_str(), "screens" | "panes" | "tabs"), "{key} left out");
                left_out += 1;
            }
            Some(kept) if matches!(key.as_str(), "screens" | "panes" | "tabs") => {
                let (full_items, kept_items) =
                    (value.as_array().unwrap(), kept.as_array().unwrap());
                assert_eq!(full_items.len(), kept_items.len());
                for (a, b) in full_items.iter().zip(kept_items) {
                    left_out += same_but_empties(a, b, level + 1);
                }
            }
            Some(kept) => {
                assert_eq!(kept, value, "{key} changed at level {level}");
                assert!(!empty(kept), "{key} = {kept} kept at level {level}");
            }
        }
    }
    assert!(slim.keys().all(|key| full.contains_key(key)));
    left_out
}

#[test]
fn a_connection_that_declared_it_reads_rows_without_their_empty_fields() {
    let mux = session("omit-empty-rows");
    let request = json!({"cmd": "list-workspaces", "known": {}, "limit": 100_000});
    let full = run_declared(&mux, &["conversation-tabs-v1"], request.clone());
    let slim = run_declared(&mux, &[LIST_WORKSPACES_OMIT_EMPTY_CAPABILITY], request);
    let (full_rows, slim_rows) =
        (full["workspaces"].as_array().unwrap(), slim["workspaces"].as_array().unwrap());
    assert!(slim_rows.len() >= full_rows.len(), "a slim page holds at least as many rows");
    let mut left_out = 0;
    for (a, b) in full_rows.iter().zip(slim_rows) {
        left_out += same_but_empties(a, b, 0);
    }
    assert!(left_out > full_rows.len() * 10, "only {left_out} fields left out");
    // The page's own fields are the same: only rows lose their empty fields.
    for key in ["total", "registry_id", "workspace_revision", "pane_revision"] {
        assert_eq!(full[key], slim[key], "{key}");
    }
    let full_bytes: usize = full_rows.iter().map(|row| row.to_string().len()).sum();
    let slim_bytes: usize =
        slim_rows.iter().take(full_rows.len()).map(|row| row.to_string().len()).sum();
    assert!(slim_bytes * 10 < full_bytes * 8, "{slim_bytes} of {full_bytes}");
    // The whole tree (an older phone's read, and a phone's on a daemon that does not page).
    let whole = run_declared(
        &mux,
        &[LIST_WORKSPACES_OMIT_EMPTY_CAPABILITY],
        json!({"cmd": "list-workspaces"}),
    );
    let whole_full = run_declared(&mux, &[], json!({"cmd": "list-workspaces"}));
    for (a, b) in whole_full["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .zip(whole["workspaces"].as_array().unwrap())
    {
        same_but_empties(a, b, 0);
    }
    mux.shutdown();
}

#[test]
fn empty_strings_nested_values_and_the_tree_arrays_stay() {
    let mut row = json!({
        "id": 1, "name": "", "title": null, "pinned": false, "active": true, "screen_groups": [],
        "screens": [{"id": 2, "name": null, "layout": {"pane": 3, "type": "leaf", "extra": null},
            "panes": [{"id": 3, "tab_groups": [], "tabs": [], "dead": false}]},
            {"id": 4, "panes": []}],
    });
    tree_json::omit_empty_fields(&mut row);
    assert_eq!(
        row,
        json!({
            "id": 1, "name": "", "active": true,
            "screens": [{"id": 2, "layout": {"pane": 3, "type": "leaf", "extra": null},
                "panes": [{"id": 3, "tabs": []}]},
                {"id": 4, "panes": []}],
        })
    );
}

/// The fields of `full` a slim row keeps at each level, as `full` has them.
fn kept(full: &Value, fields: &[&str]) -> serde_json::Map<String, Value> {
    full.as_object()
        .unwrap()
        .iter()
        .filter(|(key, value)| {
            fields.contains(&key.as_str())
                && (!empty(value) || matches!(key.as_str(), "screens" | "panes" | "tabs"))
        })
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect()
}

#[test]
fn a_slim_row_keeps_every_tab_and_only_the_fields_the_phone_reads() {
    let mux = session("slim-rows");
    // A second tab in every workspace: each row's pane holds more than one tab.
    let panes = mux.with_state(|state| {
        state.workspaces.iter().map(|ws| ws.screens[0].root.pane_ids_vec()[0]).collect::<Vec<_>>()
    });
    for pane in panes {
        mux.new_tab_as(&crate::Actor::Daemon, Some(pane), None, Some((80, 24))).unwrap();
    }
    let request = json!({"cmd": "list-workspaces", "known": {}, "limit": 100_000});
    let full = run_declared(&mux, &[], request.clone());
    let slim = run_declared(
        &mux,
        &[LIST_WORKSPACES_OMIT_EMPTY_CAPABILITY, LIST_WORKSPACES_SLIM_CAPABILITY],
        request,
    );
    let (full_rows, slim_rows) =
        (full["workspaces"].as_array().unwrap(), slim["workspaces"].as_array().unwrap());
    assert!(slim_rows.len() >= full_rows.len());
    let (workspace, screen, pane, tab) = (
        &[
            "id",
            "key",
            "resource_id",
            "name",
            "title",
            "color",
            "icon",
            "group",
            "pinned",
            "unread_count",
            "marked_unread",
            "kind",
            "screens",
        ][..],
        &["id", "name", "active", "active_pane", "zoomed_pane", "layout", "columns", "panes"][..],
        &["id", "resource_id", "name", "dead", "active_tab", "focused_at", "tab_groups", "tabs"][..],
        &[
            "surface",
            "kind",
            "short_id",
            "name",
            "title",
            "dead",
            "relaunch",
            "pinned",
            "group",
            "cwd",
            "git_branch",
            "url",
            "conversation",
            "notification",
            "tab_resource_id",
            "content_resource_id",
            "terminal_id",
            "terminal_incarnation",
            "terminal_resource_id",
        ][..],
    );
    let mut tabs = 0;
    for (a, b) in full_rows.iter().zip(slim_rows) {
        let mut expected = kept(a, workspace);
        let screens = a["screens"]
            .as_array()
            .unwrap()
            .iter()
            .map(|s| {
                let mut s_kept = kept(s, screen);
                let panes = s["panes"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|p| {
                        let mut p_kept = kept(p, pane);
                        let all = p["tabs"].as_array().unwrap();
                        tabs += all.len();
                        p_kept.insert(
                            "tabs".into(),
                            Value::Array(all.iter().map(|t| Value::Object(kept(t, tab))).collect()),
                        );
                        Value::Object(p_kept)
                    })
                    .collect();
                s_kept.insert("panes".into(), Value::Array(panes));
                Value::Object(s_kept)
            })
            .collect();
        expected.insert("screens".into(), Value::Array(screens));
        assert_eq!(b, &Value::Object(expected));
    }
    assert_eq!(tabs, full_rows.len() * 2, "every tab of every row");
    let full_bytes: usize = full_rows.iter().map(|row| row.to_string().len()).sum();
    let slim_bytes: usize =
        slim_rows.iter().take(full_rows.len()).map(|row| row.to_string().len()).sum();
    assert!(slim_bytes * 2 < full_bytes, "{slim_bytes} of {full_bytes}");
    mux.shutdown();
}
