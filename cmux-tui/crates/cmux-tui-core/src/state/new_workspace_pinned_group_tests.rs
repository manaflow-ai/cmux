//! A new workspace made from a member of a pinned group joins that group.
//!
//! A member of a pinned group is an ordinary row of its group: only a row at
//! the Pinned band's top level, or a member carrying `extra.pinned`, is
//! pinned. A create placed the new workspace against this machine's section
//! alone, and the group's members sit in `sec_pinned`, so under `top` and
//! `afterCurrent` the new one went first in the unpinned list, out of the
//! group it was made in. It goes where a new workspace made in an unpinned
//! group goes: first in the group under `top`, right below the current one
//! under `afterCurrent`. It is not pinned. A new workspace made while the
//! current one is a pinned row at the band's top level still goes first in
//! the list.

use cmux_layout_reducer::sidebar_doc::{
    Doc, Item, PINNED_SECTION_ID, UNPIN_TO_KEY, WorkspaceRef, group_item_id,
};
use serde_json::json;

use super::tests::{Session, empty_workspace, mutate, read, send};
use crate::mux::*;
use crate::state::prelude::*;
use crate::user_settings::NewWorkspacePlacement;

fn with_doc<T>(mux: &Arc<Mux>, read: impl FnOnce(&Doc, &str) -> T) -> T {
    mux.read_registry_state(|connection| {
        let local = super::values::local_registry_id(connection)?;
        super::sidebar_doc_store::with_doc(connection, |doc| Ok(read(doc, &local)))
    })
    .unwrap()
}

/// The document item of workspace `workspace`.
fn item(mux: &Arc<Mux>, workspace: &str) -> Item {
    with_doc(mux, |doc, local| doc.workspace_item(&WorkspaceRef::new(local, workspace)).cloned())
        .unwrap_or_else(|| panic!("workspace {workspace} has no sidebar item"))
}

/// Whether the document shows `item` pinned: a row at the Pinned band's top
/// level, or a member carrying `extra.pinned`.
fn pinned(item: &Item) -> bool {
    (item.section == PINNED_SECTION_ID && item.parent.is_none())
        || item.pinned_in_group()
        || item.extra.contains_key(UNPIN_TO_KEY)
}

/// The workspaces that are members of group `group`, in document order.
fn members(mux: &Arc<Mux>, group: &str) -> Vec<String> {
    with_doc(mux, |doc, _| {
        let item = doc.item(&group_item_id(group)).expect("the group has no sidebar item");
        doc.list(&item.section, Some(item.id.as_str()))
            .filter_map(|member| member.body.workspace())
            .map(|reference| reference.workspace_id.clone())
            .collect()
    })
}

/// The workspaces at the top level of this machine's section, in document
/// order: the unpinned list above its groups.
fn loose(mux: &Arc<Mux>) -> Vec<String> {
    with_doc(mux, |doc, local| {
        let section = doc.machine_section(local).expect("no machine section").id.clone();
        doc.list(&section, None)
            .filter_map(|item| item.body.workspace())
            .map(|reference| reference.workspace_id.clone())
            .collect()
    })
}

/// The personal group of workspace `id` (`workspace.placement.list`).
fn group_of(mux: &Arc<Mux>, id: &str) -> Value {
    read(mux, "workspace.placement.list", json!({}))
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["workspace"]["workspace_id"] == id)
        .map(|row| row["group_id"].clone())
        .unwrap_or(Value::Null)
}

struct Rows {
    home: String,
    w1: String,
    a1: String,
    a2: String,
    /// The pinned group PGA, an old group id.
    pga: String,
}

/// Home and loose `w1` in this machine's section; in the Pinned band, the
/// group PGA with members `a1` and `a2`.
fn rows(mux: &Arc<Mux>) -> Rows {
    let home = send(mux, "workspace.ensure_home", json!({}), Some("connect")).unwrap()["value"]
        ["workspace_id"]
        .as_str()
        .unwrap()
        .to_string();
    let bottom = NewWorkspacePlacement::Bottom.set_for_test();
    let w1 = empty_workspace(mux, "w1");
    let a1 = empty_workspace(mux, "a1");
    let a2 = empty_workspace(mux, "a2");
    drop(bottom);
    let pga = mutate(mux, "workspace_group.create", json!({"name": "PGA"}), "group-pga")["id"]
        .as_str()
        .unwrap()
        .to_string();
    mutate(mux, "workspace.place", json!({"workspace": a1, "group": pga}), "a1-in-pga");
    mutate(mux, "workspace.place", json!({"workspace": a2, "group": pga}), "a2-in-pga");
    mutate(mux, "workspace_group.update", json!({"workspace_group": pga, "pinned": true}), "pin");
    let rows = Rows { home, w1, a1, a2, pga };
    let group = with_doc(mux, |doc, _| doc.item(&group_item_id(&rows.pga)).cloned())
        .expect("the group has no sidebar item");
    assert_eq!(group.section, PINNED_SECTION_ID, "the fixture's group is not in the Pinned band");
    assert_eq!(group.parent, None, "the fixture's group is not at the band's top level");
    assert_eq!(members(mux, &rows.pga), [rows.a1.as_str(), rows.a2.as_str()]);
    assert_eq!(loose(mux), [rows.home.as_str(), rows.w1.as_str()]);
    assert!(!pinned(&item(mux, &rows.a1)), "a member of a pinned group reads pinned");
    rows
}

fn focus(mux: &Arc<Mux>, workspace: &str) {
    mutate(mux, "workspace.focus", json!({"workspace": workspace}), &format!("focus-{workspace}"));
}

#[test]
fn top_from_a_member_of_a_pinned_group_is_first_in_that_group_and_not_pinned() {
    let session = Session::new("new-in-pinned-group-top");
    let mux = session.open();
    let rows = rows(&mux);
    let _top = NewWorkspacePlacement::Top.set_for_test();
    focus(&mux, &rows.a2);
    let n1 = empty_workspace(&mux, "n1");

    assert_eq!(
        members(&mux, &rows.pga),
        [n1.as_str(), rows.a1.as_str(), rows.a2.as_str()],
        "the new workspace is not first in the pinned group it was made in"
    );
    assert_eq!(
        loose(&mux),
        [rows.home.as_str(), rows.w1.as_str()],
        "the new workspace went to the unpinned list"
    );
    assert!(!pinned(&item(&mux, &n1)), "the new workspace is pinned");
    assert_eq!(group_of(&mux, &n1), json!(rows.pga), "its personal row did not follow it");

    // The next one, made from the new one, stays in the group too.
    focus(&mux, &n1);
    let n2 = empty_workspace(&mux, "n2");
    let expected = [n2.as_str(), n1.as_str(), rows.a1.as_str(), rows.a2.as_str()];
    assert_eq!(members(&mux, &rows.pga), expected);
    assert!(!pinned(&item(&mux, &n2)), "the next new workspace is pinned");

    drop(mux);
    let mux = session.open();
    assert_eq!(members(&mux, &rows.pga), expected, "a reopened session lost the group's rows");
    assert_eq!(loose(&mux), [rows.home.as_str(), rows.w1.as_str()]);
    mux.shutdown();
}

#[test]
fn after_current_from_a_member_of_a_pinned_group_is_right_below_it_and_not_pinned() {
    let session = Session::new("new-in-pinned-group-after");
    let mux = session.open();
    let rows = rows(&mux);
    let _after = NewWorkspacePlacement::AfterCurrent.set_for_test();
    focus(&mux, &rows.a1);
    let n1 = empty_workspace(&mux, "n1");

    assert_eq!(
        members(&mux, &rows.pga),
        [rows.a1.as_str(), n1.as_str(), rows.a2.as_str()],
        "the new workspace is not right below the current one in its pinned group"
    );
    assert_eq!(
        loose(&mux),
        [rows.home.as_str(), rows.w1.as_str()],
        "the new workspace went to the unpinned list"
    );
    assert!(!pinned(&item(&mux, &n1)), "the new workspace is pinned");
    assert_eq!(group_of(&mux, &n1), json!(rows.pga), "its personal row did not follow it");
    mux.shutdown();
}

/// Unchanged: a pinned row at the band's top level is no group to join, so a
/// new workspace made from it goes first in the list (below Home), unpinned.
#[test]
fn a_new_workspace_made_from_a_pinned_row_still_goes_first_in_the_list() {
    for (placement, name) in [
        (NewWorkspacePlacement::Top, "new-from-pinned-row-top"),
        (NewWorkspacePlacement::AfterCurrent, "new-from-pinned-row-after"),
    ] {
        let session = Session::new(name);
        let mux = session.open();
        let rows = rows(&mux);
        mutate(&mux, "workspace.update", json!({"workspace": rows.w1, "pinned": true}), "pin-w1");
        assert!(pinned(&item(&mux, &rows.w1)), "the fixture's row is not pinned");
        let _placement = placement.set_for_test();
        focus(&mux, &rows.w1);
        let n1 = empty_workspace(&mux, "n1");

        assert_eq!(loose(&mux), [rows.home.as_str(), n1.as_str()], "{placement:?}");
        assert_eq!(members(&mux, &rows.pga), [rows.a1.as_str(), rows.a2.as_str()], "{placement:?}");
        assert!(!pinned(&item(&mux, &n1)), "{placement:?}: the new workspace is pinned");
        mux.shutdown();
    }
}
