//! An old-way write of a group that names no place leaves the group's item
//! where the sidebar document has it (`sidebar_doc_slot`).
//!
//! Seen 2026-12-09: a group folded from the command line
//! (`cmux workspace group update --collapse`) left its place in the sidebar
//! at the fold's own commit, and a row dropped beside it afterwards showed
//! somewhere else than where it was let go.

use cmux_layout_reducer::sidebar_doc::group_item_id;
use rusqlite::Connection;
use serde_json::json;

use super::tests::{Session, changes_after, empty_workspace, mutate, read, revision, send};
use crate::mux::*;
use crate::state::prelude::*;
use crate::user_settings::NewWorkspacePlacement;

/// One top-level sidebar item: its order key and the label it has here.
type Shown = Vec<(String, &'static str)>;

fn home(mux: &Arc<Mux>) -> String {
    send(mux, "workspace.ensure_home", json!({}), Some("connect")).unwrap()["value"]["workspace_id"]
        .as_str()
        .unwrap()
        .to_string()
}

fn group(mux: &Arc<Mux>, params: Value, key: &str) -> String {
    mutate(mux, "workspace_group.create", params, key)["id"].as_str().unwrap().to_string()
}

/// The top-level sidebar items named in `names` (a workspace id or a group's
/// item id, each with a label), in document order.
fn shown(mux: &Arc<Mux>, names: &[(&str, &'static str)]) -> Shown {
    let doc = read(mux, "sidebar.get", json!({}));
    let mut items: Shown = doc["items"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|item| item["parent"].is_null())
        .filter_map(|item| {
            let id = if item["body"]["type"] == "workspace" {
                item["body"]["ref"]["workspace_id"].as_str()?
            } else {
                item["id"].as_str()?
            };
            let (_, label) = names.iter().find(|(known, _)| *known == id)?;
            Some((item["order"].as_str()?.to_string(), *label))
        })
        .collect();
    items.sort();
    items
}

fn labels(items: &Shown) -> Vec<&'static str> {
    items.iter().map(|(_, label)| *label).collect()
}

/// The order key of the item labelled `label`.
fn key(items: &Shown, label: &str) -> String {
    let found = items.iter().find(|(_, known)| *known == label);
    found.map(|(key, _)| key.clone()).unwrap_or_else(|| panic!("{label} is not shown: {items:?}"))
}

/// A document item by `id`.
fn item(mux: &Arc<Mux>, id: &str) -> Value {
    let doc = read(mux, "sidebar.get", json!({}));
    let found = doc["items"].as_array().unwrap().iter().find(|item| item["id"] == id).cloned();
    found.unwrap_or_else(|| panic!("no sidebar item {id}"))
}

/// The document item of `workspace`.
fn row(mux: &Arc<Mux>, workspace: &str) -> Value {
    let doc = read(mux, "sidebar.get", json!({}));
    let shows = |item: &&Value| item["body"]["ref"]["workspace_id"] == workspace;
    let found = doc["items"].as_array().unwrap().iter().find(shows).cloned();
    found.unwrap_or_else(|| panic!("no sidebar item for {workspace}"))
}

/// Whether the commits after `revision` published a sidebar item that names `id`.
fn published(mux: &Mux, revision: u64, id: &str) -> bool {
    changes_after(mux, revision)
        .iter()
        .any(|change| change["resource"] == "sidebar_item" && change.to_string().contains(id))
}

/// Two groups made with no place stand first below Home, the newer one
/// first, and share one slot in the old order: "right before the row after
/// Home". Following a fold of the older one by that slot put it right under
/// Home, over the newer one. A fold, a name, a color and an icon change those
/// and leave the place.
#[test]
fn an_old_way_write_that_names_no_place_leaves_the_group_where_it_is() {
    let session = Session::new("old-write-fold");
    let mux = session.open();
    let home = home(&mux);
    let (a, b) = {
        let _bottom = NewWorkspacePlacement::Bottom.set_for_test();
        (empty_workspace(&mux, "a"), empty_workspace(&mux, "b"))
    };
    let _top = NewWorkspacePlacement::Top.set_for_test();
    let g1 = group(&mux, json!({"name": "G1"}), "g1");
    let g2 = group(&mux, json!({"name": "G2"}), "g2");
    let (i1, i2) = (group_item_id(&g1), group_item_id(&g2));
    let names = [
        (home.as_str(), "home"),
        (a.as_str(), "a"),
        (b.as_str(), "b"),
        (i1.as_str(), "G1"),
        (i2.as_str(), "G2"),
    ];
    let before = shown(&mux, &names);
    assert_eq!(labels(&before), ["home", "G2", "G1", "a", "b"], "the scene: {before:?}");

    // What `cmux workspace group update` sends.
    let writes = [
        (json!({"collapsed": true}), "fold"),
        (json!({"name": "Renamed"}), "name"),
        (json!({"color": "#225588"}), "color"),
        (json!({"icon": "folder.fill"}), "icon"),
    ];
    for (mut params, what) in writes {
        params["workspace_group"] = json!(g1);
        mutate(&mux, "workspace_group.update", params, what);
        assert_eq!(shown(&mux, &names), before, "{what}: the group left its place");
    }
    let body = item(&mux, &i1)["body"].clone();
    assert_eq!(body["collapsed"], true, "the fold did not reach the document: {body}");
    assert_eq!(body["name"], "Renamed", "the name did not reach the document: {body}");
    mux.shutdown();
}

/// The sequence seen in an app, at the daemon: two groups made from the
/// command line, the older one folded from the command line, then a row let
/// go right before it. The fold moved the group over the newer one (third at
/// the top level to second), and the list showed that only at the drop. The
/// fold leaves it, and the dropped row lands before it, both groups still in
/// their places.
#[test]
fn a_group_folded_the_old_way_stays_and_a_row_dropped_before_it_lands_there() {
    let session = Session::new("old-write-drop");
    let mux = session.open();
    let home = home(&mux);
    let (a, b) = {
        let _bottom = NewWorkspacePlacement::Bottom.set_for_test();
        (empty_workspace(&mux, "a"), empty_workspace(&mux, "b"))
    };
    let _top = NewWorkspacePlacement::Top.set_for_test();
    let g1 = group(&mux, json!({"name": "G1"}), "g1");
    let g2 = group(&mux, json!({"name": "G2"}), "g2");
    let (i1, i2) = (group_item_id(&g1), group_item_id(&g2));
    let names = [
        (home.as_str(), "home"),
        (a.as_str(), "a"),
        (b.as_str(), "b"),
        (i1.as_str(), "G1"),
        (i2.as_str(), "G2"),
    ];
    let before = shown(&mux, &names);
    assert_eq!(labels(&before), ["home", "G2", "G1", "a", "b"], "the scene: {before:?}");

    let fold = json!({"workspace_group": g1, "collapsed": true});
    mutate(&mux, "workspace_group.update", fold, "fold");
    assert_eq!(item(&mux, &i1)["body"]["collapsed"], true, "the fold did not reach the document");
    assert_eq!(shown(&mux, &names), before, "the fold moved the group");

    // The drop: one move of the row to right before the group.
    let dropped = row(&mux, &b);
    let to = json!({"section": dropped["section"], "before": i1});
    mutate(&mux, "sidebar.move", json!({"items": [dropped["id"]], "to": to}), "drop");
    let after = shown(&mux, &names);
    assert_eq!(
        labels(&after),
        ["home", "G2", "b", "G1", "a"],
        "the row is not where it was dropped"
    );
    for still in ["G1", "G2"] {
        assert_eq!(key(&after, still), key(&before, still), "the drop moved {still}");
    }
    mux.shutdown();
}

/// A write that names a group's place still moves it, it alone, and reaches
/// a client that follows the session's events: the group moved in the group
/// order (after the loose rows, where groups with no slot stand in that
/// order), and the group given a slot among the loose rows.
#[test]
fn a_write_of_a_groups_place_moves_that_group_and_no_other() {
    let _bottom = NewWorkspacePlacement::Bottom.set_for_test();
    let session = Session::new("old-write-slot");
    let mux = session.open();
    let home = home(&mux);
    let a = empty_workspace(&mux, "a");
    let b = empty_workspace(&mux, "b");
    let g1 = group(&mux, json!({"name": "G1", "index": 0}), "g1");
    let g2 = group(&mux, json!({"name": "G2", "index": 1}), "g2");
    let g3 = group(&mux, json!({"name": "G3", "index": 2}), "g3");
    let (i1, i2, i3) = (group_item_id(&g1), group_item_id(&g2), group_item_id(&g3));
    let names = [
        (home.as_str(), "home"),
        (a.as_str(), "a"),
        (b.as_str(), "b"),
        (i1.as_str(), "G1"),
        (i2.as_str(), "G2"),
        (i3.as_str(), "G3"),
    ];
    let made = shown(&mux, &names);
    assert_eq!(labels(&made), ["home", "a", "b", "G1", "G2", "G3"], "the scene: {made:?}");

    let before = revision(&mux);
    mutate(&mux, "workspace_group.move", json!({"workspace_group": g3, "index": 0}), "g3-first");
    let moved = shown(&mux, &names);
    assert_eq!(labels(&moved), ["home", "a", "b", "G3", "G1", "G2"], "the group order: {moved:?}");
    for still in ["G1", "G2"] {
        assert_eq!(key(&moved, still), key(&made, still), "{still} was placed again by the move");
    }
    assert!(published(&mux, before, &i3), "the move published no sidebar item for the group");

    let before = revision(&mux);
    let slot = json!({"workspace_group": g1, "top_index": 1});
    mutate(&mux, "workspace_group.update", slot, "g1-before-a");
    let slotted = shown(&mux, &names);
    assert_eq!(labels(&slotted), ["home", "G1", "a", "b", "G3", "G2"], "the slot: {slotted:?}");
    for still in ["G2", "G3"] {
        assert_eq!(
            key(&slotted, still),
            key(&moved, still),
            "{still} was placed again by the slot"
        );
    }
    assert!(published(&mux, before, &i1), "the slot published no sidebar item for the group");
    mux.shutdown();
}

/// A group made with no place goes first below Home and takes index 0 of
/// the group order, which renumbers every group. Each of those was placed
/// again by its old slot. They keep their places, under a row made since.
#[test]
fn a_new_group_places_itself_and_no_group_made_before_it() {
    let session = Session::new("old-write-create");
    let mux = session.open();
    let home = home(&mux);
    let (a, b) = {
        let _bottom = NewWorkspacePlacement::Bottom.set_for_test();
        (empty_workspace(&mux, "a"), empty_workspace(&mux, "b"))
    };
    let _top = NewWorkspacePlacement::Top.set_for_test();
    let g1 = group(&mux, json!({"name": "G1"}), "g1");
    let g2 = group(&mux, json!({"name": "G2"}), "g2");
    let n = empty_workspace(&mux, "n");
    let (i1, i2) = (group_item_id(&g1), group_item_id(&g2));
    let names = [
        (home.as_str(), "home"),
        (a.as_str(), "a"),
        (b.as_str(), "b"),
        (n.as_str(), "n"),
        (i1.as_str(), "G1"),
        (i2.as_str(), "G2"),
    ];
    let before = shown(&mux, &names);
    assert_eq!(labels(&before), ["home", "n", "G2", "G1", "a", "b"], "the scene: {before:?}");

    let i3 = group_item_id(&group(&mux, json!({"name": "G3"}), "g3"));
    let mut all = names.to_vec();
    all.push((i3.as_str(), "G3"));
    let after = shown(&mux, &all);
    assert_eq!(labels(&after), ["home", "G3", "n", "G2", "G1", "a", "b"], "{after:?}");
    for still in ["G1", "G2", "n"] {
        assert_eq!(
            key(&after, still),
            key(&before, still),
            "{still} was placed again by the create"
        );
    }
    mux.shutdown();
}

/// The marks, at the store. A group's fold, name, color, icon, room and
/// place in the group order mark the group; its insert, its slot and its pin
/// mark its place too, and so does the move's own mark. A store that an
/// older binary wrote has no slot triggers: the open that makes them marks
/// the place of every group that waits to be followed, once.
#[test]
fn a_place_is_marked_by_a_write_that_names_it_and_waiting_marks_are_carried_over_once() {
    let connection = Connection::open_in_memory().unwrap();
    connection
        .execute_batch(
            "CREATE TABLE personal_workspaces (
               session_id TEXT, workspace_key TEXT, group_id TEXT, position INTEGER);
             CREATE TABLE personal_groups (
               group_id TEXT PRIMARY KEY, profile_id TEXT, name TEXT, color TEXT, icon TEXT,
               collapsed INTEGER DEFAULT 0, pinned INTEGER DEFAULT 0, top_position INTEGER,
               position INTEGER);
             CREATE TABLE workspace_presentation (workspace_key TEXT, pinned INTEGER);",
        )
        .unwrap();
    let tx = connection.unchecked_transaction().unwrap();
    let marks = || -> Vec<String> {
        let mut statement =
            tx.prepare("SELECT kind || ':' || a FROM sidebar_doc_dirty ORDER BY kind, a").unwrap();
        let rows = statement.query_map([], |row| row.get(0)).unwrap();
        let marks = rows.collect::<Result<Vec<String>, _>>().unwrap();
        super::sidebar_doc_sync::clear_dirty(&tx).unwrap();
        marks
    };
    let update = |write: &str| {
        tx.execute(&format!("UPDATE personal_groups SET {write} WHERE group_id = 'g'"), [])
            .unwrap();
    };
    super::sidebar_doc_sync::create_triggers(&tx).unwrap();
    tx.execute("INSERT INTO personal_groups(group_id, name, position) VALUES('g', 'G', 0)", [])
        .unwrap();
    assert_eq!(marks(), ["group:g", "slot:g"], "an insert");
    for write in
        ["collapsed = 1", "name = 'N'", "color = 'blue'", "icon = 'star'", "profile_id = 'p'"]
    {
        update(write);
        assert_eq!(marks(), ["group:g"], "{write}");
    }
    update("position = 4");
    assert_eq!(marks(), ["group:g"], "a renumbered group");
    for write in ["top_position = 7", "pinned = 1"] {
        update(write);
        assert_eq!(marks(), ["group:g", "slot:g"], "{write}");
    }
    super::sidebar_doc_slot::mark_slot(&tx, "g").unwrap();
    assert_eq!(marks(), ["slot:g"], "the moved group's own mark");

    // A store an older binary wrote: no slot triggers, and a write waits.
    tx.execute_batch(
        "DROP TRIGGER sidebar_doc_group_slot_insert; DROP TRIGGER sidebar_doc_group_slot_update;",
    )
    .unwrap();
    update("top_position = 9");
    super::sidebar_doc_sync::create_triggers(&tx).unwrap();
    assert_eq!(marks(), ["group:g", "slot:g"], "the open that makes the triggers");
    // A later open carries nothing over.
    update("collapsed = 0");
    super::sidebar_doc_sync::create_triggers(&tx).unwrap();
    assert_eq!(marks(), ["group:g"], "a later open");
}
