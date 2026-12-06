//! Behavioral tests of the state resources (state-ownership.md steps A and
//! B), driven through `cmux.protocol/2` requests.

use std::path::PathBuf;

use serde_json::json;

use crate::mux::ProviderWorkspaceState;
use crate::mux::*;
use crate::resource_router::handle_resource_message;
use crate::state::prelude::*;
use crate::surface::SurfaceOptions;
use crate::workspace_registry::WorkspacePresentationUpdate;
use crate::workspace_registry::WorkspaceRegistry;

pub(super) struct Session {
    pub(super) root: PathBuf,
    pub(super) name: &'static str,
}

impl Session {
    pub(super) fn new(name: &'static str) -> Self {
        let root = std::env::temp_dir()
            .join(format!("cmux-state-{name}-{}", WorkspacePublicId::random().unwrap()));
        Self { root, name }
    }

    pub(super) fn open(&self) -> Arc<Mux> {
        let registry = WorkspaceRegistry::open(&self.root, self.name).unwrap();
        Mux::from_workspace_registry(
            self.name.into(),
            SurfaceOptions::default(),
            registry,
            ProviderWorkspaceState::default(),
            true,
        )
        .unwrap()
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

pub(super) fn send(
    mux: &Arc<Mux>,
    operation: &str,
    params: Value,
    key: Option<&str>,
) -> Result<Value, ResourceError> {
    let mut params = params;
    params["machine"] = json!("current");
    params["session"] = json!("current");
    let mut envelope = json!({
        "protocol": "cmux.protocol/2",
        "type": "request",
        "id": format!("{operation}-test"),
        "operation": operation,
        "params": params,
    });
    if let Some(key) = key {
        envelope["idempotency_key"] = json!(key);
    }
    let response = handle_resource_message(mux, &serde_json::to_string(&envelope).unwrap())?;
    if response["ok"] == true {
        Ok(response["result"].clone())
    } else {
        Err(serde_json::from_value(response["error"].clone()).unwrap())
    }
}

/// A committed mutation's value.
pub(super) fn mutate(mux: &Arc<Mux>, operation: &str, params: Value, key: &str) -> Value {
    let result = send(mux, operation, params, Some(key))
        .unwrap_or_else(|error| panic!("{operation} failed: {error:?}"));
    assert_eq!(result["replayed"], false, "{operation} unexpectedly replayed");
    result["value"].clone()
}

pub(super) fn read(mux: &Arc<Mux>, operation: &str, params: Value) -> Value {
    send(mux, operation, params, None)
        .unwrap_or_else(|error| panic!("{operation} failed: {error:?}"))
}

pub(super) fn error_code(result: Result<Value, ResourceError>) -> String {
    result.expect_err("request unexpectedly succeeded").code
}

/// The changes after `revision` as a connection without `placement-shift-v1`
/// reads them: each batch's placement shift restated from the current state
/// (server/session_event_stream.rs `delta_item`).
pub(super) fn changes_after(mux: &Mux, revision: u64) -> Vec<Value> {
    mux.resource_events_after(revision)
        .unwrap()
        .batches
        .into_iter()
        .flat_map(|batch| {
            let mut changes = batch.changes.as_array().cloned().unwrap_or_default();
            if let Some(shift) = batch
                .placement_shift
                .as_ref()
                .and_then(super::placement_shift::PlacementShift::from_value)
            {
                let all = mux.read_registry_state(super::placement_shift::all_changes).unwrap();
                changes.extend(super::placement_shift::restatement(&all, shift));
            }
            changes
        })
        .collect()
}

/// `workspace.placement.list` as `session/key -> (index, group_id)`.
pub(super) fn placements_by_id(mux: &Arc<Mux>) -> std::collections::BTreeMap<String, (u64, Value)> {
    let list = read(mux, "workspace.placement.list", json!({}));
    list.as_array()
        .unwrap()
        .iter()
        .map(|row| {
            let id = format!(
                "{}/{}",
                row["workspace"]["session_id"].as_str().unwrap(),
                row["workspace"]["workspace_ref"].as_str().unwrap()
            );
            (id, (row["index"].as_u64().unwrap(), row["group_id"].clone()))
        })
        .collect()
}

/// The placements a client that rebuilds from `session.events` holds:
/// `start` with every `workspace_placement` change after `revision` applied.
pub(super) fn replayed_placements(
    mux: &Mux,
    mut start: std::collections::BTreeMap<String, (u64, Value)>,
    revision: u64,
) -> std::collections::BTreeMap<String, (u64, Value)> {
    for change in changes_after(mux, revision) {
        if change["resource"] != "workspace_placement" {
            continue;
        }
        let id = change["id"].as_str().unwrap().to_string();
        if change["kind"] == "state_delete" {
            start.remove(&id);
        } else {
            let value = &change["value"];
            start.insert(id, (value["index"].as_u64().unwrap(), value["group_id"].clone()));
        }
    }
    start
}

pub(super) fn revision(mux: &Mux) -> u64 {
    mux.with_state(|state| state.resource_revision)
}

pub(super) fn snapshot(mux: &Mux) -> Value {
    crate::resource_api::public_session_snapshot(mux).unwrap()
}

pub(super) fn empty_workspace(mux: &Arc<Mux>, name: &str) -> String {
    let created = mutate(
        mux,
        "workspace.create",
        json!({"name": name, "initial_content": "empty"}),
        &format!("create-{name}"),
    );
    created["workspace_id"].as_str().unwrap().to_string()
}

pub(super) fn tab_id(mux: &Mux, surface: SurfaceId) -> String {
    mux.with_state(|state| state.resource_indexes.tab_ids[&surface].to_string())
}

pub(super) fn pane_id(mux: &Mux, surface: SurfaceId) -> String {
    mux.with_state(|state| {
        let pane = state.pane_of(surface).unwrap();
        state.resource_indexes.pane_ids[&pane].to_string()
    })
}

pub(super) fn pane_tab_ids(mux: &Mux, surface: SurfaceId) -> Vec<String> {
    mux.with_state(|state| {
        let pane = state.pane_of(surface).unwrap();
        state.panes[&pane]
            .tabs
            .iter()
            .map(|tab| state.resource_indexes.tab_ids[tab].to_string())
            .collect()
    })
}

/// One workspace with one pane holding `count` terminal tabs.
pub(super) fn terminal_tabs(mux: &Arc<Mux>, count: usize) -> Vec<SurfaceId> {
    let first = mux.new_workspace(None, None).unwrap().id;
    let pane = mux.with_state(|state| state.pane_of(first)).unwrap();
    let mut tabs = vec![first];
    for _ in 1..count {
        tabs.push(mux.new_tab(Some(pane), None, None).unwrap().id);
    }
    tabs
}

#[test]
fn workspace_update_carries_identity_through_snapshot_events_and_replay() {
    let mux = Mux::new_for_test("state-identity", SurfaceOptions::default());
    let workspace = empty_workspace(&mux, "api");
    let before = revision(&mux);
    let params = json!({"workspace": workspace, "title": "API server", "color": "#336699", "icon": "server.rack"});
    let updated = mutate(&mux, "workspace.update", params.clone(), "identity-1");
    assert_eq!(updated["id"], workspace);
    assert_eq!(updated["extra"]["title"], "API server");
    assert_eq!(updated["extra"]["color"], "#336699");
    assert_eq!(updated["extra"]["icon"], "server.rack");

    let replay = send(&mux, "workspace.update", params, Some("identity-1")).unwrap();
    assert_eq!(replay["replayed"], true);
    assert_eq!(replay["value"], updated);
    let conflict = send(
        &mux,
        "workspace.update",
        json!({"workspace": workspace, "title": "Other"}),
        Some("identity-1"),
    );
    assert_eq!(error_code(conflict), "idempotency.conflict");

    let snapshot = snapshot(&mux);
    let listed = snapshot["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .find(|value| value["id"] == workspace)
        .unwrap();
    assert_eq!(listed["extra"]["title"], "API server");
    let events = changes_after(&mux, before);
    assert!(events.iter().any(|change| change["resource"] == "workspace"
        && change["value"]["extra"]["icon"] == "server.rack"));

    // A later rename restates the workspace without losing its identity.
    let renamed = mutate(
        &mux,
        "workspace.rename",
        json!({"workspace": workspace, "name": "api-2"}),
        "rename-1",
    );
    assert_eq!(renamed["extra"]["title"], "API server");
    let cleared = mutate(
        &mux,
        "workspace.update",
        json!({"workspace": workspace, "title": null}),
        "identity-2",
    );
    assert!(cleared["extra"].get("title").is_none());
    assert_eq!(cleared["extra"]["color"], "#336699");
    assert_eq!(
        error_code(send(
            &mux,
            "workspace.update",
            json!({"workspace": workspace}),
            Some("identity-3")
        )),
        "validation.invalid"
    );
    assert_eq!(
        error_code(send(
            &mux,
            "workspace.update",
            json!({"workspace": workspace, "color": "not a color!"}),
            Some("identity-4")
        )),
        "validation.invalid"
    );
}

#[test]
fn workspace_pin_is_read_back_by_workspace_list_and_its_filter() {
    let mux = Mux::new_for_test("workspace-list-pin", SurfaceOptions::default());
    let workspace = empty_workspace(&mux, "pin me");
    let group = mutate(&mux, "workspace_group.create", json!({"name": "Work"}), "pin-group");
    let group_id = group["id"].as_str().unwrap().to_string();
    mutate(
        &mux,
        "workspace.place",
        json!({"workspace": workspace, "group": group_id, "index": 0}),
        "pin-place",
    );

    let pinned = mutate(
        &mux,
        "workspace.update",
        json!({"workspace": workspace, "pinned": true}),
        "pin-workspace",
    );
    assert_eq!(pinned["extra"]["pinned"], true);

    let listed = read(&mux, "workspace.list", json!({}));
    let row = listed.as_array().unwrap().iter().find(|value| value["id"] == workspace).unwrap();
    assert_eq!(row["pinned"], true, "workspace list must expose the pin: {row}");
    assert_eq!(row["group_id"], group_id);
    assert_eq!(row["group_name"], "Work");
    assert!(row.get("sidebar_position").is_some());
    assert!(row.get("group_id").is_some());
    assert!(row.get("group_name").is_some());

    let filtered = read(&mux, "workspace.list", json!({"pinned": true}));
    let filtered_ids = filtered["items"]
        .as_array()
        .or_else(|| filtered.as_array())
        .unwrap()
        .iter()
        .filter_map(|value| value["id"].as_str())
        .collect::<Vec<_>>();
    assert_eq!(filtered_ids, vec![workspace.as_str()]);
    let unfiltered = read(&mux, "workspace.list", json!({"pinned": false}));
    assert!(unfiltered.as_array().unwrap().iter().all(|value| value["pinned"] != true));

    let replay = send(
        &mux,
        "workspace.update",
        json!({"workspace": workspace, "pinned": true}),
        Some("pin-workspace"),
    )
    .unwrap();
    assert_eq!(replay["replayed"], true);
    assert_eq!(replay["value"], pinned);
    let conflict = send(
        &mux,
        "workspace.update",
        json!({"workspace": workspace, "pinned": false}),
        Some("pin-workspace"),
    )
    .unwrap_err();
    assert_eq!(error_code(conflict), "idempotency.conflict");
}

/// workspace-description-v1 and workspace-status-v1: Edit Workspace
/// Description and the task status (Mark as Done, Set Workspace Status) write
/// through `workspace.update`; every client reads them from the workspace's
/// `extra`, a rename keeps them, and null clears each one alone.
#[test]
fn workspace_update_sets_and_clears_description_and_task_status() {
    let mux = Mux::new_for_test("state-workspace-notes", SurfaceOptions::default());
    let workspace = empty_workspace(&mux, "notes");
    let before = revision(&mux);
    let params = json!({
        "workspace": workspace,
        "description": "Ship the release\n- changelog",
        "task_status": "needs-attention",
    });
    let updated = mutate(&mux, "workspace.update", params, "notes-1");
    assert_eq!(updated["extra"]["description"], "Ship the release\n- changelog");
    assert_eq!(updated["extra"]["task_status"], "needs-attention");
    let listed = snapshot(&mux)["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .find(|value| value["id"] == workspace)
        .cloned()
        .unwrap();
    assert_eq!(listed["extra"]["task_status"], "needs-attention");
    assert!(changes_after(&mux, before).iter().any(|change| change["resource"] == "workspace"
        && change["value"]["extra"]["description"] == "Ship the release\n- changelog"));

    let renamed = mutate(
        &mux,
        "workspace.rename",
        json!({"workspace": workspace, "name": "notes-2"}),
        "notes-rename",
    );
    assert_eq!(renamed["extra"]["task_status"], "needs-attention", "a rename keeps the status");
    let done = mutate(
        &mux,
        "workspace.update",
        json!({"workspace": workspace, "task_status": "done"}),
        "notes-2",
    );
    assert_eq!(done["extra"]["task_status"], "done");
    assert_eq!(done["extra"]["description"], "Ship the release\n- changelog");
    let cleared = mutate(
        &mux,
        "workspace.update",
        json!({"workspace": workspace, "description": null}),
        "notes-3",
    );
    assert!(cleared["extra"].get("description").is_none());
    assert_eq!(
        cleared["extra"]["task_status"], "done",
        "clearing the description keeps the status"
    );
    let automatic = mutate(
        &mux,
        "workspace.update",
        json!({"workspace": workspace, "task_status": null}),
        "notes-4",
    );
    assert!(automatic["extra"].get("task_status").is_none());
    for (key, bad) in [
        ("notes-5", json!({"workspace": workspace, "task_status": "inProgress"})),
        ("notes-6", json!({"workspace": workspace, "description": "  "})),
    ] {
        assert_eq!(
            error_code(send(&mux, "workspace.update", bad, Some(key))),
            "validation.invalid"
        );
    }
}

#[test]
fn tab_pin_moves_the_tab_first_and_unpin_returns_it_behind_the_pinned_run() {
    let mux = Mux::new_for_test("state-pins", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 3);
    let third = tab_id(&mux, tabs[2]);
    let before = revision(&mux);
    let pinned = mutate(&mux, "tab.pin", json!({"tab": third}), "pin-1");
    assert_eq!(pinned["id"], third);
    assert_eq!(pinned["index"], 0);
    assert_eq!(pinned["extra"]["pinned"], true);
    assert_eq!(pane_tab_ids(&mux, tabs[0])[0], third);
    assert!(
        changes_after(&mux, before)
            .iter()
            .any(|change| change["id"] == third && change["value"]["extra"]["pinned"] == true)
    );
    assert_eq!(
        send(&mux, "tab.pin", json!({"tab": third}), Some("pin-1")).unwrap()["replayed"],
        true
    );

    let second = tab_id(&mux, tabs[1]);
    let pinned = mutate(&mux, "tab.pin", json!({"tab": second}), "pin-2");
    assert_eq!(pinned["index"], 1);
    let unpinned = mutate(&mux, "tab.unpin", json!({"tab": third}), "unpin-1");
    assert_eq!(unpinned["index"], 1);
    assert!(unpinned["extra"].get("pinned").is_none());
    assert_eq!(pane_tab_ids(&mux, tabs[0]), vec![second.clone(), third, tab_id(&mux, tabs[0])]);
    let snapshot = snapshot(&mux);
    let listed =
        snapshot["tabs"].as_array().unwrap().iter().find(|tab| tab["id"] == second).unwrap();
    assert_eq!(listed["extra"]["pinned"], true);
}

#[test]
fn tab_update_stores_zoom_and_rejects_history_on_a_terminal_tab() {
    let mux = Mux::new_for_test("state-tab-update", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 1);
    let tab = tab_id(&mux, tabs[0]);
    let zoomed = mutate(&mux, "tab.update", json!({"tab": tab, "zoom": 1.5}), "zoom-1");
    assert_eq!(zoomed["extra"]["zoom"], 1.5);
    let cleared = mutate(&mux, "tab.update", json!({"tab": tab, "zoom": null}), "zoom-2");
    assert!(cleared["extra"].get("zoom").is_none());
    assert_eq!(
        error_code(send(&mux, "tab.update", json!({"tab": tab, "zoom": 9.0}), Some("zoom-3"))),
        "validation.invalid"
    );
    assert_eq!(
        error_code(send(
            &mux,
            "tab.update",
            json!({"tab": tab, "back": ["https://example.com"]}),
            Some("zoom-4")
        )),
        "validation.invalid"
    );
}

/// tab-mark-unread-v1: Mark Tab Unread sets a manual mark on any tab, with
/// no notification; every client sees it as `extra.marked_unread`, and
/// `false` clears it without touching the tab's other state.
#[test]
fn tab_update_marks_a_tab_unread_and_clears_it() {
    let mux = Mux::new_for_test("state-tab-mark-unread", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 1);
    let tab = tab_id(&mux, tabs[0]);
    let before = revision(&mux);
    let marked = mutate(&mux, "tab.update", json!({"tab": tab, "marked_unread": true}), "unread-1");
    assert_eq!(marked["extra"]["marked_unread"], true);
    assert!(
        changes_after(&mux, before)
            .iter()
            .any(|change| change["id"] == tab && change["value"]["extra"]["marked_unread"] == true)
    );
    let listed = snapshot(&mux)["tabs"]
        .as_array()
        .unwrap()
        .iter()
        .find(|listed| listed["id"] == tab)
        .cloned()
        .unwrap();
    assert_eq!(listed["extra"]["marked_unread"], true);
    let zoomed = mutate(&mux, "tab.update", json!({"tab": tab, "zoom": 1.5}), "unread-2");
    assert_eq!(zoomed["extra"]["marked_unread"], true, "another field keeps the mark");
    let cleared =
        mutate(&mux, "tab.update", json!({"tab": tab, "marked_unread": false}), "unread-3");
    assert!(cleared["extra"].get("marked_unread").is_none());
    assert_eq!(cleared["extra"]["zoom"], 1.5, "clearing the mark keeps the zoom");
    assert_eq!(
        error_code(send(
            &mux,
            "tab.update",
            json!({"tab": tab, "marked_unread": "yes"}),
            Some("unread-4")
        )),
        "validation.invalid"
    );
}

/// ICON-PICKER-ALL-EMOJI-AND-SF-SYMBOLS: a tab carries a user icon (one
/// emoji or an SF Symbol name, the shared icon wire string) on its record,
/// listed in the snapshot so every client shows it; null clears it.
#[test]
fn tab_update_sets_and_clears_a_user_icon() {
    let mux = Mux::new_for_test("state-tab-icon", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 1);
    let tab = tab_id(&mux, tabs[0]);
    let before = revision(&mux);
    let set = mutate(&mux, "tab.update", json!({"tab": tab, "icon": "🚀"}), "icon-1");
    assert_eq!(set["extra"]["icon"], "🚀");
    assert!(
        changes_after(&mux, before)
            .iter()
            .any(|change| change["id"] == tab && change["value"]["extra"]["icon"] == "🚀")
    );
    let symbol = mutate(
        &mux,
        "tab.update",
        json!({"tab": tab, "icon": "hammer.fill", "zoom": 1.25}),
        "icon-2",
    );
    assert_eq!(symbol["extra"]["icon"], "hammer.fill");
    assert_eq!(symbol["extra"]["zoom"], 1.25);
    let listed = snapshot(&mux)["tabs"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["id"] == tab)
        .unwrap()
        .clone();
    assert_eq!(listed["extra"]["icon"], "hammer.fill");
    // Clearing the zoom keeps the icon; clearing the icon removes it.
    let zoom_cleared = mutate(&mux, "tab.update", json!({"tab": tab, "zoom": null}), "icon-3");
    assert_eq!(zoom_cleared["extra"]["icon"], "hammer.fill");
    let cleared = mutate(&mux, "tab.update", json!({"tab": tab, "icon": null}), "icon-4");
    assert!(cleared["extra"].get("icon").is_none());
    for (index, bad) in ["two words", "🚀🚀", "Hammer", ""].into_iter().enumerate() {
        let key = format!("icon-bad-{index}");
        assert_eq!(
            error_code(send(&mux, "tab.update", json!({"tab": tab, "icon": bad}), Some(&key))),
            "validation.invalid",
            "{bad:?} must be refused"
        );
    }
}

/// cx-qno.2.2: a tab icon may name a stored image or SVG asset
/// (`icon-assets-v1`), as workspace and screen icons do. An asset this
/// daemon never stored is refused, and the blob sweep keeps one a tab names.
#[test]
fn tab_update_takes_a_stored_asset_icon_and_keeps_it_from_the_sweep() {
    use crate::workspace_registry::personal_store::blobs::{prepare_blob, sweep_blobs};
    let mux = Mux::new_for_test("state-tab-asset-icon", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 1);
    let tab = tab_id(&mux, tabs[0]);
    let svg = br#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><path d="M0 0h16v16H0z"/></svg>"#;
    let stored = mux
        .with_icon_registry(|registry| registry.put_blob(prepare_blob("image/svg+xml", svg)?))
        .unwrap();
    let icon = stored.icon();

    let set = mutate(&mux, "tab.update", json!({"tab": tab, "icon": icon}), "asset-1");
    assert_eq!(set["extra"]["icon"], json!(icon));
    let missing = format!("svg:sha256-{}", "0".repeat(64));
    assert_eq!(
        error_code(send(&mux, "tab.update", json!({"tab": tab, "icon": missing}), Some("asset-2"))),
        "validation.invalid"
    );

    // Long after the put, only a reference keeps the blob.
    let later = u64::MAX / 2;
    mux.with_icon_registry(|registry| sweep_blobs(&registry.connection.get(), later)).unwrap();
    mux.with_icon_registry(|registry| registry.get_blob(&icon)).unwrap();
}

#[test]
fn tab_groups_create_edit_move_ungroup_and_close_through_public_ids() {
    let mux = Mux::new_for_test("state-tab-groups", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 4);
    let ids = tabs.iter().map(|tab| tab_id(&mux, *tab)).collect::<Vec<_>>();
    let before = revision(&mux);
    let group = mutate(
        &mux,
        "tab_group.create",
        json!({"tabs": [ids[3], ids[1]], "name": "Build", "color": "blue"}),
        "group-create",
    );
    let group_id = group["id"].as_str().unwrap().to_string();
    assert!(group_id.starts_with("tgrp_"));
    assert_eq!(group["tab_ids"], json!([ids[1], ids[3]]));
    assert_eq!(group["pane_id"], pane_id(&mux, tabs[0]));
    assert_eq!(
        pane_tab_ids(&mux, tabs[0]),
        vec![ids[0].clone(), ids[1].clone(), ids[3].clone(), ids[2].clone()]
    );
    let events = changes_after(&mux, before);
    assert!(events.iter().any(|change| change["kind"] == "state_upsert"
        && change["resource"] == "tab_group"
        && change["id"] == group_id));
    assert!(events.iter().any(|change| change["resource"] == "tab"
        && change["id"] == ids[3]
        && change["value"]["extra"]["tab_group_id"] == group_id));

    let updated = mutate(
        &mux,
        "tab_group.update",
        json!({"tab_group": group_id, "name": "CI", "collapsed": true}),
        "group-update",
    );
    assert_eq!(
        (updated["name"].as_str(), updated["collapsed"].as_bool()),
        (Some("CI"), Some(true))
    );
    let added = mutate(
        &mux,
        "tab_group.add_tabs",
        json!({"tab_group": group_id, "tabs": [ids[0]]}),
        "group-add",
    );
    assert_eq!(added["tab_ids"], json!([ids[1], ids[3], ids[0]]));
    let moved =
        mutate(&mux, "tab_group.move", json!({"tab_group": group_id, "index": 1}), "group-move");
    assert_eq!(moved["tab_ids"], json!([ids[1], ids[3], ids[0]]));
    assert_eq!(pane_tab_ids(&mux, tabs[0])[0], ids[2]);
    let removed = mutate(&mux, "tab_group.remove_tabs", json!({"tabs": [ids[0]]}), "group-remove");
    assert_eq!(removed[0]["tab_ids"], json!([ids[1], ids[3]]));

    let listed = read(&mux, "tab_group.list", json!({}));
    assert_eq!(listed.as_array().unwrap().len(), 1);
    assert_eq!(read(&mux, "tab_group.get", json!({"tab_group": group_id}))["name"], "CI");
    let snapshot = snapshot(&mux);
    assert_eq!(snapshot["extra"]["state"]["tab_groups"][0]["id"], group_id);

    let ungrouped =
        mutate(&mux, "tab_group.ungroup", json!({"tab_group": group_id}), "group-ungroup");
    assert_eq!(ungrouped["tab_ids"], json!([ids[1], ids[3]]));
    assert_eq!(
        error_code(send(&mux, "tab_group.get", json!({"tab_group": group_id}), None)),
        "resource.not_found"
    );

    let second = mutate(&mux, "tab_group.create", json!({"tabs": [ids[2]]}), "group-create-2");
    let second_id = second["id"].as_str().unwrap().to_string();
    // No color named: no color (not grey, not a palette pick).
    assert_eq!(second["color"], "none");
    let closed = mutate(&mux, "tab_group.close", json!({"tab_group": second_id}), "group-close");
    assert_eq!(closed["tab_ids"], json!([ids[2]]));
    assert!(mux.with_state(|state| {
        !state.resource_indexes.tab_ids.values().any(|id| id.as_str() == ids[2])
    }));
    let replay =
        send(&mux, "tab_group.close", json!({"tab_group": second_id}), Some("group-close"))
            .unwrap();
    assert_eq!(replay["replayed"], true);
    assert_eq!(replay["value"], closed);
}

#[test]
fn tab_group_color_is_absent_until_explicitly_chosen() {
    let mux = Mux::new_for_test("state-group-no-color", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 2);
    let ids = tabs.iter().map(|tab| tab_id(&mux, *tab)).collect::<Vec<_>>();
    let group = mutate(&mux, "tab_group.create", json!({"tabs": ids}), "no-color-create");
    assert_eq!(group["name"], "");
    assert_eq!(group["color"], "none");
    let group_id = group["id"].as_str().unwrap();
    for color in ["grey", "orange", "#336699", "none"] {
        let updated = mutate(
            &mux,
            "tab_group.update",
            json!({"tab_group": group_id, "color": color}),
            &format!("choose-{color}"),
        );
        assert_eq!(updated["color"], color);
    }
}

#[test]
fn pinned_tabs_cannot_be_grouped() {
    let mux = Mux::new_for_test("state-pinned-groups", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 2);
    let first = tab_id(&mux, tabs[0]);
    mutate(&mux, "tab.pin", json!({"tab": first}), "pin");
    assert_eq!(
        error_code(send(&mux, "tab_group.create", json!({"tabs": [first]}), Some("group"))),
        "validation.invalid"
    );
}

#[test]
fn personal_groups_placements_and_rooms_commit_personal_state_with_replay() {
    let mux = Mux::new_for_test("state-personal", SurfaceOptions::default());
    let a = empty_workspace(&mux, "a");
    let b = empty_workspace(&mux, "b");
    let personal_before = mux.personal_snapshot().unwrap().personal_revision;
    let before = revision(&mux);

    let work =
        mutate(&mux, "workspace_group.create", json!({"name": "Work", "color": "#225588"}), "wg-1");
    let work_id = work["id"].as_str().unwrap().to_string();
    assert_eq!(work["room_id"], "default");
    assert!(mux.personal_snapshot().unwrap().personal_revision > personal_before);
    assert_eq!(
        send(
            &mux,
            "workspace_group.create",
            json!({"name": "Work", "color": "#225588"}),
            Some("wg-1")
        )
        .unwrap()["replayed"],
        true
    );
    assert_eq!(
        mux.personal_snapshot().unwrap().groups.iter().filter(|group| group.name == "Work").count(),
        1
    );

    let play = mutate(&mux, "workspace_group.create", json!({"name": "Play", "index": 0}), "wg-2");
    assert_eq!(play["index"], 0);
    let moved = mutate(
        &mux,
        "workspace_group.move",
        json!({"workspace_group": work_id, "index": 0}),
        "wg-3",
    );
    assert_eq!(moved["index"], 0);
    let updated = mutate(
        &mux,
        "workspace_group.update",
        json!({"workspace_group": work_id, "collapsed": true, "color": null}),
        "wg-4",
    );
    assert_eq!((updated["collapsed"].as_bool(), updated["color"].is_null()), (Some(true), true));

    let placed = mutate(
        &mux,
        "workspace.place",
        json!({"workspace": b, "group": work_id, "index": 0}),
        "place-1",
    );
    assert_eq!(placed["workspace"]["workspace_id"], b);
    assert_eq!(placed["group_id"], work_id);
    assert_eq!(placed["index"], 0);
    let placements = read(&mux, "workspace.placement.list", json!({}));
    assert!(placements.as_array().unwrap().iter().any(|row| row["workspace"]["workspace_id"] == a));
    assert_eq!(
        error_code(send(
            &mux,
            "workspace.place",
            json!({"workspace": a, "group": "grp_missing"}),
            Some("place-2")
        )),
        "resource.not_found"
    );

    let room =
        mutate(&mux, "room.create", json!({"name": "Side project", "icon": "star"}), "room-1");
    let room_id = room["id"].as_str().unwrap().to_string();
    assert!(room_id.starts_with("prof_"));
    let pinned = mutate(&mux, "room.pin", json!({"room": room_id, "workspace": a}), "room-2");
    assert_eq!(pinned["pins"][0]["workspace_id"], a);
    let followed =
        mutate(&mux, "room.follow", json!({"room": room_id, "sessions": ["build-box"]}), "room-3");
    assert_eq!(followed["follows"], json!(["build-box"]));
    let renamed = mutate(
        &mux,
        "room.update",
        json!({"room": room_id, "name": "Side", "icon": null}),
        "room-4",
    );
    assert_eq!((renamed["name"].as_str(), renamed["icon"].is_null()), (Some("Side"), true));
    let moved_room = mutate(&mux, "room.move", json!({"room": room_id, "index": 0}), "room-5");
    assert_eq!(moved_room["index"], 0);
    let unpinned = mutate(&mux, "room.unpin", json!({"workspace": a}), "room-6");
    assert!(unpinned["room_id"].is_null());
    assert_eq!(
        error_code(send(&mux, "room.delete", json!({"room": "default"}), Some("room-7"))),
        "operation.failed"
    );
    let deleted = mutate(&mux, "room.delete", json!({"room": room_id}), "room-8");
    assert_eq!(deleted["id"], room_id);
    assert_eq!(read(&mux, "room.list", json!({})).as_array().unwrap().len(), 1);

    let removed =
        mutate(&mux, "workspace_group.delete", json!({"workspace_group": work_id}), "wg-5");
    assert_eq!(removed["ungrouped"][0]["workspace_id"], b);
    let groups = read(&mux, "workspace_group.list", json!({}));
    assert_eq!(groups.as_array().unwrap().len(), 1);
    assert_eq!(
        error_code(send(
            &mux,
            "workspace_group.delete",
            json!({"workspace_group": work_id}),
            Some("wg-6")
        )),
        "resource.not_found"
    );

    let events = changes_after(&mux, before);
    for resource in ["workspace_group", "workspace_placement", "room"] {
        assert!(
            events
                .iter()
                .any(|change| change["kind"] == "state_upsert" && change["resource"] == resource),
            "no {resource} change on session.events"
        );
    }
    assert!(
        events
            .iter()
            .any(|change| change["kind"] == "state_delete" && change["resource"] == "room")
    );
}

#[test]
fn saved_tab_groups_are_personal_and_reopen_after_their_live_group_closes() {
    let mux = Mux::new_for_test("state-saved-groups", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 2);
    let ids = tabs.iter().map(|tab| tab_id(&mux, *tab)).collect::<Vec<_>>();
    let group = mutate(
        &mux,
        "tab_group.create",
        json!({"tabs": [ids[1]], "name": "Docs", "color": "green"}),
        "g",
    );
    let group_id = group["id"].as_str().unwrap().to_string();
    let saved = mutate(&mux, "saved_tab_group.save", json!({"tab_group": group_id}), "save");
    let saved_id = saved["id"].as_str().unwrap().to_string();
    assert!(saved_id.starts_with("saved_"));
    assert_eq!(saved["room_id"], "default");
    assert_eq!(saved["members"][0]["kind"], "terminal");
    assert_eq!(
        read(&mux, "tab_group.get", json!({"tab_group": group_id}))["saved_tab_group_id"],
        saved_id
    );
    assert_eq!(
        read(&mux, "saved_tab_group.list", json!({"room": "default"})).as_array().unwrap().len(),
        1
    );
    assert!(
        read(&mux, "saved_tab_group.list", json!({"room": "prof_none"}))
            .as_array()
            .unwrap()
            .is_empty()
    );

    mutate(&mux, "tab_group.close", json!({"tab_group": group_id}), "close");
    let reopened = mutate(
        &mux,
        "saved_tab_group.reopen",
        json!({"saved_tab_group": saved_id, "pane_id": pane_id(&mux, tabs[0])}),
        "reopen",
    );
    assert_eq!(reopened["saved_tab_group_id"], saved_id);
    assert_eq!(reopened["tab_group"]["name"], "Docs");
    assert_eq!(reopened["tab_group"]["saved_tab_group_id"], saved_id);
    let replay = send(
        &mux,
        "saved_tab_group.reopen",
        json!({"saved_tab_group": saved_id, "pane_id": pane_id(&mux, tabs[0])}),
        Some("reopen"),
    )
    .unwrap();
    assert_eq!(replay["replayed"], true);

    let deleted =
        mutate(&mux, "saved_tab_group.delete", json!({"saved_tab_group": saved_id}), "delete");
    assert_eq!(deleted, json!({"id": saved_id, "deleted": true}));
    assert!(read(&mux, "saved_tab_group.list", json!({})).as_array().unwrap().is_empty());
    let live = reopened["tab_group"]["id"].as_str().unwrap();
    assert!(
        read(&mux, "tab_group.get", json!({"tab_group": live}))["saved_tab_group_id"].is_null()
    );
}

/// A pane close leaves the row of the group it emptied until a strip edit
/// prunes it, and `tab.update` is not a strip edit (it writes one tab's
/// record). That row holds no open tab: it is not the saved group's live
/// group, and the saved group opens again.
#[test]
fn a_saved_tab_group_reopens_when_only_the_row_of_its_closed_group_is_left() {
    let mux = Mux::new_for_test("state-saved-groups-left-row", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 1);
    let first_pane = mux.with_state(|state| state.pane_of(tabs[0])).unwrap();
    let grouped = mux.split(first_pane, crate::SplitDir::Right, None).unwrap().id;
    let group = mutate(
        &mux,
        "tab_group.create",
        json!({"tabs": [tab_id(&mux, grouped)], "name": "Docs", "color": "green"}),
        "g",
    );
    let group_id = group["id"].as_str().unwrap().to_string();
    let saved = mutate(&mux, "saved_tab_group.save", json!({"tab_group": group_id}), "save");
    let saved_id = saved["id"].as_str().unwrap().to_string();

    send(&mux, "pane.close", json!({"pane": pane_id(&mux, grouped)}), Some("pane-close")).unwrap();
    mutate(&mux, "tab.update", json!({"tab": tab_id(&mux, tabs[0]), "zoom": 1.5}), "zoom");

    let reopened = mutate(
        &mux,
        "saved_tab_group.reopen",
        json!({"saved_tab_group": saved_id, "pane_id": pane_id(&mux, tabs[0])}),
        "reopen",
    );
    assert_eq!(reopened["saved_tab_group_id"], saved_id);
    assert_eq!(reopened["tab_group"]["name"], "Docs");
    assert_eq!(reopened["tab_group"]["saved_tab_group_id"], saved_id);
    // The group holds an open tab again: the member came back in the pane.
    assert_eq!(pane_tab_ids(&mux, tabs[0]).len(), 2, "the reopened member is in the pane");
    let live = reopened["tab_group"]["id"].as_str().unwrap();
    assert_eq!(
        read(&mux, "tab_group.get", json!({"tab_group": live}))["saved_tab_group_id"],
        saved_id
    );
}

#[test]
fn shared_saved_tab_groups_move_to_the_personal_table_once_at_open() {
    let session = Session::new("saved-migration");
    {
        let registry = WorkspaceRegistry::open(&session.root, session.name).unwrap();
        registry
            .read_state(|connection| {
                connection.execute("DELETE FROM meta WHERE key = 'personal_saved_tab_groups_v1'", [])?;
                connection.execute("DELETE FROM personal_saved_tab_groups", [])?;
                connection.execute(
                    "INSERT INTO saved_tab_groups(saved_id, name, color, members_json, position, updated_at_ms)
                     VALUES('saved_legacy', 'Legacy', 'red', '[]', 0, 7)",
                    [],
                )?;
                Ok(())
            })
            .unwrap();
    }
    let mux = session.open();
    let listed = read(&mux, "saved_tab_group.list", json!({}));
    assert_eq!(listed[0]["id"], "saved_legacy");
    assert_eq!(listed[0]["room_id"], "default");
    assert_eq!(listed[0]["updated_at_ms"], "7");
}

#[test]
fn screens_pin_first_move_and_group_contiguously() {
    let mux = Mux::new_for_test("state-screens", SurfaceOptions::default());
    let first = mux.new_workspace(None, None).unwrap().id;
    let workspace = mux.with_state(|state| state.workspaces[state.active_workspace].id);
    for _ in 0..3 {
        mux.new_screen(Some(workspace), None).unwrap();
    }
    let screens = || {
        mux.with_state(|state| {
            let index = state.workspace_index(workspace).unwrap();
            state.workspaces[index]
                .screens
                .iter()
                .map(|screen| screen.public_id.to_string())
                .collect::<Vec<_>>()
        })
    };
    let s = screens();
    assert_eq!(s.len(), 4);
    let _ = first;

    let pinned = mutate(
        &mux,
        "screen.update",
        json!({"screen": s[2], "pinned": true, "color": "red"}),
        "pin",
    );
    assert_eq!(
        (pinned["index"].as_u64(), pinned["extra"]["pinned"].as_bool()),
        (Some(0), Some(true))
    );
    assert_eq!(pinned["extra"]["color"], "red");
    assert_eq!(screens(), vec![s[2].clone(), s[0].clone(), s[1].clone(), s[3].clone()]);
    // An unpinned screen cannot move ahead of the pinned run.
    let moved = mutate(&mux, "screen.move", json!({"screen": s[3], "index": 0}), "move");
    assert_eq!(moved["index"], 1);

    let group = mutate(
        &mux,
        "screen_group.create",
        json!({"screens": [s[0], s[1]], "name": "Agents"}),
        "group",
    );
    let group_id = group["id"].as_str().unwrap().to_string();
    assert!(group_id.starts_with("sgrp_"));
    assert_eq!(group["screen_ids"], json!([s[0], s[1]]));
    assert_eq!(
        error_code(send(
            &mux,
            "screen_group.create",
            json!({"screens": [s[2]]}),
            Some("group-pinned")
        )),
        "validation.invalid"
    );
    let added = mutate(
        &mux,
        "screen_group.add_screens",
        json!({"screen_group": group_id, "screens": [s[3]]}),
        "add",
    );
    assert_eq!(added["screen_ids"], json!([s[0], s[1], s[3]]));
    assert_eq!(screens(), vec![s[2].clone(), s[0].clone(), s[1].clone(), s[3].clone()]);
    let updated = mutate(
        &mux,
        "screen_group.update",
        json!({"screen_group": group_id, "collapsed": true, "color": "cyan"}),
        "update",
    );
    assert_eq!(
        (updated["collapsed"].as_bool(), updated["color"].as_str()),
        (Some(true), Some("cyan"))
    );
    let removed = mutate(&mux, "screen_group.remove_screens", json!({"screens": [s[0]]}), "remove");
    assert_eq!(removed[0]["screen_ids"], json!([s[1], s[3]]));
    assert_eq!(read(&mux, "screen_group.list", json!({})).as_array().unwrap().len(), 1);
    let snapshot = snapshot(&mux);
    let screen =
        snapshot["screens"].as_array().unwrap().iter().find(|value| value["id"] == s[1]).unwrap();
    assert_eq!(screen["extra"]["screen_group_id"], group_id);
    let ungrouped =
        mutate(&mux, "screen_group.ungroup", json!({"screen_group": group_id}), "ungroup");
    assert_eq!(ungrouped["screen_ids"], json!([s[1], s[3]]));
    assert_eq!(
        error_code(send(&mux, "screen_group.get", json!({"screen_group": group_id}), None)),
        "resource.not_found"
    );
}

#[test]
fn raw_screen_commands_and_v2_operations_share_one_storage() {
    let mux = Mux::new_for_test("state-screens-shared", SurfaceOptions::default());
    mux.new_workspace(None, None).unwrap();
    let workspace = mux.with_state(|state| state.workspaces[state.active_workspace].id);
    mux.new_screen(Some(workspace), None).unwrap();
    let (ids, publics) = mux.with_state(|state| {
        let record = &state.workspaces[state.workspace_index(workspace).unwrap()];
        (
            record.screens.iter().map(|screen| screen.id).collect::<Vec<_>>(),
            record.screens.iter().map(|screen| screen.public_id.to_string()).collect::<Vec<_>>(),
        )
    });

    // A raw command publishes the state change v2 readers follow.
    let before = revision(&mux);
    let outcome = mux.create_screen_group(&ids, Some("Raw".into()), Some("blue".into())).unwrap();
    let group = outcome.group.unwrap().id;
    assert!(changes_after(&mux, before).iter().any(|change| {
        change["kind"] == "state_upsert"
            && change["resource"] == "screen_group"
            && change["id"] == group
            && change["value"]["screen_ids"] == json!(publics)
    }));
    assert_eq!(read(&mux, "screen_group.get", json!({"screen_group": group}))["name"], "Raw");

    // A v2 operation writes the rows the raw tree reads.
    mutate(&mux, "screen_group.update", json!({"screen_group": group, "name": "Both"}), "rename");
    mutate(&mux, "screen.update", json!({"screen": publics[1], "color": "red"}), "color");
    let presentation = mux.presentation_snapshot();
    assert_eq!(presentation.screens.groups[&group].name, "Both");
    assert_eq!(
        presentation.screens.screen(&publics[1]).and_then(|record| record.color.clone()),
        Some("red".to_string())
    );
    // A retry with the same key replays without a second commit.
    let replay =
        send(&mux, "screen.update", json!({"screen": publics[1], "color": "red"}), Some("color"))
            .unwrap();
    assert_eq!(replay["replayed"], true);
}

#[test]
fn closed_tabs_and_workspaces_are_recorded_and_reopen() {
    let mux = Mux::new_for_test("state-closed", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 2);
    let pane = pane_id(&mux, tabs[0]);
    mux.rename_surface(tabs[1], "logs".into());
    let before = revision(&mux);
    assert!(mux.close_surface(tabs[1]).unwrap());
    let closed = read(&mux, "closed.list", json!({}));
    assert_eq!(closed[0]["kind"], "tab");
    assert_eq!(closed[0]["name"], "logs");
    assert_eq!(closed[0]["pane_id"], pane);
    assert_eq!(closed[0]["screens"][0]["tabs"][0]["kind"], "terminal");
    assert!(
        changes_after(&mux, before)
            .iter()
            .any(|change| change["kind"] == "state_upsert" && change["resource"] == "closed")
    );
    let closed_id = closed[0]["id"].as_str().unwrap().to_string();

    let reopened = mutate(&mux, "closed.reopen", json!({"closed": closed_id}), "reopen");
    assert_eq!(reopened["kind"], "tab");
    let tab = reopened["tab_ids"][0].as_str().unwrap().to_string();
    assert!(pane_tab_ids(&mux, tabs[0]).contains(&tab));
    assert!(read(&mux, "closed.list", json!({})).as_array().unwrap().is_empty());
    assert_eq!(
        send(&mux, "closed.reopen", json!({"closed": closed_id}), Some("reopen")).unwrap()["replayed"],
        true
    );
    assert_eq!(
        error_code(send(&mux, "closed.reopen", json!({"closed": closed_id}), Some("reopen-2"))),
        "resource.not_found"
    );

    let workspace = empty_workspace(&mux, "scratch");
    mutate(&mux, "workspace.close", json!({"workspace": workspace}), "close-scratch");
    let closed = read(&mux, "closed.list", json!({}));
    assert_eq!(closed[0]["kind"], "workspace");
    assert_eq!(closed[0]["name"], "scratch");
    let reopened =
        mutate(&mux, "closed.reopen", json!({"closed": closed[0]["id"]}), "reopen-workspace");
    assert_eq!(reopened["kind"], "workspace");
    let restored = reopened["workspace_id"].as_str().unwrap();
    assert!(
        snapshot(&mux)["workspaces"]
            .as_array()
            .unwrap()
            .iter()
            .any(|value| value["id"] == restored && value["name"] == "scratch")
    );
}

/// Closed history records what a user or client closed, not what ended on
/// its own: an explicit tab close leaves a record, a terminal whose process
/// exited (its tab detaches) leaves none. Follow-up with the host-death
/// branch: a lost host (`TerminalEnd::HostLost`, including signal exits
/// during owner shutdown) keeps its tab and must leave no record either.
#[cfg(unix)]
#[test]
fn closed_history_records_explicit_closes_but_not_process_exits() {
    const TERMINAL: &str = "0000000000004000800000000000c105";
    const INCARNATION: &str = "1000000000004000800000000000c105";
    let mux = Mux::new_for_test("state-closed-exit", SurfaceOptions::default());
    let workspace = mux
        .create_empty_workspace(
            Some("exits".into()),
            Some("018f6e21-7b70-7e70-8000-00000000c105".into()),
            None,
        )
        .unwrap();
    let exited = mux.seed_running_terminal_for_test(TERMINAL, INCARNATION, &workspace.key).unwrap();
    let pane = mux.with_state(|state| state.pane_of(exited).unwrap());
    let closed = mux.new_tab(Some(pane), None, Some((80, 24))).unwrap().id;
    let kept = mux.new_tab(Some(pane), None, Some((80, 24))).unwrap().id;
    let terminal =
        mux.workspace_registry.lock().unwrap().terminal_resource_id(TERMINAL).unwrap().unwrap();
    let exit = crate::terminal_host_protocol::TerminalExit {
        outcome: crate::terminal_host_protocol::TerminalExitOutcome::Exit { code: 0 },
        exited_at_ms: 1_000,
    };
    assert!(mux.persist_terminal_exit_for_test(&terminal, &exit).unwrap());
    mux.surface_exited(exited);
    mux.with_state(|state| assert!(!state.surfaces.contains_key(&exited)));
    assert_eq!(read(&mux, "closed.list", json!({})), json!([]), "a process exit is not a close");

    assert!(mux.close_surface(closed).unwrap());
    let records = read(&mux, "closed.list", json!({}));
    assert_eq!(records.as_array().unwrap().len(), 1, "{records}");
    assert_eq!(records[0]["kind"], "tab");
    mux.with_state(|state| assert!(state.surfaces.contains_key(&kept)));
    mux.shutdown();
}

/// Closed history keeps every group (ARCHIVE-1: retention forever); a
/// list returns the newest `limit` groups (default 100).
#[test]
fn closed_history_keeps_every_group_and_lists_the_newest_limit() {
    let mux = Mux::new_for_test("state-closed-bound", SurfaceOptions::default());
    for index in 0..52 {
        let workspace = empty_workspace(&mux, &format!("w{index}"));
        mutate(&mux, "workspace.close", json!({"workspace": workspace}), &format!("close-{index}"));
    }
    let closed = read(&mux, "closed.list", json!({}));
    assert_eq!(closed.as_array().unwrap().len(), 52);
    assert_eq!(closed[0]["name"], "w51");
    assert_eq!(closed[51]["name"], "w0");
    let newest = read(&mux, "closed.list", json!({"limit": 10}));
    assert_eq!(newest.as_array().unwrap().len(), 10);
    assert_eq!(newest[9]["name"], "w42");
}

#[test]
fn ephemeral_workspaces_are_flagged_unrecorded_and_closed_at_the_next_start() {
    let session = Session::new("ephemeral");
    let mux = session.open();
    let kept = empty_workspace(&mux, "kept");
    let created = mutate(
        &mux,
        "workspace.create",
        json!({"name": "incognito", "initial_content": "empty", "ephemeral": true}),
        "create-ephemeral",
    );
    let ephemeral = created["workspace_id"].as_str().unwrap().to_string();
    let listed = snapshot(&mux)["workspaces"].as_array().unwrap().clone();
    let value = listed.iter().find(|value| value["id"] == ephemeral).unwrap();
    assert_eq!(value["extra"]["ephemeral"], true);
    assert!(
        listed.iter().find(|value| value["id"] == kept).unwrap()["extra"]
            .get("ephemeral")
            .is_none()
    );
    // A replay repeats the mark idempotently.
    let replay = send(
        &mux,
        "workspace.create",
        json!({"name": "incognito", "initial_content": "empty", "ephemeral": true}),
        Some("create-ephemeral"),
    )
    .unwrap();
    assert_eq!(replay["replayed"], true);
    drop(mux);

    let mux = session.open();
    let workspaces = snapshot(&mux)["workspaces"].as_array().unwrap().clone();
    assert!(workspaces.iter().any(|value| value["id"] == kept));
    assert!(!workspaces.iter().any(|value| value["id"] == ephemeral));
    // Incognito content leaves no closed-history record.
    assert!(read(&mux, "closed.list", json!({})).as_array().unwrap().is_empty());
}

/// `workspace.create {ephemeral: true}` commits the workspace and its flag
/// in one transaction on both creation paths: no committed read and no
/// `session.events` change ever shows the workspace without the flag.
#[test]
fn ephemeral_workspace_create_commits_the_flag_with_the_workspace() {
    let mux = Mux::new_for_test("state-ephemeral-atomic", SurfaceOptions::default());
    let done = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let reader = {
        let mux = Arc::clone(&mux);
        let done = Arc::clone(&done);
        std::thread::spawn(move || {
            let mut observed = 0usize;
            loop {
                let finished = done.load(std::sync::atomic::Ordering::Acquire);
                for value in snapshot(&mux)["workspaces"].as_array().unwrap() {
                    if value["name"].as_str().is_some_and(|name| name.starts_with("incognito-")) {
                        assert_eq!(
                            value["extra"]["ephemeral"], true,
                            "read without the flag: {value}"
                        );
                        observed += 1;
                    }
                }
                if finished {
                    return observed;
                }
            }
        })
    };
    let before = revision(&mux);
    let mut created = Vec::new();
    for index in 0..6 {
        let content = if index % 2 == 0 { "empty" } else { "terminal" };
        let value = mutate(
            &mux,
            "workspace.create",
            json!({"name": format!("incognito-{index}"), "initial_content": content, "ephemeral": true}),
            &format!("atomic-ephemeral-{index}"),
        );
        created.push(value["workspace_id"].as_str().unwrap().to_string());
    }
    done.store(true, std::sync::atomic::Ordering::Release);
    assert!(reader.join().unwrap() > 0, "the reader saw no created workspace");

    let changes = changes_after(&mux, before);
    for workspace in &created {
        let upserts = changes
            .iter()
            .filter(|change| {
                change["kind"] == "upsert"
                    && change["resource"] == "workspace"
                    && change["id"] == workspace.as_str()
            })
            .collect::<Vec<_>>();
        assert!(!upserts.is_empty(), "no upsert for {workspace}");
        for upsert in upserts {
            assert_eq!(
                upsert["value"]["extra"]["ephemeral"], true,
                "event without the flag: {upsert}"
            );
        }
    }
    // The flag is part of the request: the same key without it is a different request.
    let retried = send(
        &mux,
        "workspace.create",
        json!({"name": "incognito-0", "initial_content": "empty"}),
        Some("atomic-ephemeral-0"),
    );
    assert!(retried.is_err(), "a retry that drops the flag replayed: {retried:?}");
    mux.shutdown();
}

/// Window records have one writer each: puts and deletes compare the
/// record's own revision, publish `state_upsert`/`state_delete`, replay by
/// key, and never touch another window's record.
#[test]
fn window_records_compare_and_swap_per_record_and_publish_their_changes() {
    let mux = Mux::new_for_test("state-window-records", SurfaceOptions::default());
    let before = revision(&mux);
    let put = |key: &str, install: &str, window: &str, record: Value, expected: Option<&str>| {
        let mut params = json!({"install_id": install, "window_id": window, "record": record});
        if let Some(expected) = expected {
            params["expected_revision"] = json!(expected);
        }
        send(&mux, "window_record.put", params, Some(key))
    };
    let first =
        put("w-1", "install_a", "win_1", json!({"workspace_key": "k1"}), Some("0")).unwrap();
    assert_eq!(first["replayed"], false);
    assert_eq!(first["value"]["owner"], "install_a");
    assert_eq!(first["value"]["revision"], "1");
    assert_eq!(first["value"]["record"]["workspace_key"], "k1");
    // A second window of the same install and a window of another install
    // are independent records.
    put("w-2", "install_a", "win_2", json!({"workspace_key": "k2"}), None).unwrap();
    put("b-1", "install_b", "win_1", json!({"workspace_key": "k3"}), Some("0")).unwrap();
    // A stale revision is a conflict and writes nothing.
    let stale = put("w-3", "install_a", "win_1", json!({"workspace_key": "lost"}), Some("0"));
    assert_eq!(error_code(stale), "revision.conflict");
    let second =
        put("w-4", "install_a", "win_1", json!({"workspace_key": "k4"}), Some("1")).unwrap();
    assert_eq!(second["value"]["revision"], "2");
    // The same key replays without writing again.
    let replay =
        put("w-4", "install_a", "win_1", json!({"workspace_key": "k4"}), Some("1")).unwrap();
    assert_eq!(replay["replayed"], true);
    let listed = read(&mux, "window_record.list", json!({}));
    let ids = listed
        .as_array()
        .unwrap()
        .iter()
        .map(|record| record["id"].as_str().unwrap().to_string())
        .collect::<Vec<_>>();
    assert_eq!(ids, ["install_a/win_1", "install_a/win_2", "install_b/win_1"]);
    assert_eq!(listed[0]["record"]["workspace_key"], "k4");
    assert_eq!(listed[2]["record"]["workspace_key"], "k3");
    // The reserved placeholder install cannot write, and records must be objects.
    assert_eq!(
        error_code(put("p-1", "install_unadopted", "win_9", json!({}), None)),
        "validation.invalid"
    );
    assert_eq!(
        error_code(put("p-2", "install_a", "win_9", json!([1]), None)),
        "validation.invalid"
    );

    let delete = |key: &str, install: &str, window: &str, expected: &str| {
        send(
            &mux,
            "window_record.delete",
            json!({"install_id": install, "window_id": window, "expected_revision": expected}),
            Some(key),
        )
    };
    assert_eq!(error_code(delete("d-1", "install_a", "win_1", "1")), "revision.conflict");
    let deleted = delete("d-2", "install_a", "win_1", "2").unwrap();
    assert_eq!(deleted["value"]["id"], "install_a/win_1");
    assert_eq!(error_code(delete("d-3", "install_a", "win_1", "2")), "resource.not_found");
    assert_eq!(read(&mux, "window_record.list", json!({})).as_array().unwrap().len(), 2);

    let changes = changes_after(&mux, before)
        .into_iter()
        .filter(|change| change["resource"] == "window_record")
        .map(|change| {
            (
                change["kind"].as_str().unwrap().to_string(),
                change["id"].as_str().unwrap().to_string(),
            )
        })
        .collect::<Vec<_>>();
    assert_eq!(
        changes,
        [
            ("state_upsert".to_string(), "install_a/win_1".to_string()),
            ("state_upsert".to_string(), "install_a/win_2".to_string()),
            ("state_upsert".to_string(), "install_b/win_1".to_string()),
            ("state_upsert".to_string(), "install_a/win_1".to_string()),
            ("state_delete".to_string(), "install_a/win_1".to_string()),
        ]
    );
    assert_eq!(snapshot(&mux)["extra"]["state"]["window_records"].as_array().unwrap().len(), 2);
}

/// The `windows` frontend projection becomes unadopted records once; the
/// first put of a window adopts its record, and the projection keeps
/// working for older apps.
#[test]
fn window_projection_migrates_to_unadopted_records_that_the_app_adopts() {
    let session = Session::new("window-records-migration");
    let mux = session.open();
    let document = json!({
        "windows": [
            {"id": "w1", "workspace_key": "k1", "order": 0},
            {"id": "w2", "workspace_key": "k2", "order": 1},
            {"workspace_key": "no-id"},
        ],
        "collapsed_groups": {},
    });
    mux.put_frontend_projection(
        &WorkspaceMutation::daemon("seed-windows", "cmux-next").unwrap(),
        "cmux-next",
        "personal",
        "windows",
        1,
        None,
        &document,
    )
    .unwrap();
    // A registry from before window records: no migration flag yet.
    mux.read_registry_state(|connection| {
        connection.execute("DELETE FROM meta WHERE key = 'window_records_v1'", [])?;
        Ok(())
    })
    .unwrap();
    drop(mux);

    let mux = session.open();
    let listed = read(&mux, "window_record.list", json!({}));
    let listed = listed.as_array().unwrap();
    assert_eq!(listed.len(), 2);
    assert_eq!(listed[0]["id"], "install_unadopted/w1");
    assert_eq!(listed[0]["owner"], "install_unadopted");
    assert_eq!(listed[0]["revision"], "1");
    assert_eq!(listed[0]["record"]["workspace_key"], "k1");

    let before = revision(&mux);
    let adopted = send(
        &mux,
        "window_record.put",
        json!({"install_id": "install_mac", "window_id": "w1", "record": {"workspace_key": "k1b"}, "expected_revision": "1"}),
        Some("adopt-w1"),
    )
    .unwrap();
    assert_eq!(adopted["value"]["id"], "install_mac/w1");
    assert_eq!(adopted["value"]["owner"], "install_mac");
    assert_eq!(adopted["value"]["revision"], "2");
    let changes = changes_after(&mux, before)
        .into_iter()
        .map(|change| {
            (
                change["kind"].as_str().unwrap().to_string(),
                change["id"].as_str().unwrap().to_string(),
            )
        })
        .collect::<Vec<_>>();
    assert_eq!(
        changes,
        [
            ("state_delete".to_string(), "install_unadopted/w1".to_string()),
            ("state_upsert".to_string(), "install_mac/w1".to_string()),
        ]
    );
    // An unadopted record the app does not want is deleted.
    send(
        &mux,
        "window_record.delete",
        json!({"install_id": "install_unadopted", "window_id": "w2"}),
        Some("drop-w2"),
    )
    .unwrap();
    let ids = read(&mux, "window_record.list", json!({}))
        .as_array()
        .unwrap()
        .iter()
        .map(|record| record["id"].as_str().unwrap().to_string())
        .collect::<Vec<_>>();
    assert_eq!(ids, ["install_mac/w1"]);
    // Older apps still read and write the projection.
    let projection =
        mux.get_frontend_projection("cmux-next", "personal", "windows").unwrap().unwrap();
    assert_eq!(projection.projection, document);
    drop(mux);
    // The migration runs once: a reopen does not bring w2 back.
    let mux = session.open();
    assert_eq!(read(&mux, "window_record.list", json!({})).as_array().unwrap().len(), 1);
}

/// A frontend browser record carries the install id of the app that hosts
/// it: set at creation or by `tab.update {owner}`, shown as `extra.owner`
/// on the tab snapshot and its `session.events` restatement, and refused on
/// a tab that is not frontend-rendered.
#[test]
fn frontend_browser_owner_is_set_by_the_app_and_shown_on_the_tab() {
    let mux = Mux::new_for_test("state-browser-owner", SurfaceOptions::default());
    let terminal = mux.new_workspace(None, None).unwrap().id;
    let pane = mux.with_state(|state| state.pane_of(terminal)).unwrap();
    let browser = mux
        .new_frontend_browser_tab(
            Some(pane),
            crate::workspace_registry::FrontendBrowserRecord {
                engine: "cef".into(),
                url: "https://example.com/".into(),
                title: None,
                favicon_url: None,
                profile_id: None,
                owner: Some("install_mac_a".into()),
            },
            None,
        )
        .unwrap();
    let browser_tab = tab_id(&mux, browser.id);
    let terminal_tab = tab_id(&mux, terminal);
    let tab_extra = |tab: &str| {
        snapshot(&mux)["tabs"].as_array().unwrap().iter().find(|value| value["id"] == tab).unwrap()
            ["extra"]
            .clone()
    };
    assert_eq!(tab_extra(&browser_tab)["owner"], "install_mac_a");
    assert!(tab_extra(&terminal_tab).get("owner").is_none());

    let before = revision(&mux);
    let updated = mutate(
        &mux,
        "tab.update",
        json!({"tab": browser_tab, "owner": "install_mac_b"}),
        "owner-b",
    );
    assert_eq!(updated["id"], browser_tab);
    assert_eq!(tab_extra(&browser_tab)["owner"], "install_mac_b");
    assert!(changes_after(&mux, before).iter().any(|change| {
        change["kind"] == "upsert"
            && change["resource"] == "tab"
            && change["id"] == browser_tab.as_str()
            && change["value"]["extra"]["owner"] == "install_mac_b"
    }));
    assert_eq!(mux.frontend_browser(&browser).unwrap().owner.as_deref(), Some("install_mac_b"));
    // The app's raw record write restates the tab too (invariant 4).
    let before = revision(&mux);
    let (record, changed) = mux
        .update_frontend_browser_tab_with_owner(
            browser.id,
            None,
            None,
            None,
            Some("install_mac_c".into()),
        )
        .unwrap();
    assert!(changed);
    assert_eq!(record.owner.as_deref(), Some("install_mac_c"));
    assert_eq!(tab_extra(&browser_tab)["owner"], "install_mac_c");
    assert!(changes_after(&mux, before).iter().any(|change| {
        change["resource"] == "tab"
            && change["id"] == browser_tab.as_str()
            && change["value"]["extra"]["owner"] == "install_mac_c"
    }));
    assert_eq!(
        error_code(send(
            &mux,
            "tab.update",
            json!({"tab": terminal_tab, "owner": "install_mac_b"}),
            Some("owner-terminal")
        )),
        "validation.invalid"
    );
    assert_eq!(
        error_code(send(
            &mux,
            "tab.update",
            json!({"tab": browser_tab, "owner": "bad/owner"}),
            Some("owner-invalid")
        )),
        "validation.invalid"
    );
}

/// Keep-layout records commit on the state path: the tab snapshot's
/// `extra.relaunch` and the `session.events` restatement agree (invariant
/// 4), and forgetting a record restates the tab with `relaunch: null`.
#[test]
fn kept_tabs_restate_relaunch_on_the_snapshot_and_the_event_stream() {
    let mux = Mux::new_for_test("state-kept-tabs", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 2);
    let kept = tab_id(&mux, tabs[0]);
    let other = tab_id(&mux, tabs[1]);
    let relaunch = |tab: &str| {
        snapshot(&mux)["tabs"].as_array().unwrap().iter().find(|value| value["id"] == tab).unwrap()
            ["extra"]["relaunch"]
            .clone()
    };
    assert_eq!(relaunch(&kept), Value::Null);

    let before = revision(&mux);
    mux.commit_kept_tabs(&[crate::state::kept_tab_store::KeptTab {
        tab_id: kept.clone(),
        cwd: Some("/tmp/project".into()),
        title: None,
        on_show: false,
        last_command: None,
    }])
    .unwrap();
    assert!(revision(&mux) > before, "a keep-layout record advances the resource revision");
    assert_eq!(relaunch(&kept), json!({"cwd": "/tmp/project"}));
    assert_eq!(relaunch(&other), Value::Null);
    let restated = changes_after(&mux, before)
        .into_iter()
        .filter(|change| change["kind"] == "upsert" && change["resource"] == "tab")
        .collect::<Vec<_>>();
    assert_eq!(restated.len(), 1, "{restated:?}");
    assert_eq!(restated[0]["id"], kept.as_str());
    assert_eq!(restated[0]["value"]["extra"]["relaunch"], json!({"cwd": "/tmp/project"}));

    let before = revision(&mux);
    mux.forget_kept_tabs(std::slice::from_ref(&kept)).unwrap();
    assert_eq!(relaunch(&kept), Value::Null);
    let restated = changes_after(&mux, before)
        .into_iter()
        .filter(|change| change["kind"] == "upsert" && change["resource"] == "tab")
        .collect::<Vec<_>>();
    assert_eq!(restated.len(), 1);
    assert!(restated[0]["value"]["extra"].get("relaunch").is_none());
    // Forgetting a tab with no record commits nothing.
    let before = revision(&mux);
    mux.forget_kept_tabs(std::slice::from_ref(&other)).unwrap();
    assert!(changes_after(&mux, before).iter().all(|change| change["resource"] != "tab"));
    mux.shutdown();
}

/// A parked tab's last command (`kept_tabs.last_command_json`) is read back
/// whole for its restored marker line, and a later record replaces it.
#[test]
fn a_kept_tab_keeps_its_last_command() {
    use crate::state::kept_tab_store::{KeptTab, LastCommand};
    let mux = Mux::new_for_test("state-kept-last-command", SurfaceOptions::default());
    let tabs = terminal_tabs(&mux, 1);
    let kept = tab_id(&mux, tabs[0]);
    let last = LastCommand {
        command: "npm test -- --watch=false".into(),
        exit_code: Some(1),
        started_at_ms: 1_700_000_000_000,
        ended_at_ms: 1_700_000_180_000,
    };
    let record = |last_command: Option<LastCommand>| KeptTab {
        tab_id: kept.clone(),
        cwd: Some("/tmp/project".into()),
        title: None,
        on_show: true,
        last_command,
    };
    mux.commit_kept_tabs(&[record(Some(last.clone()))]).unwrap();
    let read = |mux: &Mux| {
        mux.workspace_registry.lock().unwrap().kept_tabs_of(std::slice::from_ref(&kept)).unwrap()
    };
    assert_eq!(read(&mux), vec![record(Some(last))]);
    mux.commit_kept_tabs(&[record(None)]).unwrap();
    assert_eq!(read(&mux), vec![record(None)], "a newer record without one clears it");
    mux.shutdown();
}

#[test]
fn workspace_status_progress_and_bounded_log() {
    let mux = Mux::new_for_test("state-status", SurfaceOptions::default());
    let workspace = empty_workspace(&mux, "status");
    let before = revision(&mux);
    let set = mutate(
        &mux,
        "workspace_status.set",
        json!({"workspace": workspace, "key": "build", "text": "compiling", "icon": "hammer"}),
        "s1",
    );
    assert_eq!(set["entries"][0]["key"], "build");
    assert_eq!(set["entries"][0]["icon"], "hammer");
    mutate(
        &mux,
        "workspace_status.set",
        json!({"workspace": workspace, "key": "tests", "text": "queued"}),
        "s2",
    );
    let replaced = mutate(
        &mux,
        "workspace_status.set",
        json!({"workspace": workspace, "key": "build", "text": "done"}),
        "s3",
    );
    assert_eq!(replaced["entries"][0]["text"], "done");
    assert_eq!(replaced["entries"][1]["key"], "tests");
    let progress = mutate(
        &mux,
        "workspace_progress.set",
        json!({"workspace": workspace, "value": 0.25, "label": "step 1"}),
        "p1",
    );
    assert_eq!(progress["progress"]["value"], 0.25);
    let indeterminate = mutate(
        &mux,
        "workspace_progress.set",
        json!({"workspace": workspace, "value": null}),
        "p2",
    );
    assert!(indeterminate["progress"]["value"].is_null());
    assert_eq!(
        error_code(send(
            &mux,
            "workspace_progress.set",
            json!({"workspace": workspace, "value": 1.5}),
            Some("p3")
        )),
        "validation.invalid"
    );

    for index in 0..201 {
        mutate(
            &mux,
            "workspace_log.append",
            json!({"workspace": workspace, "text": format!("line {index}")}),
            &format!("log-{index}"),
        );
    }
    let lines = read(&mux, "workspace_log.list", json!({"workspace": workspace}));
    assert_eq!(lines.as_array().unwrap().len(), 200);
    assert_eq!(lines[0]["text"], "line 1");
    assert_eq!(lines[199]["text"], "line 200");
    assert_eq!(
        read(&mux, "workspace_log.list", json!({"workspace": workspace, "limit": 2}))[1]["text"],
        "line 200"
    );
    let listed = read(&mux, "workspace_status.list", json!({}));
    assert_eq!(listed[0]["log_count"], 200);
    assert_eq!(listed[0]["last_log"]["level"], "info");
    assert!(
        changes_after(&mux, before)
            .iter()
            .any(|change| change["kind"] == "state_upsert"
                && change["resource"] == "workspace_status")
    );

    let cleared = mutate(
        &mux,
        "workspace_status.clear",
        json!({"workspace": workspace, "key": "build"}),
        "c1",
    );
    assert_eq!(cleared["entries"].as_array().unwrap().len(), 1);
    let cleared = mutate(&mux, "workspace_progress.clear", json!({"workspace": workspace}), "c2");
    assert!(cleared["progress"].is_null());
    let cleared = mutate(&mux, "workspace_log.clear", json!({"workspace": workspace}), "c3");
    assert_eq!(cleared["log_count"], 0);
    let cleared = mutate(&mux, "workspace_status.clear", json!({"workspace": workspace}), "c4");
    assert!(cleared["entries"].as_array().unwrap().is_empty());
    assert!(read(&mux, "workspace_status.list", json!({})).as_array().unwrap().is_empty());
}

#[test]
fn raw_metadata_and_pin_commands_publish_the_same_state_on_session_events() {
    let mux = Mux::new_for_test("state-raw-paths", SurfaceOptions::default());
    let workspace = empty_workspace(&mux, "raw");
    let slot = mux.with_state(|state| {
        state
            .workspaces
            .iter()
            .find(|candidate| candidate.public_id.as_str() == workspace)
            .unwrap()
            .id
    });
    let before = revision(&mux);
    mux.set_workspace_metadata(
        Some(slot),
        None,
        WorkspacePresentationUpdate {
            color: Some(Some("red".into())),
            ..WorkspacePresentationUpdate::default()
        },
        None,
        None,
        &WorkspaceMutation::daemon_local("state-test"),
    )
    .unwrap();
    assert!(changes_after(&mux, before).iter().any(|change| {
        change["resource"] == "workspace"
            && change["id"] == workspace
            && change["value"]["extra"]["color"] == "red"
    }));

    let tabs = terminal_tabs(&mux, 2);
    let second = tab_id(&mux, tabs[1]);
    let before = revision(&mux);
    let change = mux.set_tab_pinned(tabs[1], true).unwrap();
    assert_eq!(change, TabPinChange { changed: true, index: 0 });
    assert!(changes_after(&mux, before).iter().any(|change| {
        change["resource"] == "tab"
            && change["id"] == second
            && change["value"]["extra"]["pinned"] == true
    }));
}

/// TUL-F7 (TYPING UNDER LOAD, STATUS 6339): under the L1 CLI storm one
/// workspace status commit held the session lock (`Mux.state`) for 452 ms
/// while its registry transaction ran, and a request waited 418 ms for it.
/// Every key whose terminal lookup takes the session lock waited with it.
/// A state mutation reads the session only to resolve its targets: the
/// lock is free while its registry transaction writes and commits.
#[test]
fn a_status_commit_frees_the_session_lock_while_it_writes_the_registry() {
    use std::sync::mpsc::sync_channel;
    let mux = Mux::new_for_test("state-status-lock", SurfaceOptions::default());
    let workspace = empty_workspace(&mux, "status");
    let (entered, entered_receiver) = sync_channel::<()>(1);
    let (release, release_receiver) = sync_channel::<()>(1);
    let release_receiver = std::sync::Mutex::new(release_receiver);
    mux.set_state_commit_after_apply_hook_for_test(Some(Arc::new(move || {
        entered.send(()).unwrap();
        let _ = release_receiver.lock().unwrap().recv_timeout(std::time::Duration::from_secs(10));
    })));
    let committing = {
        let mux = mux.clone();
        std::thread::spawn(move || {
            mutate(
                &mux,
                "workspace_status.set",
                json!({"workspace": workspace, "key": "build", "text": "slow write"}),
                "status-while-writing",
            )
        })
    };
    entered_receiver.recv_timeout(std::time::Duration::from_secs(10)).unwrap();
    // A key's terminal lookup (`Mux::surface` on the send path) takes the
    // session lock; it must not wait for the registry write.
    let (looked_up, looked_up_receiver) = sync_channel::<()>(1);
    let key = {
        let mux = mux.clone();
        std::thread::spawn(move || {
            mux.with_state(|state| state.surfaces.len());
            looked_up.send(()).unwrap();
        })
    };
    let waited = looked_up_receiver.recv_timeout(std::time::Duration::from_secs(2));
    release.send(()).unwrap();
    let set = committing.join().unwrap();
    key.join().unwrap();
    mux.set_state_commit_after_apply_hook_for_test(None);
    assert!(waited.is_ok(), "a key's session lookup waited for a status commit's registry write");
    assert_eq!(set["entries"][0]["text"], "slow write", "{set}");
}

/// A list decorates its rows on cached statements (`values::query_row_cached`,
/// on the registry's read-only connections): read again it is the same, it
/// equals the snapshot, and a change made between two lists is in the second.
#[test]
fn repeated_tab_lists_decorate_as_the_snapshot_and_show_each_change() {
    let session = Session::new("cached-decorations");
    let mux = session.open();
    let tabs = terminal_tabs(&mux, 3);
    let marked = tab_id(&mux, tabs[1]);
    mutate(
        &mux,
        "tab.update",
        json!({"tab": marked, "marked_unread": true, "zoom": 1.5}),
        "deco-1",
    );
    let tab_of = |list: &Value| {
        list.as_array().unwrap().iter().find(|tab| tab["id"] == marked).cloned().unwrap()
    };

    let first = read(&mux, "tab.list", json!({}));
    assert_eq!(read(&mux, "tab.list", json!({})), first, "a list read again is the same");
    assert_eq!(first, snapshot(&mux)["tabs"], "the list is the snapshot's tabs");
    assert_eq!(tab_of(&first)["extra"]["marked_unread"], true);
    assert_eq!(tab_of(&first)["extra"]["zoom"], 1.5);

    mutate(&mux, "tab.update", json!({"tab": marked, "marked_unread": false}), "deco-2");
    let after = read(&mux, "tab.list", json!({}));
    assert!(tab_of(&after)["extra"].get("marked_unread").is_none(), "the cleared mark is gone");
    assert_eq!(tab_of(&after)["extra"]["zoom"], 1.5);
    assert_eq!(after, snapshot(&mux)["tabs"]);
    mux.shutdown();
}
