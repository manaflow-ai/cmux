use super::*;

fn ids(v: &[&str]) -> Vec<String> {
    v.iter().map(|s| (*s).to_string()).collect()
}

#[test]
fn a_live_insert_is_an_edit_not_a_rebuild() {
    let edit =
        feed_snapshot_edit(ids(&["a", "b", "c"]), ids(&["n1", "n2", "a", "b", "x", "c", "z"])).unwrap();
    assert!(edit.removed.is_empty());
    assert_eq!(
        edit.groups,
        [
            FeedInsertGroup { before: "a".into(), ids: ids(&["n1", "n2"]) },
            FeedInsertGroup { before: "c".into(), ids: ids(&["x"]) },
        ]
    );
    assert_eq!(edit.tail, ["z"]);
}

#[test]
fn a_removal_is_an_edit() {
    let edit = feed_snapshot_edit(ids(&["a", "b", "c"]), ids(&["a", "c"])).unwrap();
    assert_eq!(edit.removed, ["b"]);
    assert!(edit.groups.is_empty() && edit.tail.is_empty());
}

#[test]
fn a_re_sort_rebuilds() {
    assert_eq!(feed_snapshot_edit(ids(&["a", "b", "c"]), ids(&["b", "a", "c"])), None);
}
