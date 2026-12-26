//! The phone's Pinned is the Mac's Pinned section: the workspaces at the top level of the Pinned
//! band, in their order. A workspace pinned inside a group stays in its group (marked, first in the
//! group's sort); a pinned group's members list under their group, above the Mac's section. The
//! shape of a Mac whose iPhone listed a pinned group's members as pinned, ahead of the real pins.

use std::collections::HashMap;
use std::sync::Arc;

use cmux_layout_reducer::sidebar_doc::{
    Body, Doc, Item, PINNED_IN_GROUP_KEY, Section, WorkspaceRef, machine_section_id,
};
use cmux_mobile_workspaces_list::order::{Entry, LiveRow, mac_order};
use serde_json::Value;

const SESSION: &str = "s";

fn ws(id: &str, section: &str, order: &str, parent: Option<&str>, pinned: bool) -> Item {
    let mut item = Item::new(
        &format!("itm_{id}"),
        section,
        Body::Workspace { reference: WorkspaceRef::new(SESSION, id) },
    );
    item.order = order.into();
    item.parent = parent.map(Into::into);
    if pinned {
        item.extra.insert(PINNED_IN_GROUP_KEY.into(), Value::Bool(true));
    }
    item
}

fn group(id: &str, section: &str, order: &str) -> Item {
    let body =
        Body::Group { name: id.into(), color: None, icon: None, collapsed: false, profile: None };
    let mut item = Item::new(id, section, body);
    item.order = order.into();
    item
}

/// `band`: the Pinned band's rows' keys; `group_pins`: members pinned in their machine groups.
fn doc(band: &[(&str, &str)], group_pins: &[&str]) -> Doc {
    let machine = machine_section_id(SESSION);
    let mut pinned = Section::pinned();
    pinned.order = "K".into();
    let mut section = Section::machine(SESSION);
    section.order = "U".into();
    let pin = |id: &str| group_pins.contains(&id);
    let mut items = vec![ws("closed", "sec_pinned", "W", None, false)];
    items.extend(band.iter().map(|(id, order)| ws(id, "sec_pinned", order, None, false)));
    items.extend([
        group("itm_g_launch", "sec_pinned", "e"),
        // A member's key ranks only among its siblings: "G" sorts before the band's "W".
        ws("speed", "sec_pinned", "G", Some("itm_g_launch"), false),
        ws("heat", "sec_pinned", "H", Some("itm_g_launch"), false),
        ws("loose", &machine, "L", None, false),
        group("itm_g_feedback", &machine, "M"),
        ws("gmail", &machine, "V", Some("itm_g_feedback"), pin("gmail")),
        ws("other", &machine, "W", Some("itm_g_feedback"), pin("other")),
        group("itm_g_ios", &machine, "N"),
        ws("tail", &machine, "0", Some("itm_g_ios"), false),
        ws("composer", &machine, "1l", Some("itm_g_ios"), pin("composer")),
    ]);
    Doc::from_parts(1, vec![pinned, section], items)
}

fn live() -> Vec<LiveRow> {
    ["appstore", "browser", "speed", "heat", "loose", "gmail", "other", "tail", "composer"]
        .into_iter()
        .map(|id| LiveRow {
            id: Arc::from(format!("k-{id}")),
            resource: Some(Arc::from(id)),
            title: Arc::from(id),
            last_activity: None,
        })
        .collect()
}

fn pinned(doc: &Doc) -> Vec<String> {
    mac_order(SESSION, Some(doc), &live(), &HashMap::new())
        .pinned
        .iter()
        .map(|id| id.trim_start_matches("k-").to_owned())
        .collect()
}

const BAND: [(&str, &str); 2] = [("appstore", "WW"), ("browser", "X")];

#[test]
fn pinned_is_only_the_band_rows_at_the_top_level() {
    assert_eq!(pinned(&doc(&BAND, &["gmail", "composer"])), ["appstore", "browser"]);
}

#[test]
fn a_pin_inside_a_group_never_lists_in_pinned() {
    assert_eq!(pinned(&doc(&BAND, &[])), ["appstore", "browser"]);
    assert_eq!(pinned(&doc(&BAND, &["gmail", "other", "composer"])), ["appstore", "browser"]);
}

#[test]
fn reordering_the_band_reorders_pinned() {
    assert_eq!(
        pinned(&doc(&[("appstore", "Y"), ("browser", "X")], &["gmail", "composer"])),
        ["browser", "appstore"]
    );
}

#[test]
fn group_pins_stay_in_their_groups_and_a_pinned_groups_members_list_under_it() {
    let doc = doc(&BAND, &["gmail", "composer"]);
    let order = mac_order(SESSION, Some(&doc), &live(), &HashMap::new());
    let rows: Vec<String> = order
        .rows
        .iter()
        .map(|entry| match entry {
            Entry::Group { item, .. } => format!("[{item}]"),
            Entry::Workspace { id, group, .. } => {
                format!("{}{}", id.trim_start_matches("k-"), if group.is_some() { "@" } else { "" })
            }
        })
        .collect();
    assert_eq!(
        rows,
        [
            "[itm_g_launch]",
            "speed@",
            "heat@",
            "loose",
            "[itm_g_feedback]",
            "gmail@",
            "other@",
            "[itm_g_ios]",
            "tail@",
            "composer@"
        ]
    );
}

/// Another machine's list may hold a workspace of this Mac: the phone still lists it.
#[test]
fn a_workspace_another_machines_list_holds_still_lists() {
    let box_section = Section::machine("box");
    let items = vec![ws("loose", &machine_section_id("box"), "L", None, false)];
    let doc = Doc::from_parts(1, vec![Section::machine(SESSION), box_section], items);
    let order = mac_order(SESSION, Some(&doc), &live(), &HashMap::new());
    assert!(
        order
            .rows
            .iter()
            .any(|row| matches!(row, Entry::Workspace { id, .. } if &**id == "k-loose"))
    );
}
