//! Making a workspace never changes whether a group is archived, and a new
//! workspace never lands inside an archived group (user, 2026-12-09, on a group
//! that came back after a new workspace: "it incorrectly made the group itself
//! unarchived").
//!
//! With a member of an archived group as the current workspace, a create
//! named that group as its place (`top`: first in it, `afterCurrent`: right
//! after the member) and the document woke the group for the live row, even
//! when the app moved the row out again a moment later. The new workspace
//! goes where the setting puts a top-level row at the group's place instead:
//! `top` first in the section, `afterCurrent` beside the group (the last
//! unarchived row of its list: archived rows list after every other), `bottom`
//! last. The group stays archived, by its header and by its members.

use serde_json::{Value, json};

use super::tests::{Session, empty_workspace, mutate, send};
use crate::mux::*;
use crate::state::prelude::*;
use crate::user_settings::NewWorkspacePlacement;

/// Home, the loose rows `a` and `b`, and the group Old with `m1` and `m2`.
struct Rows {
    mux: Arc<Mux>,
    home: String,
    a: String,
    b: String,
    m1: String,
    m2: String,
    /// The group's document item.
    group: String,
}

/// How the group came to be archived.
#[derive(Clone, Copy, PartialEq)]
enum Archived {
    /// Archive Group: the header is archived, its members ride with it.
    Whole,
    /// Each member archived by itself; the group followed its members.
    ByMembers,
    /// A control: the group is live.
    No,
}

fn rows(session: &Session, archived: Archived) -> Rows {
    let mux = session.open();
    let home = send(&mux, "workspace.ensure_home", json!({}), Some("connect")).unwrap()["value"]
        ["workspace_id"]
        .as_str()
        .unwrap()
        .to_string();
    // In the order made, so the fixture reads top to bottom.
    let bottom = NewWorkspacePlacement::Bottom.set_for_test();
    let [a, b, m1, m2] = ["a", "b", "m1", "m2"].map(|name| empty_workspace(&mux, name));
    drop(bottom);
    let old = mutate(&mux, "workspace_group.create", json!({"name": "Old"}), "group-old")["id"]
        .as_str()
        .unwrap()
        .to_string();
    mutate(&mux, "workspace.place", json!({"workspace": m1, "group": old}), "m1-in-old");
    mutate(&mux, "workspace.place", json!({"workspace": m2, "group": old}), "m2-in-old");
    let group = document(&mux, |doc, _| {
        crate::state::sidebar_doc_sync::group_item(doc, &old).expect("the group's item").id.clone()
    });
    let rows = Rows { mux, home, a, b, m1, m2, group };
    match archived {
        Archived::Whole => archive(&rows.mux, "archive-old", &[rows.group.clone()]),
        Archived::ByMembers => {
            archive(&rows.mux, "archive-m1", &[item(&rows.mux, &rows.m1)]);
            archive(&rows.mux, "archive-m2", &[item(&rows.mux, &rows.m2)]);
        }
        Archived::No => {}
    }
    rows
}

fn document<T>(
    mux: &Arc<Mux>,
    read: impl FnOnce(&cmux_layout_reducer::sidebar_doc::Doc, &str) -> T,
) -> T {
    mux.read_registry_state(|connection| {
        let local = crate::state::values::local_registry_id(connection)?;
        crate::state::sidebar_doc_store::with_doc(connection, |doc| Ok(read(doc, &local)))
    })
    .unwrap()
}

/// The document item of workspace `id`.
fn item(mux: &Arc<Mux>, id: &str) -> String {
    document(mux, |doc, local| {
        doc.workspace_item(&cmux_layout_reducer::sidebar_doc::WorkspaceRef::new(local, id))
            .expect("the workspace has a sidebar item")
            .id
            .clone()
    })
}

fn archive(mux: &Arc<Mux>, key: &str, items: &[String]) {
    mutate(mux, "sidebar.apply", json!({"ops": [{"op": "archive", "items": items}]}), key);
}

/// Whether the item `id` (a group's, or a workspace's by [`item`]) is archived.
fn is_archived(mux: &Arc<Mux>, id: &str) -> bool {
    document(mux, |doc, _| doc.item(id).expect("the item").archived())
}

/// The group item that holds workspace `id`, none for a top-level row.
fn group_of(mux: &Arc<Mux>, id: &str) -> Option<String> {
    let item = item(mux, id);
    document(mux, |doc, _| doc.item(&item).expect("the item").parent.clone())
}

/// This machine's top-level rows in document order: a workspace by its id, a
/// group by its item id.
fn top_level(mux: &Arc<Mux>) -> Vec<String> {
    document(mux, |doc, local| {
        let section = cmux_layout_reducer::sidebar_doc::machine_section_id(local);
        doc.list(&section, None)
            .map(|item| {
                item.body.workspace().map_or_else(|| item.id.clone(), |r| r.workspace_id.clone())
            })
            .collect()
    })
}

/// A plain `workspace.create`: Cmd-N's daemon create, the menu's, the +'s and
/// `cmux workspace new` alike.
fn create(mux: &Arc<Mux>, name: &str, placement: &str, created_by: Option<Value>) -> String {
    let mut params = json!({"name": name, "initial_content": "empty", "placement": placement});
    if let Some(created_by) = created_by {
        params["created_by"] = created_by;
    }
    mutate(mux, "workspace.create", params, &format!("create-{name}"))["workspace_id"]
        .as_str()
        .unwrap()
        .to_string()
}

/// Selects `workspace`. A key per call: the same workspace selected twice is
/// two requests, not one and its replay.
fn focus(mux: &Arc<Mux>, workspace: &str) {
    static CALLS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
    let call = CALLS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let key = format!("focus-{workspace}-{call}");
    mutate(mux, "workspace.focus", json!({"workspace": workspace}), &key);
}

/// The group is archived as it was: its header, and by which rule.
fn assert_still_archived(rows: &Rows, archived: Archived, what: &str) {
    assert!(is_archived(&rows.mux, &rows.group), "{what}: the archived group came back live");
    let by_members = document(&rows.mux, |doc, _| {
        doc.item(&rows.group).expect("the group").extra.get("archived_by").cloned()
    });
    let members_archived =
        [&rows.m1, &rows.m2].map(|id| is_archived(&rows.mux, &item(&rows.mux, id)));
    match archived {
        Archived::ByMembers => {
            assert_eq!(by_members, Some(json!("members")), "{what}: the group's archive rule");
            assert_eq!(members_archived, [true, true], "{what}: a member came back live");
        }
        _ => assert_eq!(by_members, None, "{what}: the group's archive rule"),
    }
    assert_eq!(group_of(&rows.mux, &rows.m1), Some(rows.group.clone()), "{what}: m1 left it");
    assert_eq!(group_of(&rows.mux, &rows.m2), Some(rows.group.clone()), "{what}: m2 left it");
}

/// The new workspace's place for each setting, with member `m1` of the
/// archived group current: a top-level row, where the setting puts one at the
/// group's place. The archived group is the section's last row.
fn a_create_from_a_member(session: &'static str, archived: Archived, placement: &str) {
    let session = Session::new(session);
    let rows = rows(&session, archived);
    let [home, a, b, group] = [&rows.home, &rows.a, &rows.b, &rows.group].map(String::as_str);
    assert_eq!(top_level(&rows.mux), [home, a, b, group], "the fixture");
    assert_still_archived(&rows, archived, "before the create");

    focus(&rows.mux, &rows.m1);
    assert_still_archived(&rows, archived, "selecting a member");
    let new = create(&rows.mux, "new", placement, None);

    let what = format!("a create under {placement}");
    assert_still_archived(&rows, archived, &what);
    assert_eq!(group_of(&rows.mux, &new), None, "{what} landed inside the archived group");
    let new = new.as_str();
    let expected = match placement {
        "top" => [home, new, a, b, group],
        // Beside the group: archived rows list after every other row, so
        // right above it. `bottom`: the last row that is not archived.
        _ => [home, a, b, new, group],
    };
    assert_eq!(top_level(&rows.mux), expected, "{what}");
    rows.mux.shutdown();
}

#[test]
fn a_create_at_the_top_from_a_member_of_an_archived_group_leaves_it_archived() {
    a_create_from_a_member("new-archived-top", Archived::Whole, "top");
}

#[test]
fn a_create_after_the_current_member_of_an_archived_group_leaves_it_archived() {
    a_create_from_a_member("new-archived-after", Archived::Whole, "after_current");
}

#[test]
fn a_create_at_the_bottom_from_a_member_of_an_archived_group_leaves_it_archived() {
    a_create_from_a_member("new-archived-bottom", Archived::Whole, "bottom");
}

/// A group archived member by member: its header must not read live again
/// over members that are all still archived.
#[test]
fn a_create_from_a_member_of_a_group_archived_by_its_members_leaves_it_archived() {
    a_create_from_a_member("new-archived-members-top", Archived::ByMembers, "top");
    a_create_from_a_member("new-archived-members-after", Archived::ByMembers, "after_current");
}

/// An agent's or a script's workspace follows its creator under
/// `afterCurrent`: a creator inside an archived group gives it the group's
/// place too, never a row in the group.
#[test]
fn an_agents_create_from_a_workspace_in_an_archived_group_leaves_it_archived() {
    let session = Session::new("new-archived-agent");
    let rows = rows(&session, Archived::Whole);
    focus(&rows.mux, &rows.a);
    let by = json!({"kind": "agent", "workspace": rows.m2, "session": "s-1"});
    let new = create(&rows.mux, "new", "after_current", Some(by));

    assert_still_archived(&rows, Archived::Whole, "an agent's create");
    assert_eq!(group_of(&rows.mux, &new), None, "it landed inside the archived group");
    let [home, a, b, group] = [&rows.home, &rows.a, &rows.b, &rows.group].map(String::as_str);
    assert_eq!(top_level(&rows.mux), [home, a, b, new.as_str(), group]);
    rows.mux.shutdown();
}

/// Controls: what already kept an archived group archived, and a live group,
/// whose new workspace still joins it.
#[test]
fn a_create_from_a_plain_row_leaves_an_archived_group_archived() {
    let session = Session::new("new-archived-plain");
    let rows = rows(&session, Archived::Whole);
    // A member selected, then another row: the create is placed from that row.
    focus(&rows.mux, &rows.m1);
    focus(&rows.mux, &rows.a);
    let after = create(&rows.mux, "after", "after_current", None);
    let top = create(&rows.mux, "top", "top", None);
    let bottom = create(&rows.mux, "bottom", "bottom", None);

    assert_still_archived(&rows, Archived::Whole, "creates from a plain row");
    let [home, a, b, group] = [&rows.home, &rows.a, &rows.b, &rows.group].map(String::as_str);
    assert_eq!(
        top_level(&rows.mux),
        [home, top.as_str(), a, after.as_str(), b, bottom.as_str(), group]
    );
    rows.mux.shutdown();
}

#[test]
fn a_create_from_a_member_of_a_live_group_still_joins_it() {
    let session = Session::new("new-live-group");
    let rows = rows(&session, Archived::No);
    focus(&rows.mux, &rows.m1);
    let after = create(&rows.mux, "after", "after_current", None);
    focus(&rows.mux, &rows.m1);
    let top = create(&rows.mux, "top", "top", None);

    assert!(!is_archived(&rows.mux, &rows.group));
    let members = document(&rows.mux, |doc, local| {
        let section = cmux_layout_reducer::sidebar_doc::machine_section_id(local);
        doc.list(&section, Some(rows.group.as_str()))
            .filter_map(|item| item.body.workspace().map(|r| r.workspace_id.clone()))
            .collect::<Vec<_>>()
    });
    assert_eq!(members, [top.as_str(), rows.m1.as_str(), after.as_str(), rows.m2.as_str()]);
    rows.mux.shutdown();
}
