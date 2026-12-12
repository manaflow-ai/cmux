//! The sidebar's drop table (Aziz 2026-12-07, "pinned workspaces and groups"): which rows a drag of each kind of
//! row may land beside or into. One test per source kind; each assertion names its cell.
//!
//! The rule: a pinned row is a workspace or group at the top level of a top section (the Pinned band). Every other
//! row is unpinned, a member of a pinned group too. A drag never pins or unpins: pinned rows reorder among the
//! pinned rows of their section, and unpinned rows land wherever unpinned rows rest, the list and the inside of
//! any group, pinned or not.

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

/// The cells an unpinned workspace shares, wherever it starts: the list, any group, never the pinned rows.
fn unpinned_workspace_cells(table: &BTreeMap<String, Acceptance>, source: &str) {
    let rows: [(&str, bool, bool, &str); 11] = [
        ("w2", true, false, "beside a plain workspace"),
        ("p2", false, false, "beside a pinned workspace: a drag does not pin"),
        ("g2", true, false, "beside a member of a group"),
        ("m2", true, false, "beside a member of a pinned group"),
        (GROUP, true, true, "beside and into a group"),
        (PINNED_GROUP, false, true, "into a pinned group, never beside it in the band"),
        (LAST_PINNED_GROUP, false, true, "into the last pinned group, never after it in the band"),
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
fn a_plain_workspace_lands_in_the_list_and_in_any_group() {
    let doc = fixture();
    let table = table(&doc, &[ws("w1")]);
    unpinned_workspace_cells(&table, "plain workspace");
    assert!(table[&machine_section_id(A)].into, "its machine section takes it");
    if let Some(header) = table.get(PINNED_SECTION_ID) {
        assert!(!header.into, "the Pinned header pins nothing: {header:?}");
    }
}

#[test]
fn a_member_of_a_group_lands_in_the_list_and_in_any_group() {
    let doc = fixture();
    let table = table(&doc, &[ws("g1")]);
    unpinned_workspace_cells(&table, "workspace in a group");
}

#[test]
fn a_member_of_a_pinned_group_is_an_unpinned_row() {
    let doc = fixture();
    let table = table(&doc, &[ws("m1")]);
    // Out of its group to the list and into other groups; among the pinned rows never: a drag does not pin.
    unpinned_workspace_cells(&table, "workspace in a pinned group");
    cell(
        &table,
        &ws("p1"),
        false,
        false,
        "member of a pinned group -> beside the first pinned workspace",
    );
}

#[test]
fn a_pinned_workspace_reorders_among_the_pinned_rows_only() {
    let doc = fixture();
    let table = table(&doc, &[ws("p1")]);
    cell(&table, &ws("p2"), true, false, "pinned workspace -> beside a pinned workspace");
    // Beside a pinned group is the band's top level; into it would drop the pin.
    cell(
        &table,
        PINNED_GROUP,
        true,
        false,
        "pinned workspace -> beside a pinned group, not into it",
    );
    cell(&table, LAST_PINNED_GROUP, true, false, "pinned workspace -> after the final pinned item");
    for member in ["m1", "m2", "n1"] {
        cell(
            &table,
            &ws(member),
            false,
            false,
            "pinned workspace -> beside a member of a pinned group",
        );
    }
    for row in [ws("w1"), ws("w3"), ws("g1"), GROUP.into(), EMPTY.into(), FOLDED.into()] {
        cell(&table, &row, false, false, "pinned workspace -> the list");
    }
    assert!(!table[&machine_section_id(A)].into, "a machine section unpins nothing");
}

#[test]
fn a_group_reorders_in_the_list_and_stays_out_of_the_pinned_rows() {
    let doc = fixture();
    let table = table(&doc, &[GROUP.into()]);
    for row in [ws("w1"), ws("w2"), ws("w3"), EMPTY.to_string(), FOLDED.to_string()] {
        let got = &table[&row];
        assert!(got.before && got.after, "group -> beside {row}: {got:?}");
    }
    for row in [ws("p1"), ws("p2"), PINNED_GROUP.to_string(), LAST_PINNED_GROUP.to_string()] {
        let got = &table[&row];
        assert!(!got.before && !got.after, "group -> beside the pinned row {row}: {got:?}");
    }
    // It joins a pinned group as it joins any group, through the header, and is not pinned there.
    cell(&table, PINNED_GROUP, false, true, "group -> into a pinned group, never beside it");
    cell(&table, LAST_PINNED_GROUP, false, true, "group -> into the last pinned group");
    cell(&table, EMPTY, true, true, "group -> beside and into a group of the list");
}

#[test]
fn a_pinned_group_reorders_among_the_pinned_rows_only() {
    let doc = fixture();
    let table = table(&doc, &[PINNED_GROUP.into()]);
    for row in [ws("p1"), ws("p2"), LAST_PINNED_GROUP.to_string()] {
        // Beside every pinned row, the final one too; into another pinned group never: its members are unpinned.
        cell(&table, &row, true, false, "pinned group -> beside a pinned row, not into it");
    }
    for row in
        [ws("w1"), ws("w3"), ws("g1"), GROUP.to_string(), EMPTY.to_string(), FOLDED.to_string()]
    {
        let got = &table[&row];
        assert!(
            !got.before && !got.after && !got.into,
            "pinned group -> the list at {row}: {got:?}"
        );
    }
    assert!(!table[&ws("n1")].before, "a pinned group does not nest by a gap");
}

/// A group inside the pinned group, holding m2.
const NESTED: &str = "grp_nested";

#[test]
fn a_group_inside_a_pinned_group_is_an_unpinned_row() {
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
        false,
        true,
        "group in a pinned group -> its own group, never beside it",
    );
    cell(
        &table,
        LAST_PINNED_GROUP,
        false,
        true,
        "group in a pinned group -> into another pinned group",
    );
    cell(&table, &ws("p1"), false, false, "group in a pinned group -> beside a pinned workspace");
}

#[test]
fn a_drag_of_a_pinned_row_and_an_unpinned_one_lands_nowhere() {
    let doc = fixture();
    let dragged = [ws("p1"), ws("m1")];
    let table = table(&doc, &dragged);
    for (row, got) in &table {
        if dragged.contains(row) {
            assert_eq!(got.refusal.as_deref(), Some("self"), "{row}");
            continue;
        }
        assert!(!got.before && !got.into && !got.after, "pinned + unpinned -> {row}: {got:?}");
        assert!(got.refusal.is_some(), "{row} says why");
    }
    for row in [ws("p2"), ws("m2"), ws("w1"), PINNED_GROUP.to_string(), GROUP.to_string()] {
        cell(&table, &row, false, false, "pinned + unpinned");
    }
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
fn the_top_section_is_a_tier_of_its_own_and_its_groups_members_are_unpinned() {
    let doc = fixture_with_a_top_section();
    let from_member = table(&doc, &[ws("m1")]);
    cell(&from_member, &ws("w2"), true, false, "member of a Top group -> the list");
    cell(&from_member, &ws("m2"), true, false, "member of a Top group -> beside its sibling");
    cell(&from_member, &ws("p2"), false, false, "member of a Top group -> beside a Top row");
    cell(&from_member, &ws("p1"), false, false, "member of a Top group -> beside a pinned row");
    cell(
        &from_member,
        LAST_PINNED_GROUP,
        false,
        true,
        "member of a Top group -> into a pinned group",
    );

    let from_list = table(&doc, &[ws("w1")]);
    cell(
        &from_list,
        PINNED_GROUP,
        false,
        true,
        "plain workspace -> into a Top group, never beside it",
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
            let Acceptance { before, into, after, refusal } = got;
            (key, geometry::Acceptance { before, into, after, refusal })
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

/// The table and the geometry together, as a drag uses them, at the places Aziz named: the end of the pinned
/// rows, a pinned group's header, and the list's last position.
#[test]
fn at_the_end_of_the_pinned_rows_each_kind_of_row_lands_in_its_own_tier() {
    let doc = fixture();
    let pinned_section = || PINNED_SECTION_ID.to_string();
    let in_last_group = |before: Option<&str>, after: Option<&str>| geometry::Target {
        section: pinned_section(),
        parent: Some(LAST_PINNED_GROUP.into()),
        before: before.map(ws),
        after: after.map(ws),
        index: None,
    };

    // A workspace of the list over the last pinned group's last member, and in the space under it: last in
    // that group. After the group is the pinned rows' level, where it never rests.
    let unpinned = drag_geometry(&doc, &[ws("w1")]);
    let n1 = row_top(&unpinned, &ws("n1"));
    for y in [n1 + 15.0, n1 + 19.8, n1 + 22.0] {
        assert_eq!(
            drop_at(&unpinned, y),
            Some(in_last_group(None, Some("n1"))),
            "unpinned at +{}",
            y - n1
        );
    }
    // Over that group's header it joins the group on every band: no band of the header shows no drop.
    let header = row_top(&unpinned, LAST_PINNED_GROUP);
    for y in [header + 2.0, header + 10.0] {
        assert_eq!(
            drop_at(&unpinned, y),
            Some(in_last_group(None, None)),
            "header +{}",
            y - header
        );
    }
    assert_eq!(drop_at(&unpinned, header + 18.0), Some(in_last_group(Some("n1"), None)));

    // A pinned workspace at the same places: after the final pinned item.
    let pinned = drag_geometry(&doc, &[ws("p1")]);
    let after_the_final_pinned_item = geometry::Target {
        section: pinned_section(),
        after: Some(LAST_PINNED_GROUP.into()),
        ..geometry::Target::default()
    };
    for y in [n1 + 15.0, n1 + 19.8, n1 + 22.0] {
        assert_eq!(
            drop_at(&pinned, y),
            Some(after_the_final_pinned_item.clone()),
            "pinned at +{}",
            y - n1
        );
    }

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
