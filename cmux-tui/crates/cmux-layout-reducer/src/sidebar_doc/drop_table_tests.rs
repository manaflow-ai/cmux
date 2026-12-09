//! The sidebar's drop table (Aziz 2026-12-07, "pinned workspaces and groups"): which rows a drag of each kind of
//! row may land beside or into. One test per source kind; each assertion names its cell.
//!
//! The rule: a pinned row is a workspace or group at the top level of a top section (the Pinned band). Every other
//! row is unpinned, an unmarked member of a pinned group too. A drag never pins a row and never takes a pinned row
//! out of its tier: pinned rows reorder among the pinned rows of their section, and unpinned rows land wherever
//! unpinned rows rest, the list and the inside of any group, pinned or not. Inside the Pinned band a pinned
//! workspace also joins the band's groups, pinned there by the member's mark, and a member carrying the mark comes
//! back out to the band's top level. A member carrying the mark never lands at the top level of a list, where it
//! would lose it: a drag never unpins.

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
/// A pinned group with no member (`fixture_with_pins_in_the_band`).
const EMPTY_PINNED_GROUP: &str = "grp_pinned_empty";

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
    rows_folding(doc, &[FOLDED])
}

/// The rows with the groups `folded` drawn folded.
fn rows_folding(doc: &Doc, folded: &[&str]) -> Vec<Row> {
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
    let collapsed = Some(folded.iter().map(|group| group.to_string()).collect());
    view(doc, &ViewRequest { live, collapsed, ..ViewRequest::default() })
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

/// Asserts the gaps before and after the row `row`, which takes no drop into it and refuses nothing.
#[track_caller]
fn gaps(table: &BTreeMap<String, Acceptance>, row: &str, wanted: (bool, bool), cell: &str) {
    let got = table.get(row).unwrap_or_else(|| panic!("{cell}: no row {row}"));
    assert_eq!((got.before, got.after), wanted, "{cell}: beside {row}: {got:?}");
    assert!(!got.into && got.refusal.is_none(), "{cell}: {row}: {got:?}");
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
fn a_pinned_workspace_reorders_among_the_pinned_rows_and_joins_the_pinned_groups() {
    let doc = fixture();
    let table = table(&doc, &[ws("p1")]);
    cell(&table, &ws("p2"), true, false, "pinned workspace -> beside a pinned workspace");
    // Beside a pinned group is the band's top level; onto its header it joins the group, pinned there.
    cell(&table, PINNED_GROUP, true, true, "pinned workspace -> beside a pinned group and into it");
    cell(
        &table,
        LAST_PINNED_GROUP,
        true,
        true,
        "pinned workspace -> after the final pinned item, and into it",
    );
    // Between a group's members too. Under a last member that is not pinned the gap is the band's, after the
    // group: the end of the pinned rows stays in reach when a group ends them.
    cell(&table, &ws("m1"), true, false, "pinned workspace -> beside a member of a pinned group");
    gaps(&table, &ws("m2"), (true, false), "pinned workspace -> the last member of a pinned group");
    gaps(
        &table,
        &ws("n1"),
        (true, false),
        "pinned workspace -> the last pinned group's one member",
    );
    for row in [ws("w1"), ws("w3"), ws("g1"), GROUP.into(), EMPTY.into(), FOLDED.into()] {
        cell(&table, &row, false, false, "pinned workspace -> the list");
    }
    assert!(!table[&machine_section_id(A)].into, "a machine section unpins nothing");
}

/// The fixture with m1 pinned inside the first pinned group, w2 moved in under m2 (the group: m1 pinned, m2,
/// w2), g1 pinned inside the list's open group, and a pinned group with no member at the band's end.
fn fixture_with_pins_in_the_band() -> Doc {
    let mut doc = fixture();
    let under_m2 = Target {
        section: PINNED_SECTION_ID.into(),
        parent: Some(PINNED_GROUP.into()),
        after: Some(ws("m2")),
        ..Target::default()
    };
    apply(
        &mut doc,
        &[
            Op::Pin { items: vec![ws("m1"), ws("g1")] },
            Op::Move { items: vec![ws("w2")], to: under_m2 },
            group(EMPTY_PINNED_GROUP, vec![]),
            Op::Pin { items: vec![EMPTY_PINNED_GROUP.into()] },
        ],
    );
    check(&doc).expect("the fixture passes the invariants");
    for member in ["m1", "g1"] {
        assert!(
            doc.item(&ws(member)).is_some_and(Item::pinned_in_group),
            "{member} is pinned in its group"
        );
    }
    let (band, groups) = pinned_state(&doc);
    assert_eq!(band, PINNED.map(ws).to_vec());
    assert_eq!(groups[PINNED_GROUP], vec![ws("m1"), ws("m2"), ws("w2")]);
    assert!(groups[EMPTY_PINNED_GROUP].is_empty(), "the empty group is pinned");
    doc
}

/// The three states of a pinned group a pinned workspace is dragged into: open with members, folded, empty.
#[test]
fn a_pinned_workspace_is_taken_by_a_pinned_group_open_folded_or_empty() {
    let doc = fixture_with_pins_in_the_band();
    let open = table(&doc, &[ws("p1")]);
    cell(&open, PINNED_GROUP, true, true, "pinned workspace -> an open pinned group's header");
    cell(&open, &ws("m1"), true, false, "pinned workspace -> beside a pinned member");
    cell(
        &open,
        &ws("m2"),
        true,
        false,
        "pinned workspace -> between two members under the pinned one",
    );
    gaps(
        &open,
        &ws("w2"),
        (true, false),
        "pinned workspace -> the group's last member, not pinned",
    );
    cell(&open, EMPTY_PINNED_GROUP, true, true, "pinned workspace -> an empty pinned group");

    let folded =
        accept::drag_begin(&doc, &rows_folding(&doc, &[FOLDED, PINNED_GROUP]), &[ws("p1")]);
    cell(&folded, PINNED_GROUP, true, true, "pinned workspace -> a folded pinned group");
    assert!(!folded.contains_key(&ws("m1")), "a folded group draws no member row");

    // Two pinned workspaces in one drag go the same way.
    let both = table(&doc, &[ws("p1"), ws("p2")]);
    cell(&both, PINNED_GROUP, true, true, "two pinned workspaces -> a pinned group");
    cell(
        &both,
        &ws("m2"),
        true,
        false,
        "two pinned workspaces -> between a pinned group's members",
    );
}

/// A group whose every member is pinned ends with a pinned member: the gap after it is the group's.
#[test]
fn a_pinned_workspace_lands_after_a_pinned_groups_last_pinned_member() {
    let mut doc = fixture();
    apply(&mut doc, &[Op::Pin { items: vec![ws("n1")] }]);
    let table = table(&doc, &[ws("p1")]);
    cell(&table, &ws("n1"), true, false, "pinned workspace -> beside a group's one pinned member");
}

#[test]
fn a_pinned_member_of_a_pinned_group_comes_out_to_the_bands_top_level() {
    let doc = fixture_with_pins_in_the_band();
    let table = table(&doc, &[ws("m1")]);
    // The way out: beside every pinned row, its own group's header too.
    for row in [ws("p1"), ws("p2")] {
        cell(&table, &row, true, false, "pinned member -> beside a pinned workspace");
    }
    for group in [PINNED_GROUP, LAST_PINNED_GROUP, EMPTY_PINNED_GROUP] {
        cell(&table, group, true, true, "pinned member -> beside a pinned group and into it");
    }
    // Inside the band's groups it rests with the pinned members; under a last member that is not pinned the
    // gap is the band's.
    cell(&table, &ws("m2"), true, false, "pinned member -> between its group's members");
    gaps(&table, &ws("w2"), (true, false), "pinned member -> its group's last member");
    gaps(&table, &ws("n1"), (true, false), "pinned member -> another pinned group's last member");
    // The list's top level would drop its mark, so no row there takes it; a group of the list does, and the
    // member keeps the mark in it.
    cell(&table, &ws("w1"), false, false, "pinned member -> the list");
    cell(&table, GROUP, false, true, "pinned member -> into a group of the list, never beside it");

    // A pinned workspace and a pinned member of a band group in one drag: both are the band's pins, so they move
    // inside the band and nowhere else.
    let both = self::table(&doc, &[ws("p1"), ws("m1")]);
    cell(
        &both,
        &ws("p2"),
        true,
        false,
        "pinned workspace + pinned member -> beside a pinned workspace",
    );
    cell(
        &both,
        LAST_PINNED_GROUP,
        true,
        true,
        "pinned workspace + pinned member -> a pinned group",
    );
    for row in [ws("w1"), ws("g2"), GROUP.to_string()] {
        cell(&both, &row, false, false, "pinned workspace + pinned member -> the list");
    }
}

/// A drag never unpins: a member pinned inside a group of the list is taken by no place at a list's top level,
/// where a move drops the mark. It moves among its group's members and into any other group, and keeps the mark.
#[test]
fn a_member_pinned_in_a_group_of_the_list_is_not_taken_by_the_lists_top_level() {
    let doc = fixture_with_pins_in_the_band();
    let table = table(&doc, &[ws("g1")]);
    for row in ["w1", "w3"] {
        cell(&table, &ws(row), false, false, "pinned list member -> beside a plain workspace");
    }
    let header = &table[&machine_section_id(A)];
    assert!(!header.into, "its machine section's header unpins nothing: {header:?}");
    assert_eq!(header.refusal.as_deref(), Some("pinned"), "the header says why");
    // Beside a group of the list is the list's top level too; onto the header it joins the group.
    for group in [GROUP, EMPTY, FOLDED] {
        cell(&table, group, false, true, "pinned list member -> into a group, never beside");
    }
    cell(&table, &ws("g2"), true, false, "pinned list member -> beside its sibling");
    cell(&table, &ws("m2"), true, false, "pinned list member -> beside a pinned group's member");

    // With a plain member of its group in the same drag the list's top level refuses both.
    let both = self::table(&doc, &[ws("g1"), ws("g2")]);
    cell(&both, &ws("w1"), false, false, "pinned member + plain member -> the list");
    assert!(!both[&machine_section_id(A)].into, "pinned + plain member -> the section header");

    // A plain member of the same group still leaves it for the list.
    let plain = self::table(&doc, &[ws("g2")]);
    cell(&plain, &ws("w1"), true, false, "plain member -> the list");
    assert!(plain[&machine_section_id(A)].into, "plain member -> the section header");
}

/// The same drag as the pointer asks it: over a plain row of the list the release is refused with the pin
/// words' reason and nothing names a place; over another group's header the member joins it, pinned there.
#[test]
fn a_pinned_member_released_over_the_list_stays_and_released_on_a_group_keeps_its_pin() {
    let doc = fixture_with_pins_in_the_band();
    let held = drag_geometry(&doc, &[ws("g1")]);
    let w3 = row_top(&held, &ws("w3"));
    for y in [w3 + 5.0, w3 + 15.0] {
        let hit = held.hit(100.0, y).expect("a row is under the pointer");
        assert_eq!(hit.target, None, "over w3 at +{}: {hit:?}", y - w3);
        assert_eq!(hit.refusal.as_deref(), Some("pinned"), "over w3 at +{}", y - w3);
    }

    let into_empty = geometry::Target {
        section: machine_section_id(A),
        parent: Some(EMPTY.into()),
        ..geometry::Target::default()
    };
    assert_eq!(drop_at(&held, row_top(&held, EMPTY) + 10.0), Some(into_empty.clone()));
    let mut after = doc;
    apply(&mut after, &[Op::Move { items: vec![ws("g1")], to: move_to(&into_empty) }]);
    check(&after).expect("the document passes the invariants");
    let item = after.item(&ws("g1")).expect("g1 is placed");
    assert_eq!(item.parent.as_deref(), Some(EMPTY));
    assert!(item.pinned_in_group(), "it is pinned in the group it joined");
}

/// What this change leaves refused: every way across the line between the pinned rows and the list.
#[test]
fn the_line_between_the_pinned_rows_and_the_list_still_refuses() {
    let doc = fixture_with_pins_in_the_band();
    // A pinned workspace: no row of the list, no group of the list, no machine section.
    let pinned = table(&doc, &[ws("p1")]);
    for row in [ws("w1"), ws("w3"), ws("g1"), ws("g2"), ws("f1")] {
        if let Some(got) = pinned.get(&row) {
            assert!(!got.before && !got.into && !got.after, "pinned workspace -> {row}: {got:?}");
            assert_eq!(got.refusal.as_deref(), Some("pinned"), "{row} says why");
        }
    }
    for group in [GROUP, EMPTY, FOLDED] {
        cell(&pinned, group, false, false, "pinned workspace -> a group of the list");
    }
    assert!(!pinned[&machine_section_id(A)].into, "a machine section unpins nothing");

    // A member pinned inside a group of the list is not the band's: the band's top level does not take it.
    let listed = table(&doc, &[ws("g1")]);
    for row in [ws("p1"), ws("p2")] {
        cell(
            &listed,
            &row,
            false,
            false,
            "pinned member of a list group -> beside a pinned workspace",
        );
    }
    cell(
        &listed,
        PINNED_GROUP,
        false,
        true,
        "pinned member of a list group -> a pinned group, never beside it",
    );
    if let Some(header) = listed.get(PINNED_SECTION_ID) {
        assert!(!header.into, "the Pinned header takes no row of the list: {header:?}");
    }

    // A member of a pinned group with no mark is an unpinned row, as it was.
    let plain = table(&doc, &[ws("m2")]);
    cell(
        &plain,
        &ws("p1"),
        false,
        false,
        "unmarked member of a pinned group -> beside a pinned workspace",
    );
    cell(
        &plain,
        PINNED_GROUP,
        false,
        true,
        "unmarked member of a pinned group -> beside its group",
    );

    // A pinned workspace with a plain one, or with an unmarked member of a pinned group: nowhere.
    for other in ["w1", "m2"] {
        let dragged = [ws("p1"), ws(other)];
        let mixed = table(&doc, &dragged);
        for (row, got) in &mixed {
            if !dragged.contains(row) {
                assert!(!got.before && !got.into && !got.after, "p1 + {other} -> {row}: {got:?}");
            }
        }
    }

    // A pinned group does not join another pinned group.
    let group = table(&doc, &[LAST_PINNED_GROUP.into()]);
    cell(&group, PINNED_GROUP, true, false, "pinned group -> beside a pinned group, not into it");
    assert!(!group[&ws("m1")].before, "a pinned group does not nest by a gap");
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

    // The Pinned band's groups take the band's own pinned workspaces: Top and Pinned still trade nothing.
    let from_pinned = table(&doc, &[ws("p1")]);
    cell(&from_pinned, LAST_PINNED_GROUP, true, true, "pinned workspace -> a pinned group");
    cell(&from_pinned, PINNED_GROUP, false, false, "pinned workspace -> a Top group");
    cell(&from_pinned, &ws("m1"), false, false, "pinned workspace -> a member of a Top group");
    let from_top = table(&doc, &[ws("p2")]);
    cell(&from_top, PINNED_GROUP, true, false, "Top workspace -> beside a Top group, not into it");
    cell(&from_top, LAST_PINNED_GROUP, false, false, "Top workspace -> a pinned group");
    cell(&from_top, &ws("n1"), false, false, "Top workspace -> a member of a pinned group");

    let from_group = table(&doc, &[PINNED_GROUP.into()]);
    cell(&from_group, &ws("p2"), true, false, "Top group -> beside a Top row");
    cell(&from_group, &ws("p1"), false, false, "Top group -> beside a pinned row");
    cell(&from_group, LAST_PINNED_GROUP, false, false, "Top group -> a pinned group");
    cell(&from_group, &ws("w1"), false, false, "Top group -> the list");
}

/// The rows as a list of 20-point rows 4 points apart, with the drag table of `items`: what a drag asks.
fn drag_geometry(doc: &Doc, items: &[ItemId]) -> geometry::Geometry {
    drag_geometry_of(doc, &rows(doc), items)
}

/// [`drag_geometry`] over `rows` (a view with other groups folded).
fn drag_geometry_of(doc: &Doc, rows: &[Row], items: &[ItemId]) -> geometry::Geometry {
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
    let table = accept::drag_begin(doc, rows, items)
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

/// The reducer's target of a drop the geometry named.
fn move_to(target: &geometry::Target) -> Target {
    Target {
        section: target.section.clone(),
        parent: target.parent.clone(),
        before: target.before.clone(),
        after: target.after.clone(),
        index: target.index.map(i64::from),
    }
}

/// A pinned workspace held over each state of a pinned group, as a drag asks, and dropped: it is the group's
/// member, pinned there by the member's mark, with the group's pinned members, and the band's top level lists it
/// no more.
#[test]
fn a_pinned_workspace_dropped_into_a_pinned_group_is_pinned_inside_it() {
    let doc = fixture_with_pins_in_the_band();
    let inside = |group: &str, before: Option<&str>| geometry::Target {
        section: PINNED_SECTION_ID.into(),
        parent: Some(group.into()),
        before: before.map(ws),
        ..geometry::Target::default()
    };
    let open = drag_geometry(&doc, &[ws("p1")]);
    let folded = drag_geometry_of(&doc, &rows_folding(&doc, &[FOLDED, PINNED_GROUP]), &[ws("p1")]);
    let top = |row: &str| row_top(&open, row);
    // Each state: the drop the geometry names at the pointer, the drop wanted, the group's members afterwards.
    let last_of_the_pins = vec!["m1", "p1", "m2", "w2"];
    let cases = [
        (
            "open, onto the header",
            drop_at(&open, top(PINNED_GROUP) + 10.0),
            inside(PINNED_GROUP, None),
            last_of_the_pins.clone(),
        ),
        (
            "open, the header's lower quarter",
            drop_at(&open, top(PINNED_GROUP) + 18.0),
            inside(PINNED_GROUP, Some("m1")),
            vec!["p1", "m1", "m2", "w2"],
        ),
        (
            "open, between the pinned member and the next",
            drop_at(&open, top(&ws("m2")) + 5.0),
            inside(PINNED_GROUP, Some("m2")),
            last_of_the_pins.clone(),
        ),
        (
            "open, between two members that are not pinned",
            drop_at(&open, top(&ws("w2")) + 5.0),
            inside(PINNED_GROUP, Some("w2")),
            last_of_the_pins.clone(),
        ),
        (
            "folded",
            drop_at(&folded, row_top(&folded, PINNED_GROUP) + 10.0),
            inside(PINNED_GROUP, None),
            last_of_the_pins,
        ),
        (
            "empty",
            drop_at(&open, top(EMPTY_PINNED_GROUP) + 10.0),
            inside(EMPTY_PINNED_GROUP, None),
            vec!["p1"],
        ),
    ];
    for (state, got, wanted, members) in cases {
        assert_eq!(got.as_ref(), Some(&wanted), "{state}: the drop the geometry names");
        let group = wanted.parent.as_deref().expect("a group");
        let mut after = doc.clone();
        apply(&mut after, &[Op::Move { items: vec![ws("p1")], to: move_to(&wanted) }]);
        check(&after).expect("the document passes the invariants");
        let item = after.item(&ws("p1")).expect("p1 is placed");
        assert_eq!(
            (item.section.as_str(), item.parent.as_deref()),
            (PINNED_SECTION_ID, Some(group)),
            "{state}: a member of the group"
        );
        assert!(item.pinned_in_group(), "{state}: it keeps its pin, as the member's mark");
        let (band, groups) = pinned_state(&after);
        assert_eq!(band, vec![ws("p2")], "{state}: the band's top level lists it no more");
        let members: Vec<ItemId> = members.into_iter().map(ws).collect();
        assert_eq!(
            groups[group], members,
            "{state}: with the pinned members, which the group lists first"
        );
    }
    // Under the group's last member, which is not pinned: the band's own gap, after the group.
    let after_the_group = geometry::Target {
        section: PINNED_SECTION_ID.into(),
        after: Some(PINNED_GROUP.into()),
        ..geometry::Target::default()
    };
    for y in [15.0, 19.8, 22.0] {
        assert_eq!(
            drop_at(&open, top(&ws("w2")) + y),
            Some(after_the_group.clone()),
            "under the last member at +{y}"
        );
    }
}

/// The way back: a member carrying the pin mark in a pinned group, dropped at the band's top level, is a pinned
/// workspace there by its place.
#[test]
fn a_pinned_member_dropped_at_the_bands_top_level_is_a_pinned_workspace() {
    let doc = fixture_with_pins_in_the_band();
    let held = drag_geometry(&doc, &[ws("m1")]);
    let before_p2 = geometry::Target {
        section: PINNED_SECTION_ID.into(),
        before: Some(ws("p2")),
        ..geometry::Target::default()
    };
    assert_eq!(drop_at(&held, row_top(&held, &ws("p2")) + 5.0), Some(before_p2.clone()));
    // Under its own group's last member it leaves the group for the band's gap after it.
    let after_its_group = geometry::Target {
        section: PINNED_SECTION_ID.into(),
        after: Some(PINNED_GROUP.into()),
        ..geometry::Target::default()
    };
    assert_eq!(drop_at(&held, row_top(&held, &ws("w2")) + 15.0), Some(after_its_group));

    let mut after = doc;
    apply(&mut after, &[Op::Move { items: vec![ws("m1")], to: move_to(&before_p2) }]);
    check(&after).expect("the document passes the invariants");
    let item = after.item(&ws("m1")).expect("m1 is placed");
    assert_eq!((item.section.as_str(), item.parent.as_deref()), (PINNED_SECTION_ID, None));
    assert!(!item.pinned_in_group(), "its place pins it now, not the mark");
    let (band, groups) = pinned_state(&after);
    assert_eq!(band, vec![ws("p1"), ws("m1"), ws("p2")]);
    assert_eq!(groups[PINNED_GROUP], vec![ws("m2"), ws("w2")]);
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
