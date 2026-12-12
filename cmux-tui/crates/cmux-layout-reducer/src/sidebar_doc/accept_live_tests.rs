//! The drop table for a drag of live rows only, beside the archived run of a list.
//!
//! An archived item lists after its unarchived siblings and the reducer keeps the two runs apart: a live row
//! moved after an archived sibling is put before the first archived one instead (`archived_side`). At a list's
//! end an archived group is often the last thing drawn, so a live row let go under that group's last member
//! (the end of the list) was offered the place after the group, and came to rest above the group's header.
//! Every gap the table takes must be a gap the row rests in.

use std::collections::BTreeMap;

use super::{Acceptance, drag_begin};
use crate::sidebar_doc::doc::Doc;
use crate::sidebar_doc::model::*;
use crate::sidebar_doc::order_key;
use crate::sidebar_doc::reduce::{apply_in_place, check};
use crate::sidebar_doc::view::{LiveWorkspace, Row, ViewRequest, view};

const A: &str = "mini";
const WORKSPACES: [&str; 9] = ["w1", "w2", "w3", "x1", "x2", "y1", "y2", "h1", "h2"];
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

fn siblings(doc: &Doc, section: &str, parent: Option<&str>) -> Vec<ItemId> {
    doc.list(section, parent).map(|item| item.id.clone()).collect()
}

/// The list: w1, w2, w3, then its archived run: x1, x2, the group archived by its members (y1, y2) and, last, the
/// group archived by hand (h1, h2).
fn fixture() -> Doc {
    let mut section = Section::machine(A);
    section.order = order_key::spread(1).remove(0);
    let mut doc = Doc::from_parts(1, vec![section], vec![]);
    let refs = WORKSPACES.map(|id| WorkspaceRef::new(A, id)).to_vec();
    apply(&mut doc, &[Op::Adopt { refs, to: None }]);
    apply(&mut doc, &[group(BY_MEMBERS, &["y1", "y2"]), group(BY_HAND, &["h1", "h2"])]);
    let archived = ["x1", "x2", "y1", "y2"].map(ws).to_vec();
    apply(
        &mut doc,
        &[Op::Archive { items: archived }, Op::Archive { items: vec![BY_HAND.into()] }],
    );
    check(&doc).expect("the fixture passes the invariants");
    let top: Vec<ItemId> = [ws("w1"), ws("w2"), ws("w3"), ws("x1"), ws("x2")]
        .into_iter()
        .chain([BY_MEMBERS.into(), BY_HAND.into()])
        .collect();
    assert_eq!(siblings(&doc, &machine_section_id(A), None), top, "the list's top level");
    doc
}

fn rows(doc: &Doc) -> Vec<Row> {
    let live = WORKSPACES
        .map(|id| LiveWorkspace { session_id: A.into(), workspace_id: id.into(), title: None })
        .to_vec();
    view(doc, &ViewRequest { live, collapsed: Some(Default::default()), ..ViewRequest::default() })
}

fn key(row: &str) -> String {
    if row.starts_with("grp_") { row.to_string() } else { ws(row) }
}

#[track_caller]
fn gaps(table: &BTreeMap<String, Acceptance>, row: &str) -> (bool, bool) {
    let got = table.get(&key(row)).unwrap_or_else(|| panic!("no row {row}"));
    (got.before, got.after)
}

/// Whether `dragged`, moved to the gap before or after `row`, rests in that gap.
fn rests_beside(doc: &Doc, row: &Row, after: bool, dragged: &[ItemId]) -> bool {
    let Some(item) = row.item.clone() else { return false };
    let to = Target {
        section: row.section.clone(),
        parent: row.parent.clone(),
        before: (!after).then(|| item.clone()),
        after: after.then(|| item.clone()),
        index: None,
    };
    let mut moved = doc.clone();
    if apply_in_place(&mut moved, &[Op::Move { items: dragged.to_vec(), to }], &mut minter())
        .is_err()
    {
        return false;
    }
    let list = siblings(&moved, &row.section, row.parent.as_deref());
    let Some(at) = list.iter().position(|id| *id == item) else { return false };
    let run = if after {
        list.get(at + 1..at + 1 + dragged.len())
    } else {
        at.checked_sub(dragged.len()).and_then(|start| list.get(start..at))
    };
    run.is_some_and(|run| run == dragged)
}

/// The film's case: a live row let go under the list's last group, which is archived.
#[test]
fn the_place_after_an_archived_group_at_the_lists_end_is_not_offered_to_a_live_row() {
    let doc = fixture();
    let table = drag_begin(&doc, &rows(&doc), &[ws("w1")]);
    assert!(!gaps(&table, BY_HAND).1, "after the last, archived, group: the row rests above it");
    assert!(!gaps(&table, BY_MEMBERS).1, "after an archived group in the archived run");
    assert!(!gaps(&table, "x1").1, "after an archived row");
    assert!(!gaps(&table, BY_MEMBERS).0, "before an archived row that is not the run's first");
    assert!(gaps(&table, "x1").0, "before the run's first archived row: where the two runs meet");
    assert_eq!(gaps(&table, "w3"), (true, true), "the live rows' gaps stay");
    // Inside an archived group every gap stays: the drop joins the group (the drop plan keeps it archived).
    assert_eq!(gaps(&table, "h2"), (true, true), "the archived group's last member");
    assert_eq!(gaps(&table, "y2"), (true, true), "a member of the group archived by its members");
    let into = table.get(BY_HAND).expect("the group's row").into;
    assert!(into, "the archived group still takes the row on its header");
}

/// Every gap the table takes at the list's top level is a gap the row rests in, and every gap it refuses
/// there is one the row would not rest in.
#[test]
fn every_top_level_gap_the_table_takes_is_where_a_live_row_rests() {
    let doc = fixture();
    let rows = rows(&doc);
    for dragged in [vec![ws("w1")], vec![ws("w1"), ws("w2")]] {
        let table = drag_begin(&doc, &rows, &dragged);
        for row in rows.iter().filter(|row| row.parent.is_none() && row.item.is_some()) {
            if row.item.as_ref().is_some_and(|item| dragged.contains(item)) {
                continue;
            }
            let got = table.get(&row.key).expect("a row of the table");
            for (after, taken) in [(false, got.before), (true, got.after)] {
                assert_eq!(
                    taken,
                    rests_beside(&doc, row, after, &dragged),
                    "{} {}: {got:?}",
                    if after { "after" } else { "before" },
                    row.key
                );
            }
        }
    }
}

/// An archived row in the middle of the run takes no gap and no drop into it (the geometry reads such a row as
/// refused: the card dims and a release there puts the row back).
#[test]
fn an_archived_row_in_the_middle_of_the_run_takes_nothing() {
    let doc = fixture();
    let table = drag_begin(&doc, &rows(&doc), &[ws("w1")]);
    let x2 = table.get(&key("x2")).expect("x2");
    assert_eq!((x2.before, x2.into, x2.after), (false, false, false), "{x2:?}");
    let x1 = table.get(&key("x1")).expect("x1");
    assert_eq!(x1.refusal, None, "x1 still takes the gap before it: {x1:?}");
}

/// A drag that holds an archived row reads the table as before (its own rule is another change's).
#[test]
fn a_drag_with_an_archived_row_is_not_read_by_this_rule() {
    let doc = fixture();
    let table = drag_begin(&doc, &rows(&doc), &[ws("x1")]);
    assert_eq!(gaps(&table, BY_HAND), (true, true), "unchanged for an archived drag");
}
