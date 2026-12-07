use std::sync::Arc;

use cmux_layout_reducer::sidebar_doc::{PINNED_SECTION_ID, WorkspaceRef};
use serde_json::{Value, json};

use super::tests::{Session, empty_workspace, error_code, mutate, read, send};
use crate::mux::*;
use crate::surface::SurfaceOptions;

fn item(mux: &Arc<Mux>, workspace: &str) -> (String, bool) {
    mux.read_registry_state(|connection| {
        let local = super::values::local_registry_id(connection)?;
        super::sidebar_doc_store::with_doc(connection, |doc| {
            let item = doc.workspace_item(&WorkspaceRef::new(&local, workspace)).unwrap();
            Ok((item.id.clone(), item.section == PINNED_SECTION_ID && item.parent.is_none()))
        })
    })
    .unwrap()
}

fn row(mux: &Arc<Mux>, workspace: &str) -> Value {
    read(mux, "workspace.list", json!({}))
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["id"] == workspace)
        .unwrap()
        .clone()
}

#[test]
fn workspace_pin_reads_sidebar_action_and_unpin_changes_the_document() {
    let session = Session::new("workspace-pin-document");
    let mux = session.open();
    let first = empty_workspace(&mux, "first");
    let workspace = empty_workspace(&mux, "pin me");
    let group =
        mutate(&mux, "workspace_group.create", json!({"name": "Work"}), "group")["id"].clone();
    mutate(&mux, "workspace.place", json!({"workspace": workspace, "group": group}), "place");
    assert_eq!(row(&mux, &workspace)["group_id"], group);
    assert_eq!(row(&mux, &workspace)["group_name"], "Work");

    // The palette uses sidebar.pin; its legacy flag mirror is a separate write.
    let sidebar_item = item(&mux, &workspace).0;
    mutate(&mux, "sidebar.pin", json!({"items": [sidebar_item]}), "palette-pin");
    assert_eq!(row(&mux, &workspace)["pinned"], true);
    assert_eq!(row(&mux, &workspace)["group_id"], Value::Null);
    assert_eq!(row(&mux, &workspace)["sidebar_position"], 0);
    let filtered = read(&mux, "workspace.list", json!({"pinned": true}));
    assert_eq!(filtered.as_array().unwrap().len(), 1);

    let unpinned =
        mutate(&mux, "workspace.update", json!({"workspace": workspace, "pinned": false}), "unpin");
    assert_eq!(unpinned["pinned"], false);
    assert!(!item(&mux, &workspace).1, "unpin must change the actual sidebar");
    mutate(
        &mux,
        "workspace.update",
        json!({"workspace": workspace, "pinned": false}),
        "unpin-again",
    );
    assert_eq!(row(&mux, &workspace)["pinned"], false);

    mutate(&mux, "workspace.update", json!({"workspace": first, "pinned": true}), "first-pin");
    mutate(&mux, "workspace.update", json!({"workspace": workspace, "pinned": true}), "pin");
    let before = read(&mux, "sidebar.get", json!({}));
    mutate(
        &mux,
        "workspace.update",
        json!({"workspace": first, "pinned": true}),
        "first-pin-again",
    );
    assert_eq!(read(&mux, "sidebar.get", json!({})), before, "pin twice must not reorder pins");
    assert_eq!(row(&mux, &workspace)["sidebar_position"], 1);
    assert_eq!(row(&mux, &first)["sidebar_position"], 0);
    let listed = read(&mux, "workspace.list", json!({"order": "session"}));
    assert!(
        listed
            .as_array()
            .unwrap()
            .windows(2)
            .all(|pair| pair[0]["index"].as_u64() < pair[1]["index"].as_u64())
    );
    assert_eq!(
        listed.as_array().unwrap().iter().find(|row| row["id"] == workspace).unwrap()["sidebar_position"],
        1
    );
    let replay = send(
        &mux,
        "workspace.update",
        json!({"workspace": workspace, "pinned": false}),
        Some("unpin"),
    )
    .unwrap();
    assert_eq!(replay["replayed"], true);
    assert!(item(&mux, &workspace).1, "replaying an old unpin must not undo a later pin");
    mux.shutdown();
    drop(mux);
    let mux = session.open();
    assert_eq!(row(&mux, &workspace)["pinned"], true);
    mux.shutdown();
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
    let grouped = row(&mux, &workspace);
    assert_eq!(grouped["group_id"], group_id);
    assert_eq!(grouped["group_name"], "Work");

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
    assert_eq!(row["group_id"], Value::Null);
    assert_eq!(row["group_name"], Value::Null);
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
    );
    assert_eq!(error_code(conflict), "idempotency.conflict");
}
