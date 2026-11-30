use super::*;

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("cmux-kept-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    dir
}

fn removes(request: Value) -> Vec<usize> {
    prune(&de(&request).unwrap())
}

#[test]
fn builds_order_newest_first_by_numeric_compare() {
    let builds = ["99", "1000", "100", "1.2.10", "1.2.9"].map(String::from);
    assert_eq!(newest_first(&builds), [1, 2, 0, 3, 4]);
    assert_eq!(newest_first(&[]), Vec::<usize>::new());
}

#[test]
fn a_prune_keeps_the_most_recently_kept_and_the_one_just_kept() {
    let kept = json!([
        {"build": "300", "keptAt": 10.0},
        {"build": "200", "keptAt": 30.0},
        {"build": "100", "keptAt": 20.0},
    ]);
    assert_eq!(removes(json!({"kept": kept, "limit": 2})), [0]);
    // The build just kept stays even when it was kept longest ago.
    assert_eq!(removes(json!({"kept": kept, "limit": 2, "keeping": "300"})), [2]);
    assert_eq!(removes(json!({"kept": kept, "limit": 0})), [1, 2, 0]);
    assert_eq!(removes(json!({"kept": kept, "limit": -1})), [1, 2, 0]);
    assert!(removes(json!({"kept": kept, "limit": 5})).is_empty());
}

#[test]
fn undated_builds_count_as_kept_long_ago_newest_build_first() {
    let kept = json!([
        {"build": "90"}, {"build": "95"}, {"build": "80", "keptAt": 1.0},
    ]);
    // Kept order: 80 (dated), then 95, then 90.
    assert_eq!(removes(json!({"kept": kept, "limit": 1})), [1, 0]);
    assert_eq!(removes(json!({"kept": kept, "limit": 2})), [0]);
}

#[test]
fn a_sweep_removes_folders_with_no_app_and_keeps_the_rest() {
    let root = scratch("sweep");
    fs::create_dir_all(root.join("100/cmux NEXT.app/Contents")).unwrap();
    fs::create_dir_all(root.join("200/.cmux NEXT.app.partial")).unwrap();
    fs::create_dir_all(root.join("300")).unwrap();
    fs::create_dir_all(root.join(".staging")).unwrap();
    fs::write(root.join("stray"), b"x").unwrap();
    let mut removed = sweep(&root);
    removed.sort();
    assert_eq!(removed, ["200", "300", "stray"]);
    assert!(root.join("100/cmux NEXT.app").exists());
    assert!(root.join(".staging").exists());
    assert!(!root.join("200").exists() && !root.join("stray").exists());
    assert!(sweep(&root.join("missing")).is_empty());
    fs::remove_dir_all(&root).unwrap();
}

#[test]
fn ops_run_through_call() {
    assert_eq!(
        super::super::call("kept.newest_first", &json!({"builds": ["1", "3", "2"]})),
        Ok(json!([1, 2, 0]))
    );
    assert_eq!(
        super::super::call("kept.prune", &json!({"kept": [{"build": "1"}], "limit": 0})),
        Ok(json!([0]))
    );
    assert_eq!(
        super::super::call("kept.sweep", &json!({"root": "/nonexistent-cmux-kept"})),
        Ok(json!([]))
    );
    assert_eq!(super::super::call("kept.bogus", &json!({})), Err(OpError::Unknown));
    assert!(matches!(super::super::call("kept.prune", &json!({})), Err(OpError::Invalid(_))));
}
