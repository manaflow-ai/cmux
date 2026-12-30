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

fn reference_natural_cmp(a: &str, b: &str) -> std::cmp::Ordering {
    use std::cmp::Ordering;
    let (mut x, mut y) = (a.chars().peekable(), b.chars().peekable());
    loop {
        match (x.peek().copied(), y.peek().copied()) {
            (None, None) => return a.cmp(b),
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(c), Some(d)) if c.is_ascii_digit() && d.is_ascii_digit() => {
                let mut left = String::new();
                while let Some(c) = x.peek().copied().filter(char::is_ascii_digit) {
                    left.push(c);
                    x.next();
                }
                let mut right = String::new();
                while let Some(d) = y.peek().copied().filter(char::is_ascii_digit) {
                    right.push(d);
                    y.next();
                }
                let (l, r) = (left.trim_start_matches('0'), right.trim_start_matches('0'));
                let by_value = l.len().cmp(&r.len()).then_with(|| l.cmp(r));
                if by_value != Ordering::Equal {
                    return by_value;
                }
            }
            (Some(c), Some(d)) => {
                let by_char = c.to_lowercase().cmp(d.to_lowercase());
                if by_char != Ordering::Equal {
                    return by_char;
                }
                x.next();
                y.next();
            }
        }
    }
}

#[test]
fn natural_cmp_matches_reference_oracle_across_ascii_digits_and_unicode() {
    let samples = [
        "",
        "0",
        "00",
        "000",
        "1",
        "01",
        "001",
        "2",
        "10",
        "010",
        "99999999999999999999999999999999",
        "100000000000000000000000000000000",
        "a",
        "A",
        "a1",
        "A1",
        "a01",
        "A01",
        "a2",
        "a10",
        "a1b02c",
        "A01B2C",
        "worker-007-v2",
        "worker-7-v10",
        "Café 2",
        "café 02",
        "CAFÉ 10",
        "Aé",
        "aé",
        "k1",
        "\u{212A}1",
        "I1",
        "\u{0130}1",
        "ß1",
        "ss1",
        "日本語 09",
        "日本語 10",
        "🎉 1",
        "🎉 02",
        "a\u{00e9}10",
        "a\u{00c9}2",
    ];
    for &a in &samples {
        for &b in &samples {
            let got = crate::order::natural_cmp(a, b);
            let want = reference_natural_cmp(a, b);
            assert_eq!(got, want, "mismatch for ({a:?}, {b:?})");
        }
    }
}

#[test]
fn structure_handles_sparse_keys_duplicate_keys_and_many_sections() {
    // Sparse huge u64 RowKeys (forces FxHashMap fallback path).
    let huge_a = u64::MAX - 10;
    let huge_b = 1u64 << 50;
    let huge_c = 1u64 << 42;
    let old = plan(&[(1, &[huge_a, huge_b, 5]), (2, &[huge_c])]);
    let new = plan(&[(1, &[5, huge_b, huge_c]), (2, &[huge_a, 999_999_999])]);
    let _ = check(&old, &new);

    // Duplicate section keys in identical plans must not trigger fast-path skip.
    let dup_sec = plan(&[(7, &[1, 2]), (7, &[3, 4])]);
    let change = structure(&dup_sec, &dup_sec);
    assert!(!change.moved_sections.is_empty());

    // > 16 sections (forces FxHashMap section map path).
    let old_many_rows: Vec<(u64, Vec<u64>)> =
        (0..20u64).map(|s| (s, vec![s * 10, s * 10 + 1])).collect();
    let mut new_many_rows = old_many_rows.clone();
    new_many_rows.swap(2, 17);
    new_many_rows.remove(5);
    new_many_rows.push((99, vec![999]));
    let old_refs: Vec<(u64, &[u64])> =
        old_many_rows.iter().map(|(k, v)| (*k, v.as_slice())).collect();
    let new_refs: Vec<(u64, &[u64])> =
        new_many_rows.iter().map(|(k, v)| (*k, v.as_slice())).collect();
    let _ = check(&plan(&old_refs), &plan(&new_refs));
}

#[test]
fn longest_increasing_handles_sorted_reversed_duplicates_and_random() {
    let sorted: Vec<u32> = (0..200).collect();
    assert_eq!(longest_increasing(&sorted), (0..200).collect::<Vec<_>>());
    let reversed: Vec<u32> = (0..50).rev().collect();
    assert_eq!(longest_increasing(&reversed).len(), 1);
    assert_eq!(longest_increasing(&[5, 5, 5, 5]).len(), 1);
    assert_eq!(longest_increasing(&[1]), vec![0]);
}
