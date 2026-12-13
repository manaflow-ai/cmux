use std::sync::Arc;

use super::*;
use crate::plan::{PlanRow, PlanSection, RowKind, SectionKind};

/// A plan of sections named by single letters, rows by numbers.
pub(crate) fn plan(sections: &[(u64, &[u64])]) -> Plan {
    Plan {
        version: 0,
        sections: sections
            .iter()
            .map(|&(key, rows)| PlanSection {
                key: SectionKey(key),
                id: Arc::from(format!("s{key}")),
                kind: SectionKind::Pinned,
                rows: rows
                    .iter()
                    .map(|&row| PlanRow {
                        key: RowKey(row),
                        id: Arc::from(format!("r{row}")),
                        kind: RowKind::Workspace {
                            mac: Arc::from("m"),
                            workspace: Arc::from(format!("{row}")),
                        },
                        depth: 0,
                    })
                    .collect(),
            })
            .collect(),
    }
}

fn check(old: &Plan, new: &Plan) -> StructureChange {
    let change = structure(old, new);
    let shown = replay(old, &change, new).unwrap_or_else(|e| panic!("{e}: {change:?}"));
    assert_eq!(shown, new.keys(), "{change:?}");
    change
}

#[test]
fn the_same_plan_is_no_change() {
    let a = plan(&[(1, &[1, 2, 3]), (2, &[4, 5])]);
    assert!(check(&a, &a).is_empty());
}

#[test]
fn one_row_moving_up_is_one_move() {
    let old = plan(&[(1, &[1, 2, 3, 4, 5])]);
    let new = plan(&[(1, &[1, 4, 2, 3, 5])]);
    let change = check(&old, &new);
    assert_eq!(change.moved_items, vec![(IndexPath::new(0, 3), IndexPath::new(0, 1))]);
    assert_eq!(change.len(), 1);
}

#[test]
fn a_row_into_needs_you_is_a_move_between_sections() {
    let old = plan(&[(1, &[]), (2, &[1, 2, 3])]);
    let new = plan(&[(1, &[2]), (2, &[1, 3])]);
    let change = check(&old, &new);
    assert_eq!(change.moved_items, vec![(IndexPath::new(1, 1), IndexPath::new(0, 0))]);
    assert_eq!(change.len(), 1);
}

#[test]
fn inserts_and_deletes_name_new_and_old_paths() {
    let old = plan(&[(1, &[1, 2, 3])]);
    let new = plan(&[(1, &[9, 1, 3, 8])]);
    let change = check(&old, &new);
    assert_eq!(change.deleted_items, vec![IndexPath::new(0, 1)]);
    assert_eq!(change.inserted_items, vec![IndexPath::new(0, 0), IndexPath::new(0, 3)]);
    assert!(change.moved_items.is_empty());
}

#[test]
fn a_new_section_brings_its_rows_and_a_gone_one_takes_them() {
    let old = plan(&[(1, &[1, 2]), (2, &[3, 4])]);
    let new = plan(&[(3, &[2, 5]), (1, &[1])]);
    let change = check(&old, &new);
    assert_eq!(change.inserted_sections, vec![0]);
    assert_eq!(change.deleted_sections, vec![1]);
    // Row 2 leaves for the inserted section: a delete, never a move.
    assert_eq!(change.deleted_items, vec![IndexPath::new(0, 1)]);
    assert!(change.moved_items.is_empty());
    assert!(change.inserted_items.is_empty());
}

#[test]
fn a_row_out_of_a_deleted_section_is_inserted() {
    let old = plan(&[(1, &[1]), (2, &[2, 3])]);
    let new = plan(&[(1, &[1, 3])]);
    let change = check(&old, &new);
    assert_eq!(change.deleted_sections, vec![1]);
    assert_eq!(change.inserted_items, vec![IndexPath::new(0, 1)]);
}

#[test]
fn sections_swapping_is_one_section_move() {
    let old = plan(&[(1, &[1]), (2, &[2]), (3, &[3])]);
    let new = plan(&[(1, &[1]), (3, &[3]), (2, &[2])]);
    let change = check(&old, &new);
    assert_eq!(change.moved_sections.len(), 1);
    assert!(change.moved_items.is_empty());
}

#[test]
fn reversing_moves_all_but_one() {
    let rows: Vec<u64> = (0..50).collect();
    let reversed: Vec<u64> = rows.iter().rev().copied().collect();
    let change = check(&plan(&[(1, &rows)]), &plan(&[(1, &reversed)]));
    assert_eq!(change.moved_items.len(), 49);
}

#[test]
fn the_longest_run_is_kept() {
    assert_eq!(longest_increasing(&[]), Vec::<usize>::new());
    assert_eq!(longest_increasing(&[3, 1, 2]), vec![1, 2]);
    assert_eq!(longest_increasing(&[0, 4, 1, 2, 3]), vec![0, 2, 3, 4]);
}

#[test]
fn replay_refuses_a_batch_uikit_would_refuse() {
    let old = plan(&[(1, &[1, 2])]);
    let new = plan(&[(1, &[2, 1])]);
    // No ops for a reorder: the stable rows are out of order.
    let wrong = replay(&old, &StructureChange::default(), &new).unwrap();
    assert_ne!(wrong, new.keys());
    let mut twice = structure(&old, &new);
    twice.deleted_items.push(IndexPath::new(0, 1));
    twice.deleted_items.push(IndexPath::new(0, 1));
    assert!(replay(&old, &twice, &new).is_err());
    let out_of_range =
        StructureChange { deleted_items: vec![IndexPath::new(0, 9)], ..StructureChange::default() };
    assert!(replay(&old, &out_of_range, &new).is_err());
}
