//! The sidebar's drop table under Position = State: dragging a workspace or group into `sec_pinned` pins it,
//! dragging it out to its machine section unpins it, and dragging a pinned workspace into a group keeps its pin
//! (`extra.pinned`). Non-Pinned top-region sections (Top / Add to Top) remain isolated. One test per source kind.

use std::collections::BTreeMap;

use super::accept::{self, Acceptance};
use super::project::{ProjectedSection, project};
use super::reduce::{apply_in_place, check};
use super::view::{LiveWorkspace, Row, ViewRequest, view};
use super::*;
use crate::sidebar_drop_geometry as geometry;

const A: &str = "mini";
/// A second machine and its one workspace: with two machines each machine section draws its header row.
const B: &str = "other";
const OTHER: &str = "o1";

const PLAIN: [&str; 3] = ["w1", "w2", "w3"];
const PINNED: [&str; 2] = ["p1", "p2"];
/// The unpinned open group and its members.
const GROUP: &str = "grp_open";
const GROUP_MEMBERS: [&str; 2] = ["g1", "g2"];
/// The unpinned group with no member.
const EMPTY: &str = "grp_empty";
/// The unpinned group drawn folded, and its member.
const FOLDED: &str = "grp_folded";
/// The pinned groups: the first with members, the second after it in the band.
const PINNED_GROUP: &str = "grp_pinned";
const PINNED_MEMBERS: [&str; 2] = ["m1", "m2"];
const LAST_PINNED_GROUP: &str = "grp_pinned_last";

fn minter() -> impl FnMut() -> ItemId {
    let mut n = 0;
    move || {
        n += 1;
        format!("itm_minted_{n}")
    }
}

fn ws(id: &str) -> ItemId {
    workspace_item_id(&WorkspaceRef::new(A, id))
}

fn all_workspaces() -> Vec<&'static str> {
    let mut ids = Vec::new();
    ids.extend(PINNED);
    ids.extend(PINNED_MEMBERS);
    ids.push("n1");
    ids.extend(GROUP_MEMBERS);
    ids.push("f1");
    ids.extend(PLAIN);
    ids
}

fn group(id: &str, items: Vec<ItemId>) -> Op {
    Op::GroupCreate {
        id: Some(id.into()),
        name: id.into(),
        color: None,
        icon: None,
        profile: None,
        items,
        to: Some(Target { section: machine_section_id(A), ..Target::default() }),
    }
}

fn apply(doc: &mut Doc, ops: &[Op]) {
    apply_in_place(doc, ops, &mut minter()).unwrap_or_else(|refusal| panic!("refused: {refusal}"));
}

/// The band: p1, p2, the pinned group (m1, m2), the last pinned group (n1). The list: w1, the open group (g1,
/// g2), the empty group, the folded group (f1), w2, w3. Then the other machine's section: o1.
fn fixture() -> Doc {
    let mut orders = order_key::spread(2).into_iter();
    let sections = [A, B].map(|session| {
        let mut section = Section::machine(session);
        section.order = orders.next().unwrap_or_default();
        section
    });
    let mut doc = Doc::from_parts(1, sections.to_vec(), vec![]);
    let refs = all_workspaces().into_iter().map(|id| WorkspaceRef::new(A, id)).collect();
    apply(
        &mut doc,
        &[
            Op::Adopt { refs, to: None },
            Op::Adopt { refs: vec![WorkspaceRef::new(B, OTHER)], to: None },
        ],
    );
    apply(
        &mut doc,
        &[
            Op::Pin { items: PINNED.map(ws).to_vec() },
            group(PINNED_GROUP, PINNED_MEMBERS.map(ws).to_vec()),
            Op::Pin { items: vec![PINNED_GROUP.into()] },
            group(LAST_PINNED_GROUP, vec![ws("n1")]),
            Op::Pin { items: vec![LAST_PINNED_GROUP.into()] },
            group(GROUP, GROUP_MEMBERS.map(ws).to_vec()),
            group(EMPTY, vec![]),
            group(FOLDED, vec![ws("f1")]),
        ],
    );
    let section = machine_section_id(A);
    let after =
        |item: ItemId| Target { section: section.clone(), after: Some(item), ..Target::default() };
    apply(
        &mut doc,
        &[
            Op::Move { items: vec![GROUP.into()], to: after(ws("w1")) },
            Op::Move { items: vec![EMPTY.into()], to: after(GROUP.into()) },
            Op::Move { items: vec![FOLDED.into()], to: after(EMPTY.into()) },
        ],
    );
    check(&doc).expect("the fixture passes the invariants");
    doc
}

fn rows(doc: &Doc) -> Vec<Row> {
    let live = all_workspaces()
        .into_iter()
        .map(|id| (A, id))
        .chain([(B, OTHER)])
        .map(|(session, id)| LiveWorkspace {
            session_id: session.into(),
            workspace_id: id.into(),
            title: None,
        })
        .collect();
    view(doc, &ViewRequest { live, collapsed: Some(vec![FOLDED.into()]), ..ViewRequest::default() })
}

/// The acceptance of every row for a drag of `items`.
fn table(doc: &Doc, items: &[ItemId]) -> BTreeMap<String, Acceptance> {
    accept::drag_begin(doc, &rows(doc), items)
}

/// Asserts the gaps beside `row` (`sides`) and the drop into it (`into`) for the drag `table` is of.
#[track_caller]
fn cell(table: &BTreeMap<String, Acceptance>, row: &str, sides: bool, into: bool, cell: &str) {
    let got = table.get(row).unwrap_or_else(|| panic!("{cell}: no row {row}"));
    assert_eq!((got.before, got.after), (sides, sides), "{cell}: beside {row}: {got:?}");
    assert_eq!(got.into, into, "{cell}: into {row}: {got:?}");
    if !sides && !into {
        assert_eq!(got.refusal.as_deref(), Some("pinned"), "{cell}: {row} says why");
    }
}

/// Every same-machine workspace (pinned, unpinned, or inside a group) can land anywhere in Pinned,
/// any same-machine group (pinned or unpinned), or its machine list.
fn workspace_cells(table: &BTreeMap<String, Acceptance>, source: &str) {
    let rows: [(&str, bool, bool, &str); 11] = [
        ("w2", true, false, "beside a plain workspace"),
        ("p2", true, false, "beside a pinned workspace (pins it)"),
        ("g2", true, false, "beside a member of a group"),
        ("m2", true, false, "beside a member of a pinned group"),
        (GROUP, true, true, "beside and into a group"),
        (PINNED_GROUP, true, true, "beside and into a pinned group"),
        (LAST_PINNED_GROUP, true, true, "beside and into the last pinned group"),
        (EMPTY, true, true, "an empty group"),
        (FOLDED, true, true, "a folded group"),
        ("w3", true, false, "the last row of the list"),
        ("n1", true, false, "the last position inside a pinned group"),
    ];
    for (row, sides, into, name) in rows {
        let row = if row.starts_with("grp_") { row.to_string() } else { ws(row) };
        cell(table, &row, sides, into, &format!("{source} -> {name}"));
    }
}

#[test]
fn a_plain_workspace_lands_in_the_list_pinned_and_any_group() {
    let doc = fixture();
    let table = table(&doc, &[ws("w1")]);
    workspace_cells(&table, "plain workspace");
    assert!(table[&machine_section_id(A)].into, "its machine section takes it");
    if let Some(header) = table.get(PINNED_SECTION_ID) {
        assert!(header.into, "the Pinned section takes it: {header:?}");
    }
}

#[test]
fn a_member_of_a_group_lands_in_the_list_pinned_and_any_group() {
    let doc = fixture();
    let table = table(&doc, &[ws("g1")]);
    workspace_cells(&table, "workspace in a group");
}

#[test]
fn a_member_of_a_pinned_group_lands_in_the_list_pinned_and_any_group() {
    let doc = fixture();
    let table = table(&doc, &[ws("m1")]);
    workspace_cells(&table, "workspace in a pinned group");
    cell(
        &table,
        &ws("p1"),
        true,
        false,
        "member of a pinned group -> beside the first pinned workspace (pins it)",
    );
}

#[test]
fn a_pinned_workspace_lands_in_pinned_groups_and_its_machine_list() {
    let doc = fixture();
    let table = table(&doc, &[ws("p1")]);
    cell(&table, &ws("p2"), true, false, "pinned workspace -> beside a pinned workspace");
    cell(
        &table,
        PINNED_GROUP,
        true,
        true,
        "pinned workspace -> beside or into a pinned group (keeps its pin in group)",
    );
    cell(
        &table,
        LAST_PINNED_GROUP,
        true,
        true,
        "pinned workspace -> beside or into final pinned group",
    );
    // Inside groups with 0 pinned members, a pinned workspace lands at the pinned boundary
    // (before the first unpinned member `m1` / `n1`), never after unpinned members (R5).
    for first_unpinned in ["m1", "n1"] {
        let row = &table[&ws(first_unpinned)];
        assert_eq!(
            (row.before, row.after),
            (true, false),
            "pinned workspace -> before first unpinned member {first_unpinned}"
        );
    }
    let m2 = &table[&ws("m2")];
    assert_eq!(
        (m2.before, m2.after),
        (false, false),
        "pinned workspace -> clamped over later unpinned m2"
    );
    for row in [ws("w1"), ws("w3")] {
        cell(&table, &row, true, false, "pinned workspace -> unpins into the list");
    }
    let g1_row = &table[&ws("g1")];
    assert_eq!(
        (g1_row.before, g1_row.after),
        (true, false),
        "pinned workspace -> before first unpinned member g1 inside unpinned group"
    );
    for group_row in [GROUP, EMPTY, FOLDED] {
        cell(&table, group_row, true, true, "pinned workspace -> beside or into an unpinned group");
    }
    assert!(table[&machine_section_id(A)].into, "its machine section unpins it");
    assert_eq!(
        table[&workspace_item_id(&WorkspaceRef::new(B, OTHER))].refusal.as_deref(),
        Some("cross_machine")
    );
}

#[test]
fn a_group_reorders_in_the_list_and_can_pin_into_pinned() {
    let doc = fixture();
    let table = table(&doc, &[GROUP.into()]);
    for row in [ws("w1"), ws("w2"), ws("w3"), EMPTY.to_string(), FOLDED.to_string()] {
        let got = &table[&row];
        assert!(got.before && got.after, "group -> beside {row}: {got:?}");
    }
    for row in [ws("p1"), ws("p2"), PINNED_GROUP.to_string(), LAST_PINNED_GROUP.to_string()] {
        let got = &table[&row];
        assert!(got.before && got.after, "group -> beside pinned row {row} (pins group): {got:?}");
    }
    cell(&table, PINNED_GROUP, true, true, "group -> beside or into a pinned group");
    cell(&table, LAST_PINNED_GROUP, true, true, "group -> beside or into the last pinned group");
    cell(&table, EMPTY, true, true, "group -> beside and into a group of the list");
}

#[test]
fn a_pinned_group_reorders_in_pinned_and_can_unpin_into_its_machine_list() {
    let doc = fixture();
    let table = table(&doc, &[PINNED_GROUP.into()]);
    for row in [ws("p1"), ws("p2")] {
        cell(&table, &row, true, false, "pinned group -> beside a pinned workspace");
    }
    cell(
        &table,
        LAST_PINNED_GROUP,
        true,
        true,
        "pinned group -> beside or into another pinned group",
    );
    for row in [ws("w1"), ws("w3")] {
        cell(&table, &row, true, false, "pinned group -> unpins beside list workspace");
    }
    for group_row in [GROUP, EMPTY, FOLDED] {
        cell(
            &table,
            group_row,
            true,
            true,
            "pinned group -> unpins beside or nests into list group",
        );
    }
    assert!(!table[&ws("n1")].before, "a pinned group does not nest by a gap");
    assert!(!table[&ws("g1")].before, "a pinned group does not nest by a gap in list groups");
    assert_eq!(
        table[&workspace_item_id(&WorkspaceRef::new(B, OTHER))].refusal.as_deref(),
        Some("cross_machine")
    );
}

/// A group inside the pinned group, holding m2.
const NESTED: &str = "grp_nested";

#[test]
fn a_group_inside_a_pinned_group_can_move_to_list_or_pinned() {
    let mut doc = fixture();
    let inside = Target {
        section: PINNED_SECTION_ID.into(),
        parent: Some(PINNED_GROUP.into()),
        ..Target::default()
    };
    apply(
        &mut doc,
        &[Op::GroupCreate {
            id: Some(NESTED.into()),
            name: NESTED.into(),
            color: None,
            icon: None,
            profile: None,
            items: vec![ws("m2")],
            to: Some(inside),
        }],
    );
    check(&doc).expect("the document passes the invariants");
    let table = table(&doc, &[NESTED.into()]);
    cell(&table, &ws("w1"), true, false, "group in a pinned group -> the list");
    cell(&table, &ws("w3"), true, false, "group in a pinned group -> the last row of the list");
    cell(
        &table,
        GROUP,
        true,
        true,
        "group in a pinned group -> beside and into a group of the list",
    );
    cell(&table, &ws("m1"), true, false, "group in a pinned group -> beside its sibling");
    cell(
        &table,
        PINNED_GROUP,
        true,
        true,
        "group in a pinned group -> beside or into its parent pinned group",
    );
    cell(
        &table,
        LAST_PINNED_GROUP,
        true,
        true,
        "group in a pinned group -> beside or into another pinned group",
    );
    cell(&table, &ws("p1"), true, false, "group in a pinned group -> beside a pinned workspace");
}

#[test]
fn a_drag_of_a_pinned_row_and_an_unpinned_one_of_same_machine_lands_anywhere() {
    let doc = fixture();
    let dragged = [ws("p1"), ws("m1")];
    let table = table(&doc, &dragged);
    for row in [ws("p2"), ws("w1")] {
        cell(&table, &row, true, false, "pinned + unpinned -> beside top-level row");
    }
    // `m2` is the first remaining unpinned member of PINNED_GROUP (after lifting `m1`):
    // mixed drag lands at the pinned boundary (`before: m2`), never after unpinned `m2`.
    let m2_row = &table[&ws("m2")];
    assert_eq!(
        (m2_row.before, m2_row.after),
        (true, false),
        "pinned + unpinned -> boundary before m2"
    );
    for group_row in [PINNED_GROUP, GROUP] {
        cell(&table, group_row, true, true, "pinned + unpinned -> beside or into group");
    }
    assert_eq!(
        table[&workspace_item_id(&WorkspaceRef::new(B, OTHER))].refusal.as_deref(),
        Some("cross_machine")
    );
}

/// The Top section above Pinned (the one Add to Top fills).
const TOP: &str = "sec_top";

/// The fixture with p2 and the first pinned group (m1, m2) in the Top section instead of Pinned.
fn fixture_with_a_top_section() -> Doc {
    let doc = fixture();
    let mut top = Section::new(TOP, SectionKind::Custom, Region::Top);
    top.order = "0".into();
    let mut sections = doc.sections().to_vec();
    sections.push(top);
    let moved = [ws("p2"), PINNED_GROUP.to_string(), ws("m1"), ws("m2")];
    let items = doc
        .items_unordered()
        .cloned()
        .map(|mut item| {
            if moved.contains(&item.id) {
                item.section = TOP.into();
            }
            item
        })
        .collect();
    Doc::from_parts(1, sections, items)
}

#[test]
fn the_top_section_stays_isolated_while_pinned_allows_cross_tier_moves() {
    let doc = fixture_with_a_top_section();
    let from_member = table(&doc, &[ws("m1")]);
    cell(&from_member, &ws("w2"), true, false, "member of a Top group -> the list");
    cell(&from_member, &ws("m2"), true, false, "member of a Top group -> beside its sibling");
    cell(&from_member, &ws("p2"), false, false, "member of a Top group -> beside a Top row");
    cell(&from_member, &ws("p1"), true, false, "member of a Top group -> beside a pinned row");
    cell(
        &from_member,
        LAST_PINNED_GROUP,
        true,
        true,
        "member of a Top group -> beside or into a pinned group",
    );

    let from_list = table(&doc, &[ws("w1")]);
    cell(
        &from_list,
        PINNED_GROUP,
        false,
        true,
        "plain workspace -> into a Top group, never beside it in Top",
    );
    cell(&from_list, &ws("m2"), true, false, "plain workspace -> beside a member of a Top group");

    let from_group = table(&doc, &[PINNED_GROUP.into()]);
    cell(&from_group, &ws("p2"), true, false, "Top group -> beside a Top row");
    cell(&from_group, &ws("p1"), false, false, "Top group -> beside a pinned row");
    cell(&from_group, LAST_PINNED_GROUP, false, false, "Top group -> a pinned group");
    cell(&from_group, &ws("w1"), false, false, "Top group -> the list");
}

/// The rows as a list of 20-point rows 4 points apart, with the drag table of `items`: what a drag asks.
fn drag_geometry(doc: &Doc, items: &[ItemId]) -> geometry::Geometry {
    let rows = rows(doc);
    let slots = rows
        .iter()
        .zip(0u32..)
        .map(|(row, index)| geometry::Slot {
            key: row.key.clone(),
            item: row.item.clone(),
            section: row.section.clone(),
            parent: row.parent.clone(),
            frame: geometry::Frame::new(0.0, f64::from(index) * 24.0, 300.0, 20.0),
            kind: match row.kind.as_str() {
                "section" => geometry::Kind::Section,
                "group" => geometry::Kind::Group,
                _ => geometry::Kind::Row,
            },
            collapsed: row.collapsed,
        })
        .collect();
    let table = accept::drag_begin(doc, &rows, items)
        .into_iter()
        .map(|(key, got)| {
            let Acceptance { before, into, after, clamped, refusal } = got;
            (key, geometry::Acceptance { before, into, after, clamped, refusal })
        })
        .collect();
    let outline =
        geometry::Outline { indent: geometry::Indent::new(16.0), leading: 0.0, width: 300.0 };
    geometry::Geometry::new(slots, table).with_outline(Some(outline))
}

fn row_top(geometry: &geometry::Geometry, key: &str) -> f64 {
    let slot = geometry.slots().iter().find(|slot| slot.key == key);
    slot.unwrap_or_else(|| panic!("no row {key}")).frame.y
}

fn drop_at(geometry: &geometry::Geometry, y: f64) -> Option<geometry::Target> {
    geometry.hit(100.0, y).and_then(|hit| hit.target)
}

/// Under Position = State, at the end of the last pinned group both pinned and unpinned workspaces follow the
/// same group-end geometry: on the member row's lower half it joins the group, and below the group's bottom edge
/// it lands after the group in the Pinned band.
#[test]
fn at_the_end_of_the_pinned_rows_group_end_geometry_is_consistent() {
    let doc = fixture();
    let pinned_section = || PINNED_SECTION_ID.to_string();
    let in_last_group = |before: Option<&str>, after: Option<&str>| geometry::Target {
        section: pinned_section(),
        parent: Some(LAST_PINNED_GROUP.into()),
        before: before.map(ws),
        after: after.map(ws),
        index: None,
    };
    let after_the_final_pinned_item = geometry::Target {
        section: pinned_section(),
        after: Some(LAST_PINNED_GROUP.into()),
        ..geometry::Target::default()
    };

    // Unpinned drag over unpinned `n1` lands after `n1` inside the group, and after the group under `n1`.
    let unpinned_geom = drag_geometry(&doc, &[ws("w1")]);
    let n1 = row_top(&unpinned_geom, &ws("n1"));
    assert_eq!(
        drop_at(&unpinned_geom, n1 + 15.0),
        Some(in_last_group(None, Some("n1"))),
        "unpinned inside last pinned group"
    );
    for y in [n1 + 19.8, n1 + 22.0] {
        assert_eq!(
            drop_at(&unpinned_geom, y),
            Some(after_the_final_pinned_item.clone()),
            "unpinned after last pinned group at +{}",
            y - n1
        );
    }
    // Pinned drag over unpinned `n1` clamps the indicator to the pinned boundary (`before: n1`),
    // so the gap opens where `reduce` will place it (R5: zero teleportation).
    let pinned_geom = drag_geometry(&doc, &[ws("p1")]);
    let n1_p = row_top(&pinned_geom, &ws("n1"));
    assert_eq!(
        drop_at(&pinned_geom, n1_p + 15.0),
        Some(in_last_group(Some("n1"), None)),
        "pinned clamps to pinned boundary before unpinned n1"
    );

    // Dropping a pinned workspace into a pinned group keeps its pin as pinned_in_group.
    let mut moved_doc = fixture();
    apply(
        &mut moved_doc,
        &[Op::Move {
            items: vec![ws("p1")],
            to: Target {
                section: PINNED_SECTION_ID.into(),
                parent: Some(PINNED_GROUP.into()),
                after: Some(ws("m1")),
                ..Target::default()
            },
        }],
    );
    check(&moved_doc).expect("the document passes the invariants");
    let p1 = moved_doc.item(&ws("p1")).expect("p1 is placed");
    assert_eq!(p1.parent.as_deref(), Some(PINNED_GROUP));
    assert!(p1.pinned_in_group(), "a pinned workspace dropped into a group keeps its pin");
    assert_eq!(pinned_state(&moved_doc).1[PINNED_GROUP][0], ws("p1"));

    // The list's last position when a group ends the list: on the group's last member the drop is last in the
    // group, under it the drop is after the group.
    let mut ending = fixture();
    let section = machine_section_id(A);
    let to = Target { section: section.clone(), after: Some(ws("w3")), ..Target::default() };
    apply(&mut ending, &[Op::Move { items: vec![GROUP.into()], to }]);
    let list = drag_geometry(&ending, &[ws("w1")]);
    let g2 = row_top(&list, &ws("g2"));
    let last_in_group = geometry::Target {
        section: section.clone(),
        parent: Some(GROUP.into()),
        after: Some(ws("g2")),
        ..geometry::Target::default()
    };
    let after_the_group =
        geometry::Target { section, after: Some(GROUP.into()), ..geometry::Target::default() };
    assert_eq!(drop_at(&list, g2 + 15.0), Some(last_in_group));
    for y in [g2 + 19.8, g2 + 22.0] {
        assert_eq!(drop_at(&list, y), Some(after_the_group.clone()), "under g2 at +{}", y - g2);
    }
}

/// The band's top-level items and the pinned groups' members, as the app's projection lists them.
fn pinned_state(doc: &Doc) -> (Vec<ItemId>, BTreeMap<ItemId, Vec<ItemId>>) {
    let projection = project(doc, &rows(doc));
    let band = projection
        .sections
        .iter()
        .find_map(|section| match section {
            ProjectedSection::Band { section, items, .. } if section.id == PINNED_SECTION_ID => {
                Some(items.iter().map(|band| band.item.id.clone()).collect())
            }
            _ => None,
        })
        .unwrap_or_default();
    let groups = projection
        .band_groups
        .iter()
        .filter(|group| group.pinned)
        .map(|group| (group.id.clone(), group.members.iter().map(|m| m.item.clone()).collect()))
        .collect();
    (band, groups)
}

#[test]
fn a_workspace_dropped_into_a_pinned_group_is_a_member_and_not_pinned() {
    let mut doc = fixture();
    let to = Target {
        section: PINNED_SECTION_ID.into(),
        parent: Some(PINNED_GROUP.into()),
        after: Some(ws("m1")),
        ..Target::default()
    };
    apply(&mut doc, &[Op::Move { items: vec![ws("w1")], to }]);
    check(&doc).expect("the document passes the invariants");
    let item = doc.item(&ws("w1")).expect("w1 is placed");
    assert_eq!(item.parent.as_deref(), Some(PINNED_GROUP));
    assert!(!item.pinned_in_group(), "it carries no pin of its own");
    assert!(item.extra.get(UNPIN_TO_KEY).is_none(), "Unpin has nothing to undo for it");
    let (band, groups) = pinned_state(&doc);
    assert_eq!(band, PINNED.map(ws).to_vec(), "the pinned workspaces are the same two");
    assert_eq!(groups[PINNED_GROUP], vec![ws("m1"), ws("w1"), ws("m2")]);
}

#[test]
fn a_member_dragged_out_of_a_pinned_group_is_a_plain_workspace() {
    let mut doc = fixture();
    let to = Target { section: machine_section_id(A), before: Some(ws("w1")), ..Target::default() };
    apply(&mut doc, &[Op::Move { items: vec![ws("m2")], to }]);
    check(&doc).expect("the document passes the invariants");
    let item = doc.item(&ws("m2")).expect("m2 is placed");
    assert_eq!(
        (item.section.as_str(), item.parent.as_deref()),
        (machine_section_id(A).as_str(), None)
    );
    assert!(item.extra.get(UNPIN_TO_KEY).is_none());
    let (band, groups) = pinned_state(&doc);
    assert_eq!(band, PINNED.map(ws).to_vec());
    assert_eq!(groups[PINNED_GROUP], vec![ws("m1")]);
    // The group it left is still pinned, with its other member.
    assert!(doc.item(PINNED_GROUP).is_some_and(|group| group.section == PINNED_SECTION_ID));
}
