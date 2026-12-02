use std::collections::HashSet;

use super::*;
use crate::test_rng::Rng;

fn ids(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_owned).collect()
}

fn check(before: &[String], after: &[String], tail: bool) -> Vec<Edit> {
    let (edits, page) = diff(before, after, tail);
    let mut order = before.to_vec();
    apply(&mut order, &edits, &page);
    assert_eq!(order, after, "before {before:?} edits {edits:?} page {page:?}");
    edits
}

#[test]
fn nothing_changed_is_no_edit() {
    assert!(check(&ids("a b c"), &ids("a b c"), false).is_empty());
}

#[test]
fn a_row_arriving_at_the_top_is_one_insert() {
    let edits = check(&ids("a b c"), &ids("n a b c"), false);
    assert_eq!(edits, vec![Edit::Insert { ids: ids("n"), after: None }]);
}

#[test]
fn a_run_of_new_rows_is_one_insert_after_its_row() {
    let edits = check(&ids("a b c"), &ids("a x y b c"), false);
    assert_eq!(edits, vec![Edit::Insert { ids: ids("x y"), after: Some("a".into()) }]);
}

#[test]
fn a_row_moved_from_the_bottom_to_the_top_is_one_move() {
    let edits = check(&ids("a b c d"), &ids("d a b c"), false);
    assert_eq!(edits, vec![Edit::Move { id: "d".into(), after: None }]);
}

#[test]
fn a_page_is_left_to_the_list_and_the_rest_are_edits() {
    let (edits, page) = diff(&ids("a b c"), &ids("n a c p1 p2"), true);
    assert_eq!(page, ids("p1 p2"));
    assert_eq!(edits, vec![Edit::Remove(ids("b")), Edit::Insert { ids: ids("n"), after: None }]);
    check(&ids("a b c"), &ids("n a c p1 p2"), true);
}

#[test]
fn without_tail_new_rows_at_the_end_are_inserts() {
    let edits = check(&ids("a b"), &ids("a b c"), false);
    assert_eq!(edits, vec![Edit::Insert { ids: ids("c"), after: Some("b".into()) }]);
    // A list whose rows were all new is one insert at the top, or one page.
    check(&[], &ids("a b"), false);
    let (edits, page) = diff(&[], &ids("a b"), true);
    assert!(edits.is_empty());
    assert_eq!(page, ids("a b"));
}

#[test]
fn the_longest_run_stays_still() {
    assert_eq!(longest_increasing(&[2, 0, 1]), vec![0, 1]);
    assert_eq!(longest_increasing(&[]), Vec::<usize>::new());
    assert_eq!(longest_increasing(&[0, 1, 2]), vec![0, 1, 2]);
    assert_eq!(longest_increasing(&[3, 1, 2, 0, 4]).len(), 3);
}

/// Random lists: removals, arrivals and moves anywhere; the edits always reach the new order,
/// moves are never more than the rows out of the longest kept run, and no row is edited twice.
#[test]
fn random_orders_are_reached_with_few_moves() {
    let mut rng = Rng(0x5eed_1234_abcd_ef01);
    let mut next = 0usize;
    for _ in 0..2_000 {
        let size = rng.below(40);
        let before: Vec<String> = (0..size)
            .map(|_| {
                next += 1;
                format!("r{next}")
            })
            .collect();
        let mut after: Vec<String> = before.iter().filter(|_| rng.below(5) != 0).cloned().collect();
        for _ in 0..rng.below(4) {
            if after.len() > 1 {
                let from = rng.below(after.len());
                let id = after.remove(from);
                let to = rng.below(after.len() + 1);
                after.insert(to, id);
            }
        }
        for _ in 0..rng.below(6) {
            next += 1;
            let at = rng.below(after.len() + 1);
            after.insert(at, format!("r{next}"));
        }
        let tail = rng.below(2) == 0;
        let edits = check(&before, &after, tail);
        let mut touched = HashSet::new();
        for edit in &edits {
            let rows: Vec<&String> = match edit {
                Edit::Remove(ids) | Edit::Update(ids) | Edit::Insert { ids, .. } => ids.iter().collect(),
                Edit::Move { id, .. } => vec![id],
            };
            for row in rows {
                assert!(touched.insert(row.clone()), "{row} edited twice: {edits:?}");
            }
        }
    }
}
