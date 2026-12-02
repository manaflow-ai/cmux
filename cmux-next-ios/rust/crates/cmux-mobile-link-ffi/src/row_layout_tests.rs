use super::*;

fn key(id: &str, content: &str, fold: u32) -> RowLayoutKey {
    RowLayoutKey { id: id.into(), content: row_layout_fingerprint(content.into()), fold }
}

#[test]
fn a_measured_row_is_unchanged_until_its_content_fold_or_width_changes() {
    let memory = RowLayoutMemory::new(64);
    let scope = "chat|L".to_string();
    assert_eq!(memory.diff(scope.clone(), 390.0, vec![key("a", "hello", 0)]), vec![RowLayoutDiff::New]);
    memory.record(scope.clone(), 390.0, key("a", "hello", 0), 44.5);
    assert_eq!(
        memory.diff(scope.clone(), 390.0, vec![key("a", "hello", 0), key("b", "x", 0)]),
        vec![RowLayoutDiff::Unchanged { height: 44.5 }, RowLayoutDiff::New]
    );
    assert_eq!(memory.diff(scope.clone(), 390.0, vec![key("a", "hello!", 0)]), vec![RowLayoutDiff::Changed]);
    assert_eq!(memory.diff(scope.clone(), 390.0, vec![key("a", "hello", 1)]), vec![RowLayoutDiff::Changed]);
    assert_eq!(memory.diff(scope.clone(), 320.0, vec![key("a", "hello", 0)]), vec![RowLayoutDiff::Changed]);
    assert_eq!(memory.diff("other".into(), 390.0, vec![key("a", "hello", 0)]), vec![RowLayoutDiff::New]);
    memory.forget(scope.clone());
    assert_eq!(memory.diff(scope, 390.0, vec![key("a", "hello", 0)]), vec![RowLayoutDiff::New]);
    assert_eq!(memory.stats().rows, 0);
}

#[test]
fn the_fingerprint_is_stable_across_launches() {
    assert_eq!(row_layout_fingerprint(String::new()), 0xcbf2_9ce4_8422_2325);
    assert_eq!(row_layout_fingerprint("a".into()), 0xaf63_dc4c_8601_ec8c);
}

#[test]
fn past_capacity_the_least_recently_used_rows_go() {
    let memory = RowLayoutMemory::new(64);
    for row in 0..64 {
        memory.record("s".into(), 390.0, key(&format!("r{row}"), "c", 0), 20.0);
    }
    // r0 is used again, so it outlives the rows after it.
    assert!(matches!(
        memory.diff("s".into(), 390.0, vec![key("r0", "c", 0)])[0],
        RowLayoutDiff::Unchanged { .. }
    ));
    memory.record("s".into(), 390.0, key("r64", "c", 0), 20.0);
    assert_eq!(memory.stats().rows, 48);
    assert!(matches!(
        memory.diff("s".into(), 390.0, vec![key("r0", "c", 0)])[0],
        RowLayoutDiff::Unchanged { .. }
    ));
    assert!(matches!(
        memory.diff("s".into(), 390.0, vec![key("r64", "c", 0)])[0],
        RowLayoutDiff::Unchanged { .. }
    ));
    assert_eq!(memory.diff("s".into(), 390.0, vec![key("r1", "c", 0)]), vec![RowLayoutDiff::New]);
}

#[test]
fn heights_survive_a_save_and_load() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("rows.tsv").to_string_lossy().into_owned();
    let memory = RowLayoutMemory::new(64);
    memory.record("chat|L".into(), 390.0, key("a", "hello", 2), 61.0);
    assert!(memory.save(path.clone()));
    let next = RowLayoutMemory::new(64);
    assert_eq!(next.load(path), 1);
    assert_eq!(
        next.diff("chat|L".into(), 390.0, vec![key("a", "hello", 2)]),
        vec![RowLayoutDiff::Unchanged { height: 61.0 }]
    );
}

#[test]
fn a_bad_height_is_not_kept() {
    let memory = RowLayoutMemory::new(64);
    memory.record("s".into(), 390.0, key("a", "c", 0), f64::NAN);
    memory.record("s".into(), 390.0, key("b", "c", 0), 0.0);
    assert_eq!(memory.stats().rows, 0);
}
