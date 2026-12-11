use std::sync::Arc;

use cmux_layout_reducer::sidebar_doc::{PINNED_SECTION_ID, WorkspaceRef};
use serde_json::{Value, json};

use super::tests::{Session, empty_workspace, error_code, mutate, read, send};
use crate::mux::*;
use crate::surface::SurfaceOptions;

/// The workspace's item in the document, and whether it is pinned there: a row of
/// the Pinned band, or a member pinned inside its group.
fn item(mux: &Arc<Mux>, workspace: &str) -> (String, bool) {
    mux.read_registry_state(|connection| {
        let local = super::values::local_registry_id(connection)?;
        super::sidebar_doc_store::with_doc(connection, |doc| {
            let item = doc.workspace_item(&WorkspaceRef::new(&local, workspace)).unwrap();
            let band = item.section == PINNED_SECTION_ID && item.parent.is_none();
            Ok((item.id.clone(), band || item.pinned_in_group()))
        })
    })
    .unwrap()
}

/// The stored document: its sections and items as `sidebar.get` reads them.
fn document(mux: &Arc<Mux>) -> Value {
    let doc = read(mux, "sidebar.get", json!({}));
    json!({"sections": doc["sections"], "items": doc["items"]})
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
    // A member is pinned inside its group: it stays a member (pinning-DESIGN.md rule 3).
    let sidebar_item = item(&mux, &workspace).0;
    mutate(&mux, "sidebar.pin", json!({"items": [sidebar_item]}), "palette-pin");
    assert_eq!(row(&mux, &workspace)["pinned"], true);
    assert_eq!(row(&mux, &workspace)["group_id"], group);
    assert_eq!(row(&mux, &workspace)["group_name"], "Work");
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
    assert_eq!(row(&mux, &workspace)["group_id"], group, "pinned inside its group after a reopen");
    assert_eq!(row(&mux, &first)["pinned"], true);
    assert_eq!(row(&mux, &first)["group_id"], Value::Null);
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
    assert_eq!(row["group_id"], group_id, "a pinned member stays in its group: {row}");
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
    );
    assert_eq!(error_code(conflict), "idempotency.conflict");
}

/// A pin inside a group is stored on the member (`extra.pinned`), and the daemon
/// opens the document as it was written. Every open used to clear that mark, so a
/// pin inside a group could not outlive a relaunch. A document written under the
/// rule of 2026-11-23 holds no marked member, only band rows that left their
/// group: it opens unchanged too.
#[test]
fn a_stored_pin_inside_a_group_is_kept_when_the_daemon_opens_again() {
    let session = Session::new("pin-in-group-reopen");
    let mux = session.open();
    let loose = empty_workspace(&mux, "loose");
    let member = empty_workspace(&mux, "member");
    let left = empty_workspace(&mux, "left the group");
    let group =
        mutate(&mux, "workspace_group.create", json!({"name": "Work"}), "group")["id"].clone();
    for (workspace, key) in [(&member, "place-member"), (&left, "place-left")] {
        mutate(&mux, "workspace.place", json!({"workspace": workspace, "group": group}), key);
    }
    // The band, and in it a row that left the group (what Pin on a member wrote before).
    mutate(&mux, "sidebar.pin", json!({"items": [item(&mux, &loose).0]}), "pin-loose");
    mutate(
        &mux,
        "sidebar.move",
        json!({"items": [item(&mux, &left).0], "to": {"section": PINNED_SECTION_ID}}),
        "to-band",
    );
    // The pin inside the group, as the document stores it.
    let id = item(&mux, &member).0;
    let mut stored = document(&mux)["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|entry| entry["id"] == id.as_str())
        .unwrap()
        .clone();
    stored["extra"]["pinned"] = json!(true);
    mutate(&mux, "sidebar.apply", json!({"ops": [{"op": "item.put", "item": stored}]}), "store");
    assert_eq!(row(&mux, &member)["pinned"], true);
    assert_eq!(row(&mux, &member)["group_id"], group);
    let before = document(&mux);

    mux.shutdown();
    drop(mux);
    let mux = session.open();
    assert_eq!(document(&mux), before, "the document opens as it was written");
    assert_eq!(row(&mux, &member)["pinned"], true, "the pin inside the group is still there");
    assert_eq!(row(&mux, &member)["group_id"], group, "and the row is still in its group");
    assert_eq!(row(&mux, &left)["pinned"], true, "a band row that left its group stays a band row");
    assert_eq!(row(&mux, &left)["group_id"], Value::Null);
    mux.shutdown();
}

/// Every personal row in personal order: the workspace's public id (its key when it has
/// none) and whether it is in a group.
fn personal_rows(mux: &Arc<Mux>) -> Vec<(String, bool)> {
    mux.read_registry_state(|connection| {
        let mut statement = connection.prepare(
            "SELECT workspace_key, group_id IS NOT NULL FROM personal_workspaces
             ORDER BY position, session_id, workspace_key",
        )?;
        let rows = statement
            .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, bool>(1)?)))?
            .collect::<Result<Vec<_>, _>>()?;
        rows.into_iter()
            .map(|(key, grouped)| {
                let id = super::values::workspace_public_id_for_key(connection, &key)?;
                Ok((id.unwrap_or(key), grouped))
            })
            .collect()
    })
    .unwrap()
}

/// Classic import's order (ClassicUpgradeSimulationTests.groupedPinsKeepTheirSavedOrderBeforeUnpinnedMembers):
/// each workspace is pinned first, then placed right after its group's last member in
/// the personal order, with loose rows between the members. Pinned members list first;
/// both the pinned and the unpinned members keep the order they were placed in.
#[test]
fn group_members_placed_after_a_pin_keep_their_order() {
    let session = Session::new("pin-in-group-import-order");
    let mux = session.open();
    let group =
        mutate(&mux, "workspace_group.create", json!({"name": "Work"}), "group")["id"].clone();
    let saved = [
        ("member first", true, false),
        ("loose first", false, false),
        ("pin first", true, true),
        ("member second", true, false),
        ("loose second", false, false),
        ("pin second", true, true),
    ];
    for (name, member, pinned) in saved {
        let workspace = empty_workspace(&mux, name);
        if pinned {
            mutate(
                &mux,
                "workspace.update",
                json!({"workspace": workspace, "pinned": true}),
                &format!("pin-{name}"),
            );
        }
        let place = if member {
            // The app's index: right after the group's last member among the other rows
            // (PersonalStore.index(afterLastMemberOf:)).
            let others: Vec<(String, bool)> =
                personal_rows(&mux).into_iter().filter(|(id, _)| *id != workspace).collect();
            let index = others.iter().rposition(|(_, grouped)| *grouped).map(|at| at + 1);
            let mut place = json!({"workspace": workspace, "group": group});
            if let Some(index) = index {
                place["index"] = json!(index);
            }
            place
        } else {
            // A loose one leaves the group its create put it in, as the import does (#37161).
            json!({"workspace": workspace, "group": null})
        };
        mutate(&mux, "workspace.place", place, &format!("place-{name}"));
    }
    let shown: Vec<String> = read(&mux, "workspace.list", json!({}))
        .as_array()
        .unwrap()
        .iter()
        .filter(|row| row["group_id"] == group)
        .map(|row| row["name"].as_str().unwrap().to_string())
        .collect();
    assert_eq!(shown, ["pin first", "pin second", "member first", "member second"]);
    mux.shutdown();
}
