//! The drop table for a drag that holds an archived row: it is taken only where the reducer rests it, so the
//! row lands where the gap showed.
//!
//! Seen 2026-12-08: the archived last member of a pinned group was let go right under the group, on the gap
//! "before the list's first row". The table took that gap; the reducer put the row under the list's last
//! unarchived row, there the end of a long list. To the eye the row had vanished.

use std::collections::BTreeMap;

use super::{Acceptance, drag_begin};
use crate::sidebar_doc::doc::Doc;
use crate::sidebar_doc::model::*;
use crate::sidebar_doc::order_key;
use crate::sidebar_doc::reduce::{apply_in_place, check};
use crate::sidebar_doc::view::{LiveWorkspace, Row, ViewRequest, view};

const A: &str = "mini";
const WORKSPACES: [&str; 15] =
    ["m1", "m2", "m3", "w1", "g1", "g2", "g3", "w2", "w3", "x1", "x2", "y1", "y2", "h1", "h2"];
/// The pinned group: m1, m2, then m3, archived.
const PINNED_GROUP: &str = "grp_pinned";
/// The list's open group: g1, g2, then g3, archived.
const GROUP: &str = "grp_open";
/// A group whose members are each archived, so it archived with them.
const BY_MEMBERS: &str = "grp_by_members";
/// A group archived by hand: its members carry no mark of their own.
const BY_HAND: &str = "grp_by_hand";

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

fn apply(doc: &mut Doc, ops: &[Op]) {
    apply_in_place(doc, ops, &mut minter()).unwrap_or_else(|refusal| panic!("refused: {refusal}"));
}

fn group(id: &str, members: &[&str]) -> Op {
    Op::GroupCreate {
        id: Some(id.into()),
        name: id.into(),
        color: None,
        icon: None,
        profile: None,
        items: members.iter().map(|id| ws(id)).collect(),
        to: Some(Target { section: machine_section_id(A), ..Target::default() }),
    }
}

/// The band: the pinned group (m1, m2, m3 archived). The list: w1, the open group (g1, g2, g3 archived), w2,
/// w3, then its archived run: x1, x2, the group archived by its members (y1, y2) and the group archived by
/// hand (h1, h2).
fn fixture() -> Doc {
    let mut section = Section::machine(A);
    section.order = order_key::spread(1).remove(0);
    let mut doc = Doc::from_parts(1, vec![section], vec![]);
    let refs = WORKSPACES.map(|id| WorkspaceRef::new(A, id)).to_vec();
    apply(&mut doc, &[Op::Adopt { refs, to: None }]);
    apply(
        &mut doc,
        &[
            group(PINNED_GROUP, &["m1", "m2", "m3"]),
            Op::Pin { items: vec![PINNED_GROUP.into()] },
            group(GROUP, &["g1", "g2", "g3"]),
            group(BY_MEMBERS, &["y1", "y2"]),
            group(BY_HAND, &["h1", "h2"]),
        ],
    );
    let after =
        Target { section: machine_section_id(A), after: Some(ws("w1")), ..Target::default() };
    apply(&mut doc, &[Op::Move { items: vec![GROUP.into()], to: after }]);
    let archived = ["m3", "g3", "x1", "x2", "y1", "y2"].map(ws).to_vec();
    apply(
        &mut doc,
        &[Op::Archive { items: archived }, Op::Archive { items: vec![BY_HAND.into()] }],
    );
    check(&doc).expect("the fixture passes the invariants");
    let top = [ws("w1"), GROUP.into(), ws("w2"), ws("w3"), ws("x1"), ws("x2")];
    let top: Vec<ItemId> = top.into_iter().chain([BY_MEMBERS.into(), BY_HAND.into()]).collect();
    assert_eq!(siblings(&doc, &machine_section_id(A), None), top, "the list's top level");
    for (id, marked) in [(BY_MEMBERS, true), (BY_HAND, true), (GROUP, false), (PINNED_GROUP, false)]
    {
        assert_eq!(doc.item(id).is_some_and(Item::archived), marked, "{id}");
    }
    assert!(!doc.item(&ws("h1")).is_some_and(Item::archived), "h1 carries no mark of its own");
    doc
}

fn rows(doc: &Doc) -> Vec<Row> {
    let live = WORKSPACES
        .map(|id| LiveWorkspace { session_id: A.into(), workspace_id: id.into(), title: None })
        .to_vec();
    view(doc, &ViewRequest { live, collapsed: Some(Default::default()), ..ViewRequest::default() })
}

fn siblings(doc: &Doc, section: &str, parent: Option<&str>) -> Vec<ItemId> {
    doc.list(section, parent).map(|item| item.id.clone()).collect()
}

/// The row of a workspace (`w1`) or of a group (`grp_open`).
fn key(row: &str) -> String {
    if row.starts_with("grp_") { row.to_string() } else { ws(row) }
}

/// Asserts the gaps before and after `row` and the drop into it; a row that takes nothing says `archived`.
#[track_caller]
fn cell(table: &BTreeMap<String, Acceptance>, row: &str, gaps: (bool, bool), into: bool) {
    let got = table.get(&key(row)).unwrap_or_else(|| panic!("no row {row}"));
    assert_eq!((got.before, got.after, got.into), (gaps.0, gaps.1, into), "{row}: {got:?}");
    let says = (gaps == (false, false) && !into).then_some("archived");
    assert_eq!(got.refusal.as_deref(), says, "{row}: {got:?}");
}

/// The list `row` is in once `dragged` moved to the gap before or after it (`None`: the move is refused).
fn list_after_move(doc: &Doc, row: &Row, after: bool, dragged: &[ItemId]) -> Option<Vec<ItemId>> {
    let item = row.item.clone()?;
    let to = Target {
        section: row.section.clone(),
        parent: row.parent.clone(),
        before: (!after).then(|| item.clone()),
        after: after.then(|| item.clone()),
        index: None,
    };
    let mut moved = doc.clone();
    let op = Op::Move { items: dragged.to_vec(), to };
    apply_in_place(&mut moved, &[op], &mut minter()).ok()?;
    Some(siblings(&moved, &row.section, row.parent.as_deref()))
}

/// Whether `dragged`, moved to the gap before or after `row`, rest in that gap: a run right beside the row.
fn rests_beside(doc: &Doc, row: &Row, after: bool, dragged: &[ItemId]) -> bool {
    let Some(list) = list_after_move(doc, row, after, dragged) else { return false };
    let Some(at) = list.iter().position(|id| Some(id) == row.item.as_ref()) else { return false };
    if after { list[at + 1..].starts_with(dragged) } else { list[..at].ends_with(dragged) }
}

/// Whether `dragged`, moved to the gap before or after `row`, are all in the row's list afterwards.
fn joins(doc: &Doc, row: &Row, after: bool, dragged: &[ItemId]) -> bool {
    list_after_move(doc, row, after, dragged)
        .is_some_and(|list| dragged.iter().all(|id| list.contains(id)))
}

/// Every gap the table takes for `dragged` is a gap the reducer rests the rows in, and a row that says
/// `archived` has no such gap on either side. Among the members of an archived group every gap is taken, and
/// the rows join that group from each of them.
fn the_table_is_the_reducers(doc: &Doc, dragged: &[ItemId]) {
    let rows = rows(doc);
    let table = drag_begin(doc, &rows, dragged);
    let (mut taken, mut refused, mut joined) = (0, 0, 0);
    for row in
        rows.iter().filter(|row| row.item.as_ref().is_some_and(|item| !dragged.contains(item)))
    {
        let entry = &table[&row.key];
        let group = row.parent.as_deref().and_then(|id| doc.item(id));
        if group.is_some_and(Item::archived) {
            assert!(entry.before && entry.after, "{dragged:?} beside {}: {entry:?}", row.key);
            assert_eq!(entry.refusal, None, "{dragged:?} beside {}", row.key);
            for after in [false, true] {
                assert!(
                    joins(doc, row, after, dragged),
                    "{dragged:?} beside {}: not joined",
                    row.key
                );
            }
            joined += 1;
            continue;
        }
        let rests = (rests_beside(doc, row, false, dragged), rests_beside(doc, row, true, dragged));
        assert!(!entry.before || rests.0, "{dragged:?} before {}: taken, rests elsewhere", row.key);
        assert!(!entry.after || rests.1, "{dragged:?} after {}: taken, rests elsewhere", row.key);
        taken += usize::from(entry.before) + usize::from(entry.after);
        if entry.refusal.as_deref() == Some("archived") {
            assert_eq!(
                rests,
                (false, false),
                "{dragged:?} beside {}: refused, would rest",
                row.key
            );
            refused += 1;
        }
    }
    assert!(taken > 0 && refused > 0, "{dragged:?}: {taken} gaps taken, {refused} rows refused");
    assert_eq!(joined, 4, "{dragged:?}: the members of the two archived groups");
}

#[test]
fn an_archived_row_is_taken_only_in_the_archived_run_of_a_list_or_group() {
    let doc = fixture();
    let table = drag_begin(&doc, &rows(&doc), &[ws("x1")]);
    // The list's top level: nothing among its unarchived rows but the gap under the last of them.
    cell(&table, "w1", (false, false), false);
    cell(&table, "w2", (false, false), false);
    cell(&table, "w3", (false, true), false);
    cell(&table, "x2", (true, true), false);
    // A group that is not archived: onto its header, and in its own archived run.
    cell(&table, GROUP, (false, false), true);
    cell(&table, "g1", (false, false), false);
    cell(&table, "g2", (false, true), false);
    cell(&table, "g3", (true, true), false);
    // A pinned group takes it as a member the same way, and never beside itself among the pinned rows.
    cell(&table, PINNED_GROUP, (false, false), true);
    cell(&table, "m1", (false, false), false);
    cell(&table, "m2", (false, true), false);
    cell(&table, "m3", (true, true), false);
    the_table_is_the_reducers(&doc, &[ws("x1")]);
}

/// The user's ask of 2026-12-08: archived and unarchived workspaces alike go into an archived group.
#[test]
fn an_archived_group_takes_archived_and_unarchived_rows() {
    let doc = fixture();
    let archived = drag_begin(&doc, &rows(&doc), &[ws("x1")]);
    // Each archived group is a row of the list's archived run and takes the row onto its header.
    cell(&archived, BY_MEMBERS, (true, true), true);
    cell(&archived, BY_HAND, (true, true), true);
    // Its members are all archived: every gap among them.
    cell(&archived, "y1", (true, true), false);
    cell(&archived, "y2", (true, true), false);
    // Archived by hand, its members carry no mark of their own: every gap among them takes the archived row
    // all the same. Let go between two of them it joins the group and rests at the group's end, and the group
    // stays archived.
    cell(&archived, "h1", (true, true), false);
    cell(&archived, "h2", (true, true), false);
    let list = machine_section_id(A);
    let between = Target {
        section: list.clone(),
        parent: Some(BY_HAND.into()),
        after: Some(ws("h1")),
        ..Target::default()
    };
    let mut moved = doc.clone();
    apply(&mut moved, &[Op::Move { items: vec![ws("x1")], to: between }]);
    assert_eq!(siblings(&moved, &list, Some(BY_HAND)), [ws("h1"), ws("h2"), ws("x1")]);
    assert!(moved.item(BY_HAND).is_some_and(Item::archived), "the group stays archived");
    assert!(moved.item(&ws("x1")).is_some_and(Item::archived), "and so does the row");
    // A row that is not archived: as before this rule, and nothing says `archived`.
    let unarchived = drag_begin(&doc, &rows(&doc), &[ws("w2")]);
    for group in [BY_MEMBERS, BY_HAND, GROUP, PINNED_GROUP] {
        assert!(unarchived[group].into, "w2 into {group}: {:?}", unarchived[group]);
    }
    for row in ["w1", "w3", "g1", "g2", "y1", "y2", "h1", "h2", "m1", "m2"] {
        let got = &unarchived[&ws(row)];
        assert!(got.before && got.after && got.refusal.is_none(), "w2 beside {row}: {got:?}");
    }
    assert!(unarchived.values().all(|entry| entry.refusal.as_deref() != Some("archived")));
}

/// The recorded drag: the archived last member of a pinned group that ends the pinned rows, let go right
/// under its group.
#[test]
fn an_archived_member_let_go_under_its_pinned_group_is_not_sent_down_the_list() {
    let doc = fixture();
    let dragged = [ws("m3")];
    let rows = rows(&doc);
    let list = machine_section_id(A);
    // What that drop did: the reducer rests an archived row in the list's archived run, under the list's last
    // unarchived row (w3) and not before its first (w1), where the gap showed.
    let first = rows.iter().find(|row| row.key == ws("w1")).expect("the list's first row");
    assert!(!rests_beside(&doc, first, false, &dragged));
    let mut moved = doc.clone();
    let to = Target { section: list.clone(), before: Some(ws("w1")), ..Target::default() };
    apply(&mut moved, &[Op::Move { items: dragged.to_vec(), to }]);
    let top = siblings(&moved, &list, None);
    assert_eq!(top[..5], [ws("w1"), GROUP.into(), ws("w2"), ws("w3"), ws("m3")]);
    // The table no longer takes it there, and says why.
    let table = drag_begin(&doc, &rows, &dragged);
    cell(&table, "w1", (false, false), false);
    // Its own place, under the group's last unarchived member, is the one gap of its group.
    cell(&table, "m1", (false, false), false);
    cell(&table, "m2", (false, true), false);
    // It still moves to the archived run of the list and of any group, and onto a group's header.
    cell(&table, "w3", (false, true), false);
    cell(&table, "x1", (true, true), false);
    cell(&table, "g3", (true, true), false);
    cell(&table, GROUP, (false, false), true);
    cell(&table, BY_HAND, (true, true), true);
    the_table_is_the_reducers(&doc, &dragged);
}

#[test]
fn archived_and_unarchived_rows_in_one_drag_are_taken_where_the_two_runs_meet() {
    let doc = fixture();
    let dragged = [ws("w2"), ws("x1")];
    let table = drag_begin(&doc, &rows(&doc), &dragged);
    // The list's top level without the dragged rows: w1, the open group, w3, then x2 and the archived groups.
    cell(&table, "w1", (false, false), false);
    cell(&table, "w3", (false, true), false);
    cell(&table, "x2", (true, false), false);
    cell(&table, BY_MEMBERS, (false, false), true);
    // Inside a group: under its last unarchived member, which is over its first archived one.
    cell(&table, "g1", (false, false), false);
    cell(&table, "g2", (false, true), false);
    cell(&table, "g3", (true, false), false);
    // Inside an archived group the two runs need not meet: every gap takes the drag, and both rows join.
    for member in ["y1", "y2", "h1", "h2"] {
        cell(&table, member, (true, true), false);
    }
    the_table_is_the_reducers(&doc, &dragged);
}

#[test]
fn the_refusal_says_why_and_what_to_do_instead() {
    let text = change_failure_text(Refusal::Archived.as_str());
    assert_eq!(text, Refusal::Archived.text());
    assert!(text.contains("stay archived") && text.contains("end of a list or group"), "{text}");
    assert!(text.contains("Unarchive in the workspace’s menu"), "{text}");
}
